#ifndef DRV_ADS8685_H
#define DRV_ADS8685_H

#include <stdbool.h>
#include <stdint.h>

enum { ADC_RVS_OK = 1, ADC_AVDD_LOW = 2, ADC_AVDD_HIGH = 4,
       ADC_RANGE_SHIFT = 3, ADC_RANGE_ERROR = 0x20, ADC_TEST_FAILED = 0x40 };
/* RANGE_SEL: 0=±12.288 V, 1=±10.24 V, 2=±6.144 V, 3=±5.12 V. */
enum { ADS8685_RANGE_MAX = 3 };

typedef struct {
    uint16_t raw;
    uint8_t flags;
} ads8685_sample_t;

typedef struct {
    uint8_t rvs_low, rvs_high;
    uint16_t id_readback, alarm, raw;
    bool spi_ok, avdd_ok;
} ads8685_test_t;

bool ads8685_init(void);
bool ads8685_set_range(uint8_t range);
ads8685_test_t ads8685_self_test(void);
ads8685_sample_t ads8685_read(void);

#endif
