#include "stm_engine.h"
#include "board_pins.h"
#include "drv_ad5761.h"
#include "drv_adc.h"
#include "drv_stepper.h"
#include "dwt_delay.h"
#include "proto_usb.h"
#include "crosstalk.h"
#include "pa4_saw.h"

#include <math.h>
#include <string.h>

enum {
    STATE_IDLE, STATE_MOTOR, STATE_WAVE, STATE_APPROACH, STATE_CC, STATE_SCAN, STATE_IV, STATE_FAULT,
};
enum { WAVE_OFF, WAVE_SAW, WAVE_TRIANGLE, WAVE_SINE };
enum { TEST_ADC = 1, TEST_DAC = 2, TEST_MOTOR = 4, TEST_ALL = 7 };
enum {
    SAMPLE_PERIOD_US = 1000, SETTLE_US = 100, APPROACH_STEP_US = 1500,
    ANALOG_SETTLE_US = 2500, /* initial 5 RC estimate, verify on bench */ APPROACH_MOTOR_SETTLE_US = 20000,
    Z_MIN = 10000, Z_MAX = 50000, Z_COARSE_STEP = 100, Z_FINE_STEP = 10,
    SCAN_CHUNK_SIZE = 64, IV_CHUNK_SIZE = 32,
    ASYNC_TX_RESERVE = 8,
};

static enum { OP_NONE, OP_APPROACH, OP_SCAN, OP_IV } operation;
static bool adc_ok, operation_fault;
static ads8685_sample_t adc;
static uint8_t event_seq;
static uint32_t led_at, sample_at;

static struct {
    bool enabled, pending;
    uint16_t rate;
    uint32_t at;
    uint8_t packet[22];
} stream = { .rate = 25 }; /* Start only after CMD_SET_STREAM. */

static struct {
    uint8_t channel, mode;
    uint16_t frequency;
    int16_t amplitude, offset;
    uint32_t at, phase;
} wave;

static struct {
    bool enabled;
    double kp, ki, kd, target_log, integral, last_error;
    uint16_t base;
    double proportional_offset;
    bool hold_first_update;
    uint32_t last_time;
    bool primed;
} pid;

static struct {
    enum { APPROACH_RETRACT, APPROACH_MOVE, APPROACH_WAIT, APPROACH_SET_Z, APPROACH_SAMPLE } stage;
    uint16_t target, interval, batch_remaining, z;
    uint8_t confirm_count;
    bool fine;
    uint32_t remaining, at;
} approach;

static struct {
    enum { SCAN_POSITION, SCAN_SET, SCAN_SAMPLE, SCAN_SEND_Z, SCAN_SEND_ADC, SCAN_RETRACE, SCAN_END } stage;
    uint16_t x0, x1, nx, y0, y1, ny, samples, row, col, offset, taken;
    uint32_t adc_sum, z_sum, at;
    uint8_t count;
    uint16_t z[SCAN_CHUNK_SIZE], raw[SCAN_CHUNK_SIZE];
} scan;

static struct {
    enum { IV_SET, IV_SAMPLE, IV_SEND, IV_END } stage;
    uint16_t bias, end, increment, samples, taken, original_bias;
    uint32_t sum, at, offset;
    bool finished;
    uint8_t count;
    uint8_t packet[3 + 4 * IV_CHUNK_SIZE];
} iv;

static struct {
    enum { MAINT_NONE, MAINT_RESET, MAINT_TEST_ADC, MAINT_TEST_DAC,
           MAINT_TEST_MOTOR, MAINT_TEST_OUT, MAINT_RESET_ACK } stage;
    uint8_t mask, seq, report[11];
    int32_t motor_origin;
    uint8_t motor_leg;
    bool cancelled, ack_reset, publish_test;
} maintenance;

static bool send_event(uint8_t type, const uint8_t *data, uint8_t length)
{
    if (proto_tx_free() <= ASYNC_TX_RESERVE || !proto_send(type, event_seq, data, length)) {
        return false;
    }
    ++event_seq;
    return true;
}

static void send_ack(uint8_t type, uint8_t seq, proto_error_t error)
{
    uint8_t data[] = {type, (uint8_t)error};
    proto_send(EVT_ACK, seq, data, sizeof(data));
}

static void stop_motion(void)
{
    pa4_saw_stop();
    xtalk_cancel_tx();
    stepper_stop();
    if (operation == OP_IV) ad5761_write(DAC_BIAS, iv.original_bias);
    wave.mode = WAVE_OFF;
    pid.enabled = false;
    operation = OP_NONE;
    if (maintenance.stage >= MAINT_TEST_ADC && maintenance.stage <= MAINT_TEST_MOTOR) {
        maintenance.cancelled = true;
    }
}

static uint8_t system_state(void)
{
    if (operation == OP_APPROACH) return STATE_APPROACH;
    if (operation == OP_SCAN) return STATE_SCAN;
    if (operation == OP_IV) return STATE_IV;
    if (pid.enabled) return STATE_CC;
    if (stepper_running()) return STATE_MOTOR;
    if (wave.mode != WAVE_OFF) return STATE_WAVE;
    return adc_ok && !operation_fault ? STATE_IDLE : STATE_FAULT;
}

static bool sample_adc(void)
{
    adc = drv_adc_read();
    /* Rail codes do not establish a finite control error. Keep the original
       code for diagnostics, but do not use it for motion, averaging or PID. */
    return (adc.flags & (ADC_RVS_OK | ADC_AVDD_LOW | ADC_AVDD_HIGH | ADC_RANGE_ERROR)) == ADC_RVS_OK &&
           adc.raw != 0 && adc.raw != UINT16_MAX;
}

