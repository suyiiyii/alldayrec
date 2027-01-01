#include "lr_auth.h"

#include <ocrypto_ed25519.h>
#include <ocrypto_sha256.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/hci.h>
#include <zephyr/kernel.h>
#include <zephyr/random/random.h>
#include <zephyr/settings/settings.h>

#include "lr_auth_logic.h"
#include "lr_log.h"
#include "transport.h"

#define HELLO_S 30        // a link with no HELLO by then goes: it holds the only connection
#define ROUND_MS 60000    // HELLO to PROVE_SECURE's end; its first piece may take all of it (the phone's pairing dialog)
#define PIECE_MS 5000     // any other piece, and the confirm of each one of ours
#define CUT_MS 6000       // a failed round's ERROR has this long to go out
#define KEY_SIZE 16       // the link's encryption key, whole: 7 is enough for the standard, and can be searched
#define OWNER_KEY "lr/owner"

BUILD_ASSERT(CONFIG_BT_SMP_MIN_ENC_KEY_SIZE == KEY_SIZE, "a shorter key must not pair");
BUILD_ASSERT(sizeof(struct lr_auth_msgs) <= LR_AUTH_SCRATCH);

/* Written by the store thread and, for the key's 10 s, the advertising work; both under owner_mtx */
static struct lr_owner owner = {.state = LR_UNKNOWN};
static K_MUTEX_DEFINE(owner_mtx);

/* The link's round. irq_lock: the RX thread, the system workqueue and the store thread all end one. */
static struct lr_auth rx;
static uint32_t round_no;     // one more at each link, its end and each revoke: what an old one left queued is dropped
static int64_t round_end;
static volatile bool open;    // RESULT confirmed: business on this link
static volatile bool committed;  // PROVE_SECURE taken: no timeout cuts the claim or the erase short
static bool bonded;           // link bonded_gen paired and nobody is let in yet: undone if that fails
static atomic_val_t bonded_gen;

static void late(struct k_work *work);
static K_WORK_DELAYABLE_DEFINE(late_work, late);

int lr_auth_rand(void *d, uint32_t n)
{
    return sys_csrand_get(d, n);  // not bt_rand: its state is the Bluetooth threads'
}

int lr_owner_save(const struct lr_owner *o)
{
    return settings_save_one(OWNER_KEY, o, sizeof(*o));
}

static void new_round(bool over)
{
    unsigned int key = irq_lock();
    round_no++;
    open = committed = false;
    lr_auth_await(&rx, LR_AUTH_HELLO);
    rx.over = over;
    irq_unlock(key);
}

void lr_auth_connected(void)
{
    new_round(false);
    k_work_reschedule(&late_work, K_SECONDS(HELLO_S));
}

void lr_auth_revoke(void)
{
    new_round(true);
    k_work_reschedule(&late_work, K_MSEC(CUT_MS));
}

bool lr_auth_open(void)
{
    return open;
}

/* Whether link gen's pairing is still to be undone; either way it is settled now, and another link's is left alone */
static bool take_bond(atomic_val_t gen)
{
    unsigned int key = irq_lock();
    bool was = bonded && bonded_gen == gen;
    bonded = bonded && !was;
    irq_unlock(key);
    return was;
}

/* Undo the pairing link gen made (which drops the link too), or just drop the link */
static void drop(struct bt_conn *conn, atomic_val_t gen)
{
    if (take_bond(gen)) {
        bt_unpair(lr_bt_id(), bt_conn_get_dst(conn));
    }
    bt_conn_disconnect(conn, BT_HCI_ERR_REMOTE_USER_TERM_CONN);
}

void lr_auth_disconnected(struct bt_conn *conn)
{
    atomic_val_t gen;
    struct bt_conn *ref = lr_conn_ref(&gen);  // transport.c lets go of it after this
    k_work_cancel_delayable(&late_work);
    if (ref && !committed) {  // committed: the store thread sees to it once the claim is done
        drop(conn, gen);
    }
    if (ref) {
        bt_conn_unref(ref);
    }
    new_round(true);
}

