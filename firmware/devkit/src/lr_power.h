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
enum { LR_ON_BATTERY = 0, LR_CHARGING = 1, LR_CHARGED = 2, LR_USB_IDLE = 3 };
uint8_t lr_charge(void);
bool lr_battery_low_warn(void);

/* Filtered (4-sample running average) and latest raw SAADC battery voltage (mV), updated atomically on each valid read. */
uint16_t lr_power_note_mv(uint16_t raw_mv);
uint16_t lr_battery_avg_mv(void);
uint16_t lr_battery_raw_mv(void);
bool lr_battery_sampled(void);

/* Reference-counted POFWARN masking (used around buzzer inductive bursts so minute() never re-arms POF mid-beep). */
void lr_pof_mask(void);
void lr_pof_unmask(void);
int lr_pof_mask_count(void);
/* Reset the pairing-mode idle auto-off counter (called on BLE activity or key press). */
void lr_power_reset_pairing_idle(void);

/* Below this filtered voltage, VBUS=1 + /CHG High-Z after a valid SAADC sample indicates USB connected but not charging
 * (e.g. precharge/safety timeout, NTC thermal pause, open cell/protector) rather than a full battery (>= 4.0 V). */
#define LR_CHARGE_IDLE_MV 4000u

/* usb: VBUS present; chg: charger status pin (battery_charging: 1 charging, 0 not charging / done, negative: the board
 * cannot read it, e.g. ProMicro -> always LR_CHARGING on USB); batt_sampled: at least one valid SAADC sample has
 * completed since boot (cold-start guard preventing avg_mv == 0 before first sample from misclassifying as LR_USB_IDLE);
 * avg_mv: filtered battery voltage in mV. */
static inline uint8_t lr_charge_state(bool usb, int chg, bool batt_sampled, uint16_t avg_mv)
{
    if (!usb) {
        return LR_ON_BATTERY;
    }
    if (chg != 0 || !batt_sampled) {
        return LR_CHARGING;
    }
    return avg_mv < LR_CHARGE_IDLE_MV ? LR_USB_IDLE : LR_CHARGED;
}

/* 2-consecutive-sample debounce state for the single background charge poll worker.
 * Seeds conservatively on USB (LR_CHARGING) until 2 consecutive identical samples confirm LR_CHARGED or LR_USB_IDLE. */
struct lr_charge_debounce {
    uint8_t state;
    uint8_t pending;
    uint8_t count;
    bool initialized;
};

static inline uint8_t lr_charge_debounce_step(struct lr_charge_debounce *d, uint8_t raw)
{
    if (!d->initialized) {
        d->initialized = true;
        d->state = (raw == LR_ON_BATTERY) ? LR_ON_BATTERY : LR_CHARGING;
        d->pending = raw;
        d->count = (raw != d->state) ? 1u : 0u;
        return d->state;
    }
    if (raw == d->state) {
        d->pending = raw;
        d->count = 0;
        return d->state;
    }
    if (raw == d->pending) {
        if (++d->count >= 2u) {
            d->state = raw;
            d->count = 0;
        }
    } else {
        d->pending = raw;
        d->count = 1u;
    }
    return d->state;
}

#define LR_CHARGE_POLL_USB_MS 250u
#define LR_CHARGE_POLL_BATT_MS 1000u
#define LR_CHARGE_LOG_COOLDOWN_MS 30000

static inline uint32_t lr_charge_poll_ms(bool usb, uint8_t state)
{
    return (usb || state != LR_ON_BATTERY) ? LR_CHARGE_POLL_USB_MS : LR_CHARGE_POLL_BATT_MS;
}

/* Rate-limit charge-state transition POWER logs so a low-battery fault board oscillating at >= 500 ms half-period
 * cannot urgent-flush the 16 KB FCB ring every second and evict boot diagnostics. First transition (last_ms < 0)
 * always logs immediately; subsequent transitions require >= LR_CHARGE_LOG_COOLDOWN_MS elapsed. */
static inline bool lr_charge_log_allow(int64_t now_ms, int64_t last_ms)
{
    return last_ms < 0 || (now_ms - last_ms) >= LR_CHARGE_LOG_COOLDOWN_MS;
}

/* 4-sample running average for battery mV. Seeds immediately on first valid sample and when recovering from 0 mV. */
static inline uint16_t lr_batt_avg_step(uint32_t *avg4, bool sampled, uint16_t raw_mv)
{
    if (!sampled || (*avg4 == 0 && raw_mv > 0)) {
        *avg4 = (uint32_t)raw_mv * 4u;
    } else {
        *avg4 = *avg4 - *avg4 / 4u + raw_mv;
    }
    return (uint16_t)(*avg4 / 4u);
}

/* POWER minute / state-change b field encoding:
 *   bit 0:      /CHG level when chg >= 0 (0 = LOW/charging, 1 = High-Z/not charging)
 *   bit 8:      1 when chg >= 0 (backwards compatible with LR-N4 CHRG bit)
 *   bit 9:      1 when VBUS is present (USB power)
 *   bits 10-11: debounced lr_charge() state (0..3) */
static inline uint32_t lr_power_trace_b(bool usb, int chg, uint8_t charge_state)
{
    uint32_t b = chg >= 0 ? (0x100u | (chg == 0 ? 1u : 0u)) : 0u;
    if (usb) {
        b |= 0x200u | (((uint32_t)charge_state & 0x3u) << 10);
    }
    return b;
}

/* Pure POFWARN mask refcount helpers (guarded by pof_lock in lr_power.c and unit-tested on host). */
static inline bool lr_pof_can_enable(int mask_cnt, bool ready)
{
    return ready && mask_cnt == 0;
}

/* Dual-color charge cue LED modes (used by charge_cue.h and verified by host tests). */
enum {
    CHG_LED_OFF = 0,
    CHG_LED_RED_BREATH = 1,
    CHG_LED_GRN_STEADY = 2,
    CHG_LED_GRN_BREATH = 3,
    CHG_LED_RED_DBL_BLINK = 4,
};

static inline uint8_t lr_charge_led_want(bool now_usb, uint8_t charge_state, bool unbound)
{
    if (now_usb) {
        if (charge_state == LR_CHARGED) {
            return CHG_LED_GRN_STEADY;
        }
        if (charge_state == LR_USB_IDLE) {
            return CHG_LED_RED_DBL_BLINK;
        }
        return CHG_LED_RED_BREATH;
    }
    return unbound ? CHG_LED_GRN_BREATH : CHG_LED_OFF;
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

/* Pairing-mode idle auto-off (CONFIG_LR_PAIRING_IDLE_OFF_MIN): count consecutive on-battery minutes while ready
 * and unbound with no active BLE connection; any other state (USB, bound, wiping, connected, or limit == 0) resets
 * the counter to 0. Caller powers off once count reaches limit. */
static inline uint16_t lr_pairing_idle_step(uint16_t count, bool pairing, bool usb, bool connected, uint16_t limit)
{
    if (!limit || !pairing || usb || connected) {
        return 0;
    }
    return count < limit ? (uint16_t)(count + 1u) : limit;
}

#endif
