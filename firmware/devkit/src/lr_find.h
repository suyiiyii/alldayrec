#ifndef LR_FIND_H
#define LR_FIND_H

#include <stdbool.h>
#include <stdint.h>

#include "lr_find_logic.h"

/* Trigger Find/Identify alert (buzzer triple-beep + alternating red/green flashes).
 * Non-blocking: safe to call from BLE GATT callbacks. Recording continues uninterrupted. */
void lr_find_start(uint8_t seconds, bool unauth);

/* Stop alert immediately, clear LEDs, and restore charge_cue LED control.
 * Idempotent: safe to call when inactive or from SW1 button / shutdown paths. */
void lr_find_stop(void);

/* True while a Find/Identify alert is currently active. */
bool lr_find_active(void);

#endif
