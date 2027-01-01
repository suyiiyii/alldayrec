/* LR-P3's slide switch, CONFIG_LR_SWITCH: P1.15 on its pull-up, closed to GND = on (LR-N4: open = on,
 * CONFIG_LR_SWITCH_OPEN_ON). A position counts once it has read the same for 0.5 s (lr_switch_debounce): 116C's lever
 * bounced on and off for seconds on 10-07, four boots in a row, two of them mounting the card. Off ends the open file,
 * drops the phone and restarts; a boot that finds the switch off, or not on for 0.5 s within 3 s, goes to System OFF at
 * once (CONFIG_LR_PARK: the park, lr_power.c), before the card or the radio, its BOOT the only record, and wakes when
 * the switch moves or USB comes (VBUS). Switched off on USB it stays up instead, not recording (the USB port still
 * takes a firmware), until the switch is on (restart, recording) or the cable goes (System OFF or the park).
 * Switched on it records with or without VBUS: only the switch is watched, and on USB lr_power.c skips the low-battery
 * cut; a wireless pad's VBUS coming and going does not stop it (VBUS_GONE matters only switched off).
 * Events: SWITCH (lr_log.h); the wake reason is BOOT's RESETREAS (OFF: the switch, VBUS: USB), parked the POWER a 3
 * before it (its RESETREAS SREQ).
 *
 * LR-N5-S (CONFIG_LR_SWITCH_KEY): SW1 on P0.31 (sw-gpios) is a momentary key, low = pressed (lr_key_step). A long
 * press toggles recording and stopped; a short one tells the state. Stopped on battery is System OFF, not the park:
 * a press of any length wakes it in hardware (SENSE), where the park would read the key once a second; only under
 * CONFIG_LR_SWITCH_KEY_OFF_MV (3.6 V) it parks, as System OFF at a low cell may never come back (lr_power.c). Woken
 * by the key it tells "stopped" once and waits 5 s from the wake for a long press (lr_key_wake), then goes down again,
 * once the key is up. Beeps (each one buzzer_segment, <= 20 ms; silent while CONFIG_LR_BUZZER_DUTY_MAX is 0) with as
 * many flashes of LED_G: 1 short press while recording, 2 recording, 3 stopped.
 *   recording:          short 1 | long 3, stopped | USB in/out: nothing changes
 *   stopped, battery:   System OFF (>= 3.6 V) or the park; a press wakes it (the park: held over its 1 s read): 3,
 *                       then 5 s for a long press (2, recording), else down again once the key is up | USB in: wakes
 *                       it, stopped on USB
 *   woken, the 5 s:     short 3, the 5 s go on | long 2, recording
 *   stopped, USB:       short 3 | long 2, recording | USB out: System OFF or the park, as on battery
 *   any other boot:     recording (a battery put in, a brown-out, a firmware, a watchdog); a key held then counts
 *                       once let go
 *   low battery:        the park as before (lr_power.c): a key held over a 1 s read, or USB, restarts it */
#include "lr_switch.h"

#include <hal/nrf_gpio.h>
#include <hal/nrf_power.h>
#include <zephyr/kernel.h>

#include "config.h"
#include "led.h"
#include "link_param.h"
#include "lr_find.h"
#include "lr_log.h"
#include "lr_power.h"
#include "transport.h"
#include "wdog_facade.h"
#ifdef CONFIG_LR_SWITCH_KEY
#include "buzzer.h"
#include "lib/battery/battery.h"
#ifdef CONFIG_LR_CHARGE_LED_CUE
#include "charge_cue.h"
#include "lr_store.h"
#endif
#endif

#if DT_NODE_HAS_PROP(LR_USER, sw_gpios)  // LR-N5-S's key (lr_n5s.overlay)
#define SWITCH LR_PIN(sw_gpios)
#else
#define SWITCH NRF_GPIO_PIN_MAP(1, 15)  // the other ProMicros leave it open: it would read off, hence the Kconfig
#endif
#define BOOT_MS 3000                    // a boot waits this long at most for the switch to settle
#define VBUS_GONE 6                     // polls in a row without VBUS (0.3 s): the cable is out

#ifndef CONFIG_LR_SWITCH_KEY
static bool last;  // lr_switch_debounce's state, from boot on
static int n;
#endif
extern bool is_off;  // main.c's status flashes stop while it goes down

static bool on(void)
{
    return nrf_gpio_pin_read(SWITCH) == IS_ENABLED(CONFIG_LR_SWITCH_OPEN_ON);
}

static bool vbus(void)
{
    return nrf_power_usbregstatus_vbusdet_get(NRF_POWER);
}

