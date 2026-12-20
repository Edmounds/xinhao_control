#include "drv_stepper.h"
#include "board_pins.h"
#include "dwt_delay.h"

static GPIO_TypeDef *const coil_ports[4] = {
    MOTOR_IN1_GPIO_Port, MOTOR_IN2_GPIO_Port, MOTOR_IN3_GPIO_Port, MOTOR_IN4_GPIO_Port,
};
static const uint16_t coil_pins[4] = {
    MOTOR_IN1_Pin, MOTOR_IN2_Pin, MOTOR_IN3_Pin, MOTOR_IN4_Pin,
};
static const uint8_t phase_masks[8] = {
    0x1, 0x3, 0x2, 0x6, 0x4, 0xC, 0x8, 0x9,
};

static enum { MOTOR_IDLE, MOTOR_MOVE, MOTOR_JOG } mode;
static uint8_t phase;
static int8_t direction;
static int32_t position;
static uint32_t remaining, interval, next_step, jog_deadline;

static void write_coils(uint8_t mask)
{
    for (int i = 0; i < 4; ++i) {
        coil_ports[i]->BSRR = (mask & (1u << i)) ? coil_pins[i] : ((uint32_t)coil_pins[i] << 16);
    }
}

static void disable_coils(void)
{
    write_coils(0);
}

void stepper_init(void)
{
    __HAL_RCC_GPIOD_CLK_ENABLE();
    __HAL_RCC_GPIOF_CLK_ENABLE();
    disable_coils();
    GPIO_InitTypeDef cfg = { .Mode = GPIO_MODE_OUTPUT_PP, .Pull = GPIO_NOPULL, .Speed = GPIO_SPEED_FREQ_LOW };
    for (int i = 0; i < 4; ++i) {
        cfg.Pin = coil_pins[i];
        HAL_GPIO_Init(coil_ports[i], &cfg);
    }
}

void stepper_stop(void)
{
    mode = MOTOR_IDLE;
    disable_coils();
}

bool stepper_move(int32_t steps, uint32_t delay_us)
{
    int64_t target = (int64_t)position + steps;
    if (target < INT32_MIN || target > INT32_MAX) {
        return false;
    }
    if (steps == 0) {
        stepper_stop();
        return true;
    }
    direction = steps < 0 ? -1 : 1;
    remaining = (uint32_t)(steps < 0 ? -(int64_t)steps : steps);
    interval = delay_us;
    next_step = micros_u32();
    mode = MOTOR_MOVE;
    return true;
}

void stepper_jog(int8_t dir, uint32_t delay_us)
{
    if (dir == 0) {
        stepper_stop();
        return;
    }
    uint32_t now = micros_u32();
    if (mode != MOTOR_JOG) {
        next_step = now;
    }
    direction = dir;
    interval = delay_us;
    jog_deadline = now + 600000u;
    mode = MOTOR_JOG;
}

void stepper_poll(uint32_t now)
{
    if (mode == MOTOR_IDLE) {
        return;
    }
    if (mode == MOTOR_JOG && time_reached(now, jog_deadline)) {
        stepper_stop();
        return;
    }
    if (!time_reached(now, next_step)) {
        return;
    }
    if ((mode == MOTOR_MOVE && remaining == 0) ||
        (direction > 0 && position == INT32_MAX) ||
        (direction < 0 && position == INT32_MIN)) {
        stepper_stop();
        return;
    }

    phase = (uint8_t)((phase + direction + 8) & 7);
    write_coils(phase_masks[phase]);
    position += direction;
    next_step = now + interval;
    if (mode == MOTOR_MOVE) {
        --remaining;
    }
}

void stepper_zero(void) { position = 0; }
bool stepper_running(void) { return mode != MOTOR_IDLE; }
bool stepper_jogging(void) { return mode == MOTOR_JOG; }
int32_t stepper_position(void) { return position; }
