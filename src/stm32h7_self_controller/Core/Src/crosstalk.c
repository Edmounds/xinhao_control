/* Finite H2 synchronous DAC/ADC measurement. No USB transmission in
 * the sampling loop. A new host request or link change aborts the drive. */
#include "board_pins.h"
#include "drv_ad5761.h"
#include "drv_adc.h"
#include "dwt_delay.h"
#include "crosstalk.h"
#include <string.h>

_Static_assert(CONTROLLER_PINOUT == 2, "H2 pinout only");
enum { MAGIC = 0x58324831, VERSION = 1, RANGE = 3, LIMIT = 640, ADC_US = 49 };
enum { N = 18000, QUARTER = N/4, RATE = 12000, TONE = 160, PERIOD = RATE / TONE };
enum { XT_OK, TIMING_ERR, RVS_ERR, FRAME_ERR, RAIL_ERR, INPUT_ERR, CANCELLED, END_ERR };
_Static_assert(RATE % TONE == 0 && QUARTER % PERIOD == 0, "Integer cycles per phase");
typedef struct {
    uint32_t dac_ticks, adc_ticks, frame;
    uint16_t dac_code, index;
} sample_t;
typedef struct {
    uint32_t magic, tone_hz, state, error, core_hz, channel, count, range;
    uint32_t start_test, end_test, zero_mask, checksum, rate, late_ticks, failure_index, version;
    sample_t samples[N];
} record_t;
_Static_assert(sizeof(record_t) == 64 + N*16, "Host layout");
static record_t rec;
static uint32_t sent, total;
static uint8_t reply_seq;
#ifndef XTALK_TEST
static const uint16_t selects[4] = {DAC_SYNC1_Pin, DAC_SYNC2_Pin, DAC_SYNC3_Pin, DAC_SYNC4_Pin};
static uint32_t us, half_bit;
#endif
/* round(0.5 V * 32768 / 10 V * sin(2*pi*i/75)). */
static const int16_t sine[PERIOD] = {
    0, 137, 273, 407, 539, 666, 789, 907, 1018, 1122, 1218, 1305, 1383, 1452, 1510,
    1558, 1595, 1621, 1635, 1638, 1629, 1609, 1578, 1536, 1482, 1419, 1345, 1262, 1171, 1071,
    963, 849, 728, 603, 474, 341, 205, 69, -69, -205, -341, -474, -603, -728, -849,
    -963, -1071, -1171, -1262, -1345, -1419, -1482, -1536, -1578, -1609, -1629, -1638, -1635, -1621, -1595,
    -1558, -1510, -1452, -1383, -1305, -1218, -1122, -1018, -907, -789, -666, -539, -407, -273, -137,
};

static uint16_t command_code(unsigned i)
{
    if (i < QUARTER || i >= 3*QUARTER) return DAC_ZERO_CODE;
    int16_t delta = sine[i % PERIOD];
    return DAC_ZERO_CODE + (i < 2*QUARTER ? delta : -delta);
}

static void center(void)
{
    const uint16_t zero[] = {32768,32768,32768,32768};
    ad5761_write_all(zero);
    rec.zero_mask = 0;
    for (unsigned i = 0; i < 4; ++i)
        if (ad5761_code(i) == DAC_ZERO_CODE) rec.zero_mask |= 1u << i;
}

static uint32_t check_frame(uint32_t frame)
{
    uint32_t raw = frame >> 16;
    if ((frame & 0xffffu) != 0x3000u) return FRAME_ERR;
    if (!raw || raw == 65535u) return RAIL_ERR;
    return raw < 32768-LIMIT || raw > 32768+LIMIT ? INPUT_ERR : XT_OK;
}

#ifndef XTALK_TEST
static inline uint32_t ticks(void) { return DWT->CYCCNT; }
static inline void wait_until(uint32_t target)
{
    while ((int32_t)(ticks() - target) < 0) {}
}
static inline void pause_bit(void) { wait_until(ticks() + half_bit); }


