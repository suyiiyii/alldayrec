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

#include "lr_log.h"
#include "lr_mcuboot_logic.h"
#include "lr_store.h"
#include "transport.h"

#define LINK_FAST_EVERY_MS 10000  // link_param.h drops back to the slow interval 30 s after the last lr_link_dfu()
#define RESET_MS 500              // the answer to SMP's reset goes out first, at the slow interval too (180 ms)

BUILD_ASSERT(CONFIG_MCUMGR_GRP_OS_RESET_MS > RESET_MS + 5000, "lr_store_shutdown() may take 5 s before our own reset");
// a static service's attributes are const: encrypted_only() could not change them
BUILD_ASSERT(IS_ENABLED(CONFIG_MCUMGR_TRANSPORT_BT_DYNAMIC_SVC_REGISTRATION));

static bool smp_up;

static void reset_fn(struct k_work *work)
{
    lr_store_shutdown();  // as before every restart: what a phone in phone mode has not acked goes to the flash first
    lr_log(LR_DFU, LR_DFU_RESET, 0, 0);
    lr_log_sync();
    NVIC_SystemReset();
}
static K_WORK_DELAYABLE_DEFINE(reset_work, reset_fn);

static void link_dfu(bool active)
{
    struct bt_conn *conn = get_current_connection();
    if (conn) {
        lr_link_dfu(conn, active);
    }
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
        k_work_schedule(&reset_work, K_MSEC(RESET_MS));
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

void lr_mcuboot_start(void)
{
    int err = encrypted_only();
    if (err) {
        smp_bt_unregister();  // never open; and never confirmed (lr_mcuboot_poll), so the next reset brings the old image back
        lr_log(LR_DFU, LR_DFU_STOP, 0, err);
        return;
    }
    mgmt_callback_register(&img_cb);
    mgmt_callback_register(&os_cb);
    smp_up = true;
}

void lr_mcuboot_poll(void)
{
    static struct lr_trial trial;
    static bool seen, done;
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
