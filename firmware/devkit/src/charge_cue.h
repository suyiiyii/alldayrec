/* R2C 1.2 UX v2: Dual-color LED (D1 Red=led0 P1.13, Green=led2 P1.15) + USB plug/unplug buzzer cue.
 * LED priority stack (highest -> lowest):
 *   1. USB charging (LR_CHARGING)        : Red 2.43 s smooth hardware breathing (NRF_PWM1, works ON & OFF!)
 *   2. USB full     (LR_CHARGED)         : Green 28 % calm steady light (NRF_PWM1)
 *   3. USB idle     (LR_USB_IDLE)        : Red double-blink alert every 2.0 s (never steady green!)
 *   4. On battery + unbound (bonds == 0) : Green 2.43 s smooth hardware breathing (NRF_PWM1, BLE pairing mode)
 *   5. On battery + low batt / store err : Red 30 ms subtle blink every 5 s (GPIO, PWM off)
 *   6. On battery + bound + normal       : COMPLETELY OFF (stealth mode on collar, 0 uA PWM!)
 * USB buzzer cues (Scheme B: never pauses recording):
 *   - USB plugged in  (0 -> 1): 1 crisp 80 ms beep
 *   - USB unplugged   (1 -> 0): 2 crisp 60 ms beeps
 */
#ifndef CHARGE_CUE_H
#define CHARGE_CUE_H

#include <stdbool.h>
#include <stdint.h>
#include <hal/nrf_gpio.h>
#include <hal/nrf_power.h>
#include <zephyr/devicetree.h>
#include <zephyr/kernel.h>
#include <zephyr/sys/atomic.h>

#include "buzzer.h"
#include "led.h"
#include "lr_power.h"

#define CHG_PWM NRF_PWM1 /* NRF_PWM0 = XIAO DT, NRF_PWM2 = buzzer.c -> NRF_PWM1 is free */
#define CHG_PWM_TOP 250u /* 16 MHz / 128 = 125 kHz -> 500 Hz flicker-free PWM (2.0 ms/period) */
#define CHG_PWM_POL (1u << 15)
#define CHG_BREATH_N 32u

#define CHG_DT_PIN(alias)                                                                      \
    (DT_GPIO_PIN(DT_ALIAS(alias), gpios) +                                                     \
     (DT_SAME_NODE(DT_GPIO_CTLR(DT_ALIAS(alias), gpios), DT_NODELABEL(gpio1)) ? 32u : 0u))

extern atomic_t chg_cue_suspended;

void charge_cue_suspend(bool on);
bool charge_cue_poll(bool led_suppressed, bool unbound, bool low_batt, bool store_err);

#ifdef CHARGE_CUE_IMPL
atomic_t chg_cue_suspended;
static uint16_t chg_seq_up[CHG_BREATH_N];
static uint16_t chg_seq_dn[CHG_BREATH_N];
static uint16_t chg_seq_steady[1] = {CHG_PWM_POL | 70u}; /* ~28 % soft steady green */
static bool chg_seq_ready;
static bool chg_prev_usb;
static uint8_t chg_led_mode;
static uint8_t chg_idle_ticks;
#if defined(CONFIG_LR_MAIN_LOOP_BATT_MS) && (CONFIG_LR_MAIN_LOOP_BATT_MS != 250)
static int64_t chg_err_last_ms;
#else
static uint8_t chg_err_ticks;
#endif

static void chg_pwm_stop(void)
{
    if (CHG_PWM->ENABLE) {
        CHG_PWM->SHORTS = 0;
        CHG_PWM->EVENTS_STOPPED = 0;
        CHG_PWM->TASKS_STOP = 1;
        for (int i = 0; i < 10 && !CHG_PWM->EVENTS_STOPPED; i++) {
            k_msleep(1);
        }
        CHG_PWM->ENABLE = 0;
    }
    CHG_PWM->PSEL.OUT[0] = 0xFFFFFFFFu;
    set_led_red(false);
    set_led_blue(false);
    chg_led_mode = CHG_LED_OFF;
    chg_idle_ticks = 0;
}

static void chg_pwm_start(uint32_t pin, uint16_t *s0, uint32_t c0, uint16_t *s1, uint32_t c1, uint32_t refresh)
{
    chg_pwm_stop();
    nrf_gpio_pin_clear(pin);
    nrf_gpio_cfg_output(pin);
    CHG_PWM->PSEL.OUT[0] = pin;
    CHG_PWM->MODE = PWM_MODE_UPDOWN_Up;
    CHG_PWM->PRESCALER = PWM_PRESCALER_PRESCALER_DIV_128;
    CHG_PWM->COUNTERTOP = CHG_PWM_TOP;
    CHG_PWM->DECODER = PWM_DECODER_LOAD_Common | (PWM_DECODER_MODE_RefreshCount << PWM_DECODER_MODE_Pos);
    CHG_PWM->SEQ[0].PTR = (uint32_t)s0;
    CHG_PWM->SEQ[0].CNT = c0;
    CHG_PWM->SEQ[0].REFRESH = refresh;
    CHG_PWM->SEQ[0].ENDDELAY = 0;
    CHG_PWM->SEQ[1].PTR = (uint32_t)s1;
    CHG_PWM->SEQ[1].CNT = c1;
    CHG_PWM->SEQ[1].REFRESH = refresh;
    CHG_PWM->SEQ[1].ENDDELAY = 0;
    CHG_PWM->LOOP = 1;
    CHG_PWM->SHORTS = PWM_SHORTS_LOOPSDONE_SEQSTART0_Msk;
    CHG_PWM->ENABLE = 1;
    CHG_PWM->TASKS_SEQSTART[0] = 1;
}

