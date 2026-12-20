#include "proto_usb.h"
#include "stm32h7xx_hal.h"
#include "usbd_cdc_if.h"
#include <stdatomic.h>
#include <string.h>

enum {
    SOF0 = 0xAA, SOF1 = 0x55, RX_SIZE = 2048, TX_SLOTS = 64,
    MAX_FRAME = PROTO_MAX_PAYLOAD + 7, PARTIAL_TIMEOUT_MS = 100,
    /* Host -> MCU only. Extended APPROACH carries 20 bytes plus TYPE and SEQ. */
    MAX_COMMAND_LEN = 20 + 2, STOP_FRAME_SIZE = 7,
};
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "RX indices must be lock-free");

static uint8_t rx[RX_SIZE];
static atomic_uint rx_head, rx_tail, rx_overflow;
static uint32_t rx_consume_to, partial_head, partial_since;
static bool partial;
static uint32_t stop_cursor, stop_end;
static bool stop_found;
static volatile uint32_t rx_session_start;

static struct {
    /* The USB FIFO implementation may read the final word past the frame end. */
    _Alignas(uint32_t) uint8_t bytes[(MAX_FRAME + 3) & ~3u];
    uint16_t length;
} tx[TX_SLOTS];
static unsigned tx_head, tx_tail;
static bool tx_active;
static volatile bool tx_done;
static volatile unsigned link_epoch;
static volatile bool host_closed;
static unsigned seen_epoch;

static uint16_t crc_byte(uint16_t crc, uint8_t byte)
{
    crc ^= (uint16_t)byte << 8;
    for (unsigned bit = 0; bit < 8; ++bit) {
        uint16_t poly = (crc & 0x8000u) ? 0x1021u : 0;
        crc = (uint16_t)((crc << 1) ^ poly);
    }
    return crc;
}

uint16_t crc16_ccitt(const uint8_t *data, size_t length)
{
    uint16_t crc = 0xFFFF;
    for (size_t i = 0; i < length; ++i) {
        crc = crc_byte(crc, data[i]);
    }
    return crc;
}

void proto_usb_rx(const uint8_t *data, uint32_t length)
{
    uint32_t head = atomic_load_explicit(&rx_head, memory_order_relaxed);
    uint32_t tail = atomic_load_explicit(&rx_tail, memory_order_acquire);
    if (atomic_load_explicit(&rx_overflow, memory_order_relaxed)) {
        return;
    }
    if (length > RX_SIZE - (head - tail)) {
        /* Keep the gap out of the parser. Foreground discards the overrun burst. */
        atomic_store_explicit(&rx_overflow, 1, memory_order_release);
        return;
    }
    for (uint32_t i = 0; i < length; ++i) {
        rx[(head + i) & (RX_SIZE - 1)] = data[i];
    }
    atomic_store_explicit(&rx_head, head + length, memory_order_release);
}

void proto_usb_link(bool open)
{
    /* The low bit is the current link state. Every open starts a new session. */
    rx_session_start = atomic_load_explicit(&rx_head, memory_order_relaxed);
    link_epoch = ((link_epoch + 2u) & ~1u) | open;
}

void proto_usb_host_closed(void)
{
    /* DTR low or suspend: cancel motion in the foreground. A transfer may
       still own the current TX slot until its completion callback. */
    rx_session_start = atomic_load_explicit(&rx_head, memory_order_relaxed);
    host_closed = true;
}

void proto_usb_tx_complete(void)
{
    tx_done = true;
}

bool proto_usb_poll(void)
{
    uint32_t primask = __get_PRIMASK();
    __disable_irq();
    bool reconfigured = link_epoch != seen_epoch;
    bool changed = reconfigured || host_closed;
    if (changed) {
        host_closed = false;
        if (reconfigured) {
            /* Deinit/reset has relinquished the previous USB buffers. */
            seen_epoch = link_epoch;
            tx_head = tx_tail = 0;
            tx_active = tx_done = false;
        } else {
            tx_head = tx_tail + (tx_active ? 1u : 0u);
        }
        partial = stop_found = false;
        stop_cursor = rx_session_start;
        atomic_store_explicit(&rx_tail, rx_session_start, memory_order_release);
        atomic_store_explicit(&rx_overflow, 0, memory_order_release);
    }
    if (tx_active && tx_done) {
        tx_done = tx_active = false;
        ++tx_tail;
    }
    if (!tx_active && tx_tail != tx_head) {
        unsigned slot = tx_tail % TX_SLOTS;
        tx_active = CDC_Transmit_HS(tx[slot].bytes, tx[slot].length) == USBD_OK;
    }
    __set_PRIMASK(primask);
    return changed;
}

bool proto_usb_connected(void)
{
    return (seen_epoch & 1u) != 0;
}

/* The host must remain quiet for one finite record. Never consume a STOP,
   a partial command or a link change here. The normal parser owns them. */
bool proto_capture_cancelled(void)
{
    return !proto_usb_connected() || seen_epoch != link_epoch || host_closed ||
           atomic_load_explicit(&rx_overflow, memory_order_acquire) ||
           atomic_load_explicit(&rx_head, memory_order_acquire) !=
           atomic_load_explicit(&rx_tail, memory_order_relaxed);
}

static uint8_t rx_byte(uint32_t index)
{
    return rx[index & (RX_SIZE - 1)];
}