static void restart(bool now_on, uint32_t then)
{
    lr_log(LR_SWITCH, now_on, then, 0);
    lr_log_sync();
    NVIC_SystemReset();
}

void lr_switch_arm(void)
{
    nrf_gpio_cfg_input(SWITCH, NRF_GPIO_PIN_PULLUP);
    k_msleep(1);
#ifdef CONFIG_LR_SWITCH_KEY
    // a press only: one come since off() saw the key up wakes it at once and off() waits for it again, where SENSE_HIGH
    // would hold a stuck key's 0.23 mA through the pull-up all through System OFF
    nrf_gpio_cfg_sense_input(SWITCH, NRF_GPIO_PIN_PULLUP, NRF_GPIO_PIN_SENSE_LOW);
#else
    // wakes on the other level, whichever way round on is
    nrf_gpio_cfg_sense_input(SWITCH, NRF_GPIO_PIN_PULLUP,
                             nrf_gpio_pin_read(SWITCH) ? NRF_GPIO_PIN_SENSE_LOW : NRF_GPIO_PIN_SENSE_HIGH);
#endif
}

/* The park (lr_power.c, CONFIG_LR_PARK): the pin's level, its pull-up on for this read only (on, the switch closed to
 * GND would draw ~0.23 mA through it all along, as it does in System OFF) */
bool lr_switch_read(void)
{
    nrf_gpio_cfg_input(SWITCH, NRF_GPIO_PIN_PULLUP);
    k_busy_wait(10);
    bool level = nrf_gpio_pin_read(SWITCH);
    nrf_gpio_cfg_default(SWITCH);
    return level;
}

#ifdef CONFIG_LR_SWITCH_KEY
#define KEY_OFF 0x5703B0FF
#define KEY_PARKED 0x5703BA4C
#define KEY_UNPAIR 0x5703FA14
#define KEY_ULTRA_MS 10000
// KEY_OFF: this restart is a long press's stop; KEY_PARKED: the park's (off() under CONFIG_LR_SWITCH_KEY_OFF_MV), a
// press or USB; KEY_UNPAIR: 10 s unpair triggered while stopped on USB (cleared right after bt_enable()).
static __noinit uint32_t key_off;
static struct lr_key key;

#ifdef CONFIG_LR_CHARGE_LED_CUE
static __noinit uint32_t key_unpair;
static bool key_long_armed;
static bool key_ultra_fired;
static bool key_find_muted;

static void cue_on(void)
{
    charge_cue_suspend(true);
    set_led_blue(true); /* Green on R2C */
    buzzer_beep(40);
    k_msleep(60);
    buzzer_beep(40);
    k_msleep(260);
    set_led_blue(false);
    charge_cue_suspend(false);
}

static void cue_off(void)
{
    charge_cue_suspend(true);
    set_led_red(true);
    buzzer_beep(120);
    k_msleep(650);
    set_led_red(false);
}

static void cue_unpair(void)
{
    charge_cue_suspend(true);
    for (int i = 0; i < 3; i++) {
        set_led_red((i & 1) == 0);
        set_led_blue((i & 1) != 0);
        buzzer_beep(60);
        k_msleep(70);
    }
    set_led_red(false);
    set_led_blue(false);
    charge_cue_suspend(false);
}

static void cue_status(void)
{
    charge_cue_suspend(true);
    bool warn = lr_battery_low_warn() || lr_store_err() != 0;
    if (warn) {
        for (int i = 0; i < 2; i++) {
            set_led_red(true);
            buzzer_segment();
            k_msleep(100);
            set_led_red(false);
            k_msleep(90);
        }
    } else {
        set_led_blue(true); /* Green on R2C */
        buzzer_segment();
        k_msleep(180);
        set_led_blue(false);
    }
    charge_cue_suspend(false);
}

static void cue_stopped_tap(void)
{
    charge_cue_suspend(true);
    set_led_red(true);
    buzzer_segment();
    k_msleep(120);
    set_led_red(false);
    charge_cue_suspend(false);
}

void lr_switch_finish_unpair(void)
{
    if (key_unpair == KEY_UNPAIR) {
        key_unpair = 0;
        lr_forget_all();
        lr_log(LR_FORGET, 1, 0, 0);
    }
}
#else
void lr_switch_finish_unpair(void) {}
#endif

#ifndef CONFIG_LR_CHARGE_LED_CUE
/* n beeps (buzzer_segment, <= 20 ms each; silent while CONFIG_LR_BUZZER_DUTY_MAX is 0), each with a flash of led2
 * (R1: LED_G): 1 a short press while recording, 2 recording from now on, 3 stopped */