static uint32_t center_distance(uint16_t raw)
{
    return raw >= 32768u ? (uint32_t)(raw - 32768u) : (uint32_t)(32768u - raw);
}

/* X-Z, -X-Z, Y-Z and -Y-Z must all stay strictly inside the +/-15 V
   supply rails. This necessary check cannot guarantee linearity under load.
   All four DACs use the +/-10 V range (32768 codes per 10 V). */
static bool inside_rails(uint16_t x, uint16_t y, uint16_t z)
{
    uint32_t dx = center_distance(x), dy = center_distance(y);
    return (dx > dy ? dx : dy) + center_distance(z) < 49152u;
}

static bool channel_inside_rails(uint8_t channel, uint16_t value)
{
    return inside_rails(channel == DAC_X ? value : ad5761_code(DAC_X),
                        channel == DAC_Y ? value : ad5761_code(DAC_Y),
                        channel == DAC_Z ? value : ad5761_code(DAC_Z));
}

static bool feedback_inside_rails(void)
{
    return channel_inside_rails(DAC_Z, Z_MIN) && channel_inside_rails(DAC_Z, Z_MAX);
}

static bool sample_adc_filtered(uint16_t *out_raw)
{
    uint32_t sum = 0;
    uint16_t min = UINT16_MAX, max = 0;
    for (unsigned i = 0; i < 4; ++i) {
        if (!sample_adc()) {
            return false;
        }
        if (adc.raw < min) min = adc.raw;
        if (adc.raw > max) max = adc.raw;
        sum += adc.raw;
    }
    *out_raw = adc.raw = (uint16_t)((sum - min - max) / 2);
    return true;
}

static void control_fault(void)
{
    if (operation == OP_APPROACH) {
        ad5761_write(DAC_Z, Z_MIN);
    }
    stop_motion();
    operation_fault = true;
}

static double log_current(uint16_t raw)
{
    /* Use the reference controller's 19-bit log scale on centered ADC codes. */
    const double log_scale = 524287.0 / log(32769.0);
    double magnitude = center_distance(raw);
    return round(log(fmax(1.0, magnitude) + 1.0) * log_scale);
}

static double clamp(double value, double low, double high)
{
    return fmin(fmax(value, low), high);
}

static void pid_update(uint32_t now)
{
    double error = pid.target_log - log_current(adc.raw);
    if (pid.hold_first_update) {
        /* Keep the approach Z on the first feedback update even with nonzero error. */
        pid.proportional_offset = pid.kp * error;
        pid.hold_first_update = false;
    }
    double proportional = pid.kp * error - pid.proportional_offset;
    double derivative = 0;
    if (pid.primed) {
        /* Ki and Kd are specified per nominal 1 ms feedback update. */
        double periods = (double)(now - pid.last_time) / SAMPLE_PERIOD_US;
        if (periods > 0) {
            derivative = pid.kd * (error - pid.last_error) / periods;
            double i = clamp(pid.integral + pid.ki * error * periods, -32768, 32768);
            double trial = pid.base + proportional + i + derivative;
            if ((trial >= Z_MIN || i > pid.integral) && (trial <= Z_MAX || i < pid.integral)) {
                pid.integral = i;
            }
        }
    }
    pid.last_time = now;
    pid.last_error = error;
    pid.primed = true;
    uint16_t z = (uint16_t)(clamp(pid.base + proportional + pid.integral + derivative, Z_MIN, Z_MAX) + 0.5);
    if (z != ad5761_code(DAC_Z)) {
        ad5761_write(DAC_Z, z);
    }
}

static void pid_poll(uint32_t now)
{
    if (pid.enabled && time_reached(now, sample_at)) {
        sample_at = now + SAMPLE_PERIOD_US;
        if (sample_adc()) {
            pid_update(now);
        } else {
            control_fault();
        }
    }
}

static void wave_poll(uint32_t now)
{
    if (wave.mode == WAVE_OFF || !time_reached(now, wave.at)) {
        return;
    }
    /* Phase units are 1/100000 of a cycle at the 1 kHz update rate. */
    uint32_t ticks = 1u + (now - wave.at) / SAMPLE_PERIOD_US;
    wave.at += ticks * SAMPLE_PERIOD_US;
    uint32_t phase_now = (uint32_t)((wave.phase + (uint64_t)wave.frequency * (ticks - 1)) % 100000u);
    float phase = phase_now * (1.0f / 100000.0f);
    float level;
    switch (wave.mode) {
    case WAVE_SAW: level = 2.0f * phase - 1.0f; break;
    case WAVE_TRIANGLE: level = 1.0f - 4.0f * fabsf(phase - 0.5f); break;
    default: level = sinf(6.283185307179586f * phase); break;
    }
    ad5761_write(wave.channel, ad5761_from_mv(wave.offset + wave.amplitude * level));
    wave.phase = (phase_now + wave.frequency) % 100000u;
}

static void approach_lock(void)
{
    pid.base = ad5761_code(DAC_Z);
    pid.integral = 0.0;
    pid.last_error = 0.0;
    pid.primed = false;
    pid.hold_first_update = true;
    pid.target_log = log_current(approach.target);
    if (pid.kp == 0.0 && pid.ki == 0.0 && pid.kd == 0.0) {
        pid.kp = 0.05;
        pid.ki = 0.02;
        pid.kd = 0.001;
    }
    pid.enabled = true;
    sample_at = micros_u32() + SAMPLE_PERIOD_US;
    operation = OP_NONE;
}