static bool frame_crc_ok(uint32_t start, uint8_t length)
{
    uint16_t crc = 0xFFFF;
    for (unsigned i = 0; i <= length; ++i) {
        crc = crc_byte(crc, rx_byte(start + 2u + i));
    }
    uint16_t received = rx_byte(start + 3u + length) |
                        (uint16_t)rx_byte(start + 4u + length) << 8;
    return crc == received;
}

/* Search frame boundaries, never the payload of a possible valid command.
   An incomplete oversized envelope cannot be a command. Look past it only
   for a CRC-verified STOP. Otherwise leave it buffered for a length NACK. */
static bool find_stop(uint32_t *cursor, uint32_t head)
{
    uint32_t pos = *cursor;
    bool oversized = false;
    while (head - pos >= 3) {
        uint8_t length = rx_byte(pos + 2);
        if (rx_byte(pos) != SOF0 || rx_byte(pos + 1) != SOF1 ||
            length < 2 || length > PROTO_MAX_PAYLOAD + 2) {
            ++pos;
            continue;
        }
        unsigned size = (unsigned)length + 5;
        if (head - pos < size) {
            if (length <= MAX_COMMAND_LEN) break;
            oversized = true;
            ++pos;
            continue;
        }
        if (!frame_crc_ok(pos, length)) {
            ++pos;
            continue;
        }
        if (length == 2 && rx_byte(pos + 3) == CMD_STOP) {
            *cursor = pos + size;
            return true;
        }
        pos += size;
    }
    /* Recheck a fragmented oversized frame as a whole on the next call. */
    if (!oversized) *cursor = pos;
    return false;
}

bool proto_stop_pending(void)
{
    if (atomic_load_explicit(&rx_overflow, memory_order_acquire)) {
        return true;
    }
    uint32_t tail = atomic_load_explicit(&rx_tail, memory_order_relaxed);
    if (stop_found && (int32_t)(tail - stop_end) < 0) {
        return true;
    }
    stop_found = false;
    if ((int32_t)(stop_cursor - tail) < 0) {
        stop_cursor = tail;
    }
    uint32_t head = atomic_load_explicit(&rx_head, memory_order_acquire);
    if (find_stop(&stop_cursor, head)) {
        stop_end = stop_cursor;
        stop_found = true;
        return true;
    }
    return false;
}

bool proto_peek(proto_frame_t *frame)
{
    uint32_t head = atomic_load_explicit(&rx_head, memory_order_acquire);
    uint32_t tail = atomic_load_explicit(&rx_tail, memory_order_relaxed);
    if (atomic_load_explicit(&rx_overflow, memory_order_acquire)) {
        head = atomic_load_explicit(&rx_head, memory_order_acquire);
        atomic_store_explicit(&rx_tail, head, memory_order_release);
        atomic_store_explicit(&rx_overflow, 0, memory_order_release);
        partial = stop_found = false;
        stop_cursor = head;
        return false;
    }

    while (head - tail >= 2) {
        if (rx_byte(tail) != SOF0 || rx_byte(tail + 1) != SOF1) {
            ++tail;
            continue;
        }
        if (head - tail == 2) {
            break;
        }
        uint8_t length = rx_byte(tail + 2);
        if (length < 2 || length > PROTO_MAX_PAYLOAD + 2) {
            ++tail;
            continue;
        }
        if (head - tail < (unsigned)length + 5u) {
            uint32_t after_stop = tail;
            if (length > MAX_COMMAND_LEN && find_stop(&after_stop, head)) {
                tail = after_stop - STOP_FRAME_SIZE;
                continue;
            }
            uint32_t now = HAL_GetTick();
            if (!partial || head != partial_head) {
                partial = true;
                partial_head = head;
                partial_since = now;
            }
            if (now - partial_since < PARTIAL_TIMEOUT_MS) {
                break;
            }
            ++tail;
            partial = false;
            continue;
        }

        frame->type = rx_byte(tail + 3);
        frame->seq = rx_byte(tail + 4);
        frame->length = length - 2;
        frame->crc_ok = frame_crc_ok(tail, length);
        if (frame->crc_ok) {
            for (unsigned i = 0; i < frame->length; ++i) {
                frame->payload[i] = rx_byte(tail + 5u + i);
            }
        }
        rx_consume_to = tail + (frame->crc_ok ? (unsigned)length + 5u : 1u);
        atomic_store_explicit(&rx_tail, tail, memory_order_release);
        partial = false;
        return true;
    }
    if (head - tail == 1 && rx_byte(tail) != SOF0) {
        ++tail;
    }
    atomic_store_explicit(&rx_tail, tail, memory_order_release);
    return false;
}

void proto_consume(void)
{
    atomic_store_explicit(&rx_tail, rx_consume_to, memory_order_release);
}

unsigned proto_tx_free(void)
{
    return TX_SLOTS - (tx_head - tx_tail);
}

bool proto_send(uint8_t type, uint8_t seq, const uint8_t *payload, uint8_t length)
{
    if (!proto_usb_connected() || proto_tx_free() == 0 || length > PROTO_MAX_PAYLOAD) {
        return false;
    }
    unsigned slot = tx_head % TX_SLOTS;
    uint8_t *bytes = tx[slot].bytes;
    bytes[0] = SOF0;
    bytes[1] = SOF1;
    bytes[2] = length + 2;
    bytes[3] = type;
    bytes[4] = seq;
    if (length != 0) {
        memcpy(bytes + 5, payload, length);
    }
    write_le16(bytes + 5 + length, crc16_ccitt(bytes + 2, (size_t)length + 3));
    tx[slot].length = length + 7;
    ++tx_head;
    return true;
}
