/* Native test fixture: actual firmware from USB RX through the engine to USB TX.
   The clock and bus peripherals live entirely in memory. */
#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "board_pins.h"
#include "drv_adc.h"
#include "drv_ad5761.h"
#include "drv_stepper.h"
#include "dwt_delay.h"
#include "proto_usb.h"
#include "stm_engine.h"
#include "usbd_cdc_if.h"

GPIO_TypeDef mock_ports[7];
static uint32_t now_us;
static bool cs_high, rvs_low, rvs_high, wrong_range, ignore_range, bad_padding;

static uint32_t reply;
static bool reading;
static uint16_t regs[256], raw = 0x8000;

uint32_t micros_u32(void) { return now_us++; }
uint32_t HAL_GetTick(void) { return now_us / 1000; }

void HAL_GPIO_WritePin(GPIO_TypeDef *port, uint16_t pin, GPIO_PinState state)
{
    if (port == ADC_CS_GPIO_Port && pin == ADC_CS_Pin) {
        cs_high = state == GPIO_PIN_SET;
        port->BSRR = 0; /* Discard the last write to the write-only register. */
    }
}

GPIO_PinState HAL_GPIO_ReadPin(GPIO_TypeDef *port, uint16_t pin)
{
    assert(port == ADC_RVS_GPIO_Port && pin == ADC_RVS_Pin);
    return rvs_high || (cs_high && !rvs_low) ? GPIO_PIN_SET : GPIO_PIN_RESET;
}

/* ADS8685 SBAS633E tables 7-5 to 7-7: a READ_HWORD returns on the next frame. */
static uint32_t sdo_word(void)
{
    if (reading) return reply;
    unsigned range = regs[0x14] ^ (wrong_range ? 1u : 0u);
    return ((uint32_t)raw << 16) | (range << 12) | ((regs[0x20] & 0xc000u) >> 4) | bad_padding;
}

static void sdi_word(uint32_t word)
{
    uint8_t addr = (uint8_t)(word >> 16);
    reading = false;
    switch (word >> 24) {
    case 0xd0:
        if (!(ignore_range && addr == 0x14)) regs[addr] = (uint16_t)word;
        break;
    case 0xc8:
        reading = true;
        reply = (uint32_t)regs[addr] << 16;
        break;
    default: assert(word == 0);
    }
}


void delay_us(uint32_t us)
{
    now_us += us;
    /* PB2/PB0 share GPIOB, PF12/PF14 share GPIOF. Sample the last BSRR
       write on each delay in the bit-banged driver, at each SCK rising edge. */
    static uint32_t tx, rx;
    static unsigned bits;
    if (ADC_CS_GPIO_Port->BSRR == (uint32_t)ADC_CS_Pin << 16) {
        cs_high = false;
        tx = bits = 0;
        rx = sdo_word();
    } else if (!cs_high && ADC_CS_GPIO_Port->BSRR == ADC_CS_Pin) {
        assert(bits == 32);
        sdi_word(tx);
        cs_high = true;
        ADC_CS_GPIO_Port->BSRR = 0;
    } else if (!cs_high && ADC_SCK_GPIO_Port->BSRR == ADC_SCK_Pin) {
        tx = (tx << 1) | (ADC_MOSI_GPIO_Port->BSRR == ADC_MOSI_Pin);
        ADC_MISO_GPIO_Port->IDR = (rx >> 31) ? ADC_MISO_Pin : 0;
        rx <<= 1;
        ++bits;
    }
}


static uint8_t seq, pong_seq, ack_seq, ack_type, ack_err, telemetry[22];
static unsigned telem_count, scan_chunks, scan_ends;
static unsigned iv_chunks, iv_ends;
static bool hold_tx;
static const uint8_t *held_slot;
static uint8_t held_copy[245];
static uint16_t held_len;
#include "pa4_saw.h"
static uint8_t xtalk_data[64 + 18000 * 16], xtalk_seq;
static unsigned received, inject;