/* The round ends with ERROR, which the store thread sends */
static void refuse(uint8_t status)
{
    unsigned int key = irq_lock();
    bool was = rx.over;
    uint32_t r = round_no;
    rx.over = true;
    irq_unlock(key);
    if (!was) {
        k_work_reschedule(&late_work, K_MSEC(CUT_MS));
        lr_store_auth(r, rx.type | status << 8);  // no room for it: the link is cut without
    }
}

static void late(struct k_work *work)
{
    atomic_val_t gen;
    struct bt_conn *conn = lr_conn_ref(&gen);
    if (!conn) {
        return;
    }
    if (!open && !committed) {
        if (rx.over || (rx.type == LR_AUTH_HELLO && !rx.busy)) {
            drop(conn, gen);
        } else {
            refuse(LR_AUTH_TIMEOUT);
        }
    }
    bt_conn_unref(conn);
}

static void wait_for(int64_t ms)
{
    k_work_reschedule(&late_work, K_MSEC(CLAMP(round_end - k_uptime_get(), 0, ms)));
}

/* A pairing that came to be though nobody was let in (the link went, or the round failed meanwhile) */
void lr_auth_bonded(struct bt_conn *conn)
{
    atomic_val_t gen;
    struct bt_conn *ref = lr_conn_ref(&gen);
    unsigned int key = irq_lock();
    bonded = !open;
    bonded_gen = gen;
    bool undo = bonded && rx.over;
    irq_unlock(key);
    if (undo) {
        drop(conn, gen);
    }
    if (ref) {
        bt_conn_unref(ref);
    }
}

/* Encrypted, with a whole key */
static bool sealed(struct bt_conn *conn)
{
    return bt_conn_get_security(conn) >= BT_SECURITY_L2 && bt_conn_enc_key_size(conn) == KEY_SIZE;
}

void lr_auth_security(struct bt_conn *conn, bool encrypted)
{
    if (!encrypted && (open || committed)) {  // a working link lost its encryption, or one whose claim is being kept
        if (open) {
            lr_auth_revoke();
        }
        bt_conn_disconnect(conn, BT_HCI_ERR_REMOTE_USER_TERM_CONN);
    }
}

/* user_data: NULL is AUTH, else AUTH_SECURE, whose permissions let only an encrypted write get here */
ssize_t lr_auth_write(struct bt_conn *conn, const struct bt_gatt_attr *attr, const void *buf, uint16_t len,
                      uint16_t offset, uint8_t flags)
{
    if (rx.over) {
        return len;  // the ERROR is on its way
    }
    int got = offset || flags ? -LR_AUTH_BAD_FRAME : lr_auth_take(&rx, lr_store_msgs(), attr->user_data, buf, len);
    if (got < 0) {
        refuse(-got);
        return len;
    }
    if (got && rx.type == LR_AUTH_HELLO) {
        round_end = k_uptime_get() + ROUND_MS;
    }
    wait_for(got ? ROUND_MS : PIECE_MS);
    if (got && lr_store_auth(round_no, rx.type)) {
        refuse(LR_AUTH_BUSY);
    }
    return len;
}

static struct bt_gatt_indicate_params ind;
static uint8_t ind_frame[6 + LR_AUTH_PIECE];
static uint32_t ind_round;
static volatile bool ind_busy;
static uint8_t ind_err;
static K_SEM_DEFINE(ind_sem, 0, 1);

static void confirmed(struct bt_conn *conn, struct bt_gatt_indicate_params *params, uint8_t err)
{
    bool opened = false, result = !err && ind_frame[1] == LR_AUTH_RESULT;
    if (result && sealed(conn)) {
        // here, not on the store thread: the phone's next write comes right behind its confirm
        unsigned int key = irq_lock();
        opened = open = ind_round == round_no && !rx.over;
        bonded = bonded && !opened;  // this link's, the only one there is
        irq_unlock(key);
    }
    ind_err = err ? err : result && !opened;  // confirmed and not let in: the store thread drops it
    ind_busy = false;
    k_sem_give(&ind_sem);
    if (opened) {
        lr_store_opened();
    }
}

/* A message in pieces, each one confirmed; next: what the phone answers, awaited from just before the last piece goes.
 * 0 or ERROR's status */
