#pragma once
#include <stdint.h>

/* In-memory GPIO ports. Use each firmware's actual board_pins.h. */
typedef struct { uint32_t BSRR, IDR; } GPIO_TypeDef;
typedef struct { unsigned Pin, Mode, Pull, Speed, Alternate; } GPIO_InitTypeDef;
typedef enum { GPIO_PIN_RESET, GPIO_PIN_SET } GPIO_PinState;
extern GPIO_TypeDef mock_ports[7];
#define GPIOA (&mock_ports[0])
#define GPIOB (&mock_ports[1])
#define GPIOC (&mock_ports[2])
#define GPIOD (&mock_ports[3])
#define GPIOE (&mock_ports[4])
#define GPIOF (&mock_ports[5])
#define GPIOG (&mock_ports[6])
enum {
    GPIO_PIN_0 = 1u << 0, GPIO_PIN_1 = 1u << 1, GPIO_PIN_2 = 1u << 2, GPIO_PIN_3 = 1u << 3,
    GPIO_PIN_4 = 1u << 4, GPIO_PIN_5 = 1u << 5, GPIO_PIN_6 = 1u << 6, GPIO_PIN_7 = 1u << 7,
    GPIO_PIN_8 = 1u << 8, GPIO_PIN_9 = 1u << 9, GPIO_PIN_10 = 1u << 10, GPIO_PIN_11 = 1u << 11,
    GPIO_PIN_12 = 1u << 12, GPIO_PIN_13 = 1u << 13, GPIO_PIN_14 = 1u << 14, GPIO_PIN_15 = 1u << 15,
    GPIO_MODE_OUTPUT_PP, GPIO_MODE_INPUT, GPIO_MODE_AF_PP, GPIO_SPEED_FREQ_LOW,
    GPIO_SPEED_FREQ_HIGH, GPIO_NOPULL, GPIO_AF5_SPI1
};
#define __HAL_RCC_GPIOA_CLK_ENABLE() ((void)0)
#define __HAL_RCC_GPIOB_CLK_ENABLE() ((void)0)
#define __HAL_RCC_GPIOC_CLK_ENABLE() ((void)0)
#define __HAL_RCC_GPIOD_CLK_ENABLE() ((void)0)
#define __HAL_RCC_GPIOE_CLK_ENABLE() ((void)0)
#define __HAL_RCC_GPIOF_CLK_ENABLE() ((void)0)
#define __HAL_RCC_GPIOG_CLK_ENABLE() ((void)0)
#define __HAL_RCC_SPI1_CONFIG(clk) ((void)0)
#define __HAL_RCC_SPI1_CLK_ENABLE() ((void)0)
#define __get_PRIMASK() 0u
#define __disable_irq() ((void)0)
#define __set_PRIMASK(mask) ((void)(mask))
#define HAL_GPIO_Init(port, config) ((void)(config))
#define HAL_GPIO_TogglePin(port, pin) ((void)0)
void HAL_GPIO_WritePin(GPIO_TypeDef *port, uint16_t pin, GPIO_PinState state);
GPIO_PinState HAL_GPIO_ReadPin(GPIO_TypeDef *port, uint16_t pin);
uint32_t HAL_GetTick(void);

typedef struct {
    unsigned Instance;
    struct {
        unsigned Mode, Direction, DataSize, CLKPolarity, CLKPhase, NSS,
                 BaudRatePrescaler, FirstBit, FifoThreshold, MasterKeepIOState;
    } Init;
} SPI_HandleTypeDef;
enum {
    HAL_OK, SPI1, SPI_MODE_MASTER, SPI_DIRECTION_2LINES, SPI_DATASIZE_32BIT,
    SPI_POLARITY_LOW, SPI_PHASE_1EDGE, SPI_NSS_SOFT, SPI_BAUDRATEPRESCALER_256,
    SPI_FIRSTBIT_MSB, SPI_FIFO_THRESHOLD_01DATA, SPI_MASTER_KEEP_IO_STATE_ENABLE
};
#define HAL_SPI_Init(spi) HAL_OK
int HAL_SPI_TransmitReceive(SPI_HandleTypeDef *spi, uint8_t *tx, uint8_t *rx,
                            uint16_t count, uint32_t timeout);