uint8_t CDC_Transmit_HS(uint8_t *buf, uint16_t length)
{
    assert(buf[0] == 0xaa && buf[1] == 0x55 && length == buf[2] + 5);
    assert(crc16_ccitt(buf + 2, length - 4) == read_le16(buf + length - 2));
    const uint8_t *p = buf + 5;
    if (buf[3] == EVT_ACK) {
        assert(length == 9);
        ack_seq = buf[4];
        ack_type = p[0];
        ack_err = p[1];
    } else if (buf[3] == EVT_PONG) {
        assert(length == 14 && p[0] == 1 && p[1] == 1 && p[2] == (2));
        pong_seq = buf[4];
    } else if (buf[3] == EVT_TELEMETRY) {
        assert(length == 7 + sizeof(telemetry));
        memcpy(telemetry, p, sizeof(telemetry));
        ++telem_count;
    } else if (buf[3] == EVT_CROSSTALK) {
        assert(buf[4] == xtalk_seq && length > 11 && length <= 235);
        assert(read_le32(p) == received && received + length - 11 <= sizeof xtalk_data);
        memcpy(xtalk_data + received, p + 4, length - 11);
        received += length - 11;
    } else if (buf[3] == EVT_IV_CHUNK) {
        if (p[2]) {
            assert(length == 22 && read_le16(p) == 0 && p[2] == 3);
            assert(read_le16(p + 3) == (iv_ends ? 0x8003 : 0x8000));
            assert(read_le16(p + 7) == (iv_ends ? 0x8001 : 0x8002));
            assert(read_le16(p + 11) == (iv_ends ? 0x8000 : 0x8003));
            for (int i = 0; i < 3; ++i) assert(read_le16(p + 5 + 4 * i) == raw);
            ++iv_chunks;
        } else {
            assert(length == 10 && read_le16(p) == 3 && iv_chunks == iv_ends + 1);
            ++iv_ends;
        }
    } else if (buf[3] == EVT_SCAN_LINE) {
        if (p[4]) {
            /* A 2 x 65 scan must send (64 + 1) Y samples per X, for Z and ADC. */
            assert(read_le16(p) == scan_chunks / 4);
            assert(read_le16(p + 2) == (scan_chunks % 4 < 2 ? 0 : 64));
            assert(p[4] == (scan_chunks % 4 < 2 ? 64 : 1));
            assert(p[5] == scan_chunks % 2);
            ++scan_chunks;
        } else {
            assert(read_le16(p) == UINT16_MAX && !read_le16(p + 2));
            ++scan_ends;
        }
    }
    if (hold_tx) {
        assert(!held_slot && length <= sizeof(held_copy));
        held_slot = buf;
        held_len = length;
        memcpy(held_copy, buf, length);
    } else {
        proto_usb_tx_complete();
    }
    return USBD_OK;
}

static void poll_after(unsigned us)
{
    now_us += us;
    stm_engine_poll();
}

static void enqueue(uint8_t type, const uint8_t *payload, uint8_t n)
{
    uint8_t frame[245] = {0xaa, 0x55, (uint8_t)(n + 2), type, ++seq};
    assert(n <= PROTO_MAX_PAYLOAD);
    if (n) memcpy(frame + 5, payload, n);
    write_le16(frame + 5 + n, crc16_ccitt(frame + 2, n + 3));
    proto_usb_rx(frame, n + 7);
}

static void command(uint8_t type, const uint8_t *payload, uint8_t n, uint8_t expected)
{
    enqueue(type, payload, n);
    for (unsigned i = 0; i < 2000 && ack_seq != seq; ++i) poll_after(10);
    if (ack_seq != seq || ack_type != type || ack_err != expected) {
        fprintf(stderr, "cmd %02x seq %u expected %u, got %02x seq %u err %u\n",
                type, seq, expected, ack_type, ack_seq, ack_err);
        assert(false);
    }
}