static int send(struct bt_conn *conn, uint32_t r, uint8_t type, const uint8_t *body, uint8_t total, uint8_t next)
{
    for (uint8_t at = 0; at < total; at += LR_AUTH_PIECE) {
        if (ind_busy) {  // one of the last link's never came back
            return LR_AUTH_TIMEOUT;
        }
        ind = (struct bt_gatt_indicate_params){.attr = lr_store_auth_attr(), .func = confirmed, .data = ind_frame,
                                               .len = lr_auth_frame(ind_frame, type, body, total, at)};
        if (next && at + LR_AUTH_PIECE >= total) {
            unsigned int key = irq_lock();
            bool ok = r == round_no && !rx.over;
            if (ok) {
                lr_auth_await(&rx, next);
            }
            irq_unlock(key);
            if (!ok) {
                return 0;  // ended meanwhile: whoever ended it has seen to the rest
            }
            wait_for(next == LR_AUTH_PROVE ? ROUND_MS : PIECE_MS);
        }
        k_sem_reset(&ind_sem);
        ind_round = r;
        ind_busy = true;
        if (bt_gatt_indicate(conn, &ind)) {  // not subscribed, or the link is gone
            ind_busy = false;
            return LR_AUTH_TIMEOUT;
        }
        if (k_sem_take(&ind_sem, K_MSEC(PIECE_MS)) || ind_err) {
            return LR_AUTH_TIMEOUT;
        }
    }
    return 0;
}

static int prove(struct bt_conn *conn, uint32_t r, atomic_val_t gen)
{
    struct lr_auth_msgs *m = lr_store_msgs();
    int err = sealed(conn) ? lr_auth_prove(m) : LR_AUTH_PLAIN;
    if (err) {
        return err;
    }
    bool erase = m->ready[0];
    k_mutex_lock(&owner_mtx, K_FOREVER);
    unsigned int key = irq_lock();
    bool ok = committed = r == round_no && !rx.over;  // the key's 10 s, a timeout or the link's end came first: not this one
    irq_unlock(key);
    if (ok && erase) {  // phones from before it changed hands: first, so a power cut in the erase leaves none
        lr_store_forget_others(conn);
    }
    int outcome = ok ? lr_owner_accept(&owner, m->cert, erase) : 0;
    bool kept = ok && (outcome >= 0 || owner.state == LR_WIPING);
    k_mutex_unlock(&owner_mtx);
    if (!ok) {
        return 0;
    }
    if (kept) {
        take_bond(gen);  // the new owner's phone, whatever becomes of this link
    }
    if (outcome < 0) {
        return -outcome;
    }
    lr_log(LR_AUTH, 0, outcome, owner.state);
    if (!sealed(conn)) {  // lost since: kept all the same, and the phone hears so on its next link
        return LR_AUTH_PLAIN;
    }
    uint8_t result[2] = {0, outcome};
    return send(conn, r, LR_AUTH_RESULT, result, sizeof(result), 0);
}

void lr_auth_run(uint32_t r, uint32_t what)
{
    atomic_val_t gen;
    struct bt_conn *conn = lr_conn_ref(&gen);
    if (!conn) {
        return;
    }
    struct lr_auth_msgs *m = lr_store_msgs();
    uint8_t type = what, status = what >> 8, was = owner.state;
    if (r == round_no && (status || !rx.over)) {
        if (!status && type == LR_AUTH_HELLO) {
            status = lr_auth_challenge(m, &owner);
            status = status ? status : send(conn, r, LR_AUTH_CHALLENGE, m->challenge, sizeof(m->challenge), LR_AUTH_CERT_PROOF);
        } else if (!status && type == LR_AUTH_CERT_PROOF) {
            status = lr_auth_cert(m, &owner);
            status = status ? status : send(conn, r, LR_AUTH_READY, m->ready, sizeof(m->ready), LR_AUTH_PROVE);
        } else if (!status) {
            status = prove(conn, r, gen);
        }
        if (status) {
            lr_log(LR_AUTH, status, type, owner.state);
            if (r == round_no) {
                rx.over = true;
                send(conn, r, LR_AUTH_ERROR, (uint8_t[]){status, type}, 2, 0);
            }
            drop(conn, gen);
        }
    }
    bt_conn_unref(conn);
    if (owner.state != was) {  // after the link's last reference: one that went meanwhile has to be free to advertise
        lr_owner_changed();
    }
}

