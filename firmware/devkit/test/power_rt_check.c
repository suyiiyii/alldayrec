// Host runtime check of src/lr_power.c:
//   - single background charge_poll() with 2-consecutive-sample debounce and non-blocking atomic lr_charge()
//   - cold-start batt_sampled guard preventing avg_mv == 0 from falsely reporting LR_USB_IDLE before first valid ADC
//   - periodic (5-minute) and state-change POWER logging while on USB
//   - atomic_t pof_mask_cnt refcounting around buzzer beeps and minute() re-enable concurrency guard
//   - lr_power_off() driving PDM_CLK_PIN OUTPUT LOW and invoking sd_power_off() on CONFIG_LR_NOR
#include <assert.h>
#include <errno.h>
#include <setjmp.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define CONFIG_LR_POWER_TRACE 1
#define CONFIG_LR_NOR 1
#define CONFIG_LR_SWITCH 1
#define CONFIG_LR_LOW_BATTERY_MV 3300
#define CONFIG_LR_BATTERY_REFRESH_MS 60000
#define CONFIG_OMI_CODEC_OPUS 1
#define CONFIG_LR_MIC_GAIN 0x38
#define __noinit
#define MIN(a, b) ((a) < (b) ? (a) : (b))
#define K_MSEC(x) (x)
#define K_SECONDS(x) ((x) * 1000)
#define K_MINUTES(x) ((x) * 60000)
#define DT_PATH(x) 0
#define DT_NODE_HAS_PROP(n, p) 0
#define NRF_GPIO_PIN_MAP(p, n) ((p) * 32u + (n))
#define CHRG_PIN 6u

typedef long atomic_t;
typedef long atomic_val_t;
#define ATOMIC_INIT(v) (v)
static atomic_val_t atomic_get(const atomic_t *a) { return *a; }
static atomic_val_t atomic_set(atomic_t *a, atomic_val_t v) { atomic_val_t p = *a; *a = v; return p; }
static atomic_val_t atomic_inc(atomic_t *a) { return (*a)++; }
static atomic_val_t atomic_dec(atomic_t *a) { return (*a)--; }

struct k_spinlock { int x; };
typedef int k_spinlock_key_t;
static k_spinlock_key_t k_spin_lock(struct k_spinlock *l) { (void)l; return 0; }
static void k_spin_unlock(struct k_spinlock *l, k_spinlock_key_t k) { (void)l; (void)k; }

struct k_work { void (*handler)(struct k_work *); };
struct k_work_delayable { struct k_work work; };
#define K_WORK_DELAYABLE_DEFINE(name, fn) struct k_work_delayable name = {.work = {.handler = fn}}
static struct k_work_delayable *k_work_delayable_from_work(struct k_work *w) { return (struct k_work_delayable *)w; }
static int last_sched_ms;
static int k_work_schedule(struct k_work_delayable *w, int ms) { (void)w; last_sched_ms = ms; return 0; }
static int k_work_reschedule(struct k_work_delayable *w, int ms) { (void)w; last_sched_ms = ms; return 0; }

static int64_t mock_now_ms = 1000;
static int64_t k_uptime_get(void) { return mock_now_ms; }
static void k_msleep(int ms) { mock_now_ms += ms; }

struct bt_conn { int x; };
struct sensor_value { int v; };
#define BT_HCI_ERR_REMOTE_POWER_OFF 0x15
static struct bt_conn *get_current_connection(void) { return NULL; }
static int bt_conn_disconnect(struct bt_conn *c, uint8_t r) { (void)c; (void)r; return 0; }

// Mock nRF POWER / GPIO / nrfx_power
#define NRF_POWER_POFTHR_V26 1
#define NRF_POWER_POFTHR_V28 2
#define NRF_POWER_POFTHRVDDH_V27 3
#define NRF_POWER_POFTHRVDDH_V33 4
#define NRF_POWER_MAINREGSTATUS_NORMAL 0
#define NRF_POWER_EVENT_POFWARN 1
static struct { volatile uint32_t SYSTEMOFF; } mock_power;
#define NRF_POWER (&mock_power)
typedef struct {
    void (*handler)(void);
    int thr;
    int thrvddh;
} nrfx_power_pofwarn_config_t;

static bool mock_vbus;
static int mock_mainreg = NRF_POWER_MAINREGSTATUS_NORMAL;
static int pof_inits, pof_enables, pof_disables, pof_clears;
static bool pof_enabled_hw;
static bool nrf_power_usbregstatus_vbusdet_get(void *p) { (void)p; return mock_vbus; }
static int nrf_power_mainregstatus_get(void *p) { (void)p; return mock_mainreg; }
static void nrf_power_event_clear(void *p, int ev) { (void)p; (void)ev; pof_clears++; }
static void nrfx_power_pof_init(const nrfx_power_pofwarn_config_t *cfg) { (void)cfg; pof_inits++; }
static void nrfx_power_pof_enable(const nrfx_power_pofwarn_config_t *cfg) { (void)cfg; pof_enables++; pof_enabled_hw = true; }
static void nrfx_power_pof_disable(void) { pof_disables++; pof_enabled_hw = false; }

