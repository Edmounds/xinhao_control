#include "drv_adc.h"

bool drv_adc_set_board(board_mode_t mode)
{
    return mode == BOARD_MODE_SELF;
}

board_mode_t drv_adc_get_board(void)
{
    return BOARD_MODE_SELF;
}

bool drv_adc_init(void)
{
    return ads8685_init();
}

ads8685_sample_t drv_adc_read(void)
{
    return ads8685_read();
}

ads8685_test_t drv_adc_self_test(void)
{
    return ads8685_self_test();
}
