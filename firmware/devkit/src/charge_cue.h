/* R2C 1.2 dual-color (D1 Red=led0, Green=led2) charging LED & USB plug/unplug buzzer cue.
 * - While on USB (zero battery impact):
 *     * LR_CHARGING: smooth 2.4 s hardware NRF_PWM1 breathing on Red (led0)
 *     * LR_CHARGED:  soft 28 % steady Green (led2)
 * - USB transitions:
 *     * Plug in  (0 -> 1): 1 crisp 80 ms beep on BZ1
 *     * Unplug   (1 -> 0): 2 crisp 60 ms beeps on BZ1
 * - On battery: NRF_PWM1 stopped & disconnected (0 uA), returning control to normal 30 ms green status flashes.
 */
#ifndef CHARGE_CUE_H
#define CHARGE_CUE_H

#include <stdbool.h>
#include <stdint.h>
#include <hal/nrf_gpio.h>
#include <hal/nrf_power.h>
#include <zephyr/devicetree.h>
#include <zephyr/kernel.h>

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

static uint16_t chg_seq_up[CHG_BREATH_N];
static uint16_t chg_seq_dn[CHG_BREATH_N];
static uint16_t chg_seq_steady[1] = {CHG_PWM_POL | 70u}; /* ~28 % soft steady green when full */
static bool chg_seq_ready;
static bool chg_prev_usb;
static uint8_t chg_led_mode; /* 0 = off/battery, 1 = red breathing, 2 = green steady */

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
    chg_led_mode = 0;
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
    /* Quadratic perceptual gamma curve: 3..230 / 250 -> silky inhale/exhale over 2.43 s */
    for (uint32_t i = 0; i < CHG_BREATH_N; i++) {
        uint32_t d = 3u + (227u * i * i) / ((CHG_BREATH_N - 1u) * (CHG_BREATH_N - 1u));
        chg_seq_up[i] = CHG_PWM_POL | (uint16_t)d;
        chg_seq_dn[CHG_BREATH_N - 1u - i] = CHG_PWM_POL | (uint16_t)d;
    }
    chg_seq_ready = true;
}

/* Poll every ~250 ms from main loop. Returns true while USB LED owns D1 (caller skips normal status flashes). */
static inline bool charge_cue_poll(bool led_suppressed)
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

    if (!now_usb || led_suppressed) {
        if (chg_led_mode != 0) {
            chg_pwm_stop();
        }
        return false;
    }

    uint8_t want = (lr_charge() == LR_CHARGED) ? 2u : 1u;
    if (want != chg_led_mode) {
        if (want == 1u) {
            /* Charging: 2.43 s smooth Red breathing on D1 (led0 = P1.13) */
            chg_pwm_start(CHG_DT_PIN(led0), chg_seq_up, CHG_BREATH_N, chg_seq_dn, CHG_BREATH_N, 18u);
        } else {
            /* Fully charged: calm 28 % steady Green on D1 (led2 = P1.15) */
            chg_pwm_start(CHG_DT_PIN(led2), chg_seq_steady, 1u, chg_seq_steady, 1u, 10u);
        }
        chg_led_mode = want;
    }
    return true;
}

#endif