static void one(uint8_t type, uint8_t value, uint8_t expected)
{
    command(type, &value, 1, expected);
}

static void check_sample(uint8_t flags)
{
    unsigned before = telem_count;
    poll_after(50000);
    for (int i = 0; i < 5; ++i) poll_after(1);
    assert(telem_count > before);
    assert(telemetry[14] == flags);
}

static void ranges(void)
{
    _Static_assert(CMD_SET_ADC_RANGE == 0x07, "wire command");
    command(0x07, NULL, 0, ERR_BAD_LEN);
    one(0x07, 4, ERR_BAD_ARG);
    one(0x07, 0xff, ERR_BAD_ARG);
    raw = 0x9587;
    for (uint8_t r = 0; r < 4; ++r) {
        one(0x07, r, ERR_OK);
        assert(regs[0x14] == r && regs[0x10] == 0x3100);
        check_sample(1u | (r << 3));
        assert(read_le16(telemetry + 12) == raw && telemetry[19] == 0);
    }
    one(CMD_SELF_TEST, 1, ERR_OK);
    check_sample(0x19);
    command(CMD_RESET, NULL, 0, ERR_OK);
    check_sample(0x19);
    assert(regs[0x14] == 3 && !stepper_position());
}

static void faults(void)
{
    regs[0x20] = 0x0c30; /* input alarms alone are not AVDD faults */
    one(0x07, 1, ERR_OK);
    check_sample(0x09);
    regs[0x20] = 0x8000;
    check_sample(0x0b);
    regs[0x20] = 0x4000;
    check_sample(0x0d);
    regs[0x20] = 0;
    bad_padding = true;
    check_sample(0x08);
    bad_padding = false;
    rvs_high = true; /* RVS must fall when CS is asserted, even after boot. */
    check_sample(0x08);
    rvs_high = false;
    wrong_range = true;
    check_sample(0x29);
    wrong_range = false;
    ignore_range = true;
    one(0x07, 2, ERR_HW_FAULT);
    check_sample(0x69);
    assert(telemetry[19] == 7);
    ignore_range = false;
    one(CMD_SELF_TEST, 1, ERR_OK);
    check_sample(0x09);
    assert(regs[0x14] == 1);
    rvs_low = true;
    one(0x07, 3, ERR_HW_FAULT);
    check_sample(0x68);
}

static void board(void)
{
    enqueue(CMD_PING, NULL, 0);
    for (unsigned i = 0; i < 10 && pong_seq != seq; ++i) poll_after(10);
    assert(pong_seq == seq);
    one(CMD_SET_BOARD, 2, ERR_BAD_ARG);
    one(CMD_SET_BOARD, 1, ERR_BAD_ARG);
    check_sample(1);
    one(0x07, 2, ERR_OK);
    check_sample(0x11);
}