/* Shift 24 bits, then wait for the scheduled SYNC rising edge. */
static inline void shift_dac(uint16_t pin, uint16_t code)
{
    const uint32_t word = 0x030000u | code;
    GPIOE->BSRR = (uint32_t)pin << 16;
    pause_bit();
    for (uint32_t bit = 1u << 23; bit; bit >>= 1) {
        GPIOE->BSRR = DAC_SCLK_Pin | ((word & bit) ? DAC_SDI_Pin : (uint32_t)DAC_SDI_Pin << 16);
        pause_bit();
        GPIOE->BSRR = (uint32_t)DAC_SCLK_Pin << 16;
        pause_bit();
    }
}

static inline bool rvs(void) { return (ADC_RVS_GPIO_Port->IDR & ADC_RVS_Pin) != 0; }

/* ADC stays in standard SPI mode 0. SDI is held at zero throughout (NOP).
 * Read the conversion from the PREVIOUS CS rising edge. */
static inline uint32_t shift_adc(void)
{
    uint32_t word = 0;
    for (unsigned i = 0; i < 32; ++i) {
        pause_bit();
        ADC_SCK_GPIO_Port->BSRR = ADC_SCK_Pin;
        pause_bit();
        word = (word << 1) | !!(ADC_MISO_GPIO_Port->IDR & ADC_MISO_Pin);
        ADC_SCK_GPIO_Port->BSRR = (uint32_t)ADC_SCK_Pin << 16;
    }
    return word;
}

static uint32_t capture(unsigned ch)
{
    const uint32_t hz = rec.core_hz, period = hz / RATE, rem = hz % RATE;
    const uint16_t sync = selects[ch];
    ADC_MOSI_GPIO_Port->BSRR = (uint32_t)ADC_MOSI_Pin << 16;
    uint32_t origin = ticks() + 100 * us, t = origin, fraction = 0;
    for (unsigned i = 0; i <= N; ++i) {
        /* Last iteration clocks out sample N-1 and writes only midscale. */
        if (proto_capture_cancelled()) return CANCELLED;
        uint16_t code = command_code(i);
        wait_until(t - 24 * us);
        shift_dac(sync, code);
        wait_until(t);
        GPIOE->BSRR = sync;
        uint32_t dac = ticks();
        if (dac - t > 2 * us) return TIMING_ERR;
        if (!rvs()) return RVS_ERR;
        wait_until(t + 8 * us);
        ADC_CS_GPIO_Port->BSRR = (uint32_t)ADC_CS_Pin << 16;
        pause_bit();
        bool low = !rvs();
        uint32_t frame = shift_adc();
        const uint32_t sample_time = t + ADC_US * us;
        wait_until(sample_time);
        ADC_CS_GPIO_Port->BSRR = ADC_CS_Pin;
        uint32_t adc = ticks();
        if (i) {
            rec.samples[i-1].frame = frame;
            rec.count = i;
            uint32_t error = check_frame(frame);
            if (error) return error;
        }
        if (!low) return RVS_ERR;
        uint32_t lag = adc - sample_time;
        if (lag > rec.late_ticks) rec.late_ticks = lag;
        if (lag > 2 * us) return TIMING_ERR;
        if (i < N) {
            rec.samples[i] = (sample_t){dac - origin, adc - origin, 0, code, i};
        }
        t += period;
        fraction += rem;
        if (fraction >= RATE) { fraction -= RATE; ++t; }
    }
    return XT_OK;
}
#else
/* Native test fixture exercises the same scheduler's data format, command
 * gating and USB flow control without touching GPIO or enabling a DAC. */
