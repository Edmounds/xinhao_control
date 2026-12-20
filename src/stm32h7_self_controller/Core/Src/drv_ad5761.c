#include "drv_ad5761.h"
#include "board_pins.h"
#include "dwt_delay.h"

enum {
    SW_FULL_RESET = 0x0F0000, WRITE_CTRL = 0x040208, WRITE_UPDATE = 0x030000,
    WRITE_INPUT = 0x010000, UPDATE_OUTPUT = 0x020000,
};

static GPIO_TypeDef *const sync_ports[] = {
    DAC_SYNC1_GPIO_Port, DAC_SYNC2_GPIO_Port, DAC_SYNC3_GPIO_Port, DAC_SYNC4_GPIO_Port,
};
static const uint16_t sync_pins[] = { DAC_SYNC1_Pin, DAC_SYNC2_Pin, DAC_SYNC3_Pin, DAC_SYNC4_Pin };
static uint16_t codes[DAC_CHANNELS];
static enum { RESET_IDLE, RESET_CONTROL, RESET_ZERO } reset_stage;
static uint32_t reset_deadline;

static void shift_word(uint32_t word)
{
    delay_us(1);
    for (uint32_t mask = 1u << 23; mask != 0; mask >>= 1) {
        DAC_SCLK_GPIO_Port->BSRR = DAC_SCLK_Pin;
        DAC_SDI_GPIO_Port->BSRR = (word & mask) ? DAC_SDI_Pin : (uint32_t)DAC_SDI_Pin << 16;
        delay_us(1);
        DAC_SCLK_GPIO_Port->BSRR = (uint32_t)DAC_SCLK_Pin << 16;
        delay_us(1);
    }
}

static void transfer(uint8_t channel, uint32_t word)
{
    GPIO_TypeDef *sync = sync_ports[channel];
    uint32_t pin = sync_pins[channel];
    sync->BSRR = pin << 16;
    shift_word(word);
    sync->BSRR = pin;
    delay_us(1);
}

static void output(GPIO_TypeDef *port, uint16_t pin, GPIO_PinState initial)
{
    HAL_GPIO_WritePin(port, pin, initial);
    GPIO_InitTypeDef cfg = { .Pin = pin, .Mode = GPIO_MODE_OUTPUT_PP,
                             .Speed = GPIO_SPEED_FREQ_HIGH };
    HAL_GPIO_Init(port, &cfg);
}

void ad5761_init(void)
{
    __HAL_RCC_GPIOB_CLK_ENABLE();
    __HAL_RCC_GPIOE_CLK_ENABLE();
    for (uint8_t ch = 0; ch < DAC_CHANNELS; ++ch) {
        output(sync_ports[ch], sync_pins[ch], GPIO_PIN_SET);
    }
    output(DAC_SCLK_GPIO_Port, DAC_SCLK_Pin, GPIO_PIN_RESET);
    output(DAC_SDI_GPIO_Port, DAC_SDI_Pin, GPIO_PIN_RESET);

    ad5761_reset_begin();
    while (!ad5761_reset_poll()) {}
}

void ad5761_reset_begin(void)
{
    for (uint8_t ch = 0; ch < DAC_CHANNELS; ++ch) {
        transfer(ch, SW_FULL_RESET);
    }
    reset_deadline = micros_u32() + 5000u;
    reset_stage = RESET_CONTROL;
}

bool ad5761_reset_poll(void)
{
    if (reset_stage == RESET_IDLE) {
        return true;
    }
    if (!time_reached(micros_u32(), reset_deadline)) {
        return false;
    }
    if (reset_stage == RESET_CONTROL) {
        for (uint8_t ch = 0; ch < DAC_CHANNELS; ++ch) {
            transfer(ch, WRITE_CTRL);
        }
        reset_deadline = micros_u32() + 5000u;
        reset_stage = RESET_ZERO;
        return false;
    }
    const uint16_t zero[DAC_CHANNELS] = {DAC_ZERO_CODE, DAC_ZERO_CODE, DAC_ZERO_CODE, DAC_ZERO_CODE};
    ad5761_write_all(zero);
    reset_stage = RESET_IDLE;
    return true;
}

void ad5761_write(uint8_t channel, uint16_t code)
{
    transfer(channel, WRITE_UPDATE | code);
    codes[channel] = code;
}

void ad5761_write_all(const uint16_t values[DAC_CHANNELS])
{
    /* LDAC is left open on the board and pulled high internally by the DAC.
       Stage each code, then latch the common software LDAC command on all four. */
    for (uint8_t ch = 0; ch < DAC_CHANNELS; ++ch) {
        transfer(ch, WRITE_INPUT | values[ch]);
    }

    for (uint8_t ch = 0; ch < DAC_CHANNELS; ++ch) {
        sync_ports[ch]->BSRR = (uint32_t)sync_pins[ch] << 16;
    }
    shift_word(UPDATE_OUTPUT);
    uint32_t primask = __get_PRIMASK();
    __disable_irq();
    for (uint8_t ch = 0; ch < DAC_CHANNELS; ++ch) {
        sync_ports[ch]->BSRR = sync_pins[ch];
    }
    __set_PRIMASK(primask);
    delay_us(1);

    for (uint8_t ch = 0; ch < DAC_CHANNELS; ++ch) {
        codes[ch] = values[ch];
    }
}

uint16_t ad5761_code(uint8_t channel)
{
    return codes[channel];
}

uint16_t ad5761_from_mv(float mv)
{
    float code = (mv + 10000.0f) * (65536.0f / 20000.0f);
    if (code <= 0.0f) {
        return 0;
    }
    if (code >= 65535.0f) {
        return UINT16_MAX;
    }
    return (uint16_t)(code + 0.5f);
}
