#ifndef LR_IDENTITY_H
#define LR_IDENTITY_H

/* R2C only. The advertising work is the sole writer after settings_load().
 * Callbacks and the store thread read the active slot for bond operations. */
struct lr_identity {
    atomic_t active;
    atomic_t pending;
    bool saving;
};

static inline uint16_t lr_suffix(void)
{
    return NRF_FICR->DEVICEADDR[0] & 0xffff;
}

/* Blank and pre-upgrade boards both keep slot 0 until the first full clear.
 * The second address itself is the migration marker, even with no bonds. */
static inline void lr_identity_restore(struct lr_identity *id)
{
    bt_addr_le_t slots[2];
    size_t n = ARRAY_SIZE(slots);
    bt_id_get(slots, &n);
    bool rotated = n == 2 && slots[1].type == BT_ADDR_LE_RANDOM &&
                   (slots[1].a.val[5] & 0xc0) == 0xc0 && sys_get_le16(slots[1].a.val) == lr_suffix();
    atomic_set(&id->active, rotated ? 1 : BT_ID_DEFAULT);
}

static inline void lr_drop_link(struct bt_conn *conn, void *arg)
{
    /* Also wait for connecting/disconnecting objects, including the last
     * reference held through disconnected(). No borrowed connection pointer. */
    *(bool *)arg = true;
    struct bt_conn_info info;
    if (!bt_conn_get_info(conn, &info) && info.state == BT_CONN_STATE_CONNECTED) {
        bt_conn_disconnect(conn, BT_HCI_ERR_REMOTE_USER_TERM_CONN);
    }
}

/* Never restart advertising on failure. disconnected() also schedules a retry. */
static inline int lr_identity_rotate(struct lr_identity *id)
{
    int stop = bt_le_adv_stop();
    if (stop) {
        return stop;
    }
    bool busy = false;
    bt_conn_foreach(BT_CONN_TYPE_LE, lr_drop_link, &busy);
    if (busy) {
        return -EAGAIN;
    }

    bt_addr_le_t slots[2];
    size_t n = ARRAY_SIZE(slots);
    bt_id_get(slots, &n);
    if (!n || (id->saving && n != 2)) {
        return -ENOENT;
    }
    if (!id->saving) {
        bt_addr_le_t next = {.type = BT_ADDR_LE_RANDOM};
        sys_put_le16(lr_suffix(), next.a.val);
        int err = bt_rand(next.a.val + 2, 4);
        if (err) {
            return err;
        }
        next.a.val[5] |= 0xc0;
        uint32_t high = sys_get_le32(next.a.val + 2) & 0x3fffffff;
        if (!high || high == 0x3fffffff || bt_addr_le_eq(&next, &slots[0]) ||
            (n == 2 && bt_addr_le_eq(&next, &slots[1]))) {
            return -EAGAIN;
        }

        err = bt_unpair(BT_ID_DEFAULT, BT_ADDR_LE_ANY);
        if (err) {
            return err;
        }
        /* reset also unpairs slot 1. Zephyr cannot reset an unallocated slot. */
        err = n == 1 ? bt_id_create(&next, NULL) : bt_id_reset(1, &next, NULL);
        if (err != 1) {
            return err < 0 ? err : -EIO;
        }
        slots[1] = next;
        id->saving = true;
    }
    /* NCS 2.7 queues this same bt/id array on the system workqueue. Commit
     * synchronously before advertising so a phone never bonds a volatile ID.
     * NVS skips identical writes. Retry the same address on storage failure. */
    int err = settings_save_one("bt/id", slots, sizeof(slots));
    if (!err) {
        id->saving = false;
        atomic_set(&id->active, 1);
        atomic_clear(&id->pending);
    }
    return err;
}

static inline void lr_identity_adv(struct lr_identity *id, struct bt_le_adv_param *adv)
{
    adv->id = atomic_get(&id->active);
    adv->options |= BT_LE_ADV_OPT_USE_IDENTITY;
}

#endif
