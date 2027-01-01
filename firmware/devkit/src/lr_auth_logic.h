#ifndef LR_AUTH_LOGIC_H
#define LR_AUTH_LOGIC_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* Who the recorder belongs to and who may use it (docs/PROTOCOLS.md 9.A-9.E, protocol version 2): a round's frames and
 * signatures, and the owner kept in the chip's own flash. Plain C: lr_auth.c has the Bluetooth, the clock and the
 * store; test/auth_check.c runs this against docs/test-vectors/tenant_cert_auth_v2.json and a power cut at every step.
 * The includer gives ocrypto_sha256() and ocrypto_ed25519_verify_ctx(), and these three: */
struct lr_owner;
int lr_auth_rand(void *d, uint32_t n);             /* cryptographic random bytes */
int lr_owner_save(const struct lr_owner *o);       /* kept over a power cut, whole or not at all */
int lr_owner_wipe(void);                           /* the whole recording flash erased, and read back as such */

enum { LR_AUTH_HELLO = 1, LR_AUTH_CHALLENGE, LR_AUTH_CERT_PROOF, LR_AUTH_READY, LR_AUTH_PROVE, LR_AUTH_RESULT, LR_AUTH_ERROR };
enum {  /* ERROR's status */
    LR_AUTH_VERSION = 1, LR_AUTH_BAD_FRAME, LR_AUTH_BAD_SIG = 5, LR_AUTH_PLAIN = 7, LR_AUTH_DENIED, LR_AUTH_BUSY,
    LR_AUTH_TIMEOUT, LR_AUTH_STORAGE, LR_AUTH_WIPE_FAILED,
};
enum { LR_UNBOUND, LR_BOUND, LR_REBIND, LR_WIPING, LR_UNKNOWN };  /* the first three are CHALLENGE's bean_state */

#define LR_AUTH_PIECE 14  /* bytes of a message in a frame, after its 6 B header */
#define LR_CERT 177
#define LR_CERT_SIGNED 113
#define LR_ANCHOR 64      /* tenant_id_hash, tenant_root_pub */
#define LR_TERM_S 3153600000ull

/* The owner's record, as it is kept. No record: never claimed (with a blank flash), or a firmware before this one.
 * LR_WIPING: the flash belongs to nobody until it is erased; anchor is already the new owner's. */
struct lr_owner {
    uint8_t version, state;     /* version 0: no record (the anchor is zeros, which no certificate has) */
    uint8_t anchor[LR_ANCHOR];
    uint8_t check[4];           /* SHA-256 of the above, its first bytes */
};

/* A round's messages. The cert and its hash stay as 03 brought them: 05 is checked against these. */
struct lr_auth_msgs {
    uint8_t cert[LR_CERT], sig[64];  /* CERT_PROOF; then PROVE_SECURE in sig */
    uint8_t challenge[34], ready[33], cert_hash[32];
    ocrypto_ed25519_ctx ctx;         /* a check's own working memory: ~900 B the store thread's stack need not have */
};

struct lr_auth {
    uint8_t type;          /* the message awaited (1, 3, 5), or the one being answered while busy */
    uint8_t have;          /* bytes of it so far */
    volatile bool busy;    /* it is whole: the answer is being made, nothing may come */
    volatile bool over;    /* failed, revoked or no link: nothing more is taken */
};

static inline void lr_auth_await(struct lr_auth *a, uint8_t type)
{
    a->type = type;
    a->have = 0;
    a->busy = false;
}

/* A frame written to AUTH, or to AUTH_SECURE (secure: the link is encrypted). 0 more to come, 1 the message is whole
 * (busy from here), or -status */