static void limits(void)
{
    /* X = -10 V and Z = +5 V reach the negative supply at X-Z. */
    uint8_t all[] = {0, 0, 0, 0x80, 0, 0xc0, 0x34, 0x81};
    command(CMD_DAC_SET_ALL, all, sizeof(all), ERR_BAD_ARG);
    for (int i = 0; i < DAC_CHANNELS; ++i) assert(ad5761_code(i) == DAC_ZERO_CODE);
    write_le16(all + 4, 0xbfff); /* one code below the rail */
    command(CMD_DAC_SET_ALL, all, sizeof(all), ERR_OK);
    command(CMD_DAC_SET_ONE, (uint8_t[]){DAC_Z, 0, 0xc0}, 3, ERR_BAD_ARG);
    assert(ad5761_code(DAC_X) == 0 && ad5761_code(DAC_Z) == 0xbfff);

    /* Current point is in bounds but the automatic Z envelope would not be. */
    uint8_t p[] = {0x40, 0x83, 1, 0, 10, 0, 0, 0};
    uint8_t pid[15] = {[12] = 0x40, [13] = 0x83, [14] = 1};
    write_le32(pid, 0x3c23d70a);
    command(CMD_APPROACH_START, p, sizeof(p), ERR_BAD_ARG);
    command(CMD_PID_CFG, pid, sizeof(pid), ERR_BAD_ARG);
    assert(!stepper_running() && ad5761_code(DAC_Z) == 0xbfff);

    write_le16(all, DAC_ZERO_CODE);
    write_le16(all + 4, 0xc000);
    command(CMD_DAC_SET_ALL, all, sizeof(all), ERR_OK);
    uint8_t raster[] = {0, 0x80, 1, 0x80, 2, 0, 0, 0x80, 0, 0, 2, 0, 1, 0};
    command(CMD_SCAN_START, raster, sizeof(raster), ERR_BAD_ARG); /* last Y would reach -10 V */
    uint8_t wave[] = {DAC_Y, 3, 100, 0, 0, 0, 0, 0};
    write_le16(wave + 4, 4000);
    write_le16(wave + 6, (uint16_t)-6000);
    command(CMD_DAC_WAVE_CFG, wave, sizeof(wave), ERR_BAD_ARG);
    write_le16(wave + 6, (uint16_t)-5999);
    command(CMD_DAC_WAVE_CFG, wave, sizeof(wave), ERR_OK);
    command(CMD_DAC_SET_ONE, (uint8_t[]){DAC_X, 0, 0x80}, 3, ERR_BUSY);
    command(CMD_STOP, NULL, 0, ERR_OK);

    /* Even with Z = 0 V now, closed-loop rastering may later use the full Z span. */
    write_le16(all + 4, DAC_ZERO_CODE);
    command(CMD_DAC_SET_ALL, all, sizeof(all), ERR_OK);
    command(CMD_PID_CFG, pid, sizeof(pid), ERR_OK);
    command(CMD_SCAN_START, raster, sizeof(raster), ERR_BAD_ARG);
    command(CMD_STOP, NULL, 0, ERR_OK);
}

static void wave(void)
{
    assert(ad5761_from_mv(-10000) == 0 && ad5761_from_mv(0) == 0x8000 &&
           ad5761_from_mv(10000) == UINT16_MAX);
    uint8_t p[] = {DAC_X, 3, 100, 0, 0, 0, 0, 0};
    write_le16(p + 4, 6000);
    write_le16(p + 6, 4001);
    command(CMD_DAC_WAVE_CFG, p, sizeof(p), ERR_BAD_ARG);
    write_le16(p + 6, (uint16_t)-4001);
    command(CMD_DAC_WAVE_CFG, p, sizeof(p), ERR_BAD_ARG);
    write_le16(p + 6, (uint16_t)-4000);
    command(CMD_DAC_WAVE_CFG, p, sizeof(p), ERR_OK);
    one(0x07, 2, ERR_BUSY);
    assert(!regs[0x14]);
    command(CMD_STOP, NULL, 0, ERR_OK);
    one(0x07, 2, ERR_OK);
}

static void iv(void)
{
    uint8_t set[] = {DAC_BIAS, 0x34, 0x81};
    uint8_t sweep[] = {0, 0x70, 0, 0x91, 1, 0, 4, 0};
    command(CMD_DAC_SET_ONE, set, sizeof(set), ERR_OK);
    for (unsigned direction = 0; direction < 2; ++direction) {
        uint8_t range[] = {0, 0, 0, 0, 1, 0, 1, 0};
        write_le16(range + (direction ? 0 : 2), UINT16_MAX);
        command(CMD_IV_START, range, sizeof(range), ERR_BAD_ARG); /* 65,536 points */
        write_le16(range, direction ? 0x8003 : 0x8000);
        write_le16(range + 2, direction ? 0x8000 : 0x8003);
        write_le16(range + 4, 2); /* step does not divide span */
        command(CMD_IV_START, range, sizeof(range), ERR_OK);
        for (int j = 0; j < 100 && iv_ends == direction; ++j) poll_after(1000);
        assert(iv_ends == direction + 1 && ad5761_code(DAC_BIAS) == 0x8134);
    }
    for (int i = 0; i < 3; ++i) {
        command(CMD_IV_START, sweep, sizeof(sweep), ERR_OK);
        assert(ad5761_code(DAC_BIAS) == 0x7000);
        one(0x07, 3, ERR_BUSY);
        if (i == 0) command(CMD_STOP, NULL, 0, ERR_OK);
        if (i == 1) { proto_usb_host_closed(); poll_after(0); }
        if (i == 2) { raw = UINT16_MAX; poll_after(6000); }
        assert(ad5761_code(DAC_BIAS) == 0x8134);
    }
}