static void hint(int n)
{
    for (int i = 0; i < n; i++) {
        set_led_blue(true);
        buzzer_segment();
        k_msleep(40);
        set_led_blue(false);
        k_msleep(150);
    }
}
#endif

/* Stopped on battery: System OFF once the key has been up for two reads (read with its pull-up on for 10 us only, so a
 * key stuck down costs no 0.23 mA through it), then SENSE armed for the next press: never down, or it would wake at
 * once, again and again. The battery under CONFIG_LR_SWITCH_KEY_OFF_MV (or not read): the park instead (lr_power.c:
 * one LR-N4 sent to System OFF at 3.28 V never came back), a press held over its 1 s read wakes it. USB coming
 * meanwhile: up on USB instead. SWITCH's b: the battery, mV. */
static void off(void)
{
    uint16_t mv = 0;
    bool park = battery_get_millivolt(&mv) || mv < CONFIG_LR_SWITCH_KEY_OFF_MV;
    lr_log(LR_SWITCH, 0, LR_SWITCH_SYSTEM_OFF, mv);
    lr_log_sync();  // the flash write before the key is seen up: from then till SENSE is armed nothing slow
    for (int up = 0; up < LR_KEY_READS;) {
        k_msleep(LR_SWITCH_POLL_MS);
        watchdog_feed();
        if (vbus()) {
            key_off = KEY_OFF;
            NVIC_SystemReset();
        }
        up = lr_switch_read() ? up + 1 : 0;
    }
    NRF_POWER->RESETREAS = NRF_POWER->RESETREAS;  // the next boot's OFF / VBUS are that wake's (BOOT has logged these)
    key_off = park ? KEY_PARKED : 0;
    lr_power_off(park);
}

void lr_switch_idle_off(void)
{
    if (is_off) {
        return;
    }
    lr_find_stop();
    is_off = true;
    lr_power_stop();
    key_off = KEY_OFF;
    restart(false, LR_SWITCH_RESTART);
}

/* Recording poll (every 50 ms) */
static void poll(struct k_work *w)
{
#ifdef CONFIG_LR_CHARGE_LED_CUE
    bool pressed = on();
    key.n = pressed == key.raw ? key.n + 1 : 1;
    key.raw = pressed;
    if (key.n >= LR_KEY_READS) {
        if (!pressed) {
            bool was_ultra = key_ultra_fired;
            bool was_long = key_long_armed;
            bool was_find_muted = key_find_muted;
            bool was_short = key.down && key.armed && !key.woke && !was_long && !was_ultra && !was_find_muted;
            key.down = false;
            key.armed = true;
            key.woke = false;
            key.held = 0;
            key_long_armed = false;
            key_ultra_fired = false;
            key_find_muted = false;
            if (was_long && !was_ultra) {
                lr_find_stop();
                is_off = true;
                cue_off();
                lr_power_stop();
                key_off = KEY_OFF;
                restart(false, LR_SWITCH_RESTART);
            } else if (was_short) {
                lr_power_reset_pairing_idle();
                lr_adv_boost(LR_ADV_WAKE_BOOST_MS);
                cue_status();
            }
        } else {
            lr_power_reset_pairing_idle();
            if (!key.down && lr_find_active()) {
                lr_find_stop();
                key_find_muted = true;
            }
            key.down = true;
            if (key.armed) {
                if (key.held < KEY_ULTRA_MS) {
                    key.held += LR_SWITCH_POLL_MS;
                }
                if (!key_long_armed && !key_ultra_fired && key.held >= CONFIG_LR_SWITCH_KEY_LONG_MS) {
                    lr_find_stop();
                    key_long_armed = true;
                    charge_cue_suspend(true);
                    set_led_red(true); /* visual confirmation: 2 s reached, release to power off or keep holding to 10 s */
                }
                if (!key_ultra_fired && key.held >= KEY_ULTRA_MS) {
                    lr_find_stop();
                    key_ultra_fired = true;
                    key_long_armed = false;
                    lr_forget_all();
                    lr_log(LR_FORGET, 1, 0, 0);
                    cue_unpair(); /* 3 rapid beeps -> immediately enters Green Breathing pairing mode! */
                }
            }
        }
    }
    k_work_reschedule(k_work_delayable_from_work(w), K_MSEC(LR_SWITCH_POLL_MS));
    return;
#else
    int e = lr_key_step(&key, on());
    if (e == LR_KEY_SHORT) {
        lr_power_reset_pairing_idle();
        if (lr_find_active()) {
            lr_find_stop();
        } else {
            lr_adv_boost(LR_ADV_WAKE_BOOST_MS);
            hint(1);
        }
    }
    if (e != LR_KEY_LONG) {
        k_work_reschedule(k_work_delayable_from_work(w), K_MSEC(LR_SWITCH_POLL_MS));
        return;
    }
    lr_find_stop();
    is_off = true;
    hint(3);
    lr_power_stop();
    key_off = KEY_OFF;
    restart(false, LR_SWITCH_RESTART);
#endif
}
static K_WORK_DELAYABLE_DEFINE(poll_work, poll);