static uint64_t gpio_cleared_mask, gpio_output_mask;
static void nrf_gpio_pin_clear(uint32_t pin) { gpio_cleared_mask |= (1ULL << pin); }
static void nrf_gpio_cfg_output(uint32_t pin) { gpio_output_mask |= (1ULL << pin); }

static int resets;
static void NVIC_SystemReset(void) { resets++; }

// Mock battery, log, store, sdcard, switch, watchdog
static int mock_chg = 1;
static int chg_reads;
static int mock_adc_err;
static uint16_t mock_adc_mv;
static int adc_reads;
int battery_charging(void) { chg_reads++; return mock_chg; }
bool battery_chrg_low(void) { chg_reads++; return mock_chg == 1; }
int battery_get_millivolt(uint16_t *mv)
{
    adc_reads++;
    if (mock_adc_err) {
        return mock_adc_err;
    }
    *mv = mock_adc_mv;
    return 0;
}

static struct { uint8_t code, x; uint32_t a, b; } logs[32];
static int n_logs;
static int log_syncs;
void lr_log(uint8_t code, uint8_t x, uint32_t a, uint32_t b)
{
    if (n_logs < 32) {
        logs[n_logs].code = code;
        logs[n_logs].x = x;
        logs[n_logs].a = a;
        logs[n_logs].b = b;
        n_logs++;
    }
}
void lr_log_sync(void) { log_syncs++; }
void lr_log_stop(void) {}
void lr_store_shutdown(void) {}
static int sd_power_offs;
void sd_power_off(void) { sd_power_offs++; }
void sd_lines_release(void) {}
bool lr_switch_read(void) { return false; }
void watchdog_feed(void) {}

// Break out of lr_power_off() cleanly right after PDM_CLK_PIN LOW and sd_power_off()
static jmp_buf sys_off_jmp;
static bool catch_sys_off;
void lr_switch_arm(void)
{
    if (catch_sys_off) {
        longjmp(sys_off_jmp, 1);
    }
}

#include "../src/lr_power.c"