static inline int lr_auth_take(struct lr_auth *a, struct lr_auth_msgs *m, bool secure, const uint8_t *f, uint16_t len)
{
    uint16_t total = a->type == LR_AUTH_HELLO ? 1 : a->type == LR_AUTH_CERT_PROOF ? LR_CERT + 64 : 64;
    uint16_t n = total - a->have < LR_AUTH_PIECE ? total - a->have : LR_AUTH_PIECE;
    if (!a->busy && a->type == LR_AUTH_HELLO && len && f[0] != 2) {
        return -LR_AUTH_VERSION;
    }
    if (!a->busy && a->type == LR_AUTH_PROVE && !secure && len > 1 && f[0] == 2 && f[1] == LR_AUTH_PROVE) {
        return -LR_AUTH_PLAIN;
    }
    if (a->busy || secure != (a->type == LR_AUTH_PROVE) || len != 6 + n || f[0] != 2 || f[1] != a->type ||
        (f[2] | f[3] << 8) != a->have || (f[4] | f[5] << 8) != total) {
        return -LR_AUTH_BAD_FRAME;
    }
    if (a->type == LR_AUTH_HELLO) {  /* flags: none yet */
        if (f[6]) {
            return -LR_AUTH_BAD_FRAME;
        }
    } else {
        uint16_t cert = a->type == LR_AUTH_CERT_PROOF ? LR_CERT : 0;  /* the message's bytes before sig */
        for (uint16_t i = 0, at = a->have; i < n; i++, at++) {
            *(at < cert ? &m->cert[at] : &m->sig[at - cert]) = f[6 + i];
        }
    }
    a->have += n;
    a->busy = a->have == total;
    return a->busy;
}

/* A frame of a message to send: its length */
static inline uint16_t lr_auth_frame(uint8_t *f, uint8_t type, const uint8_t *body, uint8_t total, uint8_t at)
{
    uint8_t n = total - at < LR_AUTH_PIECE ? total - at : LR_AUTH_PIECE;
    memcpy(f, (uint8_t[]){2, type, at, 0, total, 0}, 6);
    memcpy(f + 6, body + at, n);
    return 6 + n;
}

/* A public key anyone could sign for, or one written two ways: y not under p (the sign bit aside) or of small order
 * (RFC 8032 5.1.7 lets a verifier take both, and libraries differ). One that is no point fails its signature. */
static inline bool lr_key_weak(const uint8_t *k)
{
    static const uint8_t order8[2][32] = {
        {0x26, 0xe8, 0x95, 0x8f, 0xc2, 0xb2, 0x27, 0xb0, 0x45, 0xc3, 0xf4, 0x89, 0xf2, 0xef, 0x98, 0xf0,
         0xd5, 0xdf, 0xac, 0x05, 0xd3, 0xc6, 0x33, 0x39, 0xb1, 0x38, 0x02, 0x88, 0x6d, 0x53, 0xfc, 0x05},
        {0xc7, 0x17, 0x6a, 0x70, 0x3d, 0x4d, 0xd8, 0x4f, 0xba, 0x3c, 0x0b, 0x76, 0x0d, 0x10, 0x67, 0x0f,
         0x2a, 0x20, 0x53, 0xfa, 0x2c, 0x39, 0xcc, 0xc6, 0x4e, 0xc7, 0xfd, 0x77, 0x92, 0xac, 0x03, 0x7a}};
    uint8_t y[32], low = 0, high = 0xff;
    memcpy(y, k, 32);
    y[31] &= 0x7f;
    for (int i = 1; i < 31; i++) {
        low |= y[i];
        high &= y[i];
    }
    return (!low && !y[31] && y[0] <= 1) ||                       /* 0: order 4; 1: order 1 */
           (high == 0xff && y[31] == 0x7f && y[0] >= 0xec) ||     /* p - 1: order 2; p and up: not canonical */
           !memcmp(y, order8[0], 32) || !memcmp(y, order8[1], 32);
}

static inline uint64_t lr_le64(const uint8_t *b)
{
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--) {
        v = v << 8 | b[i];
    }
    return v;
}

/* sig over label || CHALLENGE [|| READY] || H(cert), by the certificate's phone */
static inline bool lr_phone_signed(struct lr_auth_msgs *m, const char *label, bool ready)
{
    uint8_t s[9 + sizeof(m->challenge) + sizeof(m->ready) + sizeof(m->cert_hash)];
    size_t n = strlen(label);
    memcpy(s, label, n);
    memcpy(s + n, m->challenge, sizeof(m->challenge));
    n += sizeof(m->challenge);
    if (ready) {
        memcpy(s + n, m->ready, sizeof(m->ready));
        n += sizeof(m->ready);
    }
    memcpy(s + n, m->cert_hash, sizeof(m->cert_hash));
    return !ocrypto_ed25519_verify_ctx(&m->ctx, m->sig, s, n + sizeof(m->cert_hash), m->cert + 65);
}