/* The wake's 5 s (lr_key_wake): a read each LR_SWITCH_POLL_MS, -1 once USB is there */
static int wake_read(void)
{
    k_msleep(LR_SWITCH_POLL_MS);
    watchdog_feed();
    return vbus() ? -1 : on();
}

static bool record(void)
{
    lr_log(LR_SWITCH, 1, LR_SWITCH_RECORDING, 0);
    k_work_schedule(&poll_work, K_MSEC(LR_SWITCH_POLL_MS));
    return true;
}

/* A long press's restart, or a wake by USB (System OFF and the park are only ever stopped): stopped. Woken by the key:
 * "stopped", then 5 s for a long press (lr_key_wake). Any other boot (a battery put in, a brown-out, a firmware's
 * restart, a watchdog): recording, the key not counted till it has been up. */
bool lr_switch_boot(void)
{
    nrf_gpio_cfg_input(SWITCH, NRF_GPIO_PIN_PULLUP);
    k_msleep(1);
    uint32_t reas = NRF_POWER->RESETREAS;
    bool stop = key_off == KEY_OFF, parked = key_off == KEY_PARKED;
    key_off = 0;
    if (stop || reas & POWER_RESETREAS_VBUS_Msk || (parked && vbus())) {
        NRF_POWER->RESETREAS = reas;  // not recording: lr_store never clears it, and a stale VBUS would stop the next
        if (!vbus()) {
            off();
        }
        lr_log(LR_SWITCH, 0, LR_SWITCH_PARKED, 0);
        return false;
    }
    // RESETREAS adds up till cleared: OFF with a reset since (a watchdog after a key wake) is that reset's boot
    uint32_t resets = POWER_RESETREAS_RESETPIN_Msk | POWER_RESETREAS_DOG_Msk | POWER_RESETREAS_SREQ_Msk |
                      POWER_RESETREAS_LOCKUP_Msk;
    if (!parked && (reas & (POWER_RESETREAS_OFF_Msk | resets)) != POWER_RESETREAS_OFF_Msk) {
        return record();
    }
#ifdef CONFIG_LR_CHARGE_LED_CUE
    /* Woken from OFF by SW1: holding straight to 2 s turns ON in 1 step (no noisy 3-beep false alarm!);
     * a quick short tap gives 1 brief Red flash+beep ("currently OFF") and waits 5 s before sleeping back. */
    key = (struct lr_key)LR_KEY_WOKEN;
    bool woke_released = false;
    for (int t = 0; t < LR_KEY_WAKE_MS; t += LR_SWITCH_POLL_MS) {
        int r = wake_read();
        if (r < 0) {
            NRF_POWER->RESETREAS = reas;
            lr_log(LR_SWITCH, 0, LR_SWITCH_PARKED, 0);
            return false;
        }
        bool was_woke = key.woke;
        int e = lr_key_step(&key, r);
        if (was_woke && !key.woke && !woke_released) {
            woke_released = true;
            cue_stopped_tap();
        } else if (e == LR_KEY_SHORT) {
            cue_stopped_tap();
        } else if (e == LR_KEY_LONG) {
            cue_on();
            return record();
        }
    }
    off();
    return false;
#else
    int e = lr_key_wake(&key, wake_read, hint);
    if (e == LR_KEY_LONG) {
        return record();
    }
    if (e < 0) {
        NRF_POWER->RESETREAS = reas;
        lr_log(LR_SWITCH, 0, LR_SWITCH_PARKED, 0);
        return false;
    }
    off();
    return false;  // not reached
#endif
}