static void initial_z_sweep(const uint8_t *p)
{
    raw = 0x8000;
    command(CMD_APPROACH_START, p, 8, ERR_OK); /* legacy, no explicit gains */
    for (int i = 0; i < 10000 && ad5761_code(DAC_Z) != 50000; ++i) {
        poll_after(1000);
        assert(!stepper_running() && stepper_position() == 0);
    }
    assert(ad5761_code(DAC_Z) == 50000);
    for (int i = 0; i < 20 && ad5761_code(DAC_Z) != 10000; ++i) poll_after(1000);
    assert(ad5761_code(DAC_Z) == 10000 && !stepper_running());
}

static void approach(void)
{
    uint8_t p[20] = {0, 0, 2, 0, 10, 0, 0, 0};
    uint8_t pid[15] = {[14] = 1};
    write_le16(p, 33600);
    write_le16(pid + 12, 33600);
    write_le32(pid, 0x3c23d70a); /* Kp = 0.01 */
    command(CMD_APPROACH_START, p, 8, ERR_BAD_ARG); /* zero bias */
    command(CMD_PID_CFG, pid, sizeof(pid), ERR_BAD_ARG);
    command(CMD_DAC_SET_ONE, (uint8_t[]){DAC_BIAS, 0x34, 0x81}, 3, ERR_OK);
    command(CMD_APPROACH_START, p, 19, ERR_BAD_LEN);
    const uint32_t bad_gain[] = {0, 0xbf800000, 0x7fc00000, 0x7f800000}; /* zero, -1, NaN, inf */
    for (unsigned i = 0; i < 4; ++i) {
        write_le32(pid, bad_gain[i]);
        write_le32(p + 8, bad_gain[i]);
        command(CMD_PID_CFG, pid, sizeof(pid), ERR_BAD_ARG);
        command(CMD_APPROACH_START, p, 20, ERR_BAD_ARG);
    }
    write_le32(pid, 0x3c23d70a);
    const uint16_t invalid[] = {0x8000, 0, UINT16_MAX};
    for (unsigned i = 0; i < 3; ++i) {
        write_le16(p, invalid[i]);
        write_le16(pid + 12, invalid[i]);
        command(CMD_APPROACH_START, p, 8, ERR_BAD_ARG);
        command(CMD_PID_CFG, pid, sizeof(pid), ERR_BAD_ARG);
    }
    write_le16(p, 33600);
    write_le16(pid + 12, 33600);
    command(CMD_PID_CFG, pid, sizeof(pid), ERR_OK);
    command(CMD_DAC_SET_ONE, (uint8_t[]){DAC_BIAS, 0, 0x80}, 3, ERR_BUSY);
    one(0x07, 1, ERR_BUSY);
    one(CMD_SELF_TEST, 1, ERR_BUSY);
    command(CMD_STOP, NULL, 0, ERR_OK);
    const uint16_t unsafe[] = {0, UINT16_MAX, 33600, 31936};
    for (unsigned i = 0; i < 4; ++i) {
        raw = unsafe[i];
        if (i < 2) command(CMD_PID_CFG, pid, sizeof(pid), ERR_HW_FAULT);
        command(CMD_APPROACH_START, p, 8, ERR_HW_FAULT);
        assert(!stepper_running() && stepper_position() == 0 && ad5761_code(DAC_Z) == 0x8000);
    }
    initial_z_sweep(p);
    raw = UINT16_MAX; /* became invalid between retract and the first move */
    poll_after(6000);
    check_sample(1);
    assert(telemetry[19] == 7 && !stepper_running() && stepper_position() == 0);

    initial_z_sweep(p);
    for (int i = 0; i < 10 && stepper_position() == 0; ++i) poll_after(1000);
    assert(stepper_position() == 1);
    raw = 31936; /* Opposite polarity threshold crossed during a two-step batch. */
    for (int i = 0; i < 30; ++i) poll_after(1000);
    check_sample(1);
    assert(telemetry[19] == 7 && !stepper_running() && stepper_position() == 1);
    assert(ad5761_code(DAC_Z) == 10000);
}