extern uint32_t xtalk_test_frame(unsigned ch, unsigned i);
static uint32_t capture(unsigned ch)
{
    for (unsigned i = 0; i < N; i++) {
        if (proto_capture_cancelled()) return CANCELLED;
        uint32_t t = (uint64_t)i * rec.core_hz / RATE;
        uint32_t frame = xtalk_test_frame(ch, i);
        rec.samples[i] = (sample_t){t, t + ADC_US*(rec.core_hz/1000000u), frame, command_code(i), i};
        rec.count = i + 1;
        uint32_t error = check_frame(frame);
        if (error) return error;
    }
    return XT_OK;
}
#endif

static uint32_t checksum(void)
{
    /* FNV-1a on the captured bytes, cross-checked after USB reassembly. */
    uint32_t hash = 2166136261u;
    const uint8_t *p = (const uint8_t *)rec.samples;
    for (uint32_t i = 0; i < rec.count * sizeof(sample_t); ++i) hash = (hash ^ p[i]) * 16777619u;
    return hash;
}
static bool good(ads8685_sample_t s)
{
    return s.flags == XTALK_ADC_FLAGS && s.raw >= 32768-LIMIT && s.raw <= 32768+LIMIT;
}

bool xtalk_pending(void) { return sent < total; }
void xtalk_cancel_tx(void) { total = sent = 0; }

proto_error_t xtalk_run(uint8_t ch, uint8_t seq)
{
    if (ch >= DAC_CHANNELS) return ERR_BAD_ARG;
    if (xtalk_pending() || proto_capture_cancelled()) return ERR_BUSY;
    for (unsigned i = 0; i < DAC_CHANNELS; i++)
        if (ad5761_code(i) != DAC_ZERO_CODE) return ERR_BUSY;

#ifdef XTALK_TEST
    rec.core_hz = 550000000;
#else
    rec.core_hz = SystemCoreClock;
    if (rec.core_hz != 520000000u && rec.core_hz != 550000000u) return ERR_HW_FAULT;
    us = rec.core_hz / 1000000u;
    half_bit = us / 4u;
#endif
    ads8685_test_t test = drv_adc_self_test();
    if (!test.spi_ok || !test.avdd_ok) return ERR_HW_FAULT;
    /* The analog supply may have been switched on after the MCU booted.
       Re-send the DAC range and midscale only for this explicit bench request. */
    if (proto_capture_cancelled()) return ERR_BUSY;
    ad5761_reset_begin();
    while (!ad5761_reset_poll()) {}
    delay_us(20000);
    ads8685_sample_t s = drv_adc_read();
    if (!good(s)) return ERR_HW_FAULT;
    rec.magic = MAGIC;
    rec.tone_hz = TONE;
    rec.rate = RATE;
    rec.channel = ch;
    rec.range = RANGE;
    rec.version = VERSION;
    rec.start_test = ((uint32_t)s.flags << 16) | s.raw;
    rec.count = rec.late_ticks = rec.zero_mask = 0;
    rec.error = capture(ch);
    center();
    if (rec.error == CANCELLED || proto_capture_cancelled()) return ERR_BUSY;
    delay_us(1000);
    s = drv_adc_read();
    rec.end_test = ((uint32_t)s.flags << 16) | s.raw;
    if (!rec.error && !good(s)) rec.error = END_ERR;
    rec.failure_index = rec.error ? rec.count : 0;
    rec.state = rec.error ? 4 : 3;
    rec.checksum = checksum();
    reply_seq = seq;
    sent = 0;
    total = 64u + rec.count * sizeof(sample_t);
    return rec.error ? ERR_HW_FAULT : ERR_OK;
}

/* Reply with explicit byte offsets. The host must verify the complete record
 * even after a successful ACK. Preserve partial captures after ADC faults. */
void xtalk_tx_poll(void)
{
    if (!xtalk_pending() || proto_tx_free() <= 8) return;
    uint8_t p[4 + 224];
    uint32_t n = total - sent;
    if (n > 224) n = 224;
    write_le32(p, sent);
    memcpy(p + 4, (const uint8_t *)&rec + sent, n);
    if (proto_send(EVT_CROSSTALK, reply_seq, p, 4 + n)) sent += n;
}