static void approach_poll(uint32_t now)
{
    switch (approach.stage) {
    case APPROACH_RETRACT:
        ad5761_write(DAC_Z, Z_MIN);
        approach.at = micros_u32() + ANALOG_SETTLE_US;
        approach.batch_remaining = approach.interval;
        approach.stage = APPROACH_MOVE;
        break;
    case APPROACH_MOVE: {
        if (!time_reached(now, approach.at)) {
            break;
        }
        /* Recheck between half-steps even when a client requests a long batch. */
        uint16_t before_move;
        if (!approach.remaining || !sample_adc_filtered(&before_move) ||
            center_distance(before_move) >= center_distance(approach.target) ||
            !stepper_move(1, APPROACH_STEP_US)) {
            control_fault();
            break;
        }
        --approach.remaining;
        --approach.batch_remaining;
        approach.z = Z_MIN;
        approach.confirm_count = 0;
        approach.fine = false;
        approach.stage = APPROACH_WAIT;
        break;
    }
    case APPROACH_WAIT:
        if (!stepper_running()) {
            if (approach.batch_remaining && approach.remaining) {
                approach.at = micros_u32() + ANALOG_SETTLE_US;
                approach.stage = APPROACH_MOVE;
            } else {
                approach.at = micros_u32() + APPROACH_MOTOR_SETTLE_US;
                approach.stage = APPROACH_SET_Z;
            }
        }
        break;
    case APPROACH_SET_Z:
        if (time_reached(now, approach.at)) {
            ad5761_write(DAC_Z, approach.z);
            approach.at = micros_u32() + ANALOG_SETTLE_US;
            approach.stage = APPROACH_SAMPLE;
        }
        break;
    case APPROACH_SAMPLE: {
        if (!time_reached(now, approach.at)) {
            break;
        }
        uint16_t filtered;
        if (!sample_adc_filtered(&filtered)) {
            control_fault();
            break;
        }
        uint32_t magnitude = center_distance(filtered);
        uint32_t target_delta = center_distance(approach.target);
        approach.fine |= magnitude * 5u >= target_delta;
        if (magnitude >= target_delta) {
            if (++approach.confirm_count >= 2) {
                approach_lock();
            } else {
                /* Confirm at the same Z without driving the tip farther in. */
                approach.at = micros_u32() + ANALOG_SETTLE_US;
            }
            break;
        }
        approach.confirm_count = 0;
        if (approach.z == Z_MAX) {
            approach.stage = APPROACH_RETRACT;
        } else {
            uint32_t next = approach.z + (approach.fine ? Z_FINE_STEP : Z_COARSE_STEP);
            approach.z = (uint16_t)(next < Z_MAX ? next : Z_MAX);
            approach.at = now;
            approach.stage = APPROACH_SET_Z;
        }
        break;
    }
    }
}

static uint16_t raster_code(uint16_t start, uint16_t end, uint16_t point, uint16_t count)
{
    if (count == 1) {
        return start;
    }
    return (uint16_t)(start + ((int64_t)end - start) * point / (count - 1));
}

static bool send_scan(uint16_t row, uint16_t offset, uint8_t count, uint8_t channel, const uint16_t *values)
{
    uint8_t data[6 + 2 * SCAN_CHUNK_SIZE];
    write_le16(data, row);
    write_le16(data + 2, offset);
    data[4] = count;
    data[5] = channel;
    for (uint8_t i = 0; i < count; ++i) {
        write_le16(data + 6 + 2 * i, values[i]);
    }
    return send_event(EVT_SCAN_LINE, data, 6 + 2 * count);
}

/* Move the start and flyback one code per tick, leaving the loop free for STOP and feedback. */
static bool scan_slew(uint8_t channel, uint16_t target)
{
    uint16_t code = ad5761_code(channel);
    if (code == target) return true;
    ad5761_write(channel, code < target ? code + 1 : code - 1);
    return false;
}

static void scan_poll(uint32_t now)
{
    switch (scan.stage) {
    case SCAN_POSITION:
    case SCAN_RETRACE:
        pid_poll(now);
        if (operation == OP_SCAN && time_reached(now, scan.at)) {
            bool x_ready = scan.stage == SCAN_RETRACE || scan_slew(DAC_X, scan.x0);
            bool y_ready = scan_slew(DAC_Y, scan.y0);
            scan.at = micros_u32() + SETTLE_US;
            if (x_ready && y_ready) scan.stage = scan.row == scan.nx ? SCAN_END : SCAN_SET;
        }
        break;
    case SCAN_SET:
        /* Match SCST: one row at each X, with Y varying across that row. */
        if (scan.col == 0) {
            ad5761_write(DAC_X, raster_code(scan.x0, scan.x1, scan.row, scan.nx));
        }
        ad5761_write(DAC_Y, raster_code(scan.y0, scan.y1, scan.col, scan.ny));
        scan.adc_sum = scan.z_sum = scan.taken = 0;
        scan.at = micros_u32() + SETTLE_US;
        scan.stage = SCAN_SAMPLE;
        break;
    case SCAN_SAMPLE:
        if (!time_reached(now, scan.at) || (pid.enabled && !time_reached(now, sample_at))) {
            break;
        }
        if (!sample_adc()) {
            control_fault();
            break;
        }
        /* Pair the conversion with the Z that was applied during sampling. */
        scan.adc_sum += adc.raw;
        scan.z_sum += ad5761_code(DAC_Z);
        if (pid.enabled) {
            pid_update(now);
            sample_at = now + SAMPLE_PERIOD_US;
        }
        if (++scan.taken == scan.samples) {
            scan.raw[scan.count] = (uint16_t)(scan.adc_sum / scan.samples);
            scan.z[scan.count] = (uint16_t)(scan.z_sum / scan.samples);
            ++scan.count;
            ++scan.col;
            scan.stage = (scan.count == SCAN_CHUNK_SIZE || scan.col == scan.ny) ? SCAN_SEND_Z : SCAN_SET;
        }
        scan.at = now + SAMPLE_PERIOD_US;
        break;
    case SCAN_SEND_Z:
        pid_poll(now);
        if (operation == OP_SCAN && send_scan(scan.row, scan.offset, scan.count, 0, scan.z)) {
            scan.stage = SCAN_SEND_ADC;
        }
        break;
    case SCAN_SEND_ADC:
        pid_poll(now);
        if (operation == OP_SCAN && send_scan(scan.row, scan.offset, scan.count, 1, scan.raw)) {
            scan.count = 0;
            scan.offset = scan.col;
            scan.stage = SCAN_SET;
            if (scan.col == scan.ny) {
                scan.offset = scan.col = 0;
                ++scan.row;
                scan.at = micros_u32() + SETTLE_US;
                scan.stage = SCAN_RETRACE;
            }
        }
        break;
    case SCAN_END:
        pid_poll(now);
        if (operation == OP_SCAN && send_scan(UINT16_MAX, 0, 0, 0, NULL)) {
            operation = OP_NONE;
        }
        break;
    }
}

