#include "drv_ads8685.h"
#include "board_pins.h"
#include "dwt_delay.h"

enum { REG_ID = 0x02, REG_DATAOUT_CTL = 0x10, REG_RANGE_SEL = 0x14, REG_ALARM = 0x20 };

static bool ready(void)
{
    return HAL_GPIO_ReadPin(ADC_RVS_GPIO_Port, ADC_RVS_Pin) == GPIO_PIN_SET;
}

static bool wait_ready(uint32_t timeout_us)
{
    uint32_t deadline = micros_u32() + timeout_us;
    while (!ready()) {
        if (time_reached(micros_u32(), deadline)) {
            return false;
        }
    }
    return true;
}

/* 32-bit MSB-first SPI Mode 0 (CPOL=0, CPHA=0) for ADS8685IPWR */
static bool transfer(uint32_t tx, uint32_t *rx)
{
    *rx = 0;
    if (!wait_ready(20u)) return false;
    uint32_t val = 0;

    ADC_SCK_GPIO_Port->BSRR = (uint32_t)ADC_SCK_Pin << 16;
    ADC_CS_GPIO_Port->BSRR = (uint32_t)ADC_CS_Pin << 16;
    delay_us(1);

    bool selected = !ready();
    for (uint32_t mask = 1u << 31; mask != 0; mask >>= 1) {
        ADC_MOSI_GPIO_Port->BSRR = (tx & mask) ? ADC_MOSI_Pin : ((uint32_t)ADC_MOSI_Pin << 16);
        delay_us(1);
        ADC_SCK_GPIO_Port->BSRR = ADC_SCK_Pin;
        delay_us(1);
        if (ADC_MISO_GPIO_Port->IDR & ADC_MISO_Pin) {
            val |= mask;
        }
        ADC_SCK_GPIO_Port->BSRR = (uint32_t)ADC_SCK_Pin << 16;
    }

    delay_us(1);
    ADC_CS_GPIO_Port->BSRR = ADC_CS_Pin;
    delay_us(1); /* ADS8685 tCONV max, avoid sampling RVS before it falls. */
    bool after = wait_ready(20u);
    *rx = val;
    return selected && after;
}

static bool write_reg(uint8_t addr, uint16_t data)
{
    uint32_t ignored;
    return transfer(0xD0000000u | ((uint32_t)addr << 16) | data, &ignored);
}

static bool read_reg(uint8_t addr, uint16_t *value)
{
    uint32_t frame;
    bool ok = transfer(0xC8000000u | ((uint32_t)addr << 16), &frame);
    ok &= transfer(0, &frame);
    *value = (uint16_t)(frame >> 16);
    return ok;
}

/* DATAOUT_CTL=0x3100. SBAS633E §7.5.3: D[15:12] is the range and
   D[11:10] is the AVDD alarm pair. Never infer the scale from the board alone. */
static uint8_t selected_range;
static bool range_verified;

ads8685_sample_t ads8685_read(void)
{
    ads8685_sample_t s = { .flags = (uint8_t)(selected_range << ADC_RANGE_SHIFT) };
    uint32_t frame;
    if (!range_verified) s.flags |= ADC_RANGE_ERROR;
    /* Discard the previous pipeline result (including a possible register reply). */
    if (!transfer(0, &frame) || !transfer(0, &frame)) return s;
    s.raw = (uint16_t)(frame >> 16);
    if (frame & 0x03FFu) return s; /* PAR_EN = 0: unused bits must be zero. */
    s.flags |= ADC_RVS_OK;
    if (((frame >> 12) & 0xFu) != selected_range) s.flags |= ADC_RANGE_ERROR;
    if (frame & 0x0C00u) {
        /* Table 7-7 does not label the individual alarm bits. Use Table 7-17
           for direction, including a trip that cleared on the next conversion. */
        uint16_t alarm;
        if (!read_reg(REG_ALARM, &alarm) || !(alarm & 0xC0C0u)) {
            s.flags &= (uint8_t)~ADC_RVS_OK;
        } else {
            if (alarm & 0x8080u) s.flags |= ADC_AVDD_LOW;
            if (alarm & 0x4040u) s.flags |= ADC_AVDD_HIGH;
        }
    }
    return s;
}

