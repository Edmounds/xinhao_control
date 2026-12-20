/* H2 preamplifier test: PA4 -> external injection resistor -> preamp input.
 * The external AD5761 channels are not used as excitation. */
#include "pa4_saw.h"
#include "board_pins.h"

enum { STEPS = 2000, RATE = 10000, MAX_CYCLES = 300 };
static volatile uint16_t remaining, step, peak_code;

bool pa4_saw_active(void) { return remaining != 0; }

static void finish(void)
{
#ifndef PA4_TEST
    TIM6->CR1 = 0;
    TIM6->DIER = 0;
    TIM6->SR = 0;
    DAC1->DHR12R1 = 0;
    DAC1->CR &= ~DAC_CR_EN1;
    HAL_NVIC_DisableIRQ(TIM6_DAC_IRQn);
    HAL_NVIC_ClearPendingIRQ(TIM6_DAC_IRQn);
#else
    extern void test_pa4_code(uint16_t code);
    test_pa4_code(0);
#endif
    remaining = 0;
}

void pa4_saw_stop(void)
{
    uint32_t mask = __get_PRIMASK();
    __disable_irq();
    if (remaining) finish();
    __set_PRIMASK(mask);
}

bool pa4_saw_start(uint16_t peak, uint16_t cycles)
{
    if (remaining || !peak || peak > 4095 || !cycles || cycles > MAX_CYCLES) return false;
#ifndef PA4_TEST
    /* main.c: APB1 = HCLK/2, so TIM6 runs at HCLK for both H723 speed grades. */
    uint32_t tim_hz = 2u * HAL_RCC_GetPCLK1Freq();
    if ((tim_hz != 260000000u && tim_hz != 275000000u) ||
        tim_hz != HAL_RCC_GetHCLKFreq()) return false;
    __HAL_RCC_GPIOA_CLK_ENABLE();
    GPIO_InitTypeDef pin = {.Pin = GPIO_PIN_4, .Mode = GPIO_MODE_ANALOG, .Pull = GPIO_NOPULL};
    HAL_GPIO_Init(GPIOA, &pin);
    __HAL_RCC_DAC12_CLK_ENABLE();
    __HAL_RCC_TIM6_CLK_ENABLE();
    DAC1->CR = 0;
    DAC1->MCR = 0; /* Normal, buffered external channel 1, factory trim. */
    DAC1->DHR12R1 = 0;
    TIM6->CR1 = 0;
    TIM6->DIER = 0;
    TIM6->PSC = tim_hz / 1000000u - 1;
    TIM6->ARR = 1000000u / RATE - 1;
    TIM6->EGR = TIM_EGR_UG;
    TIM6->SR = 0;
    HAL_NVIC_SetPriority(TIM6_DAC_IRQn, 2, 0);
    HAL_NVIC_ClearPendingIRQ(TIM6_DAC_IRQn);
#endif
    peak_code = peak;
    step = 0;
    remaining = cycles;
#ifndef PA4_TEST
    DAC1->CR = DAC_CR_EN1;
    TIM6->DIER = TIM_DIER_UIE;
    HAL_NVIC_EnableIRQ(TIM6_DAC_IRQn);
    TIM6->CR1 = TIM_CR1_CEN;
#endif
    return true;
}

void TIM6_DAC_IRQHandler(void)
{
#ifndef PA4_TEST
    if (!(TIM6->SR & TIM_SR_UIF)) return;
    TIM6->SR = 0;
#endif
    if (!remaining) return;
    if (++step == STEPS) {
        if (remaining == 1) {
            finish();
            return;
        }
        --remaining;
        step = 0;
    }
    uint16_t code = (uint32_t)step * peak_code / (STEPS - 1u);
#ifndef PA4_TEST
    DAC1->DHR12R1 = code;
#else
    extern void test_pa4_code(uint16_t code);
    test_pa4_code(code);
#endif
}