static void iv_poll(uint32_t now)
{
    switch (iv.stage) {
    case IV_SET:
        ad5761_write(DAC_BIAS, iv.bias);
        iv.taken = iv.sum = 0;
        iv.at = micros_u32() + ANALOG_SETTLE_US;
        iv.stage = IV_SAMPLE;
        break;
    case IV_SAMPLE: {
        if (!time_reached(now, iv.at)) {
            break;
        }
        if (!sample_adc()) {
            control_fault();
            break;
        }
        iv.sum += adc.raw;
        iv.at = now + SAMPLE_PERIOD_US;
        if (++iv.taken != iv.samples) {
            break;
        }
        uint8_t *point = iv.packet + 3 + 4 * iv.count;
        write_le16(point, iv.bias);
        write_le16(point + 2, (uint16_t)(iv.sum / iv.samples));
        ++iv.count;
        iv.finished = iv.bias == iv.end;
        if (!iv.finished) {
            int32_t next;
            if (iv.bias < iv.end) {
                next = (int32_t)iv.bias + iv.increment;
                iv.bias = (uint16_t)(next >= iv.end ? iv.end : next);
            } else {
                next = (int32_t)iv.bias - iv.increment;
                iv.bias = (uint16_t)(next <= iv.end ? iv.end : next);
            }
        } else {
            ad5761_write(DAC_BIAS, iv.original_bias);
        }
        iv.stage = (iv.finished || iv.count == IV_CHUNK_SIZE) ? IV_SEND : IV_SET;
        break;
    }
    case IV_SEND:
        write_le16(iv.packet, (uint16_t)iv.offset);
        iv.packet[2] = iv.count;
        if (send_event(EVT_IV_CHUNK, iv.packet, 3 + 4 * iv.count)) {
            iv.offset += iv.count;
            iv.count = 0;
            iv.stage = iv.finished ? IV_END : IV_SET;
        }
        break;
    case IV_END:
        write_le16(iv.packet, (uint16_t)iv.offset);
        iv.packet[2] = 0;
        if (send_event(EVT_IV_CHUNK, iv.packet, 3)) {
            if (pid.enabled) {
                pid.base = ad5761_code(DAC_Z);
                pid.integral = 0;
                pid.primed = false;
                pid.hold_first_update = true;
                sample_at = micros_u32() + ANALOG_SETTLE_US;
            }
            operation = OP_NONE;
        }
        break;
    }
}

static void maintenance_poll(void)
{
    switch (maintenance.stage) {
    case MAINT_NONE:
        break;
    case MAINT_RESET:
        if (ad5761_reset_poll()) {
            adc_ok = drv_adc_init();
            sample_adc();
            operation_fault = false;
            maintenance.stage = maintenance.ack_reset ? MAINT_RESET_ACK : MAINT_NONE;
        }
        break;
    case MAINT_RESET_ACK:
        if (proto_tx_free() > 1) {
            send_ack(CMD_RESET, maintenance.seq, adc_ok ? ERR_OK : ERR_HW_FAULT);
            maintenance.stage = MAINT_NONE;
        }
        break;
    case MAINT_TEST_ADC:
        if (maintenance.mask & TEST_ADC) {
            ads8685_test_t test = drv_adc_self_test();
            adc_ok = test.spi_ok && test.avdd_ok;
            if (adc_ok) operation_fault = false;
            sample_adc();
            maintenance.report[0] = (test.spi_ok ? 1 : 0) | (test.avdd_ok ? 2 : 0);
            maintenance.report[1] = test.rvs_low;
            maintenance.report[2] = test.rvs_high;
            write_le16(maintenance.report + 3, test.id_readback);
            write_le16(maintenance.report + 5, test.alarm);
            write_le16(maintenance.report + 7, test.raw);
        }
        if (maintenance.mask & TEST_DAC) {
            ad5761_reset_begin();
            maintenance.stage = MAINT_TEST_DAC;
        } else {
            maintenance.stage = MAINT_TEST_MOTOR;
        }
        break;
    case MAINT_TEST_DAC:
        if (ad5761_reset_poll()) {
            /* The board routes no DAC readback signal to the MCU. */
            maintenance.report[0] |= 4;
            maintenance.report[9] = 1;
            maintenance.stage = MAINT_TEST_MOTOR;
        }
        break;
    case MAINT_TEST_MOTOR:
        if (!(maintenance.mask & TEST_MOTOR) || maintenance.cancelled) {
            maintenance.stage = MAINT_TEST_OUT;
        } else if (!stepper_running()) {
            if (maintenance.motor_leg == 0) {
                maintenance.motor_origin = stepper_position();
                int32_t steps = maintenance.motor_origin > INT32_MAX - 4 ? -4 : 4;
                maintenance.motor_leg = stepper_move(steps, APPROACH_STEP_US) ? 1 : 3;
            } else if (maintenance.motor_leg == 1) {
                int32_t steps = maintenance.motor_origin - stepper_position();
                maintenance.motor_leg = stepper_move(steps, APPROACH_STEP_US) ? 2 : 3;
            } else {
                if (maintenance.motor_leg == 2 && stepper_position() == maintenance.motor_origin) {
                    maintenance.report[0] |= 8;
                    maintenance.report[10] = 1;
                }
                maintenance.stage = MAINT_TEST_OUT;
            }
        }
        break;
    case MAINT_TEST_OUT:
        if (!maintenance.publish_test ||
            send_event(EVT_SELF_TEST, maintenance.report, sizeof(maintenance.report))) {
            maintenance.stage = MAINT_NONE;
        }
        break;
    }
}

