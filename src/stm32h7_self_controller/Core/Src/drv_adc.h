#ifndef DRV_ADC_H
#define DRV_ADC_H

#include "drv_ads8685.h"

typedef enum { BOARD_MODE_SELF = 0, BOARD_MODE_PANDA = 1 } board_mode_t;
enum { ADC_BOARD_PANDA = 0x80 };

bool drv_adc_set_board(board_mode_t mode);
board_mode_t drv_adc_get_board(void);
bool drv_adc_init(void);
ads8685_sample_t drv_adc_read(void);
ads8685_test_t drv_adc_self_test(void);

#endif
