#ifndef DRV_STEPPER_H
#define DRV_STEPPER_H

#include <stdbool.h>
#include <stdint.h>

enum { STEPPER_MIN_DELAY_US = 900, STEPPER_MAX_DELAY_US = UINT16_MAX };

void stepper_init(void);
void stepper_poll(uint32_t now);
bool stepper_move(int32_t steps, uint32_t delay_us);
void stepper_jog(int8_t direction, uint32_t delay_us);
void stepper_zero(void);
void stepper_stop(void);
bool stepper_running(void);
bool stepper_jogging(void);
int32_t stepper_position(void);

#endif