static bool motion_busy(void)
{
    return operation != OP_NONE || maintenance.stage != MAINT_NONE;
}

static bool exclusive_busy(void)
{
    return motion_busy() || stepper_running() || wave.mode != WAVE_OFF;
}

static proto_error_t config_wave(const uint8_t *p)
{
    uint16_t frequency = read_le16(p + 2);
    int16_t amplitude = (int16_t)read_le16(p + 4);
    int16_t offset = (int16_t)read_le16(p + 6);
    if (p[0] >= DAC_CHANNELS || p[1] > WAVE_SINE ||
        (p[1] != WAVE_OFF && (frequency == 0 || amplitude < 0 || amplitude > 10000 ||
                             offset - amplitude < -10000 || offset + amplitude > 10000))) {
        return ERR_BAD_ARG;
    }
    if (p[1] == WAVE_OFF) {
        wave.mode = WAVE_OFF;
        return ERR_OK;
    }
    if (motion_busy() || pid.enabled || stepper_running()) {
        return ERR_BUSY;
    }
    if (!channel_inside_rails(p[0], ad5761_from_mv(offset - amplitude)) ||
        !channel_inside_rails(p[0], ad5761_from_mv(offset + amplitude))) return ERR_BAD_ARG;
    wave.channel = p[0];
    wave.mode = p[1];
    wave.frequency = frequency;
    wave.amplitude = amplitude;
    wave.offset = offset;
    wave.phase = 0;
    wave.at = micros_u32();
    return ERR_OK;
}

static bool decode_gains(const uint8_t *p, float gains[3])
{
    for (unsigned i = 0; i < 3; ++i) {
        uint32_t bits = read_le32(p + 4 * i);
        memcpy(&gains[i], &bits, sizeof(bits));
        if (!isfinite(gains[i]) || gains[i] < 0) return false;
    }
    return gains[0] > 0 || gains[1] > 0 || gains[2] > 0;
}

static proto_error_t config_pid(const uint8_t *p)
{
    if (p[14] > 1) return ERR_BAD_ARG;
    if (exclusive_busy()) return ERR_BUSY;
    if (p[14] == 0) {
        pid.enabled = false;
        return ERR_OK;
    }
    float gains[3];
    uint16_t target = read_le16(p + 12);
    uint16_t z = ad5761_code(DAC_Z);
    if (target == 0 || target == 0x8000 || target == UINT16_MAX ||
        !decode_gains(p, gains) || ad5761_code(DAC_BIAS) == DAC_ZERO_CODE ||
        z < Z_MIN || z > Z_MAX || !feedback_inside_rails()) return ERR_BAD_ARG;
    if (!adc_ok || !sample_adc()) return ERR_HW_FAULT;
    pid.kp = gains[0];
    pid.ki = gains[1];
    pid.kd = gains[2];
    pid.target_log = log_current(target);
    pid.enabled = true;
    pid.base = ad5761_code(DAC_Z);
    pid.integral = 0;
    pid.primed = false;
    pid.proportional_offset = 0;
    pid.hold_first_update = true;
    operation_fault = false;
    sample_at = micros_u32();
    return ERR_OK;
}

static proto_error_t start_approach(const uint8_t *p, bool with_gains)
{
    float gains[3];
    uint16_t interval = read_le16(p + 2);
    uint32_t max_steps = read_le32(p + 4);
    uint16_t target = read_le16(p);
    if (target == 0 || target == 0x8000 || target == UINT16_MAX ||
        !feedback_inside_rails() || ad5761_code(DAC_BIAS) == DAC_ZERO_CODE || (with_gains && !decode_gains(p + 8, gains)) ||
        interval == 0 || max_steps == 0 || (int64_t)stepper_position() + max_steps > INT32_MAX) {
        return ERR_BAD_ARG;
    }
    if (exclusive_busy() || pid.enabled) {
        return ERR_BUSY;
    }
    if (!adc_ok) {
        return ERR_HW_FAULT;
    }
    uint16_t initial;
    if (!sample_adc_filtered(&initial) || center_distance(initial) >= center_distance(target)) {
        operation_fault = true;
        return ERR_HW_FAULT;
    }
    if (with_gains) {
        pid.kp = gains[0];
        pid.ki = gains[1];
        pid.kd = gains[2];
    }
    approach.target = target;
    approach.interval = interval;
    approach.remaining = max_steps;
    /* Search at the current motor position before taking a coarse step. */
    approach.z = Z_MIN;
    approach.confirm_count = 0;
    approach.fine = false;
    approach.at = micros_u32();
    approach.stage = APPROACH_SET_Z;
    operation_fault = false;
    operation = OP_APPROACH;
    return ERR_OK;
}