static void scan(void)
{
    uint8_t p[] = {0xfc, 0x7f, 0xfd, 0x7f, 2, 0, 3, 0x80, 67, 0x80, 65, 0, 1, 0};
    command(CMD_SCAN_START, p, sizeof(p), ERR_OK);
    assert(ad5761_code(DAC_X) > 0x7ffc && ad5761_code(DAC_Y) < 0x8003);
    one(CMD_SELF_TEST, 1, ERR_BUSY);
    if (drv_adc_get_board() == BOARD_MODE_SELF) one(0x07, 1, ERR_BUSY);
    for (int i = 0; i < 5000 && !scan_ends; ++i) {
        int prev_y = ad5761_code(DAC_Y);
        poll_after(1000);
        int dy = ad5761_code(DAC_Y) - prev_y;
        assert(dy >= -1 && dy <= 1);
    }
    assert(scan_chunks == 8 && scan_ends == 1);
    assert(ad5761_code(DAC_X) == 0x7ffd && ad5761_code(DAC_Y) == 0x8003);
}

static void cc(void)
{
    command(CMD_DAC_SET_ONE, (uint8_t[]){DAC_BIAS, 0x34, 0x81}, 3, ERR_OK);
    uint8_t p[20] = {0, 0, 2, 0, 10, 0, 0, 0};
    write_le16(p, 33600);
    write_le32(p + 8, 0x3c23d70a); /* Kp = 0.01, Ki = Kd = 0 */
    command(CMD_APPROACH_START, p, sizeof(p), ERR_OK);
    bool saw_min = false;
    for (int i = 0; i < 1000; ++i) {
        assert(!stepper_running() && stepper_position() == 0);
        if (ad5761_code(DAC_Z) == 10000) saw_min = true;
        if (saw_min && ad5761_code(DAC_Z) > 10000) break;
        poll_after(1000);
    }
    uint16_t z = ad5761_code(DAC_Z);
    assert(saw_min && z > 10000);
    raw = 34000;
    poll_after(4000); /* First threshold crossing, stay at this Z. */
    assert(ad5761_code(DAC_Z) == z && !stepper_running());
    poll_after(4000); /* Confirm it at this Z, then enter constant current. */
    raw = 32868;
    poll_after(2000);
    assert(ad5761_code(DAC_Z) == z); /* Nonzero error, but no first-update jump. */
    raw = 32818;
    poll_after(2000);
    assert(ad5761_code(DAC_Z) > z); /* Lower current causes the P term to respond. */
    raw = 32868;
    check_sample(1);
    assert(telemetry[19] == 4 && ad5761_code(DAC_Z) == z);
    scan();
    check_sample(1);
    assert(telemetry[19] == 4 && ad5761_code(DAC_Z) == z && stepper_position() == 0);
    command(CMD_STOP, NULL, 0, ERR_OK);
    check_sample(1);
    assert(telemetry[19] == 0 && !stepper_running());
}