static void chg_init_tables(void)
{
    if (chg_seq_ready) {
        return;
    }
    /* Quadratic perceptual gamma curve: 3..230 / 250 -> silky 2.43 s inhale/exhale */
    for (uint32_t i = 0; i < CHG_BREATH_N; i++) {
        uint32_t d = 3u + (227u * i * i) / ((CHG_BREATH_N - 1u) * (CHG_BREATH_N - 1u));
        chg_seq_up[i] = CHG_PWM_POL | (uint16_t)d;
        chg_seq_dn[CHG_BREATH_N - 1u - i] = CHG_PWM_POL | (uint16_t)d;
    }
    chg_seq_ready = true;
}

void charge_cue_suspend(bool on)
{
    if (on) {
        atomic_set(&chg_cue_suspended, 1);
        chg_pwm_stop();
    } else {
        atomic_set(&chg_cue_suspended, 0);
    }
}

/* Poll every ~250 ms from main loop (or lr_switch_park when OFF on USB). */
bool charge_cue_poll(bool led_suppressed, bool unbound, bool low_batt, bool store_err)
{
    chg_init_tables();
    bool now_usb = nrf_power_usbregstatus_vbusdet_get(NRF_POWER);

    if (now_usb && !chg_prev_usb) {
        chg_prev_usb = true;
        (void)buzzer_beep(80); /* USB plugged in: 1 crisp beep */
    } else if (!now_usb && chg_prev_usb) {
        chg_prev_usb = false;
        chg_pwm_stop();
        (void)buzzer_beep(60); /* USB unplugged: 2 crisp beeps */
        k_msleep(80);
        (void)buzzer_beep(60);
    }

    if (atomic_get(&chg_cue_suspended)) {
        return true;
    }
    if (led_suppressed) {
        if (chg_led_mode != CHG_LED_OFF) {
            chg_pwm_stop();
        }
        return true;
    }

    uint8_t want = lr_charge_led_want(now_usb, lr_charge(), unbound);

    if (want != chg_led_mode) {
        if (want == CHG_LED_RED_BREATH) {
            chg_pwm_start(CHG_DT_PIN(led0), chg_seq_up, CHG_BREATH_N, chg_seq_dn, CHG_BREATH_N, 18u);
        } else if (want == CHG_LED_GRN_STEADY) {
            chg_pwm_start(CHG_DT_PIN(led2), chg_seq_steady, 1u, chg_seq_steady, 1u, 10u);
        } else if (want == CHG_LED_GRN_BREATH) {
            chg_pwm_start(CHG_DT_PIN(led2), chg_seq_up, CHG_BREATH_N, chg_seq_dn, CHG_BREATH_N, 18u);
        } else {
            chg_pwm_stop();
        }
        chg_idle_ticks = 0;
        chg_led_mode = want;
    }

    /* USB connected but not charging (LR_USB_IDLE): non-blocking red double-blink every 2.0 s (8 x 250 ms). */
    if (want == CHG_LED_RED_DBL_BLINK) {
        uint8_t phase = chg_idle_ticks % 8u;
        set_led_red(phase == 0u || phase == 2u);
        chg_idle_ticks = (uint8_t)((chg_idle_ticks + 1u) % 8u);
        return true;
    }

    /* On battery + bound: stealth OFF unless low battery or Flash error (30 ms subtle Red blink every 5 s) */
    if (want == CHG_LED_OFF) {
        if (low_batt || store_err) {
#if defined(CONFIG_LR_MAIN_LOOP_BATT_MS) && (CONFIG_LR_MAIN_LOOP_BATT_MS != 250)
            int64_t now = k_uptime_get();
            if (chg_err_last_ms == 0) {
                chg_err_last_ms = now;
            } else if (now - chg_err_last_ms >= 5000) {
                chg_err_last_ms = now;
                set_led_red(true);
                k_msleep(30);
                set_led_red(false);
            }
#else
            if (++chg_err_ticks >= 20u) { /* 20 x 250 ms = 5.0 s */
                chg_err_ticks = 0;
                set_led_red(true);
                k_msleep(30);
                set_led_red(false);
            }
#endif
        } else {
#if defined(CONFIG_LR_MAIN_LOOP_BATT_MS) && (CONFIG_LR_MAIN_LOOP_BATT_MS != 250)
            chg_err_last_ms = 0;
#else
            chg_err_ticks = 0;
#endif
        }
    }
    return true;
}
#endif

#endif