static proto_error_t start_scan(const uint8_t *p)
{
    uint16_t nx = read_le16(p + 4), ny = read_le16(p + 10), samples = read_le16(p + 12);
    if (!nx || !ny || !samples) {
        return ERR_BAD_ARG;
    }
    if (exclusive_busy()) {
        return ERR_BUSY;
    }
    if (!adc_ok) {
        return ERR_HW_FAULT;
    }
    /* Each axis moves monotonically between endpoints. Check the outer
       envelope including the current position and the full feedback range. */
    uint16_t x[3] = {ad5761_code(DAC_X), read_le16(p), read_le16(p + 2)};
    uint16_t y[3] = {ad5761_code(DAC_Y), read_le16(p + 6), read_le16(p + 8)};
    for (unsigned i = 0; i < 3; ++i) {
        if (!inside_rails(x[i], y[i], ad5761_code(DAC_Z)) ||
            (pid.enabled && (!inside_rails(x[i], y[i], Z_MIN) || !inside_rails(x[i], y[i], Z_MAX)))) {
            return ERR_BAD_ARG;
        }
    }
    scan.x0 = read_le16(p);
    scan.x1 = read_le16(p + 2);
    scan.y0 = read_le16(p + 6);
    scan.y1 = read_le16(p + 8);
    scan.nx = nx;
    scan.ny = ny;
    scan.samples = samples;
    scan.row = scan.col = scan.offset = scan.count = 0;
    scan.stage = SCAN_POSITION;
    scan.at = micros_u32();
    operation_fault = false;
    operation = OP_SCAN;
    return ERR_OK;
}

static proto_error_t start_iv(const uint8_t *p)
{
    uint16_t step = read_le16(p + 4), samples = read_le16(p + 6);
    /* The end marker carries a uint16 point count. */
    uint16_t start = read_le16(p), end = read_le16(p + 2);
    uint32_t span = start > end ? start - end : end - start;
    if (!step || !samples || (span + step - 1u) / step >= UINT16_MAX) {
        return ERR_BAD_ARG;
    }
    if (exclusive_busy()) {
        return ERR_BUSY;
    }
    if (!adc_ok) {
        return ERR_HW_FAULT;
    }
    iv.bias = read_le16(p);
    iv.end = read_le16(p + 2);
    iv.increment = step;
    iv.samples = samples;
    iv.original_bias = ad5761_code(DAC_BIAS);
    iv.offset = iv.count = 0;
    iv.stage = IV_SET;
    operation_fault = false;
    operation = OP_IV;
    return ERR_OK;
}

static bool motor_delay_valid(uint32_t delay)
{
    return delay >= STEPPER_MIN_DELAY_US && delay <= STEPPER_MAX_DELAY_US;
}

