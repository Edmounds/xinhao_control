/* CDC interface for the STM32 USB Device Library. */
#include "usbd_cdc_if.h"
#include "proto_usb.h"
#include <string.h>

extern USBD_HandleTypeDef hUsbDeviceHS;

/* Full-Speed bulk packets are 64 bytes on the OTG_HS embedded PHY. */
static _Alignas(uint32_t) uint8_t rx_buffer[CDC_DATA_FS_MAX_PACKET_SIZE];
static uint8_t line_coding[7] = {0x00, 0xC2, 0x01, 0, 0, 0, 8};

static int8_t CDC_Init_HS(void)
{
    USBD_CDC_SetTxBuffer(&hUsbDeviceHS, NULL, 0);
    USBD_CDC_SetRxBuffer(&hUsbDeviceHS, rx_buffer);
    proto_usb_link(true);
    return USBD_OK;
}

static int8_t CDC_DeInit_HS(void)
{
    proto_usb_link(false);
    return USBD_OK;
}

static int8_t CDC_Control_HS(uint8_t cmd, uint8_t *buf, uint16_t length)
{
    if (cmd == CDC_SET_CONTROL_LINE_STATE && length == 0 && buf != NULL) {
        /* USBD_CDC_Setup passes the setup request for no-data commands. */
        USBD_SetupReqTypedef req;
        memcpy(&req, buf, sizeof(req));
        if (!(req.wValue & 1u)) proto_usb_host_closed();
    } else if (cmd == CDC_SET_LINE_CODING && length == sizeof(line_coding)) {
        memcpy(line_coding, buf, sizeof(line_coding));
    } else if (cmd == CDC_GET_LINE_CODING && length >= sizeof(line_coding)) {
        memcpy(buf, line_coding, sizeof(line_coding));
    }
    return USBD_OK;
}

static int8_t CDC_Receive_HS(uint8_t *buf, uint32_t *length)
{
    proto_usb_rx(buf, *length);
    USBD_CDC_SetRxBuffer(&hUsbDeviceHS, rx_buffer);
    USBD_CDC_ReceivePacket(&hUsbDeviceHS);
    return USBD_OK;
}

uint8_t CDC_Transmit_HS(uint8_t *buf, uint16_t length)
{
    /* Caller masks the USB IRQ across the class state check and submission. */
    USBD_CDC_HandleTypeDef *cdc = hUsbDeviceHS.pClassData;
    if (hUsbDeviceHS.dev_state != USBD_STATE_CONFIGURED || cdc == NULL) {
        return USBD_FAIL;
    }
    if (cdc->TxState != 0) {
        return USBD_BUSY;
    }
    USBD_CDC_SetTxBuffer(&hUsbDeviceHS, buf, length);
    return USBD_CDC_TransmitPacket(&hUsbDeviceHS);
}

static int8_t CDC_TransmitCplt_HS(uint8_t *buf, uint32_t *length, uint8_t epnum)
{
    UNUSED(buf);
    UNUSED(length);
    UNUSED(epnum);
    proto_usb_tx_complete();
    return USBD_OK;
}

USBD_CDC_ItfTypeDef USBD_Interface_fops_HS = {
    CDC_Init_HS, CDC_DeInit_HS, CDC_Control_HS, CDC_Receive_HS, CDC_TransmitCplt_HS,
};
