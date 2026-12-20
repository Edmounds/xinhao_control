#pragma once
#include <stdbool.h>
#include <stdint.h>

/* PA4 / DAC1_OUT1. No free-running setting. */
bool pa4_saw_start(uint16_t peak, uint16_t cycles);
bool pa4_saw_active(void);
void pa4_saw_stop(void);
void TIM6_DAC_IRQHandler(void);