static proto_error_t dispatch(uint8_t type, const uint8_t *p, uint8_t length)
{
    switch (type) {
    case CMD_SELF_TEST:
        if (p[0] != 0xFF && (p[0] & ~TEST_ALL)) return ERR_BAD_ARG;
        if (exclusive_busy() || pid.enabled) return ERR_BUSY;
        stream.pending = false;
        memset(maintenance.report, 0, sizeof(maintenance.report));
        maintenance.mask = p[0] & TEST_ALL;
        maintenance.motor_leg = 0;
        maintenance.cancelled = false;
        maintenance.publish_test = true;
        maintenance.stage = MAINT_TEST_ADC;
        return ERR_OK;
    case CMD_SET_STREAM: {
        uint16_t rate = read_le16(p + 1);
        if (p[0] > 1 || rate == 0 || rate > 100) return ERR_BAD_ARG;
        stream.enabled = p[0] != 0;
        stream.rate = rate;
        stream.pending = false;
        stream.at = micros_u32();
        return ERR_OK;
    }
    case CMD_SET_BOARD: {
        if (!drv_adc_set_board((board_mode_t)p[0])) return ERR_BAD_ARG;
        stop_motion();
        if (maintenance.stage == MAINT_TEST_ADC ||
            maintenance.stage == MAINT_TEST_MOTOR ||
            maintenance.stage == MAINT_TEST_OUT) {
            maintenance.stage = MAINT_NONE;
        }
        /* Let a DAC reset already in progress finish without publishing the old ADC report. */
        maintenance.publish_test = false;
        adc_ok = drv_adc_init();
        operation_fault = false;
        sample_adc();
        stream.pending = false;
        stream.at = micros_u32();
        return ERR_OK;
    }
    case CMD_SET_ADC_RANGE:
        if (drv_adc_get_board() != BOARD_MODE_SELF || p[0] > ADS8685_RANGE_MAX) return ERR_BAD_ARG;
        if (exclusive_busy() || pid.enabled) return ERR_BUSY;
        adc_ok = ads8685_set_range(p[0]);
        sample_adc();
        stream.pending = false;
        stream.at = micros_u32();
        if (!adc_ok || (adc.flags & (ADC_RVS_OK | ADC_RANGE_ERROR | ADC_AVDD_LOW | ADC_AVDD_HIGH)) != ADC_RVS_OK)
            return ERR_HW_FAULT;
        return ERR_OK;
    case CMD_DAC_SET_ONE:
        if (p[0] >= DAC_CHANNELS) return ERR_BAD_ARG;
        if (motion_busy() || pid.enabled) return ERR_BUSY;
        if (wave.mode != WAVE_OFF && wave.channel != p[0]) return ERR_BUSY;
        if (!channel_inside_rails(p[0], read_le16(p + 1))) return ERR_BAD_ARG;
        wave.mode = WAVE_OFF;
        ad5761_write(p[0], read_le16(p + 1));
        return ERR_OK;
    case CMD_DAC_SET_ALL: {
        if (motion_busy() || pid.enabled) return ERR_BUSY;
        uint16_t codes[DAC_CHANNELS];
        for (uint8_t ch = 0; ch < DAC_CHANNELS; ++ch) {
            codes[ch] = read_le16(p + 2 * ch);
        }
        if (!inside_rails(codes[DAC_X], codes[DAC_Y], codes[DAC_Z])) return ERR_BAD_ARG;
        wave.mode = WAVE_OFF;
        ad5761_write_all(codes);
        return ERR_OK;
    }
    case CMD_DAC_WAVE_CFG:
        return config_wave(p);
    case CMD_MOTOR_MOVE:
        if (!motor_delay_valid(read_le16(p + 4))) return ERR_BAD_ARG;
        if (exclusive_busy() || pid.enabled) return ERR_BUSY;
        return stepper_move((int32_t)read_le32(p), read_le16(p + 4)) ? ERR_OK : ERR_BAD_ARG;
    case CMD_MOTOR_JOG: {
        int8_t dir = (int8_t)p[0];
        uint16_t delay = read_le16(p + 1);
        if (dir == 0) {
            stepper_stop();
            if (operation == OP_APPROACH) {
                operation = OP_NONE;
            }
            if (maintenance.stage >= MAINT_TEST_ADC && maintenance.stage <= MAINT_TEST_MOTOR) {
                maintenance.cancelled = true;
            }
            return ERR_OK;
        }
        if (dir < -1 || dir > 1 || !motor_delay_valid(delay)) return ERR_BAD_ARG;
        if (motion_busy() || pid.enabled || wave.mode != WAVE_OFF ||
            (stepper_running() && !stepper_jogging())) return ERR_BUSY;
        stepper_jog(dir, delay);
        return ERR_OK;
    }
    case CMD_MOTOR_ZERO:
        if (motion_busy() || stepper_running()) return ERR_BUSY;
        stepper_zero();
        return ERR_OK;
    case CMD_APPROACH_START:
        return start_approach(p, length == 20);
    case CMD_PID_CFG:
        return config_pid(p);
    case CMD_SCAN_START:
        return start_scan(p);
    case CMD_IV_START:
        return start_iv(p);
    default:
        return ERR_UNKNOWN_CMD;
    }
}

static int command_length(uint8_t type)
{
    switch (type) {
    case CMD_PA4_SAW: return 8;
    case CMD_CROSSTALK: return 5;
    case CMD_PING: case CMD_STOP: case CMD_RESET: case CMD_MOTOR_ZERO: return 0;
    case CMD_SELF_TEST: case CMD_SET_BOARD: case CMD_SET_ADC_RANGE: return 1;
    case CMD_SET_STREAM: case CMD_DAC_SET_ONE: case CMD_MOTOR_JOG: return 3;
    case CMD_MOTOR_MOVE: return 6;
    case CMD_DAC_SET_ALL: case CMD_DAC_WAVE_CFG: case CMD_APPROACH_START: case CMD_IV_START: return 8;
    case CMD_SCAN_START: return 14;
    case CMD_PID_CFG: return 15;
    default: return -1;
    }
}