/* HELLO's answer. 0 or ERROR's status, as the next two */
static inline int lr_auth_challenge(struct lr_auth_msgs *m, const struct lr_owner *o)
{
    m->challenge[0] = 1;  /* capabilities: version 2 */
    m->challenge[1] = o->state;
    return o->state > LR_REBIND ? LR_AUTH_BUSY : lr_auth_rand(m->challenge + 2, 32) ? LR_AUTH_STORAGE : 0;
}

/* CERT_PROOF's: a certificate its root signed, held by this phone, of the owner or (not bound) of anyone. There is no
 * clock to trust here, so its dates are checked for their term only: the phone checks them against its own. */
static inline int lr_auth_cert(struct lr_auth_msgs *m, const struct lr_owner *o)
{
    const uint8_t *c = m->cert;
    uint8_t s[8 + LR_CERT_SIGNED] = "LR2/CERT";
    uint64_t issued = lr_le64(c + 97);
    memcpy(s + 8, c, LR_CERT_SIGNED);
    ocrypto_sha256(m->cert_hash, c, LR_CERT);
    if (c[0] != 1 || issued > UINT64_MAX - LR_TERM_S || lr_le64(c + 105) != issued + LR_TERM_S ||
        lr_key_weak(c + 33) || lr_key_weak(c + 65) ||
        ocrypto_ed25519_verify_ctx(&m->ctx, c + LR_CERT_SIGNED, s, sizeof(s), c + 33) ||
        !lr_phone_signed(m, "LR2/PROOF", false)) {
        return LR_AUTH_BAD_SIG;
    }
    bool same = o->state != LR_UNBOUND && !memcmp(o->anchor, c + 1, LR_ANCHOR);
    if (o->state > LR_REBIND || (o->state == LR_BOUND && !same)) {
        return o->state > LR_REBIND ? LR_AUTH_BUSY : LR_AUTH_DENIED;
    }
    m->ready[0] = o->state == LR_REBIND && !same;  /* erase_required */
    return lr_auth_rand(m->ready + 1, 32) ? LR_AUTH_STORAGE : 0;
}

static inline int lr_auth_prove(struct lr_auth_msgs *m)
{
    return lr_phone_signed(m, "LR2/SEC", true) ? 0 : LR_AUTH_BAD_SIG;
}

static inline void lr_owner_check(const struct lr_owner *o, uint8_t check[4])
{
    uint8_t h[32];
    ocrypto_sha256(h, (const uint8_t *) o, offsetof(struct lr_owner, check));
    memcpy(check, h, 4);
}

static inline bool lr_owner_valid(const struct lr_owner *o)
{
    uint8_t check[4];
    lr_owner_check(o, check);
    return o->version == 1 && o->state >= LR_BOUND && o->state <= LR_WIPING && !memcmp(check, o->check, 4);
}

/* Kept first, in force after */
static inline int lr_owner_set(struct lr_owner *o, uint8_t state, const uint8_t *anchor)
{
    struct lr_owner n = {.version = 1, .state = state};
    memcpy(n.anchor, anchor, LR_ANCHOR);
    lr_owner_check(&n, n.check);
    if (lr_owner_save(&n)) {
        return LR_AUTH_STORAGE;
    }
    *o = n;
    return 0;
}

/* LR_WIPING to its end, from the start however far it got before. Any failure leaves the mark: nobody gets in. */
static inline int lr_owner_finish_wipe(struct lr_owner *o)
{
    return lr_owner_wipe() ? LR_AUTH_WIPE_FAILED : lr_owner_set(o, LR_BOUND, o->anchor);
}

/* A proven phone's certificate takes the recorder, or comes back to it: RESULT's outcome, or -status. erase as READY
 * said it, so what the person at the phone agreed to */
static inline int lr_owner_accept(struct lr_owner *o, const uint8_t *cert, bool erase)
{
    int was = o->state, err = 0;
    if (erase) {
        err = lr_owner_set(o, LR_WIPING, cert + 1);
        err = err ? err : lr_owner_finish_wipe(o);
    } else if (was != LR_BOUND) {
        err = lr_owner_set(o, LR_BOUND, cert + 1);
    }
    return err ? -err : erase ? 3 : was == LR_REBIND ? 2 : was == LR_UNBOUND;
}

/* The key's 10 s, or a phone's FORGET of all: the owner stays on record and so do the recordings */
static inline int lr_owner_unbind(struct lr_owner *o)
{
    return o->state == LR_BOUND ? lr_owner_set(o, LR_REBIND, o->anchor) : 0;
}

#endif
