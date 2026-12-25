#include "boards.h"
#include "uf2/configkeys.h"

void board_init2(void)
{
  /* R2C 1.2 hardware safety:
   * - P0.15 drives Q2 -> BZ1 buzzer: clamp OUTPUT LOW immediately so bootloader NEVER energizes buzzer.
   * - P0.17 is MIC_DAT driven push-pull by U5 (MCP6561): keep strictly high-Z INPUT NOPULL. */
  nrf_gpio_pin_clear(PINNUM(0, 15));
  nrf_gpio_cfg_output(PINNUM(0, 15));
  nrf_gpio_cfg_input(PINNUM(0, 17), NRF_GPIO_PIN_NOPULL);
}

__attribute__((used, section(".bootloaderConfig")))
const uint32_t bootloaderConfig[] =
{
  /* CF2 START */
  CFG_MAGIC0, CFG_MAGIC1,                       // magic
  5, 100,                                       // used entries, total entries

  204, 0x100000,                                // FLASH_BYTES = 0x100000
  205, 0x40000,                                 // RAM_BYTES = 0x40000
  208, (USB_DESC_VID << 16) | USB_DESC_UF2_PID, // BOOTLOADER_BOARD_ID
  209, 0xada52840,                              // UF2_FAMILY = 0xada52840
  210, 0x20,                                    // PINS_PORT_SIZE = PA_32

  0, 0, 0, 0, 0, 0, 0, 0
  /* CF2 END */
};
