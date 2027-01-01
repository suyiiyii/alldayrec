/* The NOR store_check build runs the actual CTRL parser and identity transitions
 * with a single simulated LE connection and a persistent Zephyr settings record. */
#define BT_ADDR_LE_RANDOM 1
#define BT_CONN_TYPE_LE 1
#define BT_CONN_STATE_CONNECTED 2
#define BT_HCI_ERR_REMOTE_USER_TERM_CONN 0x13
#define BT_LE_ADV_OPT_USE_IDENTITY 4
#define NRF_FICR (&ficr)
static struct { uint32_t DEVICEADDR[1]; } ficr = {{0x1234beef}};
struct bt_le_adv_param { uint8_t id; unsigned options; };
typedef int atomic_t, atomic_val_t;
#define atomic_get(a) (*(a))
#define atomic_set(a, v) (*(a) = (v))
#define atomic_clear(a) atomic_set(a, 0)

static bt_addr_le_t ids[2], saved[2];
static size_t id_count;
static unsigned peers[2], creates, id_resets, disconnects;
static uint32_t random_high;
static bool advertising, fail_stop, fail_save;
static const bt_addr_le_t phone_addr = {.type = 1};
static const bt_addr_le_t *bt_conn_get_dst(struct bt_conn *c) { return &phone_addr; }
static bool bt_addr_le_eq(const bt_addr_le_t *a, const bt_addr_le_t *b)
{
    return !memcmp(a, b, sizeof(*a));
}
static void bt_id_get(bt_addr_le_t *out, size_t *n)
{
    *n = MIN(*n, id_count);
    memcpy(out, ids, *n * sizeof(*out));
}
static int bt_le_adv_stop(void)
{
    if (fail_stop) return -EIO;
    advertising = false;
    return 0;
}
static void bt_conn_foreach(int type, void (*f)(struct bt_conn *, void *), void *arg)
{
    assert(!advertising && type == BT_CONN_TYPE_LE);
    if (linked) f(&the_conn, arg);
}
static int bt_conn_disconnect(struct bt_conn *conn, int reason)
{
    assert(linked && !advertising && reason == BT_HCI_ERR_REMOTE_USER_TERM_CONN);
    disconnects++;
    return 0;  // disconnected() later
}
static int bt_rand(void *p, size_t n)
{
    assert(n == 4 && !linked && !advertising);
    sys_put_le32(random_high, p);
    return 0;
}
static int bt_unpair(int id, const bt_addr_le_t *addr)
{
    if (bt_addr_le_eq(addr, BT_ADDR_LE_ANY)) {
        assert(!advertising && !linked);
        peers[id] = 0;
    } else {
        assert(!bt_addr_le_eq(addr, &phone_addr) && peers[id] == 2);
        peers[id]--;
    }
    return 0;
}
static void bt_foreach_bond(int id, void (*f)(const struct bt_bond_info *, void *), void *arg)
{
    if (peers[id]) f(&(struct bt_bond_info){phone_addr}, arg);
    if (peers[id] > 1) f(&(struct bt_bond_info){.addr.type = 2}, arg);
}
static int bt_id_create(bt_addr_le_t *next, void *irk)
{
    assert(id_count == 1 && !peers[0] && !linked && !advertising && !irk);
    creates++;
    ids[id_count++] = *next;
    return 1;
}
static int bt_id_reset(int id, bt_addr_le_t *next, void *irk)
{
    assert(id == 1 && id_count == 2 && !linked && !advertising && !irk);
    id_resets++;
    peers[1] = 0;
    ids[1] = *next;
    return 1;
}
static int settings_save_one(const char *key, const void *data, size_t len)
{
    assert(!strcmp(key, "bt/id") && len == sizeof(saved) && !advertising);
    assert(!memcmp(data, ids, len));
    if (fail_save) return -EIO;
    memcpy(saved, data, len);
    return 0;
}
#include "../src/lr_identity.h"
static struct lr_identity identity;
uint8_t lr_bt_id(void) { return identity.active; }
void lr_forget_all(void) { identity.pending = 1; }
int lr_bond_count(void) { return peers[lr_bt_id()]; }
static int unbind_sent;
static void k_sem_reset(int *s) { *s = 0; }
struct bt_gatt_notify_params {
    const struct bt_gatt_attr *attr;
    const void *data;
    uint16_t len;
    void (*func)(struct bt_conn *, void *);
};
static int bt_gatt_notify_cb(struct bt_conn *conn, struct bt_gatt_notify_params *p)
{
    assert(!identity.pending);
    if (!linked) return -ENOTCONN;
    int err = bt_gatt_notify(conn, p->attr, p->data, p->len);
    p->func(conn, NULL);
    return err;
}

static void check_adv(int slot)
{
    struct bt_le_adv_param adv = {0};
    lr_identity_adv(&identity, &adv);
    assert(adv.id == slot && (adv.options & BT_LE_ADV_OPT_USE_IDENTITY));
    advertising = true;
}
