#ifndef LR_AUTH_H
#define LR_AUTH_H

#include <errno.h>
#include <stdbool.h>
#include <stdint.h>

/*
 * CONFIG_LR_TENANT_AUTH (R2C): the recorder belongs to a tenant, and every connection proves it is that tenant's phone
 * before it gets anything but the battery, the device info and UNBOUND FIND (docs/PROTOCOLS.md 9.A-9.E, version 2).
 *
 *   AUTH 7c3e0006 write, indicate    HELLO ->, <- CHALLENGE, CERT_PROOF ->, <- READY, <- RESULT or ERROR
 *   AUTH_SECURE 7c3e0007 write       PROVE_SECURE ->, over an encrypted (LESC, 16 B key) link only: what makes a phone pair
 *
 * The RX thread puts a message together, the store thread answers it (Ed25519, NVS, the flash's erase). Pairing is
 * refused but between READY and PROVE_SECURE. Until RESULT is confirmed every attribute that needs encryption answers
 * "insufficient authorization", bond or not, and nothing of the store is notified (lr_auth_open).
 *
 *   UNBOUND         never claimed, the recording flash blank: the first phone claims it
 *   BOUND           its tenant's phones only
 *   REBIND_PENDING  the key's 10 s (or FORGET of all): bonds gone, the address new, owner and recordings kept. The same
 *                   tenant goes on with them; another one's first phone erases the flash first. Also a recorder with
 *                   something on its flash and no owner on record (a firmware before this one): anyone's erases it
 *   WIPING          marked in NVS before the first block goes: taken up again at boot, and no advertising, recording or
 *                   claim until the flash reads blank and the new owner is on record
 */
struct bt_conn;
struct bt_gatt_attr;

#ifdef CONFIG_LR_TENANT_AUTH
#include <sys/types.h>

struct lr_auth_msgs;
enum { LR_OWNER_READY = 1, LR_OWNER_CLAIMED = 2, LR_OWNER_BOUND = 4, LR_OWNER_REBIND = 8 };

int lr_auth_init(void);  // before the first advertisement
void lr_auth_connected(void);
void lr_auth_disconnected(struct bt_conn *conn);
void lr_auth_bonded(struct bt_conn *conn);
void lr_auth_security(struct bt_conn *conn, bool encrypted);
void lr_auth_revoke(void);  // this link may do nothing more; it is cut in a few seconds if it does not go by itself
bool lr_auth_open(void);    // the phone has RESULT: this link may do everything
ssize_t lr_auth_write(struct bt_conn *conn, const struct bt_gatt_attr *attr, const void *buf, uint16_t len,
                      uint16_t offset, uint8_t flags);

/* LR_OWNER_*. READY: the owner is known and no erase is due, so it may advertise; CLAIMED: not UNBOUND; REBIND: by the
 * record, so bonds left over are an interrupted clear's */
uint8_t lr_owner_flags(void);
int lr_owner_forget(void);  // BOUND -> REBIND_PENDING, kept; -EAGAIN: an erase or a claim is going on. Never waits for it

/* The store thread's: lr_owner_load before the last boot's ring is written out (true: an erase is due, the ring goes);
 * lr_owner_settle till it is 0; lr_auth_run for what came by lr_store_auth(). The scratch is the store thread's read
 * buffer: no READ goes on while a message is awaited, and no message is awaited while an erase or a check uses it. */
bool lr_owner_load(void);
int lr_owner_settle(void);
void lr_auth_run(uint32_t round, uint32_t what);

/* lr_store.c */
#define LR_AUTH_SCRATCH 2048                       // at least, 8-aligned
struct lr_auth_msgs *lr_store_msgs(void);
int lr_store_auth(uint32_t round, uint32_t what);  // to the store thread; what: type | status << 8
void lr_store_opened(void);                        // RESULT confirmed: LIVE may be subscribed already
const struct bt_gatt_attr *lr_store_auth_attr(void);
int lr_store_blank(void);
int lr_store_forget_others(struct bt_conn *conn);  // every bond but this phone's: how many
/* transport.c */
void lr_owner_changed(void);  // advertise it
#else
#define lr_auth_open() true
#define lr_auth_init() 0
#define lr_auth_connected()
#define lr_auth_disconnected(conn)
#define lr_auth_bonded(conn)
#define lr_auth_security(conn, encrypted)
#define lr_auth_revoke()
#define lr_owner_forget() 0
#endif

/* The phone the recorder does business with, or NULL */
#define lr_auth_conn() (lr_auth_open() ? get_current_connection() : NULL)
#endif