/* Stopped on USB: charging breathing LED works here too! SHORT = status tap, LONG 2s = start recording, ULTRA 10s = unpair */
void lr_switch_park(void)
{
    int gone = 0;
#ifdef CONFIG_LR_CHARGE_LED_CUE
    int sub = 0;
    key_long_armed = false;
    key_ultra_fired = false;
    for (;;) {
        k_msleep(LR_SWITCH_POLL_MS);
        watchdog_feed();
        if ((sub++ % 5) == 0) {
            charge_cue_poll(false, false, false, false); /* 250 ms: charging Red breath / full Green steady + USB beeps */
        }
        gone = vbus() ? 0 : gone + 1;
        bool pressed = on();
        key.n = pressed == key.raw ? key.n + 1 : 1;
        key.raw = pressed;
        if (key.n >= LR_KEY_READS) {
            if (!pressed) {
                bool was_long = key_long_armed;
                bool was_ultra = key_ultra_fired;
                bool was_short = key.down && key.armed && !key.woke && !was_long && !was_ultra;
                key.down = false;
                key.armed = true;
                key.woke = false;
                key.held = 0;
                key_long_armed = false;
                key_ultra_fired = false;
                if (was_long && !was_ultra) {
                    cue_on();
                    restart(true, LR_SWITCH_RESTART);
                } else if (was_short) {
                    cue_stopped_tap();
                }
            } else {
                key.down = true;
                if (key.armed) {
                    if (key.held < KEY_ULTRA_MS) {
                        key.held += LR_SWITCH_POLL_MS;
                    }
                    if (!key_long_armed && !key_ultra_fired && key.held >= CONFIG_LR_SWITCH_KEY_LONG_MS) {
                        key_long_armed = true;
                        charge_cue_suspend(true);
                        set_led_blue(true); /* Green cue: 2 s reached, release to start recording */
                    }
                    if (!key_ultra_fired && key.held >= KEY_ULTRA_MS) {
                        key_ultra_fired = true;
                        key_long_armed = false;
                        cue_unpair();
                        key_unpair = KEY_UNPAIR;
                        restart(true, LR_SWITCH_RESTART);
                    }
                }
            }
        }
        if (gone >= VBUS_GONE) {
            charge_cue_poll(false, false, false, false); /* play 2 unplug beeps before sleeping */
            off();
        }
    }
#else
    for (;;) {
        k_msleep(LR_SWITCH_POLL_MS);
        watchdog_feed();
        gone = vbus() ? 0 : gone + 1;
        int e = lr_key_step(&key, on());
        if (e == LR_KEY_SHORT) {
            hint(3);
        }
        if (e == LR_KEY_LONG) {
            hint(2);
            restart(true, LR_SWITCH_RESTART);
        }
        if (gone >= VBUS_GONE) {
            off();
        }
    }
#endif
}
#else
static void power_off(void)
{
    lr_log(LR_SWITCH, 0, LR_SWITCH_SYSTEM_OFF, 0);
    lr_power_off(true);
}

/* Running: off for 0.5 s, the open file closed and the phone told before the restart that decides what comes next */
static void poll(struct k_work *w)
{
    if (lr_switch_debounce(on(), &last, &n) != 0) {
        k_work_reschedule(k_work_delayable_from_work(w), K_MSEC(LR_SWITCH_POLL_MS));
        return;
    }
    is_off = true;
    k_msleep(500);  // a status flash under way ends first
    for (int i = 0; i < 3; i++) {  // switched off: 3 quick flashes (led2: P0.15), then down
        set_led_blue(true);
        k_msleep(100);
        set_led_blue(false);
        k_msleep(100);
    }
    lr_power_stop();
    restart(false, LR_SWITCH_RESTART);
}
static K_WORK_DELAYABLE_DEFINE(poll_work, poll);

bool lr_switch_boot(void)
{
    nrf_gpio_cfg_input(SWITCH, NRF_GPIO_PIN_PULLUP);
    k_msleep(1);
    int at = lr_switch_debounce(on(), &last, &n);
    for (int t = 0; at < 0 && t < BOOT_MS; t += LR_SWITCH_POLL_MS) {
        k_msleep(LR_SWITCH_POLL_MS);
        at = lr_switch_debounce(on(), &last, &n);
    }
    if (at == 1) {
        lr_log(LR_SWITCH, 1, LR_SWITCH_RECORDING, 0);
        k_work_schedule(&poll_work, K_MSEC(LR_SWITCH_POLL_MS));
        return true;
    }
    if (!vbus()) {
        lr_power_off(true);  // no SWITCH event: a lever bouncing in System OFF wakes it again and again, one BOOT each
    }
    lr_log(LR_SWITCH, 0, LR_SWITCH_PARKED, 0);
    return false;
}

void lr_switch_park(void)
{
    int gone = 0;
    for (;;) {
        k_msleep(LR_SWITCH_POLL_MS);
        watchdog_feed();
        gone = vbus() ? 0 : gone + 1;
        if (lr_switch_debounce(on(), &last, &n) == 1) {
            restart(true, LR_SWITCH_RESTART);
        }
        if (gone >= VBUS_GONE) {
            power_off();
        }
    }
}
#endif