int main(void)
{
    // 1. Cold start on USB with failed initial SAADC read -> batt_sampled == false, must NOT misclassify LR_USB_IDLE
    mock_vbus = true;
    mock_chg = 0;         // /CHG high-Z
    mock_adc_err = -EIO;  // SAADC not yet sampled
    lr_power_init();
    assert(!lr_battery_sampled());
    assert(lr_battery_avg_mv() == 0 && lr_battery_raw_mv() == 0);
    assert(lr_charge() == LR_CHARGING);
    assert(pof_inits == 1 && pof_enables == 1 && pof_clears == 1 && pof_enabled_hw);

    // Even after multiple charge_poll ticks before batt_sampled, still LR_CHARGING (never LR_USB_IDLE)
    charge_poll(&charge_poll_work.work);
    charge_poll(&charge_poll_work.work);
    assert(lr_charge() == LR_CHARGING);

    // Non-blocking atomic read: calling lr_charge() never touches battery_charging() / CHRG_PIN
    int reads_before = chg_reads;
    for (int i = 0; i < 10; i++) {
        assert(lr_charge() == LR_CHARGING);
    }
    assert(chg_reads == reads_before);

    // 2. First valid SAADC sample arrives with 0 mV (e.g. open battery / U8 cutoff) -> batt_sampled becomes true
    mock_adc_err = 0;
    mock_adc_mv = 0;
    lr_power_note_mv(0);
    assert(lr_battery_sampled() && lr_battery_avg_mv() == 0 && lr_battery_raw_mv() == 0);

    // 2-consecutive-sample debounce: 1st poll stays LR_CHARGING, 2nd poll flips to LR_USB_IDLE and logs POWER
    n_logs = 0;
    charge_poll(&charge_poll_work.work);
    assert(lr_charge() == LR_CHARGING && n_logs == 0);
    charge_poll(&charge_poll_work.work);
    assert(lr_charge() == LR_USB_IDLE);
    assert(n_logs == 1 && logs[0].code == LR_POWER && logs[0].a == LR_POWER_MINUTE && logs[0].x == 0);
    assert(logs[0].b == lr_power_trace_b(true, 0, LR_USB_IDLE));

    // 3. Low-battery oscillation within 30 s cooldown: lr_charge() tracks every transition, but POWER log
    //    is rate-limited to 1 record per 30 s so repeated toggling cannot flood the 16 KB FCB ring
    mock_adc_mv = 1400;
    lr_power_note_mv(1400);
    assert(lr_battery_avg_mv() == 1400 && lr_battery_raw_mv() == 1400);
    for (int cyc = 0; cyc < 5; cyc++) {
        mock_now_ms += 1000;
        mock_chg = 1;
        charge_poll(&charge_poll_work.work);
        charge_poll(&charge_poll_work.work);
        assert(lr_charge() == LR_CHARGING);
        mock_now_ms += 1000;
        mock_chg = 0;
        charge_poll(&charge_poll_work.work);
        charge_poll(&charge_poll_work.work);
        assert(lr_charge() == LR_USB_IDLE);
    }
    assert(n_logs == 1);  // still only the initial transition logged during the 30 s window

    // Once >= 30 s has elapsed since the first transition log, the next transition logs again
    mock_now_ms = 1000 + LR_CHARGE_LOG_COOLDOWN_MS;
    mock_chg = 1;
    charge_poll(&charge_poll_work.work);
    assert(lr_charge() == LR_USB_IDLE);  // 1st poll
    charge_poll(&charge_poll_work.work);
    assert(lr_charge() == LR_CHARGING);  // 2nd poll
    assert(n_logs == 2 && logs[1].x == 1400 / 20 && logs[1].b == lr_power_trace_b(true, 1, LR_CHARGING));

    // 4. Plugged-in periodic 5-minute POWER log (while refreshing ADC if stale)
    n_logs = 0;
    mock_adc_mv = 2200;
    for (int m = 1; m <= 5; m++) {
        mock_now_ms += 60000;
        minute(&minute_work.work);
    }
    assert(n_logs == 1 && logs[0].code == LR_POWER && logs[0].a == LR_POWER_MINUTE);
    assert(logs[0].x == 2200 / 20 && logs[0].b == lr_power_trace_b(true, 1, LR_CHARGING));

    // 5. POFWARN atomic mask refcount + minute() concurrency guard + stale-event clear check
    int en_before = pof_enables;
    int dis_before = pof_disables;
    int clr_before = pof_clears;
    lr_pof_mask();  // 0 -> 1 (outer buzzer_beep)
    assert(lr_pof_mask_count() == 1 && !pof_enabled_hw && pof_disables == dis_before + 1);
    lr_pof_mask();  // 1 -> 2 (nested buzzer_segment)
    assert(lr_pof_mask_count() == 2 && !pof_enabled_hw);
    // minute() runs concurrently while masked -> MUST NOT clear or re-enable POFWARN!
    mock_now_ms += 60000;
    minute(&minute_work.work);
    assert(pof_enables == en_before && pof_clears == clr_before && !pof_enabled_hw);
    // Inner unmask: 2 -> 1 -> MUST NOT clear or re-enable yet!
    lr_pof_unmask();
    assert(lr_pof_mask_count() == 1 && pof_enables == en_before && pof_clears == clr_before && !pof_enabled_hw);
    // Outer unmask: 1 -> 0 -> clears stale event and re-enables POFWARN!
    lr_pof_unmask();
    assert(lr_pof_mask_count() == 0 && pof_enables == en_before + 1 && pof_clears == clr_before + 1 && pof_enabled_hw);
    // Extra unmask at 0 is safely clamped (never underflows or clears/re-enables)
    lr_pof_unmask();
    assert(lr_pof_mask_count() == 0 && pof_enables == en_before + 1 && pof_clears == clr_before + 1);
    // minute() runs when unmasked -> clears stale event and re-enables POFWARN
    mock_now_ms += 60000;
    minute(&minute_work.work);
    assert(pof_enables == en_before + 2 && pof_clears == clr_before + 2 && pof_enabled_hw);

    // 6. Unplug -> 2 polls settle to LR_ON_BATTERY and cadence drops to 1000 ms
    mock_vbus = false;
    charge_poll(&charge_poll_work.work);
    assert(lr_charge() == LR_CHARGING && last_sched_ms == LR_CHARGE_POLL_USB_MS);
    charge_poll(&charge_poll_work.work);
    assert(lr_charge() == LR_ON_BATTERY && last_sched_ms == LR_CHARGE_POLL_BATT_MS);

    // 7. lr_power_off() drives PDM_CLK_PIN OUTPUT LOW (P1.00 = 32 under this host stub's #else branch;
    //    P0.13 on R2C overlay) and powers off SPI NOR
    gpio_cleared_mask = 0;
    gpio_output_mask = 0;
    sd_power_offs = 0;
    catch_sys_off = true;
    if (setjmp(sys_off_jmp) == 0) {
        lr_power_off(false);
        assert(!"lr_power_off returned");
    }
    catch_sys_off = false;
    assert((gpio_cleared_mask & (1ULL << PDM_CLK_PIN)) != 0);
    assert((gpio_output_mask & (1ULL << PDM_CLK_PIN)) != 0);
    assert(sd_power_offs == 1);

    puts("power_rt_check ok");
    return 0;
}