ads8685_test_t ads8685_self_test(void)
{
    ads8685_test_t test = {0};
    range_verified = false;
    /* POR to RVS high is typically 20 ms (Table 6.7). Wait independently
       of MCU boot time. 50 ms is our timeout, not a guaranteed POR maximum. */
    if (!wait_ready(50000u)) return test;
    HAL_GPIO_WritePin(ADC_CS_GPIO_Port, ADC_CS_Pin, GPIO_PIN_RESET);
    delay_us(5);
    test.rvs_low = ready();
    HAL_GPIO_WritePin(ADC_CS_GPIO_Port, ADC_CS_Pin, GPIO_PIN_SET);
    delay_us(5);
    test.rvs_high = ready();

    uint32_t discarded_frame;
    uint16_t ctl, range, previous_alarm;
    bool ok = transfer(0, &discarded_frame);
    ok &= write_reg(REG_ID, 0x000A);
    ok &= read_reg(REG_ID, &test.id_readback);
    ok &= write_reg(REG_ID, 0);
    ok &= write_reg(REG_DATAOUT_CTL, 0x3100);
    ok &= read_reg(REG_DATAOUT_CTL, &ctl);
    ok &= write_reg(REG_RANGE_SEL, selected_range);
    ok &= read_reg(REG_RANGE_SEL, &range);
    range_verified = ok && ctl == 0x3100 && range == selected_range &&
                     !test.rvs_low && test.rvs_high && test.id_readback == 0x000A;

    /* First read clears historical trips. Input alarms are not AVDD faults. */
    ok &= read_reg(REG_ALARM, &previous_alarm);
    ok &= read_reg(REG_ALARM, &test.alarm);
    ads8685_sample_t sample = ads8685_read();
    test.raw = sample.raw;
    test.spi_ok = ok && (sample.flags & (ADC_RVS_OK | ADC_RANGE_ERROR)) == ADC_RVS_OK;
    test.avdd_ok = test.spi_ok && !(test.alarm & 0xC0C0u) &&
                   !(sample.flags & (ADC_AVDD_LOW | ADC_AVDD_HIGH));
    return test;
}

bool ads8685_set_range(uint8_t range)
{
    if (range > ADS8685_RANGE_MAX) return false;
    uint8_t previous = selected_range;
    selected_range = range;
    ads8685_test_t test = ads8685_self_test();
    if (test.spi_ok && test.avdd_ok) return true;
    /* A failed write may still have changed hardware. Keep the last good
       setting for recovery, but inhibit conversion until verified again. */
    selected_range = previous;
    range_verified = false;
    return false;
}

bool ads8685_init(void)
{
    range_verified = false;
    __HAL_RCC_GPIOB_CLK_ENABLE();
    __HAL_RCC_GPIOF_CLK_ENABLE();
    __HAL_RCC_GPIOG_CLK_ENABLE();

    HAL_GPIO_WritePin(ADC_CS_GPIO_Port, ADC_CS_Pin, GPIO_PIN_SET);
    HAL_GPIO_WritePin(ADC_SCK_GPIO_Port, ADC_SCK_Pin, GPIO_PIN_RESET);
    HAL_GPIO_WritePin(ADC_MOSI_GPIO_Port, ADC_MOSI_Pin, GPIO_PIN_RESET);

    GPIO_InitTypeDef cfg = {
        .Mode = GPIO_MODE_OUTPUT_PP,
        .Pull = GPIO_NOPULL,
        .Speed = GPIO_SPEED_FREQ_HIGH,
    };
    cfg.Pin = ADC_CS_Pin;
    HAL_GPIO_Init(ADC_CS_GPIO_Port, &cfg);
    cfg.Pin = ADC_MOSI_Pin;
    HAL_GPIO_Init(ADC_MOSI_GPIO_Port, &cfg);
    cfg.Pin = ADC_SCK_Pin;
    HAL_GPIO_Init(ADC_SCK_GPIO_Port, &cfg);

    cfg.Mode = GPIO_MODE_INPUT;
    cfg.Pin = ADC_MISO_Pin;
    HAL_GPIO_Init(ADC_MISO_GPIO_Port, &cfg);
    cfg.Pin = ADC_RVS_Pin;
    HAL_GPIO_Init(ADC_RVS_GPIO_Port, &cfg);

    ads8685_test_t test = ads8685_self_test();
    return test.spi_ok && test.avdd_ok;
}
