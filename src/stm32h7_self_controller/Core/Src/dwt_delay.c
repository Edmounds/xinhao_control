#include "dwt_delay.h"
#include "stm32h7xx_hal.h"

static uint32_t cycles_per_us;
static uint32_t last_cycles;
static uint32_t elapsed_us;

void dwt_delay_init(void)
{
    CoreDebug->DEMCR |= CoreDebug_DEMCR_TRCENA_Msk;
    DWT->LAR = 0xC5ACCE55;
    DWT->CYCCNT = 0;
    DWT->CTRL |= DWT_CTRL_CYCCNTENA_Msk;
    cycles_per_us = SystemCoreClock / 1000000u;
}

void delay_us(uint32_t us)
{
    /* Keep each interval small enough for unsigned wrap-safe subtraction. */
    while (us != 0) {
        uint32_t chunk = us > 1000000u ? 1000000u : us;
        uint32_t start = DWT->CYCCNT;
        while ((uint32_t)(DWT->CYCCNT - start) < chunk * cycles_per_us) {}
        us -= chunk;
    }
}

uint32_t micros_u32(void)
{
    uint32_t delta = DWT->CYCCNT - last_cycles;
    uint32_t whole_us = delta / cycles_per_us;
    last_cycles += whole_us * cycles_per_us;
    elapsed_us += whole_us;
    return elapsed_us;
}