static void jog(void)
{
    uint8_t p[] = {1, 0xd0, 7};
    command(CMD_MOTOR_JOG, p, sizeof(p), ERR_OK);
    assert(stepper_running());
    one(0x07, 3, ERR_BUSY);
    command(CMD_MOTOR_ZERO, NULL, 0, ERR_BUSY);
    poll_after(600001);
    assert(!stepper_running());
    hold_tx = true;
    poll_after(10);
    assert(held_slot);
    proto_usb_host_closed();
    poll_after(0);
    unsigned before = telem_count;
    enqueue(0x07, (uint8_t[]){2}, 1);
    poll_after(100000);
    assert(!memcmp(held_slot, held_copy, held_len));
    hold_tx = false;
    proto_usb_tx_complete();
    poll_after(100000);
    assert(ack_type == 0x07 && ack_seq == seq && ack_err == (ERR_OK) && telem_count == before);
}

static uint16_t pa4_level;
void test_pa4_code(uint16_t code) { pa4_level = code; }

static void pa4_test(void)
{
    uint8_t req[] = {'P','A','4','S',255,15,2,0};
    assert(!pa4_saw_active());
    command(0x14, req, 7, ERR_BAD_LEN);
    req[5] = 16;
    command(0x14, req, 8, ERR_BAD_ARG);
    req[5] = 15;
    req[7] = 2;
    command(0x14, req, 8, ERR_BAD_ARG);
    req[7] = 0;
    ad5761_write(DAC_X, 32769);
    command(0x14, req, 8, ERR_BUSY);
    ad5761_write(DAC_X, 32768);
    command(0x14, req, 8, ERR_OK);
    check_sample(1);
    assert(telemetry[19] == 2 && telemetry[20] == 4 && telemetry[21] == 1);
    command(0x14, req, 8, ERR_BUSY);
    command(0x13, (uint8_t[]){'X','T','1','6',0}, 5, ERR_BUSY);
    command(CMD_DAC_SET_ONE, (uint8_t[]){0,1,128}, 3, ERR_BUSY);
    one(0x07, 3, ERR_BUSY);
    for (unsigned i = 1; i <= 4000; i++) {
        assert(pa4_saw_active());
        TIM6_DAC_IRQHandler();
        assert(pa4_level == (i%2000)*4095/1999);
    }
    assert(!pa4_saw_active());
    check_sample(1);
    assert(telemetry[19] == 0 && telemetry[21] == 0);
    command(0x14, req, 8, ERR_OK);
    command(0x14, (uint8_t[]){'P','A','4','S',0,0,0,0}, 8, ERR_OK);
    assert(!pa4_saw_active());
    command(0x14, req, 8, ERR_OK);
    command(CMD_STOP, NULL, 0, ERR_OK);
    assert(!pa4_saw_active());
    command(0x14, req, 8, ERR_OK);
    proto_usb_host_closed();
    poll_after(1);
    assert(!pa4_saw_active());
    for(unsigned ch = 0; ch < 4; ch++) assert(ad5761_code(ch) == 32768);
}

uint32_t xtalk_test_frame(unsigned ch, unsigned i)
{
    assert(ch < 4 && i < 18000);
    if (i == 5000) {
        if (inject == 1) return 0x80003400;
        if (inject == 2) proto_usb_host_closed();
        if (inject == 3) enqueue(CMD_STOP, NULL, 0);
    }
    return 0x80003000;
}

