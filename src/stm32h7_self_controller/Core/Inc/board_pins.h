#ifndef BOARD_PINS_H
#define BOARD_PINS_H

/* PONG hw_rev identifies the compiled pinout, not the connected PCB. */
#define CONTROLLER_PINOUT 2u

#include "stm32h7xx_hal.h"

#define USB_DM_GPIO_Port GPIOA
#define USB_DM_Pin GPIO_PIN_11
#define USB_DP_GPIO_Port GPIOA
#define USB_DP_Pin GPIO_PIN_12
#define LED1_GPIO_Port GPIOG
#define LED1_Pin GPIO_PIN_7

/*
 * DIY STM PCB (H2 2x13 header, skipping NC pins H2.14 & H2.16)
 * Mapped to 11 consecutive pins on the top outer header row of LXB723ZG-P1 V2.0 (PB0 .. PE15):
 *
 *   H2.2  (ADC_MOSI)       -> PB0
 *   H2.4  (ADC_CS)         -> PB2
 *   H2.6  (ADC_SCK)        -> PF12
 *   H2.8  (ADC_SDO)        -> PF14
 *   H2.10 (ADC_RVS)        -> PG0
 *   H2.12 (DAC_SYNC4/Bias) -> PE7
 *   H2.18 (DAC_SYNC2/Y)    -> PE8
 *   H2.20 (DAC_SYNC3/Z)    -> PE10
 *   H2.22 (DAC_SYNC1/X)    -> PE12
 *   H2.24 (DAC_SDI)        -> PE14
 *   H2.26 (DAC_SCLK)       -> PE15
 *
 * ULN2003 Stepper (unchanged, skipping PB14, PB12 after PE15):
 *   IN1..IN4 -> PD8, PD10, PF10, PF8
 */

/* ADS8685IPWR (16-bit ADC, default +/-12.288 V, bit-banged SPI Mode 0) */
#define ADC_MOSI_GPIO_Port GPIOB
#define ADC_MOSI_Pin GPIO_PIN_0
#define ADC_CS_GPIO_Port GPIOB
#define ADC_CS_Pin GPIO_PIN_2
#define ADC_SCK_GPIO_Port GPIOF
#define ADC_SCK_Pin GPIO_PIN_12
#define ADC_MISO_GPIO_Port GPIOF
#define ADC_MISO_Pin GPIO_PIN_14
#define ADC_RVS_GPIO_Port GPIOG
#define ADC_RVS_Pin GPIO_PIN_0

/* 4x AD5761RBRUZ (16-bit DAC, +/-10 V, bit-banged 24-bit SPI Mode 1) */
#define DAC_SYNC4_GPIO_Port GPIOE
#define DAC_SYNC4_Pin GPIO_PIN_7
#define DAC_SYNC2_GPIO_Port GPIOE
#define DAC_SYNC2_Pin GPIO_PIN_8
#define DAC_SYNC3_GPIO_Port GPIOE
#define DAC_SYNC3_Pin GPIO_PIN_10
#define DAC_SYNC1_GPIO_Port GPIOE
#define DAC_SYNC1_Pin GPIO_PIN_12
#define DAC_SDI_GPIO_Port GPIOE
#define DAC_SDI_Pin GPIO_PIN_14
#define DAC_SCLK_GPIO_Port GPIOE
#define DAC_SCLK_Pin GPIO_PIN_15

/* ULN2003 Stepper (28BYJ-48 8-step half-stepping) */
#define MOTOR_IN1_GPIO_Port GPIOD
#define MOTOR_IN1_Pin GPIO_PIN_8
#define MOTOR_IN2_GPIO_Port GPIOD
#define MOTOR_IN2_Pin GPIO_PIN_10
#define MOTOR_IN3_GPIO_Port GPIOF
#define MOTOR_IN3_Pin GPIO_PIN_10
#define MOTOR_IN4_GPIO_Port GPIOF
#define MOTOR_IN4_Pin GPIO_PIN_8

#endif
