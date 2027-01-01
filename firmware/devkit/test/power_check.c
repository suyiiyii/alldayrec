// Host check of lr_low_count, lr_park_wake and lr_park_end (src/lr_power.h), what turns a recorder off and on again: cc -o power_check test/power_check.c && ./power_check
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include "../src/lr_power.h"

// readings a minute apart -> the minute the third low one in a row comes (1-based), 0: never
static int off_at(const uint16_t *mv, int n, bool usb, int err, uint16_t limit)
{
    for (int i = 0, low = 0; i < n; i++) {
        if ((low = lr_low_count(low, usb, err, mv[i], limit)) >= 3) {
            return i + 1;
        }
    }
    return 0;
}

int main(void)
{
    const uint16_t fall[] = {3400, 3320, 3290, 3280, 3260, 3240}, blip[] = {3290, 3290, 3310, 3290, 3290, 3310};
    const uint16_t misread[] = {0, 0, 0, 1500, 1500, 1500};
    assert(off_at(fall, 6, false, 0, 3300) == 5);   // three in a row under 3.3 V
    assert(off_at(blip, 6, false, 0, 3300) == 0);   // one over starts the count again
    assert(off_at(fall, 6, true, 0, 3300) == 0);    // on USB: the cable's voltage
    assert(off_at(fall, 6, false, -5, 3300) == 0);  // the ADC failed
    assert(off_at(misread, 6, false, 0, 3300) == 0);  // no board runs at that: a misread
    assert(off_at(fall, 6, false, 0, 0) == 0);      // CONFIG_LR_LOW_BATTERY_MV 0: never
    // what the status read says the board runs on (lr_charge_state): 4-state + cold-start batt_sampled guard
    assert(lr_charge_state(false, 0, true, 0) == LR_ON_BATTERY);      // unplugged: ~CHG is open, as when done
    assert(lr_charge_state(false, -ENOTSUP, false, 0) == LR_ON_BATTERY);
    assert(lr_charge_state(true, 1, false, 0) == LR_CHARGING);        // actively charging before first ADC
    assert(lr_charge_state(true, 1, true, 1400) == LR_CHARGING);      // precharge / CC charging
    assert(lr_charge_state(true, -ENOTSUP, true, 3500) == LR_CHARGING);  // ProMicro: USB is all it knows
    assert(lr_charge_state(true, 0, false, 0) == LR_CHARGING);        // cold-start guard: never LR_USB_IDLE before batt_sampled
    assert(lr_charge_state(true, 0, true, 0) == LR_USB_IDLE);         // sampled 0 mV + VBUS + /CHG high-Z -> usb_idle
    assert(lr_charge_state(true, 0, true, 1400) == LR_USB_IDLE);      // precharge timeout / overtemp -> usb_idle
    assert(lr_charge_state(true, 0, true, 3999) == LR_USB_IDLE);      // just below 4.0 V threshold -> usb_idle
    assert(lr_charge_state(true, 0, true, 4000) == LR_CHARGED);       // >= 4.0 V full / recharge hysteresis -> charged
    assert(lr_charge_state(true, 0, true, 4180) == LR_CHARGED);       // normal full charge

    // 2-consecutive-sample debounce state machine (lr_charge_debounce_step)
    {
        struct lr_charge_debounce d = {0};
        // Boot on battery -> immediate LR_ON_BATTERY
        assert(lr_charge_debounce_step(&d, LR_ON_BATTERY) == LR_ON_BATTERY);
        // Single-sample USB glitch ignored
        assert(lr_charge_debounce_step(&d, LR_CHARGING) == LR_ON_BATTERY);
        assert(lr_charge_debounce_step(&d, LR_ON_BATTERY) == LR_ON_BATTERY);
        // Two consecutive LR_CHARGING -> transitions
        assert(lr_charge_debounce_step(&d, LR_CHARGING) == LR_ON_BATTERY);
        assert(lr_charge_debounce_step(&d, LR_CHARGING) == LR_CHARGING);
        // Single-sample /CHG high-Z glitch while charging does not flip to LR_USB_IDLE
        assert(lr_charge_debounce_step(&d, LR_USB_IDLE) == LR_CHARGING);
        assert(lr_charge_debounce_step(&d, LR_CHARGING) == LR_CHARGING);
        // Oscillating Battery Detect pulses never flip state
        assert(lr_charge_debounce_step(&d, LR_USB_IDLE) == LR_CHARGING);
        assert(lr_charge_debounce_step(&d, LR_CHARGED) == LR_CHARGING);
        assert(lr_charge_debounce_step(&d, LR_USB_IDLE) == LR_CHARGING);
        // Two consecutive LR_USB_IDLE -> transitions
        assert(lr_charge_debounce_step(&d, LR_USB_IDLE) == LR_USB_IDLE);
        // Two consecutive LR_CHARGED -> transitions
        assert(lr_charge_debounce_step(&d, LR_CHARGED) == LR_USB_IDLE);
        assert(lr_charge_debounce_step(&d, LR_CHARGED) == LR_CHARGED);
        // Unplug requires two consecutive LR_ON_BATTERY
        assert(lr_charge_debounce_step(&d, LR_ON_BATTERY) == LR_CHARGED);
        assert(lr_charge_debounce_step(&d, LR_ON_BATTERY) == LR_ON_BATTERY);

        // Cold boot directly on USB with /CHG high-Z + low mV seeds conservatively as LR_CHARGING,
        // then promotes to LR_USB_IDLE on the 2nd consecutive poll
        struct lr_charge_debounce d2 = {0};
        assert(lr_charge_debounce_step(&d2, LR_USB_IDLE) == LR_CHARGING);
        assert(lr_charge_debounce_step(&d2, LR_USB_IDLE) == LR_USB_IDLE);
    }

    // Charge poll cadence: 250 ms on USB or while settling unplug, 1000 ms steady on battery
    assert(lr_charge_poll_ms(true, LR_CHARGING) == LR_CHARGE_POLL_USB_MS);
    assert(lr_charge_poll_ms(true, LR_USB_IDLE) == LR_CHARGE_POLL_USB_MS);
    assert(lr_charge_poll_ms(false, LR_CHARGING) == LR_CHARGE_POLL_USB_MS);
    assert(lr_charge_poll_ms(false, LR_ON_BATTERY) == LR_CHARGE_POLL_BATT_MS);

    // Transition POWER log cooldown: first transition logs immediately, then suppressed for 30 s
    assert(lr_charge_log_allow(0, -1));
    assert(lr_charge_log_allow(1000, -1));
    assert(!lr_charge_log_allow(1000, 1000));
    assert(!lr_charge_log_allow(1000 + LR_CHARGE_LOG_COOLDOWN_MS - 1, 1000));
    assert(lr_charge_log_allow(1000 + LR_CHARGE_LOG_COOLDOWN_MS, 1000));

    // 4-sample battery mV running average: first sample seeds, 0 -> >0 recovery seeds immediately
    {
        uint32_t avg4 = 0;
        assert(lr_batt_avg_step(&avg4, false, 0) == 0);
        assert(lr_batt_avg_step(&avg4, true, 0) == 0);
        assert(lr_batt_avg_step(&avg4, true, 1400) == 1400);
        assert(lr_batt_avg_step(&avg4, true, 1800) == 1500);
        uint32_t avg4_b = 0;
        assert(lr_batt_avg_step(&avg4_b, false, 3800) == 3800);
        assert(lr_batt_avg_step(&avg4_b, true, 3760) == 3790);
    }

    // POWER trace b encoding: preserves battery CHRG bit 8+0 and adds USB flag (bit 9) + state (bits 10-11)
    assert(lr_power_trace_b(false, -ENODATA, LR_ON_BATTERY) == 0u);
    assert(lr_power_trace_b(false, 1, LR_ON_BATTERY) == 0x100u);
    assert(lr_power_trace_b(false, 0, LR_ON_BATTERY) == 0x101u);
    assert(lr_power_trace_b(true, 1, LR_CHARGING) == (0x100u | 0x200u | (LR_CHARGING << 10)));
    assert(lr_power_trace_b(true, 0, LR_USB_IDLE) == (0x101u | 0x200u | (LR_USB_IDLE << 10)));
    assert(lr_power_trace_b(true, 0, LR_CHARGED) == (0x101u | 0x200u | (LR_CHARGED << 10)));

    // POFWARN mask guard helper
    assert(!lr_pof_can_enable(0, false));
    assert(lr_pof_can_enable(0, true));
    assert(!lr_pof_can_enable(1, true));
    assert(!lr_pof_can_enable(2, true));

    // Charge cue LED selection: LR_USB_IDLE uses red double-blink, NEVER steady green
    assert(lr_charge_led_want(true, LR_CHARGING, false) == CHG_LED_RED_BREATH);
    assert(lr_charge_led_want(true, LR_CHARGED, false) == CHG_LED_GRN_STEADY);
    assert(lr_charge_led_want(true, LR_USB_IDLE, false) == CHG_LED_RED_DBL_BLINK);
    assert(lr_charge_led_want(true, LR_USB_IDLE, true) == CHG_LED_RED_DBL_BLINK);
    assert(lr_charge_led_want(true, LR_ON_BATTERY, false) == CHG_LED_RED_BREATH);
    assert(lr_charge_led_want(false, LR_ON_BATTERY, true) == CHG_LED_GRN_BREATH);
    assert(lr_charge_led_want(false, LR_ON_BATTERY, false) == CHG_LED_OFF);
    // a second of the park (lr_park_wake): what restarts it, as the bits the park's end logs
    assert(lr_park_wake(false, false, true, false, -EAGAIN, 0) == 0);  // low, nothing new: parked on
    assert(lr_park_wake(true, false, false, false, -EAGAIN, 0) == LR_WAKE_SWITCH);  // the switch moved
    assert(lr_park_wake(false, true, false, false, -EAGAIN, 0) == LR_WAKE_USB);
    assert(lr_park_wake(false, false, true, true, -EAGAIN, 0) == LR_WAKE_CHARGING);  // USB the board cannot see
    assert(lr_park_wake(false, false, false, true, 0, 4000) == 0);  // switched off: charging or a full cell, parked on
    assert(lr_park_wake(false, false, true, false, 0, 3600) == LR_WAKE_BATTERY);  // low, the battery back at 3.6 V
    assert(lr_park_wake(false, false, true, false, 0, 3590) == 0);
    assert(lr_park_wake(false, false, true, false, -EIO, 3700) == 0);  // a failed read
    assert(lr_park_wake(true, true, true, true, 0, 3700) == 15);       // all at once: every bit
    assert(lr_park_wake(false, true, true, true, -EAGAIN, 0) == (LR_WAKE_USB | LR_WAKE_CHARGING));
    // the park's end (POWER a 3's b): seconds in bits 0-27, the wake in 28-31, as recorderLog.check.ts decodes it
    assert(lr_park_end(1, LR_WAKE_SWITCH) == 0x10000001u);
    assert(lr_park_end(3600, LR_WAKE_BATTERY) == 0x80000E10u);
    assert(lr_park_end(LR_PARK_S_MAX, 15) == 0xFFFFFFFFu);
    assert(lr_park_end(0xFFFFFFFFu, LR_WAKE_USB) == (0x20000000u | LR_PARK_S_MAX));  // saturates, the wake intact
    // main loop sleep period: USB always 250 ms, battery uses configured interval (min 250 ms)
    assert(lr_main_loop_sleep_ms(true, 1000) == 250);
    assert(lr_main_loop_sleep_ms(false, 1000) == 1000);
    assert(lr_main_loop_sleep_ms(false, 250) == 250);
    assert(lr_main_loop_sleep_ms(false, 100) == 250);
    // ADC cache reuse: valid fresh on-battery sample reused once, never double-counted or stale or from USB
    assert(lr_adc_cache_fresh(3850, false, 60000, 118500, 75000, 0));
    assert(!lr_adc_cache_fresh(3850, false, 60000, 118500, 75000, 60000));   // already consumed: do not double-count
    assert(!lr_adc_cache_fresh(3850, false, 60000, 135001, 75000, 0));       // stale (> max_age_ms)
    assert(!lr_adc_cache_fresh(3850, true, 60000, 61000, 75000, 0));         // sampled while on USB: force fresh read
    assert(!lr_adc_cache_fresh(0, false, 60000, 61000, 75000, 0));           // invalid 0 mV
    assert(!lr_adc_cache_fresh(3850, false, 70000, 65000, 75000, 0));        // negative age
    // Pairing-mode idle auto-off counter: counts only ready+unbound+battery+disconnected, resets otherwise
    assert(lr_pairing_idle_step(0, true, false, false, 0) == 0);             // disabled
    assert(lr_pairing_idle_step(0, true, false, false, 30) == 1);
    assert(lr_pairing_idle_step(29, true, false, false, 30) == 30);
    assert(lr_pairing_idle_step(30, true, false, false, 30) == 30);          // saturates at limit
    assert(lr_pairing_idle_step(15, false, false, false, 30) == 0);          // bound or wiping (!pairing)
    assert(lr_pairing_idle_step(15, true, true, false, 30) == 0);            // on USB
    assert(lr_pairing_idle_step(15, true, false, true, 30) == 0);            // BLE connected
    puts("power_check ok");
    return 0;
}