static void crosstalk(void)
{
    uint8_t request[] = {'X','T','1','6',0};
    command(0x13, request, 4, ERR_BAD_LEN);
    command(0x13, request, 5, ERR_BUSY); /* telemetry still enabled */
    command(CMD_SET_STREAM, (uint8_t[]){0,50,0}, 3, ERR_OK);
    command(0x13, request, 5, ERR_HW_FAULT); /* wrong ADC range */
    one(CMD_SET_ADC_RANGE, 3, ERR_OK);
    command(0x13, (uint8_t[]){0,0,0,0,0}, 5, ERR_BAD_ARG);
    request[4] = 4;
    command(0x13, request, 5, ERR_BAD_ARG);
    request[4] = 0;
    ad5761_write(DAC_Y, 32769);
    command(0x13, request, 5, ERR_BUSY);
    assert(ad5761_code(DAC_Y) == 32769);
    ad5761_write(DAC_Y, 32768);
    for (unsigned ch = 0; ch < 4; ch++) {
        request[4] = ch;
        received = 0;
        xtalk_seq = seq + 1;
        command(0x13, request, 5, ERR_OK);
        for (unsigned k = 0; k < 1500; k++) poll_after(1);
        assert(received == sizeof xtalk_data);
        assert(read_le32(xtalk_data) == (0x58324831));
        assert(read_le32(xtalk_data + 28) == (3));
        assert(read_le32(xtalk_data + 60) == (1));
        assert(read_le32(xtalk_data + 4) == 160 && read_le32(xtalk_data + 20) == ch);
        assert(read_le32(xtalk_data + 24) == 18000 && read_le32(xtalk_data + 40) == 15);
        assert(read_le32(xtalk_data + 48) == 12000);
        for (unsigned k = 0; k < 18000; k++) {
            const uint8_t *p = xtalk_data + 64 + k*16;
            assert(read_le16(p + 14) == k && read_le32(p + 8) == (0x80003000));
            assert(read_le32(p + 4)-read_le32(p) == (49u)*550u);
            uint16_t code = read_le16(p + 12);
            if (k < 4500 || k >= 13500) assert(code == 32768);
            else assert(code >= 31130 && code <= 34406);
            if (k >= 9000 && k < 13500) assert(code + read_le16(p + 12 - 4500*16) == 65536);
        }
        char path[] = "0.raw";
        path[0] += ch;
        FILE *out = fopen(path, "wb");
        assert(out && fwrite(xtalk_data, 1, received, out) == received);
        fclose(out);
    }
    for (inject = 2; inject <= 3; ++inject) {
        received = 0;
        enqueue(0x13, request, 5);
        for (unsigned k = 0; k < 50; k++) poll_after(1);
        assert(!received && !stepper_running());
        if (inject == 3) assert(ack_type == CMD_STOP && ack_err == ERR_OK);
        for (unsigned ch = 0; ch < 4; ch++) assert(ad5761_code(ch) == 32768);
    }
    inject = 1;
    received = 0;
    xtalk_seq = seq + 1;
    command(0x13, request, 5, ERR_HW_FAULT);
    for (unsigned k = 0; k < 400; k++) poll_after(1);
    assert(received == 64+5001*16 && read_le32(xtalk_data + 12) == 3);
    assert(read_le32(xtalk_data + 40) == 15);
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    stm_engine_init();
    proto_usb_link(true);
    poll_after(0);
    poll_after(50000);
    assert(telem_count == 0 && regs[0x10] == (0x3100) && regs[0x14] == 0);
    command(CMD_SET_STREAM, (uint8_t[]){1, 50, 0}, 3, ERR_OK);
    check_sample(1);
    assert(telemetry[19] == 0);
    if (!strcmp(argv[1], "ranges")) ranges();
    else if (!strcmp(argv[1], "faults")) faults();
    else if (!strcmp(argv[1], "board")) board();
    else if (!strcmp(argv[1], "wave")) wave();
    else if (!strcmp(argv[1], "limits")) limits();
    else if (!strcmp(argv[1], "iv")) iv();
    else if (!strcmp(argv[1], "approach")) approach();
    else if (!strcmp(argv[1], "scan")) scan();
    else if (!strcmp(argv[1], "cc")) cc();
    else if (!strcmp(argv[1], "jog")) jog();
    else if (!strcmp(argv[1], "crosstalk")) crosstalk();
    else if (!strcmp(argv[1], "pa4")) pa4_test();
    else return 1;
    printf("%s %s OK\n", "H2", argv[1]);
    return 0;
}
