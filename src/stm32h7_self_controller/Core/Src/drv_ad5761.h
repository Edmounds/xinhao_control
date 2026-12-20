#ifndef DRV_AD5761_H
#define DRV_AD5761_H

#include <stdbool.h>
#include <stdint.h>

enum { DAC_X, DAC_Y, DAC_Z, DAC_BIAS, DAC_CHANNELS };
#define DAC_ZERO_CODE 0x8000u

void ad5761_init(void);
void ad5761_reset_begin(void);
bool ad5761_reset_poll(void);
void ad5761_write(uint8_t channel, uint16_t code);
void ad5761_write_all(const uint16_t codes[DAC_CHANNELS]);
uint16_t ad5761_code(uint8_t channel);
uint16_t ad5761_from_mv(float mv);

#endif
