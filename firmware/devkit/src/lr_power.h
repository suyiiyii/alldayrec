#ifndef LR_POWER_H
#define LR_POWER_H

#include <stdbool.h>
#include <stdint.h>

/* What a POWER event is (its a, lr_log.h) */
enum { LR_POWER_MINUTE, LR_POWER_WARNING, LR_POWER_LOW, LR_POWER_PARK_END };

/* After lr_log_init, before the card and the radio: the restart after a low battery goes to System OFF here; else
 * the battery is read once a minute from now on (lr_power.c) */
void lr_power_init(void);
/* The open file written out and closed, the phone told: before a restart that stops recording */
void lr_power_stop(void);
/* The log to flash, then System OFF with the card's and the mic's supplies off; USB (VBUS) wakes it, and LR-P3's
 * switch moving. CONFIG_LR_PARK and may_park: parked in System ON instead, the same wakes as a restart (lr_power.c);
 * LR-N5-S's key stop (lr_switch.c) passes false at CONFIG_LR_SWITCH_KEY_OFF_MV and over: a press of any length wakes
 * System OFF, the park reads once a second. Does not return. */
void lr_power_off(bool may_park);

/* What the board runs on, for the status read (lr_store.c, byte 47): the phone shows it next to the battery */
enum { LR_ON_BATTERY, LR_CHARGING, LR_CHARGED };
uint8_t lr_charge(void);
bool lr_battery_low_warn(void);

/* usb: VBUS there; chg: the charger's status pin (battery_charging: 1 charging, 0 done, negative: the board cannot read
 * it, the ProMicro: on USB it says charging) */
static inline uint8_t lr_charge_state(bool usb, int chg)
{
    return !usb ? LR_ON_BATTERY : chg == 0 ? LR_CHARGED : LR_CHARGING;
}

/* A minute's battery reading: how many in a row are under limit now. On USB (the reading is the cable's), a failed
 * read, or one the board could not run at (a misread, not an empty battery): none. */
static inline int lr_low_count(int count, bool usb, int err, uint16_t mv, uint16_t limit)
{
    return !usb && !err && mv > 2000 && mv < limit ? count + 1 : 0;
}

/* A second of the park (CONFIG_LR_PARK), what restarts it, 0: nothing: the switch moved, USB; after a low battery
 * (low) also the charger charging, or the battery read (err 0) back at LR_PARK_UP_MV. Switched off, charging is no
 * reason: on a board that cannot see VBUS, every boot would find the switch off and park again. */
#define LR_PARK_UP_MV 3600  // a cell rested after the 3.3 V cut reads ~3.35-3.45 V: this is charging
enum { LR_WAKE_SWITCH = 1, LR_WAKE_USB = 2, LR_WAKE_CHARGING = 4, LR_WAKE_BATTERY = 8 };
static inline uint32_t lr_park_wake(bool moved, bool usb, bool low, bool charging, int err, uint16_t mv)
{
    return (moved ? LR_WAKE_SWITCH : 0) | (usb ? LR_WAKE_USB : 0) | (low && charging ? LR_WAKE_CHARGING : 0) |
           (low && !err && mv >= LR_PARK_UP_MV ? LR_WAKE_BATTERY : 0);
}

/* The park's end, POWER a 3's b: the seconds parked (bits 0-27, saturating at ~8.5 years) | lr_park_wake << 28 */
#define LR_PARK_S_MAX 0x0FFFFFFFu
static inline uint32_t lr_park_end(uint32_t s, uint32_t wake)
{
    return (s < LR_PARK_S_MAX ? s : LR_PARK_S_MAX) | wake << 28;
}

/* Main loop sleep period (CONFIG_LR_CHARGE_LED_CUE): keep 250 ms on USB for responsive charge/unplug cues,
 * and use the configured battery period (e.g. 1000 ms on R2C) on battery to cut idle wakeups. */
#define LR_MAIN_LOOP_USB_MS 250u
static inline uint32_t lr_main_loop_sleep_ms(bool on_usb, uint32_t batt_ms)
{
    return on_usb || batt_ms < LR_MAIN_LOOP_USB_MS ? LR_MAIN_LOOP_USB_MS : batt_ms;
}

/* Reuse a cached on-battery SAADC reading only when it is valid, sampled on battery (not USB), within max_age_ms,
 * and has not already been consumed by a previous minute check (so low-battery shutdown never double-counts one sample). */
static inline bool lr_adc_cache_fresh(uint16_t cached_mv, bool cached_usb, int64_t cached_at, int64_t now_ms,
                                      int64_t max_age_ms, int64_t last_used_at)
{
    int64_t age = now_ms - cached_at;
    return cached_mv > 0 && !cached_usb && age >= 0 && age <= max_age_ms && cached_at != last_used_at;
}

/* Minimum on-battery thresholds to enter BLE OTA DFU (prevents mid-flash brownout on sealed USB-less boards).
 * External USB power or active charging bypasses the battery floor; failed/implausible ADC reads fail safe. */
#define LR_DFU_MIN_BATTERY_PCT 20u
#define LR_DFU_MIN_BATTERY_MV  3650u
static inline bool lr_dfu_battery_ok(bool usb, bool charging, int err, uint16_t mv, uint8_t pct)
{
    if (usb || charging) {
        return true;
    }
    return !err && mv > 2000 && mv >= LR_DFU_MIN_BATTERY_MV && pct >= LR_DFU_MIN_BATTERY_PCT;
}

#endif
