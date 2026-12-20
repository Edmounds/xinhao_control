#pragma once
#include <stdint.h>
enum { USBD_OK = 0 };
uint8_t CDC_Transmit_HS(uint8_t *buf, uint16_t length);
