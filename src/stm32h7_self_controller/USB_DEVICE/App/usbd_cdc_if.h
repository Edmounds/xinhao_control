/* CDC interface for the STM32 USB Device Library. */
#ifndef USBD_CDC_IF_H
#define USBD_CDC_IF_H

#include "usbd_cdc.h"

extern USBD_CDC_ItfTypeDef USBD_Interface_fops_HS;
uint8_t CDC_Transmit_HS(uint8_t *buf, uint16_t length);

#endif