static bool command_poll(void)
{
    /* Act on a verified STOP even when earlier replies are waiting for USB IN. */
    bool stop_pending = proto_stop_pending();
    if (stop_pending) {
        stop_motion();
    }
    proto_frame_t frame;
    if (!proto_peek(&frame)) {
        return false;
    }
    bool stop = frame.crc_ok && frame.type == CMD_STOP && frame.length == 0;
    if (stop) {
        stop_motion();
    }
    if (proto_tx_free() <= (stop ? 0u : 1u)) {
        return false;
    }
    proto_consume();

    int length = command_length(frame.type);
    if (!frame.crc_ok) {
        send_ack(frame.type, frame.seq, ERR_CRC);
    } else if (length < 0) {
        send_ack(frame.type, frame.seq, ERR_UNKNOWN_CMD);
    } else if (frame.length != length && !(frame.type == CMD_APPROACH_START && frame.length == 20)) {
        send_ack(frame.type, frame.seq, ERR_BAD_LEN);
    } else if (frame.type == CMD_PING) {
        uint8_t pong[7] = {1, 1, CONTROLLER_PINOUT};
        write_le32(pong + 3, HAL_GetTick());
        proto_send(EVT_PONG, frame.seq, pong, sizeof(pong));
    } else if (stop) {
        send_ack(frame.type, frame.seq, ERR_OK);
    } else if (stop_pending && frame.type != CMD_SET_STREAM) {
        send_ack(frame.type, frame.seq, ERR_BUSY);
    } else if (xtalk_pending() && frame.type != CMD_RESET) {
        send_ack(frame.type, frame.seq, ERR_BUSY);
    } else if (frame.type == CMD_PA4_SAW) {
        uint16_t peak = read_le16(frame.payload + 4);
        uint16_t cycles = read_le16(frame.payload + 6);
        proto_error_t result = ERR_OK;
        if (memcmp(frame.payload, "PA4S", 4) || peak > 4095 || cycles > 300 ||
            ((peak == 0) != (cycles == 0))) {
            result = ERR_BAD_ARG;
        } else if (peak == 0) {
            pa4_saw_stop();
        } else if (exclusive_busy() || pid.enabled || pa4_saw_active() || proto_capture_cancelled()) {
            result = ERR_BUSY;
        } else if (!adc_ok || operation_fault || !sample_adc()) {
            result = ERR_HW_FAULT;
        } else {
            for (unsigned i = 0; i < DAC_CHANNELS; ++i)
                if (ad5761_code(i) != DAC_ZERO_CODE) result = ERR_BUSY;
            if (result == ERR_OK && !pa4_saw_start(peak, cycles)) result = ERR_HW_FAULT;
        }
        stream.pending = false;
        send_ack(frame.type, frame.seq, result);
    } else if (pa4_saw_active() && frame.type != CMD_RESET && frame.type != CMD_SET_STREAM) {
        send_ack(frame.type, frame.seq, ERR_BUSY);
    } else if (frame.type == CMD_CROSSTALK) {
        proto_error_t result;
        if (memcmp(frame.payload, XTALK_REQUEST, 4) || frame.payload[4] >= DAC_CHANNELS)
            result = ERR_BAD_ARG;
        else if (exclusive_busy() || pid.enabled || stream.enabled || stream.pending)
            result = ERR_BUSY;
        else if (!adc_ok || operation_fault || !sample_adc() || adc.flags != XTALK_ADC_FLAGS)
            result = ERR_HW_FAULT;
        else {
            result = xtalk_run(frame.payload[4], frame.seq);
            if (result == ERR_HW_FAULT) operation_fault = true;
        }
        send_ack(frame.type, frame.seq, result);
        /* Process link changes before reading any commands received during capture. */
        return false;
    } else if (frame.type == CMD_RESET) {
        if (maintenance.stage == MAINT_RESET || maintenance.stage == MAINT_RESET_ACK) {
            send_ack(frame.type, frame.seq, ERR_BUSY);
        } else {
            stop_motion();
            if (maintenance.stage >= MAINT_TEST_ADC && maintenance.stage <= MAINT_TEST_OUT &&
                maintenance.publish_test) {
                /* Complete the accepted test with the results collected before RESET. */
                proto_send(EVT_SELF_TEST, event_seq++, maintenance.report, sizeof(maintenance.report));
            }
            stepper_zero();
            stream.pending = false;
            ad5761_reset_begin();
            maintenance.seq = frame.seq;
            maintenance.ack_reset = true;
            maintenance.stage = MAINT_RESET;
        }
    } else {
        send_ack(frame.type, frame.seq, dispatch(frame.type, frame.payload, frame.length));
    }
    return true;
}

static void telemetry_poll(uint32_t now)
{
    if (!stream.enabled || !proto_usb_connected() || maintenance.stage != MAINT_NONE) {
        return;
    }
    if (!stream.pending && time_reached(now, stream.at)) {
        if (operation == OP_NONE && !pid.enabled && maintenance.stage == MAINT_NONE) {
            if (!sample_adc() && pa4_saw_active()) {
                pa4_saw_stop();
                operation_fault = true;
            }
        }
        uint8_t *p = stream.packet;
        write_le32(p, HAL_GetTick());
        for (uint8_t ch = 0; ch < DAC_CHANNELS; ++ch) {
            write_le16(p + 4 + 2 * ch, ad5761_code(ch));
        }
        write_le16(p + 12, adc.raw);
        p[14] = adc.flags | (adc_ok ? 0 : ADC_TEST_FAILED);
        write_le32(p + 15, (uint32_t)stepper_position());
        bool pa4 = pa4_saw_active();
        p[19] = pa4 ? STATE_WAVE : system_state();
        p[20] = pa4 ? 4 : wave.channel;
        p[21] = pa4 ? WAVE_SAW : wave.mode;
        stream.pending = true;
    }
    if (stream.pending && send_event(EVT_TELEMETRY, stream.packet, sizeof(stream.packet))) {
        stream.pending = false;
        uint32_t period = 1000000u / stream.rate;
        stream.at += period;
        if (time_reached(now, stream.at)) {
            stream.at = now + period;
        }
    }
}

void stm_engine_init(void)
{
    stepper_init();
    ad5761_init();
    adc_ok = drv_adc_init();
}

void stm_engine_poll(void)
{
    if (proto_usb_poll()) {
        stop_motion();
        event_seq = 0;
        stream.enabled = false;
        stream.at = micros_u32();
        stream.pending = false;
        maintenance.ack_reset = false;
        maintenance.publish_test = false;
        if (maintenance.stage == MAINT_RESET_ACK || maintenance.stage == MAINT_TEST_OUT) {
            maintenance.stage = MAINT_NONE;
        }
    }
    if (proto_usb_connected()) {
        for (unsigned i = 0; i < 8 && command_poll(); ++i) {}
        xtalk_tx_poll();
    }

    uint32_t now = micros_u32();
    stepper_poll(now);
    maintenance_poll();
    wave_poll(now);

    switch (operation) {
    case OP_APPROACH: approach_poll(now); break;
    case OP_SCAN: scan_poll(now); break;
    case OP_IV: iv_poll(now); break;
    case OP_NONE: pid_poll(now); break;
    }

    telemetry_poll(now);
    uint32_t ms = HAL_GetTick();
    if (time_reached(ms, led_at)) {
        HAL_GPIO_TogglePin(LED1_GPIO_Port, LED1_Pin);
        led_at = ms + 500u;
    }
}