/* Attributes that need encryption are the recorder's business: closed until RESULT, whatever the link's security. What
 * needs none (discovery, battery, device info, AUTH, and FIND which enforces owner state in find_write) says nothing
 * of what is on it. */
static bool may_read(struct bt_conn *conn, const struct bt_gatt_attr *attr)
{
    return open || !(attr->perm & (BT_GATT_PERM_READ_ENCRYPT | BT_GATT_PERM_READ_AUTHEN | BT_GATT_PERM_READ_LESC));
}

static bool may_write(struct bt_conn *conn, const struct bt_gatt_attr *attr)
{
    return open || attr->write == lr_auth_write ||
           !(attr->perm & (BT_GATT_PERM_WRITE_ENCRYPT | BT_GATT_PERM_WRITE_AUTHEN | BT_GATT_PERM_WRITE_LESC));
}

static enum bt_security_err may_pair(struct bt_conn *conn, const struct bt_conn_pairing_feat *const feat)
{
    return rx.type == LR_AUTH_PROVE && !rx.busy && !rx.over && feat->max_enc_key_size == KEY_SIZE ? BT_SECURITY_ERR_SUCCESS : BT_SECURITY_ERR_PAIR_NOT_ALLOWED;
}

int lr_auth_init(void)
{
    static const struct bt_gatt_authorization_cb gatt = {.read_authorize = may_read, .write_authorize = may_write};
    static const struct bt_conn_auth_cb pairing = {.pairing_accept = may_pair};
    int err = bt_gatt_authorization_cb_register(&gatt);
    return err ? err : bt_conn_auth_cb_register(&pairing);
}

uint8_t lr_owner_flags(void)
{
    uint8_t s = owner.state;
    return (s <= LR_REBIND ? LR_OWNER_READY : 0) | (s != LR_UNBOUND ? LR_OWNER_CLAIMED : 0) |
           (s == LR_BOUND ? LR_OWNER_BOUND : 0) | (s == LR_REBIND && owner.version ? LR_OWNER_REBIND : 0);
}

int lr_owner_forget(void)
{
    if (k_mutex_lock(&owner_mtx, K_NO_WAIT)) {
        return -EAGAIN;
    }
    int err = owner.state == LR_WIPING ? -EAGAIN : lr_owner_unbind(&owner) ? -EIO : 0;
    k_mutex_unlock(&owner_mtx);
    return err;
}

struct found {
    struct lr_owner o;
    bool any;
};

static int found_owner(const char *key, size_t len, settings_read_cb read, void *arg, void *param)
{
    struct found *f = param;
    f->any = true;
    if (len != sizeof(f->o) || read(arg, &f->o, len) != (ssize_t) len) {
        f->o.version = 0;
    }
    return 0;
}

/* A record that is there but no good is an owner lost, not a recorder never claimed: anyone's claim erases it first */
bool lr_owner_load(void)
{
    struct found f = {0};
    settings_subsys_init();
    int err = settings_load_subtree_direct(OWNER_KEY, found_owner, &f);
    if (err || f.any) {
        if (err || !lr_owner_valid(&f.o)) {
            lr_log(LR_AUTH, LR_AUTH_STORAGE, 0, err);
            f.o = (struct lr_owner){.state = LR_REBIND};
        }
        owner = f.o;
    }
    return owner.state == LR_WIPING;
}

/* What the boot left open: whose a recorder with no record is, an erase cut short. 0 once nothing is */
int lr_owner_settle(void)
{
    if (owner.state <= LR_REBIND) {
        return 0;
    }
    k_mutex_lock(&owner_mtx, K_FOREVER);
    int err = 0;
    if (owner.state == LR_UNKNOWN) {  // not kept: until it is claimed nothing is recorded, and each boot finds the same
        owner.state = lr_store_blank() ? LR_REBIND : LR_UNBOUND;
    } else {
        err = lr_owner_finish_wipe(&owner);
        lr_log(LR_AUTH, err, LR_AUTH_PROVE, owner.state);
    }
    k_mutex_unlock(&owner_mtx);
    lr_owner_changed();
    return err;
}
