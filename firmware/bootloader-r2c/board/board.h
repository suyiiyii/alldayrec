/*
 * AllDayRec R2C 1.2 custom UF2 / BLE OTA Bootloader board definition
 * (Adafruit_nRF52_Bootloader 0.10.0, SoftDevice S140 6.1.1, app @ 0x26000)
 *
 * Key hardware differences from stock nice!nano (why stock nice!nano bootloader MUST NEVER be used):
 *   1. P0.15 is BZ1 buzzer gate (Q2) — stock nice!nano PWMs P0.15 as LED! Here LEDs are P1.15/P1.13,
 *      and board_init2() explicitly clamps P0.15 OUTPUT LOW.
 *   2. P0.17 is MIC_DAT driven push-pull by U5 (MCP6561) — board_init2() keeps it strictly INPUT NOPULL.
 *   3. No 32.768 kHz crystal X1 — Adafruit bootloader uses LFRC (NRF_CLOCK_LF_SRC_RC).
 *   4. Normal Voltage mode (VDDH=VDD=3.0 V via U3 SGM2036-3.0) — UICR_REGOUT0_VALUE is intentionally NOT defined.
 *   5. SW1 (P0.31) is NOT bound to BUTTON_DFU so waking from System OFF via SW1 never traps into DFU;
 *      DFU is entered via BLE OTA (GPREGRET=0xA8/0xB1) or blank/invalid app.
 *   6. Sealed / USB-less field recovery: DEFAULT_TO_OTA_DFU=1 ensures that any blank, erased, or
 *      validation-failed app (including after reset, WDT reset, or 6-minute DFU timeout) always
 *      boots back into BLE OTA ("AdaDFU") rather than USB-only DFU.
 */

#ifndef _ALLDAYREC_R2C_H
#define _ALLDAYREC_R2C_H

/*------------------------------------------------------------------*/
/* LED (D1 dual LED, active high)
 *------------------------------------------------------------------*/
#define LEDS_NUMBER       2
#define LED_PRIMARY_PIN   PINNUM(1, 15) // D1 Green (DFU breathing pulse)
#define LED_SECONDARY_PIN PINNUM(1, 13) // D1 Red (BLE OTA / status)
#define LED_STATE_ON      1

/*------------------------------------------------------------------*/
/* BUTTON
 *------------------------------------------------------------------*/
// Intentionally unbound: SW1 (P0.31) is used to wake from System OFF in lr_switch.c.
// Enter DFU via BLE OTA (GPREGRET=0xB1), USB 1200 bps touch (GPREGRET=0x57), or SWD.

//--------------------------------------------------------------------+
// BLE OTA
//--------------------------------------------------------------------+
#define DEFAULT_TO_OTA_DFU  1
#define BLEDIS_MANUFACTURER "AllDayRec"
#define BLEDIS_MODEL        "LR-R2C"

//--------------------------------------------------------------------+
// USB
//--------------------------------------------------------------------+
#define USB_DESC_VID          0x239A
#define USB_DESC_UF2_PID      0x00B3
#define USB_DESC_CDC_ONLY_PID 0x00B3

#define UF2_PRODUCT_NAME      "AllDayRec R2C"
#define UF2_VOLUME_LABEL      "R2CBOOT"
#define UF2_BOARD_ID          "nRF52840-AllDayRec-R2C"
#define UF2_INDEX_URL         "https://github.com/suyiiyii"

#endif // _ALLDAYREC_R2C_H
