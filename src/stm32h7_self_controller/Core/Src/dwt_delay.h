#ifndef DWT_DELAY_H
#define DWT_DELAY_H

#include <stdint.h>

void dwt_delay_init(void);
void delay_us(uint32_t us);
/* Foreground timestamp. Call at least once per CYCCNT wrap (~7.8 s at 550 MHz). */
uint32_t micros_u32(void);

static inline int time_reached(uint32_t now, uint32_t deadline)
{
    return (int32_t)(now - deadline) >= 0;
}

#endif
