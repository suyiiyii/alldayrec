/* Updates on the boards with MCUboot (lr.sh build r2c-mcuboot). The phone sends the image over SMP into the second slot
 * while this one runs and records, marks it for a test and resets; MCUboot swaps the slots and starts it once. Here the
 * new image confirms itself when it has run well for a while; a crash, a hang (the watchdog) or any reset before that,
 * and MCUboot swaps the old one back. */
#include "lr_mcuboot.h"

#include <errno.h>
#include <hal/nrf_wdt.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/uuid.h>
#include <zephyr/dfu/mcuboot.h>
#include <zephyr/kernel.h>
#include <zephyr/mgmt/mcumgr/mgmt/callbacks.h>
#include <zephyr/mgmt/mcumgr/transport/smp_bt.h>
#include <zephyr/sys/reboot.h>

#include "lr_log.h"
#include "lr_mcuboot_logic.h"
#include "lr_store.h"
#include "transport.h"

#define LINK_FAST_EVERY_MS 10000  // link_param.h drops back to the slow interval 30 s after the last lr_link_dfu()
#define RESET_MS 500              // the answer to SMP's reset goes out first, at the slow interval too (180 ms)

BUILD_ASSERT(CONFIG_MCUMGR_GRP_OS_RESET_MS > RESET_MS + 5000, "lr_store_shutdown() may take 5 s before the deadline");
// a static service's attributes are const: encrypted_only() could not change them
BUILD_ASSERT(IS_ENABLED(CONFIG_MCUMGR_TRANSPORT_BT_DYNAMIC_SVC_REGISTRATION));

static bool smp_up;
static atomic_t reset_at;  // k_uptime_get_32() | 1 when SMP asked for a reset; 0: not

/* The deadline, from the timer's interrupt: no thread, queue or lock that lr_store_shutdown() may be stuck in can hold it
 * up, and SMP's own reset at the same time waits in the system workqueue. */
static void reset_now(struct k_timer *timer)
{
    lr_log(LR_DFU, LR_DFU_RESET, 0, -ETIMEDOUT);  // stays in RAM over the reset
    sys_reboot(SYS_REBOOT_COLD);
}
static K_TIMER_DEFINE(reset_timer, reset_now, NULL);

/* On the main loop, which feeds no watchdog meanwhile */
static void reset_poll(void)
{
    uint32_t at = atomic_get(&reset_at);
    if (!at || (int32_t)(k_uptime_get_32() - at) < RESET_MS) {  // signed: | 1 may be a millisecond ahead
        return;
    }
    lr_store_shutdown();  // as before every restart: what a phone in phone mode has not acked goes to the flash first
    lr_log(LR_DFU, LR_DFU_RESET, 0, 0);
    lr_log_sync();
    sys_reboot(SYS_REBOOT_COLD);
}

/* The link may drop and another come up at any moment: a reference of our own, and an upload's end does not slow down a
 * link that came after it. */
static void link_dfu(bool active)
{
    static atomic_val_t upload_gen;
    atomic_val_t gen;
    struct bt_conn *conn = lr_conn_ref(&gen);
    if (!conn) {
        return;
    }
    if (active) {
        upload_gen = gen;
    }
    if (gen == upload_gen) {
        lr_link_dfu(conn, active);
    }
    bt_conn_unref(conn);
}

