#ifndef PROTO_USB_H
#define PROTO_USB_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum {
    CMD_PING = 0x01, CMD_STOP, CMD_RESET, CMD_SELF_TEST, CMD_SET_STREAM,
    CMD_SET_BOARD = 0x06, CMD_SET_ADC_RANGE = 0x07,
    CMD_DAC_SET_ONE = 0x10, CMD_DAC_SET_ALL, CMD_DAC_WAVE_CFG, CMD_CROSSTALK,
    CMD_PA4_SAW = 0x14,
    CMD_MOTOR_MOVE = 0x20, CMD_MOTOR_JOG, CMD_MOTOR_ZERO,
    CMD_APPROACH_START = 0x30, CMD_PID_CFG, CMD_SCAN_START, CMD_IV_START,
    EVT_ACK = 0x80, EVT_PONG, EVT_TELEMETRY, EVT_SELF_TEST, EVT_SCAN_LINE, EVT_IV_CHUNK, EVT_CROSSTALK,
};

typedef enum {
    ERR_OK, ERR_BAD_LEN, ERR_BAD_ARG, ERR_BUSY, ERR_HW_FAULT, ERR_CRC, ERR_UNKNOWN_CMD,
} proto_error_t;

enum { PROTO_MAX_PAYLOAD = 238 };

typedef struct {
    uint8_t type, seq, length;
    bool crc_ok;
    uint8_t payload[PROTO_MAX_PAYLOAD];
} proto_frame_t;

/* USB IRQ entry points. */
void proto_usb_rx(const uint8_t *data, uint32_t length);
void proto_usb_link(bool open);
void proto_usb_tx_complete(void);
void proto_usb_host_closed(void);

/* Foreground entry points. Poll returns true when the CDC session changes. */
bool proto_usb_poll(void);
bool proto_usb_connected(void);
bool proto_capture_cancelled(void);
bool proto_stop_pending(void);
bool proto_peek(proto_frame_t *frame);
void proto_consume(void);
unsigned proto_tx_free(void);
bool proto_send(uint8_t type, uint8_t seq, const uint8_t *payload, uint8_t length);
uint16_t crc16_ccitt(const uint8_t *data, size_t length);

static inline uint16_t read_le16(const uint8_t *p)
{
    return (uint16_t)(p[0] | ((uint16_t)p[1] << 8));
}

static inline uint32_t read_le32(const uint8_t *p)
{
    return (uint32_t)read_le16(p) | ((uint32_t)read_le16(p + 2) << 16);
}

static inline void write_le16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
}

static inline void write_le32(uint8_t *p, uint32_t v)
{
    write_le16(p, (uint16_t)v);
    write_le16(p + 2, (uint16_t)(v >> 16));
}

#endif