static enum mgmt_cb_return on_mgmt(uint32_t event, enum mgmt_cb_return prev_status, int32_t *rc, uint16_t *group,
                                   bool *abort_more, void *data, size_t data_size)
{
    static int64_t fast_at;
    switch (event) {
    case MGMT_EVT_OP_IMG_MGMT_DFU_STARTED:
        lr_log(LR_DFU, LR_DFU_START, 0, 0);
        fast_at = k_uptime_get();
        link_dfu(true);
        break;
    case MGMT_EVT_OP_IMG_MGMT_DFU_CHUNK_WRITE_COMPLETE:
        if (k_uptime_get() - fast_at >= LINK_FAST_EVERY_MS) {
            fast_at = k_uptime_get();
            link_dfu(true);
        }
        break;
    case MGMT_EVT_OP_IMG_MGMT_DFU_STOPPED:
        lr_log(LR_DFU, LR_DFU_STOP, 0, 0);
        link_dfu(false);
        break;
    case MGMT_EVT_OP_IMG_MGMT_DFU_PENDING:
        lr_log(LR_DFU, LR_DFU_RECEIVED, 0, 0);
        link_dfu(false);
        break;
    case MGMT_EVT_OP_OS_MGMT_RESET:
        if (atomic_cas(&reset_at, 0, k_uptime_get_32() | 1)) {  // asked again: the first deadline stays
            k_timer_start(&reset_timer, K_MSEC(CONFIG_MCUMGR_GRP_OS_RESET_MS), K_NO_WAIT);
        }
        break;
    default:
        break;
    }
    return MGMT_CB_OK;
}

static struct mgmt_callback img_cb = {
    .callback = on_mgmt,
    .event_id = MGMT_EVT_OP_IMG_MGMT_DFU_STARTED | MGMT_EVT_OP_IMG_MGMT_DFU_CHUNK_WRITE_COMPLETE |
                MGMT_EVT_OP_IMG_MGMT_DFU_STOPPED | MGMT_EVT_OP_IMG_MGMT_DFU_PENDING};
static struct mgmt_callback os_cb = {.callback = on_mgmt, .event_id = MGMT_EVT_OP_OS_MGMT_RESET};

/* NCS 2.7's SMP service is open to anyone, or (AUTHEN) wants a MITM pairing that Just Works never gives. Its attributes
 * get what every other characteristic here has: an encrypted link. */
static int encrypted_only(void)
{
    static const struct bt_uuid_128 chr =
        BT_UUID_INIT_128(BT_UUID_128_ENCODE(0xda2e7828, 0xfbce, 0x4e01, 0xae9e, 0x261174997c48));
    struct bt_gatt_attr *value = bt_gatt_find_by_uuid(NULL, 0, &chr.uuid);
    if (!value || bt_uuid_cmp(value[1].uuid, BT_UUID_GATT_CCC)) {
        return -ENOENT;
    }
    value->perm = BT_GATT_PERM_WRITE_ENCRYPT;
    value[1].perm = BT_GATT_PERM_READ | BT_GATT_PERM_WRITE_ENCRYPT;
    return 0;
}

int lr_mcuboot_start(void)
{
    int err = encrypted_only();
    if (err) {  // never open; and never confirmed (lr_mcuboot_poll), so the next reset brings the old image back
        lr_log(LR_DFU, LR_DFU_STOP, 0, err);
        return smp_bt_unregister();
    }
    mgmt_callback_register(&img_cb);
    mgmt_callback_register(&os_cb);
    smp_up = true;
    return 0;
}

void lr_mcuboot_poll(void)
{
    static struct lr_trial trial;
    static bool seen, done;
    reset_poll();
    if (done) {
        return;
    }
    if (!seen) {
        seen = true;
        if (boot_is_img_confirmed()) {  // also an image flashed over SWD: nothing to go back to
            done = true;
            return;
        }
        lr_log(LR_DFU, LR_DFU_TRIAL, 0, 0);
    }
    int err = lr_store_err();  // a full flash is no fault of the image
    bool healthy = smp_up && (!err || err == -ENOSPC) && lr_adv_up() && nrf_wdt_started_check(NRF_WDT);
    if (!lr_trial_poll(&trial, healthy, k_uptime_get(), CONFIG_LR_MCUBOOT_CONFIRM_MS)) {
        return;
    }
    done = true;
    if (IS_ENABLED(CONFIG_LR_MCUBOOT_TEST_NO_CONFIRM)) {
        lr_log(LR_DFU, LR_DFU_HELD, 0, 0);
    } else {
        lr_log(LR_DFU, LR_DFU_CONFIRMED, 0, boot_write_img_confirmed());
    }
}
