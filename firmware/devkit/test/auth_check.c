// Host check of the tenant certificate handshake and the owner's record (src/lr_auth_logic.h, src/lr_auth.c), against the
// protocol's shared vectors (docs/test-vectors/tenant_cert_auth_v2.json: every case frame by frame, both ways) and on its
// own: bad frames, weak keys, every byte of every message changed, a wipe cut short at every step, NVS and flash that
// fail; then whole connections: what is open when, who may pair, a pairing undone, timeouts, the key's 10 s and a link
// lost at each point. Ed25519 and SHA-256 are OpenSSL's here, nrf_oberon's on the board.
//   d=$(mktemp -d) && mkdir -p $d/zephyr/{bluetooth,random,settings} && touch $d/ocrypto_{ed25519,sha256}.h $d/zephyr/kernel.h &&
//   touch $d/zephyr/bluetooth/{conn,gatt,hci}.h $d/zephyr/random/random.h $d/zephyr/settings/settings.h &&
//   cc -Wall -Wextra -Wno-unused-parameter -Werror -O1 -I$d -o $d/auth_check test/auth_check.c -lcrypto &&
//   python3 test/auth_vectors.py | $d/auth_check
#include <assert.h>
#include <openssl/evp.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>

#define MAX(a, b) ((a) > (b) ? (a) : (b))

static void ocrypto_sha256(uint8_t *r, const uint8_t *in, size_t n)
{
    assert(EVP_Digest(in, n, r, NULL, EVP_sha256(), NULL));
}

typedef struct { uint64_t b[112]; } ocrypto_ed25519_ctx;  // the board's is this big or so, and wiped over here as there
static int ocrypto_ed25519_verify_ctx(ocrypto_ed25519_ctx *ctx, const uint8_t *sig, const uint8_t *m, size_t n, const uint8_t *pk)
{
    EVP_PKEY *k = EVP_PKEY_new_raw_public_key(EVP_PKEY_ED25519, NULL, pk, 32);
    EVP_MD_CTX *c = EVP_MD_CTX_new();
    bool ok = k && EVP_DigestVerifyInit(c, NULL, NULL, NULL, k) == 1 && EVP_DigestVerify(c, sig, 64, m, n) == 1;
    EVP_MD_CTX_free(c);
    EVP_PKEY_free(k);
    memset(ctx, 0xA5, sizeof(*ctx));
    return ok ? 0 : -1;
}

// --- the Zephyr API src/lr_auth.c uses, on one thread: queued work and the store thread run when the test says so
#define CONFIG_LR_TENANT_AUTH 1
#define CONFIG_BT_SMP_MIN_ENC_KEY_SIZE 16
#define BUILD_ASSERT(x, ...) _Static_assert(x, #x)
#define TRANSPORT_H  // src/transport.h: the two it takes are here
#define K_MUTEX_DEFINE(name) bool name
#define K_SEM_DEFINE(name, ...) int name
#define K_WORK_DELAYABLE_DEFINE(name, fn) int64_t name = -1; static void (*const name##_fn)(struct k_work *) = fn
#define K_FOREVER -1
#define K_NO_WAIT 0
#define K_MSEC(x) (x)
#define K_SECONDS(x) ((x) * 1000)
#define CLAMP(v, lo, hi) ((v) < (lo) ? (lo) : (v) > (hi) ? (hi) : (v))
#define BT_GATT_PERM_READ 1
#define BT_GATT_PERM_WRITE 2
#define BT_GATT_PERM_READ_ENCRYPT 4
#define BT_GATT_PERM_WRITE_ENCRYPT 8
#define BT_GATT_PERM_READ_AUTHEN 16
#define BT_GATT_PERM_WRITE_AUTHEN 32
#define BT_GATT_PERM_READ_LESC 128
#define BT_GATT_PERM_WRITE_LESC 256
#define BT_HCI_ERR_REMOTE_USER_TERM_CONN 0x13
typedef long atomic_val_t;
struct k_work;
enum bt_security_err { BT_SECURITY_ERR_SUCCESS, BT_SECURITY_ERR_PAIR_NOT_ALLOWED = 6 };
enum { BT_SECURITY_L1 = 1, BT_SECURITY_L2 };
struct bt_conn { int security; uint8_t key; };
struct bt_conn_pairing_feat { uint8_t max_enc_key_size; };
typedef struct { int x; } bt_addr_le_t;
struct bt_gatt_attr {
    ssize_t (*write)(struct bt_conn *, const struct bt_gatt_attr *, const void *, uint16_t, uint16_t, uint8_t);
    void *user_data;
    uint16_t perm;
};
struct bt_gatt_indicate_params {
    const struct bt_gatt_attr *attr;
    void (*func)(struct bt_conn *, struct bt_gatt_indicate_params *, uint8_t);
    const void *data;
    uint16_t len;
};
struct bt_gatt_authorization_cb { bool (*read_authorize)(struct bt_conn *, const struct bt_gatt_attr *),
                                       (*write_authorize)(struct bt_conn *, const struct bt_gatt_attr *); };
struct bt_conn_auth_cb { enum bt_security_err (*pairing_accept)(struct bt_conn *, const struct bt_conn_pairing_feat *); };
typedef ssize_t (*settings_read_cb)(void *arg, void *data, size_t len);

static int64_t now_ms;
static struct bt_conn phone;
static bool linked;
static int link_gen, refs;
static int drops, unpairs, others_gone;
static int64_t k_uptime_get(void) { return now_ms; }
static unsigned int irq_lock(void) { return 0; }
static void irq_unlock(unsigned int k) {}
static int k_mutex_lock(bool *m, int t) { return *m ? assert(t == K_NO_WAIT), -16 : (*m = true, 0); }
static void k_mutex_unlock(bool *m) { *m = false; }
static void k_sem_reset(int *s) { *s = 0; }
static void k_sem_give(int *s) { *s = 1; }
static int k_sem_take(int *s, int t) { return *s ? *s = 0, 0 : (now_ms += t, -11); }
static void k_work_reschedule(int64_t *w, int64_t ms) { *w = now_ms + ms; }
static void k_work_cancel_delayable(int64_t *w) { *w = -1; }
static struct bt_conn *get_current_connection(void) { return linked ? &phone : NULL; }
static struct bt_conn *lr_conn_ref(atomic_val_t *gen) { return *gen = link_gen, refs += linked, get_current_connection(); }
static void bt_conn_unref(struct bt_conn *c) { refs--; }
static int bt_conn_get_security(struct bt_conn *c) { return c->security; }
static uint8_t bt_conn_enc_key_size(struct bt_conn *c) { return c->security >= BT_SECURITY_L2 ? c->key : 0; }
static const bt_addr_le_t *bt_conn_get_dst(struct bt_conn *c) { static bt_addr_le_t a; return &a; }
static int bt_conn_disconnect(struct bt_conn *c, int why) { drops += linked; return 0; }  // disconnected() comes later
static uint8_t lr_bt_id(void) { return 0; }
static int bt_unpair(uint8_t id, const bt_addr_le_t *a) { unpairs++; return 0; }
static int sys_csrand_get(void *d, size_t n);
static int settings_subsys_init(void) { return 0; }
static int settings_save_one(const char *key, const void *d, size_t n);
static int settings_load_subtree_direct(const char *key, int (*cb)(const char *, size_t, settings_read_cb, void *, void *), void *p);
static int bt_gatt_indicate(struct bt_conn *c, struct bt_gatt_indicate_params *p);
static const struct bt_gatt_authorization_cb *gate;
static const struct bt_conn_auth_cb *pairing_gate;
static int bt_gatt_authorization_cb_register(const struct bt_gatt_authorization_cb *cb) { gate = cb; return 0; }
static int bt_conn_auth_cb_register(const struct bt_conn_auth_cb *cb) { pairing_gate = cb; return 0; }
#define open link_open  // not the libc's
#define send send_message
#include "../src/lr_auth.c"

void lr_log(uint8_t code, uint8_t x, uint32_t a, uint32_t b) {}

// --- the board: NVS, the recording flash, power
static struct lr_owner nvs;
static bool nvs_any, flash_blank;
static int steps_left = -1;  // the power goes at this step (a save begun or done, a wipe begun, half way or done); -1: never
static int fail_save, fail_wipe;
static bool dead;
static const uint8_t *nonce;  // what the next lr_auth_rand gives (a vector's), else counted up

static bool cut(void)
{
    dead = dead || !steps_left;
    steps_left -= steps_left > 0;
    return dead;
}

static int sys_csrand_get(void *d, size_t n)
{
    static uint8_t count;
    assert(n == 32);
    if (nonce) {
        memcpy(d, nonce, n);
    } else {
        memset(d, ++count, n);
    }
    return 0;
}

static int settings_save_one(const char *key, const void *d, size_t n)
{
    const struct lr_owner *o = d;
    assert(!strcmp(key, "lr/owner") && n == sizeof(*o));
    if (cut() || (fail_save && !--fail_save)) {
        return -5;
    }
    if (o->state == LR_BOUND && nvs_any && nvs.state == LR_WIPING) {
        assert(flash_blank);  // never the new owner's before the old one's recordings are gone
    }
    nvs = *o;
    nvs_any = true;
    return cut() ? -5 : 0;
}

static void (*during_wipe)(void);
int lr_owner_wipe(void)
{
    assert(nvs_any && nvs.state == LR_WIPING);  // the mark is down before the first block goes
    if (during_wipe) {
        during_wipe();
    }
    if (cut() || (fail_wipe && !--fail_wipe)) {
        return -5;
    }
    flash_blank = true;
    return cut() ? -5 : 0;
}

static ssize_t nvs_read(void *arg, void *d, size_t n) { memcpy(d, &nvs, n); return n; }
static int load_err;
static int settings_load_subtree_direct(const char *key, int (*cb)(const char *, size_t, settings_read_cb, void *, void *), void *p)
{
    assert(!strcmp(key, "lr/owner"));
    return load_err ? load_err : nvs_any ? cb("", sizeof(nvs), nvs_read, NULL, p) : 0;
}
int lr_store_blank(void) { return !flash_blank; }
static int changed;
void lr_owner_changed(void) { assert(!refs); changed++; }  // advertising needs the link's object back

// a boot, up to whose it is: an erase due is left for lr_owner_settle()
static struct lr_owner boot(void)
{
    dead = false;
    steps_left = -1;
    owner = (struct lr_owner){.state = LR_UNKNOWN};
    bool due = lr_owner_load();
    assert(due == (owner.state == LR_WIPING));
    if (!due) {
        assert(!lr_owner_settle());
    }
    return owner;
}

static struct lr_auth_msgs m;
struct lr_auth_msgs *lr_store_msgs(void) { return &m; }

static int put(uint8_t type, const uint8_t *body, int total)
{
    int got = 0;
    for (int at = 0; at < total && got >= 0; at += 14) {
        uint8_t f[20];
        got = lr_auth_take(&rx, &m, type == 5, f, lr_auth_frame(f, type, body, total, at));
    }
    return got;
}

// --- the vectors, as test/auth_vectors.py writes them: a case a line of words
static int unhex(const char *s, uint8_t *b)
{
    int n = 0;
    for (; s[0] && s[1]; s += 2, n++) {
        unsigned v;
        assert(sscanf(s, "%2x", &v) == 1);
        b[n] = v;
    }
    return n;
}

static struct lr_owner who(int state, const uint8_t *anchor, int n)
{
    struct lr_owner o = {0};
    nvs_any = false;
    flash_blank = false;
    if (n) {
        assert(n == LR_ANCHOR && !lr_owner_set(&o, state, anchor));
    } else {
        o.state = state;
    }
    return o;
}

static uint8_t certs[4][LR_CERT], prove05[64], challenge02[34], ready04[33], proof[64];  // a claim's, for the checks below

static uint8_t bad_certs[4][LR_CERT];  // the vectors' invalid_certificates
static int n_bad;

static int vectors(void)
{
    static char line[16384];
    int cases = 0;
    char name[64], anchor_hex[200], after_hex[200];
    int state, status, failed, outcome, state_after, pairing, business, erase, wiped;
    while (fgets(line, sizeof(line), stdin)) {
        char hex[1024];
        int k;
        if (sscanf(line, "cert %d %1023s", &k, hex) == 2) {
            assert(unhex(hex, certs[k]) == LR_CERT);
            continue;
        }
        if (sscanf(line, "bad %1023s", hex) == 1) {
            assert(n_bad < 4 && unhex(hex, bad_certs[n_bad++]) == LR_CERT);
            continue;
        }
        uint8_t anchor[64], after[64];
        assert(sscanf(line, "case %63s %d %199s %d %d %d %d %199s %d %d %d %d", name, &state, anchor_hex, &status, &failed,
                      &outcome, &state_after, after_hex, &pairing, &business, &erase, &wiped) == 12);
        int an = anchor_hex[0] == '-' ? 0 : unhex(anchor_hex, anchor), bn = after_hex[0] == '-' ? 0 : unhex(after_hex, after);
        struct lr_owner o = who(state, anchor, an);
        int got_status = 0, got_failed = 0, got_outcome = -1;
        bool may_pair = false, erases = false;
        rx = (struct lr_auth){.type = LR_AUTH_HELLO};
        const uint8_t *out = NULL;  // the message the board says now
        uint8_t say[2];
        flash_blank = false;
        uint8_t body[241];
        // messages: "type body frame frame ..." each on a line, then "end"; board's (2, 4, 6, 7) are checked, the phone's put in
        static char next[16384];
        uint8_t nonces[2][32];
        // the board's nonces first: they are needed before its messages come
        assert(fgets(next, sizeof(next), stdin) && sscanf(next, "nonces %1023s", hex) == 1);
        unhex(hex, nonces[0]);
        nonce = nonces[0];
        while (fgets(next, sizeof(next), stdin) && strncmp(next, "end", 3)) {
            char *w = strtok(next, " \n");
            int type = atoi(w), total = unhex(strtok(NULL, " \n"), body), at = 0, got = 0;
            for (; (w = strtok(NULL, " \n")); at += 14) {
                uint8_t want[20], f[20];
                int n = unhex(w, want);
                assert(n == lr_auth_frame(f, type, type & 1 && type != 7 ? body : out, total, at) && !memcmp(f, want, n));
                if (type & 1 && type != 7) {
                    got = lr_auth_take(&rx, &m, type == 5, want, n);
                }
            }
            assert(at >= total);
            if (!(type & 1) || type == 7) {
                out = NULL;
                continue;
            }
            assert(got == 1 && rx.busy);
            int err = 0;
            if (type == 1) {
                err = lr_auth_challenge(&m, &o);
                nonce = nonces[1];
                lr_auth_await(&rx, 3);
                out = m.challenge;
                if (!strcmp(name, "first_phone")) memcpy(challenge02, m.challenge, 34);
            } else if (type == 3) {
                err = lr_auth_cert(&m, &o);
                lr_auth_await(&rx, 5);
                out = m.ready;
                may_pair = !err;
                erases = !err && m.ready[0];
                if (!strcmp(name, "first_phone")) memcpy(ready04, m.ready, 33), memcpy(proof, m.sig, 64);
            } else {
                err = lr_auth_prove(&m);
                if (!strcmp(name, "first_phone")) memcpy(prove05, m.sig, 64);
                if (!err) {
                    got_outcome = lr_owner_accept(&o, m.cert, m.ready[0]);
                    assert(got_outcome >= 0);
                    say[0] = 0, say[1] = got_outcome;
                    out = say;
                }
            }
            if (err) {
                got_status = err, got_failed = type;
                say[0] = err, say[1] = type;
                out = say;
            }
        }
        nonce = NULL;
        bool let_in = got_outcome >= 0;
        assert(got_status == status && got_failed == failed && got_outcome == outcome);
        assert(o.state == state_after && (!bn || !memcmp(o.anchor, after, 64)) && (bn || !o.version));
        assert(may_pair == pairing && let_in == business && erases == erase && flash_blank == wiped);
        assert(!let_in || (nvs_any && !memcmp(&nvs, &o, sizeof(o)) && lr_owner_valid(&nvs)));
        printf("  %-14s status %2d failed_type %d outcome %2d, state %d -> %d%s\n", name, status, failed, outcome, state,
               o.state, flash_blank ? ", erased" : "");
        cases++;
    }
    return cases;
}

// a claim replayed from the vectors' first_phone, up to a message of it
static void replay(int upto)
{
    rx = (struct lr_auth){.type = LR_AUTH_HELLO};
    assert(put(1, (uint8_t[]){0}, 1) == 1);
    memcpy(m.challenge, challenge02, 34);
    lr_auth_await(&rx, 3);
    if (upto > 1) {
        uint8_t b[241];
        memcpy(b, certs[0], LR_CERT);
        memcpy(b + LR_CERT, proof, 64);
        assert(put(3, b, 241) == 1);
        struct lr_owner blank = {0};
        assert(!lr_auth_cert(&m, &blank));
        memcpy(m.ready, ready04, 33);
        lr_auth_await(&rx, 5);
    }
}

static void frames(void)
{
    uint8_t f[20] = {0}, b[241] = {0};
    // HELLO
    rx = (struct lr_auth){.type = LR_AUTH_HELLO};
    assert(lr_auth_take(&rx, &m, false, (uint8_t[]){1, 1, 0, 0, 1, 0, 0}, 7) == -LR_AUTH_VERSION);
    assert(lr_auth_take(&rx, &m, false, (uint8_t[]){2, 1, 0, 0, 1, 0, 1}, 7) == -LR_AUTH_BAD_FRAME);   // a flag
    assert(lr_auth_take(&rx, &m, false, (uint8_t[]){2, 1, 0, 0, 1, 0}, 6) == -LR_AUTH_BAD_FRAME);      // empty
    assert(lr_auth_take(&rx, &m, false, (uint8_t[]){2, 1, 0, 0, 1, 0, 0, 0}, 8) == -LR_AUTH_BAD_FRAME);  // longer
    assert(lr_auth_take(&rx, &m, true, (uint8_t[]){2, 1, 0, 0, 1, 0, 0}, 7) == -LR_AUTH_BAD_FRAME);    // on AUTH_SECURE
    assert(lr_auth_take(&rx, &m, false, f, 0) == -LR_AUTH_BAD_FRAME);
    assert(lr_auth_take(&rx, &m, false, f, lr_auth_frame(f, 3, b, 241, 0)) == -LR_AUTH_BAD_FRAME);      // out of turn
    assert(lr_auth_take(&rx, &m, false, (uint8_t[]){2, 1, 0, 0, 1, 0, 0}, 7) == 1 && rx.busy);
    assert(lr_auth_take(&rx, &m, false, (uint8_t[]){2, 1, 0, 0, 1, 0, 0}, 7) == -LR_AUTH_BAD_FRAME);   // while answered
    // CERT_PROOF: the same piece twice, one left out, another total, version or type midway
    for (int i = 0; i < 5; i++) {
        lr_auth_await(&rx, 3);
        assert(!lr_auth_take(&rx, &m, false, f, lr_auth_frame(f, 3, b, 241, 0)) && rx.have == 14);
        int n = lr_auth_frame(f, 3, b, 241, i == 0 ? 0 : i == 1 ? 28 : 14);
        f[4] += i == 2, f[0] -= i == 3, f[1] += i == 4;
        assert(lr_auth_take(&rx, &m, false, f, n) == -LR_AUTH_BAD_FRAME);
    }
    // its last piece is 3 B: nothing past the message's end
    lr_auth_await(&rx, 3);
    assert(put(3, b, 241) == 1 && rx.have == 241);
    // PROVE_SECURE on the plain characteristic
    lr_auth_await(&rx, 5);
    assert(lr_auth_take(&rx, &m, false, f, lr_auth_frame(f, 5, b, 64, 0)) == -LR_AUTH_PLAIN);
    assert(put(5, b, 64) == 1);
}

// m.cert's proof by the vectors' test phone A1 (9.E: its seed is public, never a real key), whatever the certificate says
static void prove_cert(void)
{
    uint8_t seed[32], s[9 + 34 + 32] = "LR2/PROOF";
    size_t n = 64;
    ocrypto_sha256(seed, (const uint8_t *) "LR2/test/phone/A1", 17);
    memcpy(s + 9, m.challenge, 34);
    ocrypto_sha256(s + 43, m.cert, LR_CERT);
    EVP_PKEY *k = EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, NULL, seed, 32);
    EVP_MD_CTX *c = EVP_MD_CTX_new();
    assert(k && EVP_DigestSignInit(c, NULL, NULL, NULL, k) == 1 && EVP_DigestSign(c, m.sig, &n, s, sizeof(s)) == 1);
    EVP_MD_CTX_free(c);
    EVP_PKEY_free(k);
}

static EVP_PKEY *test_key(const char *who)  // 9.E: seeds anyone can make
{
    uint8_t seed[32];
    ocrypto_sha256(seed, (const uint8_t *) who, strlen(who));
    return EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, NULL, seed, 32);
}
static void root_signs(uint8_t *cert)  // tenant A's
{
    uint8_t s[8 + LR_CERT_SIGNED] = "LR2/CERT";
    size_t sl = 64;
    memcpy(s + 8, cert, LR_CERT_SIGNED);
    EVP_PKEY *k = test_key("LR2/test/root/A");
    EVP_MD_CTX *c = EVP_MD_CTX_new();
    assert(EVP_DigestSignInit(c, NULL, NULL, NULL, k) == 1 && EVP_DigestSign(c, cert + LR_CERT_SIGNED, &sl, s, sizeof(s)) == 1);
    EVP_MD_CTX_free(c);
    EVP_PKEY_free(k);
}

static void signatures(void)
{
    struct lr_owner blank = {0};
    replay(5);
    memcpy(m.sig, prove05, 64);
    assert(!lr_auth_prove(&m));
    uint8_t *parts[] = {m.sig, m.challenge, m.ready, m.cert_hash, m.cert + 65};
    int sizes[] = {64, 34, 33, 32, 32};
    for (int p = 0; p < 5; p++) {
        for (int i = 0; i < sizes[p]; i++) {
            parts[p][i] ^= 1;
            assert(lr_auth_prove(&m) == LR_AUTH_BAD_SIG);
            parts[p][i] ^= 1;
        }
    }
    replay(1);
    memcpy(m.cert, certs[0], LR_CERT);
    memcpy(m.sig, proof, 64);
    for (int i = 0; i < LR_CERT + 64 + 34; i++) {  // the certificate, the proof, the challenge
        uint8_t *b = (uint8_t *) &m + i;
        *b ^= 1;
        assert(lr_auth_cert(&m, &blank) == LR_AUTH_BAD_SIG);
        *b ^= 1;
    }
    assert(!lr_auth_cert(&m, &blank));
    // the same with the proof right each time: the root's signature alone has to find it
    prove_cert();
    assert(!lr_auth_cert(&m, &blank));
    for (int i = 0; i < LR_CERT; i++) {
        m.cert[i] ^= 1;
        prove_cert();
        assert(lr_auth_cert(&m, &blank) == LR_AUTH_BAD_SIG);
        m.cert[i] ^= 1;
    }
    for (int i = 0; i < n_bad; i++) {
        memcpy(m.cert, bad_certs[i], LR_CERT);
        prove_cert();
        assert(lr_auth_cert(&m, &blank) == LR_AUTH_BAD_SIG);
    }
    // signed by its own root, and still no certificate: another version, not 100 years, an end past 2^64
    for (int i = 0; i < 5; i++) {
        uint64_t from = i == 4 ? UINT64_MAX - LR_TERM_S + 1 : lr_le64(certs[0] + 97);
        uint64_t to = from + LR_TERM_S + (i == 2 ? 1 : i == 3 ? -1 : 0);
        memcpy(m.cert, certs[0], LR_CERT);
        m.cert[0] = i == 1 ? 2 : 1;
        for (int b = 0; b < 8; b++) {
            m.cert[97 + b] = from >> 8 * b, m.cert[105 + b] = to >> 8 * b;
        }
        root_signs(m.cert);
        prove_cert();
        assert(lr_auth_cert(&m, &blank) == (i ? LR_AUTH_BAD_SIG : 0));
    }
    // a root of order 1 "signs" anything: the signature holds, the key is refused
    uint8_t s[8 + LR_CERT_SIGNED] = "LR2/CERT";
    memcpy(m.cert, certs[0], LR_CERT);
    memset(m.cert + 33, 0, 32), m.cert[33] = 1;
    memset(m.cert + 113, 0, 64), m.cert[113] = 1;
    memcpy(s + 8, m.cert, LR_CERT_SIGNED);
    assert(!ocrypto_ed25519_verify_ctx(&m.ctx, m.cert + 113, s, sizeof(s), m.cert + 33));
    prove_cert();
    assert(lr_auth_cert(&m, &blank) == LR_AUTH_BAD_SIG);
    // keys of order 1, 2, 4 and 8, and the same points and others not canonical, either sign
    uint8_t k[32];
    for (int i = 0; i < 2; i++) {
        uint8_t sign = i << 7;
        memset(k, 0, 32), k[31] = sign;
        assert(lr_key_weak(k)), k[0] = 1, assert(lr_key_weak(k)), k[0] = 2, assert(!lr_key_weak(k));
        memset(k, 0xff, 32), k[31] = 0x7f | sign;
        for (int y = 0xeb; y < 0x100; y++) {
            k[0] = y;
            assert(lr_key_weak(k) == (y > 0xeb));
        }
        unhex("26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05", k), k[31] |= sign;
        assert(lr_key_weak(k));
        unhex("c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a", k), k[31] |= sign;
        assert(lr_key_weak(k));
    }
    for (int i = 0; i < 4; i++) {
        assert(!lr_key_weak(certs[i] + 33) && !lr_key_weak(certs[i] + 65));
    }
}

// certs: 0 tenant A phone 1, 1 tenant A phone 2, 2 tenant B, 3 tenant A with another root
static void owners(void)
{
    struct lr_owner o;
    nvs_any = false, flash_blank = true;
    o = boot();
    assert(o.state == LR_UNBOUND && !lr_owner_unbind(&o) && !nvs_any);           // the key on one never claimed
    assert(lr_owner_accept(&o, certs[0] + 0, false) == 1 && o.state == LR_BOUND);
    flash_blank = false;  // it records
    assert(lr_owner_accept(&o, certs[1], false) == 0);                          // another phone of the same tenant
    // the key's 10 s, twice, a boot between: the owner and the recordings stay
    assert(!lr_owner_unbind(&o) && o.state == LR_REBIND && nvs.state == LR_REBIND);
    o = boot();
    assert(!lr_owner_unbind(&o) && o.state == LR_REBIND && !memcmp(o.anchor, certs[0] + 1, 64) && !flash_blank);
    assert(lr_owner_accept(&o, certs[1], false) == 2 && o.state == LR_BOUND && !flash_blank);
    // the key's press not kept: still bound (the board tries again)
    fail_save = 1;
    assert(lr_owner_unbind(&o) == LR_AUTH_STORAGE && o.state == LR_BOUND && nvs.state == LR_BOUND);

    // another tenant, the power cut at every step of the claim: after the boot either nothing has changed or the erase
    // is taken up again, and the recordings are never the new owner's nor lost to the old one without the mark
    int cuts = 0;
    for (;; cuts++) {
        o = who(LR_REBIND, certs[0] + 1, 64);
        steps_left = cuts;
        int got = lr_owner_accept(&o, certs[2], true);
        bool survived = !dead;
        assert(survived == (got == 3));
        o = boot();
        if (o.state == LR_REBIND) {
            assert(!memcmp(o.anchor, certs[0] + 1, 64) && !flash_blank);
        } else if (o.state == LR_WIPING) {
            uint8_t c[241] = {0};
            memcpy(m.cert, c, LR_CERT);
            assert(lr_auth_challenge(&m, &o) == LR_AUTH_BUSY);  // nobody gets in meanwhile
            flash_blank = false;                                // however far the erase got
            fail_wipe = 1;
            assert(lr_owner_finish_wipe(&o) == LR_AUTH_WIPE_FAILED && o.state == LR_WIPING && nvs.state == LR_WIPING);
            fail_save = 1;
            assert(lr_owner_finish_wipe(&o) == LR_AUTH_STORAGE && o.state == LR_WIPING && nvs.state == LR_WIPING);
            flash_blank = false;
            assert(!lr_owner_finish_wipe(&o) && flash_blank);
        }
        if (o.state == LR_BOUND) {
            assert(!memcmp(o.anchor, certs[2] + 1, 64) && flash_blank);
        }
        if (survived) {
            break;
        }
    }
    assert(cuts == 6);
    // NVS refuses the mark: nothing erased; the erase fails: the mark stays
    o = who(LR_REBIND, certs[0] + 1, 64);
    fail_save = 1;
    assert(lr_owner_accept(&o, certs[2], true) == -LR_AUTH_STORAGE && o.state == LR_REBIND && !flash_blank);
    fail_wipe = 1;
    assert(lr_owner_accept(&o, certs[2], true) == -LR_AUTH_WIPE_FAILED && o.state == LR_WIPING);
    // something on the flash and no record (an older firmware's, or the record lost): anyone's claim erases it first
    nvs_any = false, flash_blank = false;
    o = boot();
    nonce = NULL;
    memcpy(m.challenge, challenge02, 34);
    memcpy(m.cert, certs[0], LR_CERT);
    memcpy(m.sig, proof, 64);
    assert(o.state == LR_REBIND && !lr_auth_cert(&m, &o) && m.ready[0] == 1);
    assert(!lr_owner_unbind(&o) && !nvs_any);
    // a record with a bit off is none
    o = who(LR_BOUND, certs[0] + 1, 64);
    for (size_t i = 0; i < sizeof(o); i++) {
        ((uint8_t *) &o)[i] ^= 4;
        assert(!lr_owner_valid(&o));
        ((uint8_t *) &o)[i] ^= 4;
    }
    assert(lr_owner_valid(&o) && sizeof(o) == 70);
}

// --- whole connections
static struct { uint32_t round, what; } jobs[8];  // the store thread's queue
static int n_jobs, opens;
int lr_store_auth(uint32_t round, uint32_t what)
{
    assert(n_jobs < 8);
    jobs[n_jobs].round = round, jobs[n_jobs++].what = what;
    return 0;
}
void lr_store_opened(void) { assert(lr_auth_conn()); opens++; }
int lr_store_forget_others(struct bt_conn *c) { assert(!flash_blank && owner.state == LR_REBIND); return others_gone++; }

static const struct bt_gatt_attr auth_attr = {lr_auth_write, NULL, BT_GATT_PERM_WRITE},
    secure_attr = {lr_auth_write, "secure", BT_GATT_PERM_WRITE_ENCRYPT | BT_GATT_PERM_WRITE_LESC},
    time_attr = {NULL, NULL, BT_GATT_PERM_READ_ENCRYPT | BT_GATT_PERM_WRITE_ENCRYPT},
    ccc_attr = {NULL, NULL, BT_GATT_PERM_READ | BT_GATT_PERM_WRITE_ENCRYPT},
    find_attr = {NULL, NULL, BT_GATT_PERM_READ | BT_GATT_PERM_WRITE};
const struct bt_gatt_attr *lr_store_auth_attr(void) { return &auth_attr; }

static uint8_t got[64];  // the last message the board sent, whole
static int got_type, got_len;
static bool deaf, unsubscribed;  // no confirm comes; no indications taken
static int at_result = -1;       // as RESULT goes out: 0 the encryption goes, 1 it goes and the stack says so, 2 revoked,
                                 // 3 the pairing is told of only now
static int bt_gatt_indicate(struct bt_conn *c, struct bt_gatt_indicate_params *p)
{
    const uint8_t *f = p->data;
    if (unsubscribed || !linked) {
        return -22;
    }
    assert(p->attr == &auth_attr && p->len > 6 && p->len <= 20 && f[0] == 2 && !f[3] && !f[5]);
    assert(f[2] == (f[2] ? got_len : 0));
    memcpy(got + f[2], f + 6, p->len - 6);
    got_type = f[1], got_len = f[2] + p->len - 6;
    if (!deaf) {
        assert(got_type != LR_AUTH_RESULT || (!lr_auth_conn() && c->security >= BT_SECURITY_L2 && c->key == 16));
        if (got_type == LR_AUTH_RESULT && at_result >= 0) {
            c->security = at_result == 3 ? lr_auth_bonded(c), BT_SECURITY_L2 : at_result < 2 ? BT_SECURITY_L1 : BT_SECURITY_L2;
            if (at_result == 1) {
                lr_auth_security(c, false);
            } else if (at_result == 2) {
                lr_auth_revoke();
            }
        }
        p->func(c, p, 0);
    }
    return 0;
}

static void run_store(void)
{
    static bool busy;  // one thread: what comes in the middle of an erase waits for its end
    while (n_jobs && !busy) {
        uint32_t r = jobs[0].round, what = jobs[0].what;
        memmove(jobs, jobs + 1, sizeof(jobs[0]) * --n_jobs);
        busy = true;
        lr_auth_run(r, what);
        busy = false;
    }
}

static void pass(int64_t ms)  // time goes by: the work due in it runs
{
    for (int64_t end = now_ms + ms; now_ms < end;) {
        bool due = late_work >= 0 && late_work <= end;
        now_ms = due ? MAX(now_ms, late_work) : end;
        if (due) {
            late_work = -1;
            late_work_fn(NULL);
        }
        run_store();
    }
}

static bool find_unauth_blocked(void)
{
    bool encrypted = phone.security >= BT_SECURITY_L2 && lr_auth_open();
    return !encrypted && (lr_owner_flags() & (LR_OWNER_BOUND | LR_OWNER_CLAIMED));
}

static bool business(void)
{
    bool all = lr_auth_conn();
    assert(gate->read_authorize(&phone, &time_attr) == all && gate->write_authorize(&phone, &time_attr) == all);
    assert(gate->write_authorize(&phone, &ccc_attr) == all && gate->read_authorize(&phone, &ccc_attr));
    assert(gate->write_authorize(&phone, &find_attr) && gate->read_authorize(&phone, &find_attr));
    assert(gate->write_authorize(&phone, &auth_attr) && gate->write_authorize(&phone, &secure_attr));
    return all;
}
static bool may_pair_now(void)
{
    for (int k = 7; k < 16; k++) {  // a key made short by someone in between
        assert(pairing_gate->pairing_accept(&phone, &(struct bt_conn_pairing_feat){k}));
    }
    return !pairing_gate->pairing_accept(&phone, &(struct bt_conn_pairing_feat){16});
}

static void link_up(int security)
{
    linked = true, phone.security = security, phone.key = 16, got_type = 0;
    drops = unpairs = others_gone = 0;
    lr_auth_connected();
    link_gen++;  // after, as transport.c does
    assert(!business() && !may_pair_now());  // encrypted from a bond or not
}
static void link_down(void)
{
    lr_auth_disconnected(&phone);
    linked = false;
    assert(!refs || owner.state == LR_WIPING);
    assert(!lr_auth_conn() && !may_pair_now());
}

static const char *const phones[] = {"LR2/test/phone/A1", "LR2/test/phone/A2", "LR2/test/phone/B1", "LR2/test/phone/A1"};
static uint8_t said[34 + 33];  // CHALLENGE, READY as the phone got them

static void phone_signs(int who, const char *label, int n_said, uint8_t *sig)
{
    uint8_t s[128];
    size_t n = strlen(label), sl = 64;
    memcpy(s, label, n);
    memcpy(s + n, said, n_said);
    ocrypto_sha256(s + n + n_said, certs[who], LR_CERT);
    EVP_PKEY *k = test_key(phones[who]);
    EVP_MD_CTX *c = EVP_MD_CTX_new();
    assert(EVP_DigestSignInit(c, NULL, NULL, NULL, k) == 1 && EVP_DigestSign(c, sig, &sl, s, n + n_said + 32) == 1);
    EVP_MD_CTX_free(c);
    EVP_PKEY_free(k);
}

static void writes(const struct bt_gatt_attr *attr, uint8_t type, const uint8_t *body, int from, int to, int total)
{
    for (int at = from; at < to; at += 14) {
        uint8_t f[20];
        uint16_t n = lr_auth_frame(f, type, body, total, at);
        assert(lr_auth_write(&phone, attr, f, n, 0, 0) == n);
    }
}

static void hello(void)
{
    writes(&auth_attr, 1, (uint8_t[]){0}, 0, 1, 1);
    run_store();
    assert(got_type == LR_AUTH_CHALLENGE && got_len == 34 && !may_pair_now() && !business());
    memcpy(said, got, 34);
}
static void prove_phone(int who)  // up to READY or an ERROR
{
    uint8_t b[241];
    memcpy(b, certs[who], LR_CERT);
    phone_signs(who, "LR2/PROOF", 34, b + LR_CERT);
    writes(&auth_attr, 3, b, 0, 241, 241);
    assert(!may_pair_now());
    run_store();
    if (got_type == LR_AUTH_READY) {
        assert(got_len == 33 && may_pair_now() && !business());
        memcpy(said + 34, got, 33);
    }
}
static void pair(void)
{
    assert(may_pair_now());
    phone.security = BT_SECURITY_L2;
    lr_auth_bonded(&phone);
    assert(!business());
}
static void secure(int who)
{
    uint8_t sig[64];
    phone_signs(who, "LR2/SEC", 67, sig);
    writes(&secure_attr, 5, sig, 0, 64, 64);
    assert(!business());
    run_store();
}
static bool refused(int status, int type) { return got_type == LR_AUTH_ERROR && got[0] == status && got[1] == type && !business(); }
static void let_in(int who, bool pairs, int outcome)
{
    link_up(pairs ? BT_SECURITY_L1 : BT_SECURITY_L2);
    hello();
    prove_phone(who);
    assert(got_type == LR_AUTH_READY && got[0] == (outcome == 3));
    if (pairs) {
        pair();
    }
    int was = opens;
    secure(who);
    assert(got_type == LR_AUTH_RESULT && !got[0] && got[1] == outcome && business() && opens == was + 1);
    assert(!drops && !unpairs && others_gone == (outcome == 3) && !bonded && owner.state == LR_BOUND && !memcmp(owner.anchor, certs[who] + 1, 64));
}

static void key_and_link_end(void)  // in the middle of the erase
{
    assert(lr_owner_forget() == -EAGAIN && owner.state == LR_WIPING && !(lr_owner_flags() & (LR_OWNER_READY | LR_OWNER_BOUND)));
    assert(!lr_auth_open() && (lr_owner_flags() & (LR_OWNER_BOUND | LR_OWNER_CLAIMED)) && find_unauth_blocked());
    pass(300000);  // no timeout cuts it
    assert(!drops);
    link_down();
}

static void encryption_lost(void)
{
    phone.security = BT_SECURITY_L1;
    lr_auth_security(&phone, false);
    assert(drops == 1 && committed);
}

static void links(void)
{
    nvs_any = false, flash_blank = true, nonce = NULL;
    assert(!lr_auth_init());
    boot();
    assert(lr_owner_flags() == LR_OWNER_READY);
    // UNBOUND: unauthenticated FIND is allowed before claiming
    link_up(BT_SECURITY_L1);
    assert(!find_unauth_blocked());
    link_down();
    let_in(0, true, 1);  // claimed
    flash_blank = false;
    assert(lr_owner_flags() == (LR_OWNER_READY | LR_OWNER_CLAIMED | LR_OWNER_BOUND));
    assert(!find_unauth_blocked());  // BOUND + v2 authenticated LESC link allows FIND
    pass(600000);
    assert(business() && !drops);  // nothing times out an open link
    phone.security = BT_SECURITY_L1;
    lr_auth_security(&phone, false);  // its encryption lost
    assert(!business() && drops == 1 && find_unauth_blocked());
    link_down();
    assert(!unpairs);
    // BOUND: unauthenticated FIND is rejected both over plaintext and bonded-but-unauthed links
    link_up(BT_SECURITY_L1);
    assert(find_unauth_blocked());
    link_down();
    link_up(BT_SECURITY_L2);
    assert(find_unauth_blocked());
    link_down();
    let_in(0, false, 0);  // back with its bond: the handshake all the same
    assert(!find_unauth_blocked());
    link_down();
    let_in(1, true, 0);  // the tenant's other phone
    writes(&auth_attr, 1, (uint8_t[]){0}, 0, 1, 1);  // a second round on an open link
    run_store();
    assert(got_type == LR_AUTH_ERROR && drops == 1 && !unpairs);
    link_down();

    for (int who = 2; who < 4; who++) {  // another tenant's phone, another root's
        link_up(BT_SECURITY_L1);
        hello();
        prove_phone(who);
        assert(refused(LR_AUTH_DENIED, 3) && !may_pair_now() && drops == 1 && !unpairs && !bonded);
        int n = n_jobs;
        writes(&auth_attr, 1, (uint8_t[]){0}, 0, 1, 1);  // nothing more on this link
        assert(n_jobs == n);
        link_down();
    }

    // the link not encrypted, or with a short key, by the time the proof is looked at: no RESULT, and it is dropped
    for (int key = 0; key < 16; key += 15) {
        link_up(BT_SECURITY_L2);
        hello();
        prove_phone(0);
        phone.security = key ? BT_SECURITY_L2 : BT_SECURITY_L1, phone.key = key;
        secure(0);
        assert(refused(LR_AUTH_PLAIN, 5) && drops == 1);
        link_down();
    }
    // the same while RESULT waits for its confirm: not let in, and dropped; the round ended meanwhile: dropped too
    for (int how = 0; how < 3; how++) {
        link_up(BT_SECURITY_L2);
        hello();
        prove_phone(0);
        at_result = how;
        secure(0);
        at_result = -1;
        assert(!business() && drops >= 1 && !unpairs);
        link_down();
    }

    // paired, then the proof is another phone's: the pairing is undone
    link_up(BT_SECURITY_L1);
    hello();
    prove_phone(0);
    pair();
    secure(1);
    assert(refused(LR_AUTH_BAD_SIG, 5) && unpairs == 1 && drops == 1);
    link_down();
    uint8_t late_sig[64];
    // paired, then the link goes before the proof, or the pairing ends after the round did
    link_up(BT_SECURITY_L1);
    hello();
    prove_phone(0);
    pair();
    link_down();
    assert(unpairs == 1);
    link_up(BT_SECURITY_L1);
    hello();
    prove_phone(0);
    pass(60001);
    assert(refused(LR_AUTH_TIMEOUT, 5) && !unpairs);
    lr_auth_bonded(&phone);
    assert(unpairs == 1);
    link_down();
    // the pairing of one link is not undone by another's end
    link_up(BT_SECURITY_L1);
    hello();
    prove_phone(0);
    pair();
    drop(&phone, link_gen - 1);
    assert(bonded && !unpairs);
    drop(&phone, link_gen);
    assert(!bonded && unpairs == 1);
    link_down();
    // the pairing told of only after PROVE_SECURE was taken, or after RESULT: kept with the phone
    link_up(BT_SECURITY_L2);
    hello();
    prove_phone(0);
    phone_signs(0, "LR2/SEC", 67, late_sig);
    writes(&secure_attr, 5, late_sig, 0, 64, 64);
    lr_auth_bonded(&phone);
    at_result = 3;
    run_store();
    at_result = -1;
    assert(business() && !bonded);
    lr_auth_bonded(&phone);
    lr_auth_revoke();
    link_down();
    assert(!unpairs);
    // PROVE_SECURE on the plain characteristic; a prepared or unanswered write; no indications taken; none confirmed
    link_up(BT_SECURITY_L1);
    hello();
    prove_phone(0);
    writes(&auth_attr, 5, said, 0, 14, 64);
    run_store();
    assert(refused(LR_AUTH_PLAIN, 5) && drops == 1);
    link_down();
    link_up(BT_SECURITY_L1);
    lr_auth_write(&phone, &auth_attr, (uint8_t[]){2, 1, 0, 0, 1, 0, 0}, 7, 0, 1);
    run_store();
    assert(refused(LR_AUTH_BAD_FRAME, 1) && drops == 1);
    link_down();
    link_up(BT_SECURITY_L1);
    unsubscribed = true;
    writes(&auth_attr, 1, (uint8_t[]){0}, 0, 1, 1);
    run_store();
    assert(!got_type && drops == 1);
    unsubscribed = false;
    link_down();
    link_up(BT_SECURITY_L1);
    deaf = true;
    writes(&auth_attr, 1, (uint8_t[]){0}, 0, 1, 1);
    run_store();
    assert(got_type == LR_AUTH_CHALLENGE && drops == 1);
    deaf = ind_busy = false;  // its end flushes what was never confirmed
    link_down();

    // the clock: no HELLO in 30 s; a piece in 5 s; the first of PROVE_SECURE any time in the round, the next in 5 s
    link_up(BT_SECURITY_L1);
    pass(29999);
    assert(!drops);
    pass(2);
    assert(drops == 1 && !got_type);
    link_down();
    link_up(BT_SECURITY_L1);
    hello();
    pass(4999);
    writes(&auth_attr, 3, certs[0], 0, 14, 241);
    pass(4999);
    assert(!drops);
    pass(2);
    assert(refused(LR_AUTH_TIMEOUT, 3) && drops == 1);
    link_down();
    link_up(BT_SECURITY_L1);
    hello();
    prove_phone(0);
    pass(59000);
    assert(!drops);
    pair();
    secure(0);
    assert(business());
    link_down();
    link_up(BT_SECURITY_L2);
    hello();
    prove_phone(0);
    pass(30000);
    writes(&secure_attr, 5, said, 0, 14, 64);
    pass(5001);
    assert(refused(LR_AUTH_TIMEOUT, 5) && drops == 1);
    link_down();

    // a message of a link that went is not the next one's
    link_up(BT_SECURITY_L1);
    writes(&auth_attr, 1, (uint8_t[]){0}, 0, 1, 1);
    link_down();
    link_up(BT_SECURITY_L1);
    run_store();
    assert(!got_type);
    hello();
    link_down();

    // the key's 10 s: on an open link, and between PROVE_SECURE and its answer
    let_in(0, false, 0);
    lr_auth_revoke();
    assert(!business() && !lr_owner_forget() && owner.state == LR_REBIND);
    assert(lr_owner_flags() == (LR_OWNER_READY | LR_OWNER_CLAIMED | LR_OWNER_REBIND));
    assert(find_unauth_blocked());  // REBIND_PENDING rejects unauthenticated FIND
    pass(6001);
    assert(drops == 1);
    link_down();
    link_up(BT_SECURITY_L1);
    hello();
    prove_phone(2);
    assert(got[0] == 1);
    pair();
    uint8_t sig[64];
    phone_signs(2, "LR2/SEC", 67, sig);
    writes(&secure_attr, 5, sig, 0, 64, 64);
    lr_auth_revoke();
    run_store();
    assert(owner.state == LR_REBIND && !flash_blank && !business());  // the erase it was about to begin is off
    link_down();
    assert(unpairs == 1);
    boot();
    let_in(1, true, 2);  // the same tenant back: recordings kept
    assert(!flash_blank);
    link_down();

    // another tenant: the link goes and the key is held in the middle of the erase
    assert(!lr_owner_forget());
    link_up(BT_SECURITY_L1);
    hello();
    prove_phone(2);
    pair();
    during_wipe = key_and_link_end;
    int adverts = changed;
    secure(2);
    during_wipe = NULL;
    assert(flash_blank && owner.state == LR_BOUND && !memcmp(owner.anchor, certs[2] + 1, 64) && !unpairs && !linked);
    assert(others_gone == 1 && !bonded && !refs && changed == adverts + 1);
    flash_blank = false;
    // the encryption is gone before the proof is looked at: no erase begins
    assert(!lr_owner_forget());
    link_up(BT_SECURITY_L1);
    hello();
    prove_phone(0);
    pair();
    phone.key = 7;
    secure(0);
    assert(refused(LR_AUTH_PLAIN, 5) && unpairs == 1 && !others_gone && owner.state == LR_REBIND && !flash_blank);
    link_down();
    let_in(2, true, 2);
    link_down();
    // the encryption goes in the middle of the erase: it ends, the owner and the bond are kept, no RESULT, a drop
    assert(!lr_owner_forget());
    link_up(BT_SECURITY_L1);
    hello();
    prove_phone(0);
    pair();
    during_wipe = encryption_lost;
    secure(0);
    during_wipe = NULL;
    assert(refused(LR_AUTH_PLAIN, 5) && drops >= 1 && !unpairs && owner.state == LR_BOUND && flash_blank);
    link_down();
    assert(!unpairs);
    flash_blank = false;
    let_in(0, false, 0);
    link_down();
    assert(!lr_owner_forget());
    let_in(2, true, 3);
    flash_blank = false;
    link_down();
    let_in(2, false, 0);
    link_down();
    // the erase fails: ERROR, the mark stays, and the next boot ends it before anything else
    assert(!lr_owner_forget());
    link_up(BT_SECURITY_L1);
    hello();
    prove_phone(0);
    pair();
    fail_wipe = 1;
    secure(0);
    assert(refused(LR_AUTH_WIPE_FAILED, 5) && drops == 1 && owner.state == LR_WIPING);
    assert(!lr_auth_open() && (lr_owner_flags() & (LR_OWNER_BOUND | LR_OWNER_CLAIMED)) && find_unauth_blocked());
    link_down();
    boot();
    assert(lr_owner_flags() == LR_OWNER_CLAIMED && lr_owner_forget() == -EAGAIN);
    assert(!lr_auth_open() && (lr_owner_flags() & (LR_OWNER_BOUND | LR_OWNER_CLAIMED)) && find_unauth_blocked());
    fail_wipe = 1;
    assert(lr_owner_settle() && lr_owner_flags() == LR_OWNER_CLAIMED);
    int was = changed;
    assert(!lr_owner_settle() && flash_blank && changed == was + 1 && lr_owner_flags() & LR_OWNER_BOUND);
    let_in(0, true, 0);
    link_down();
    // NVS that does not read, or reads wrong: never taken for a recorder nobody claimed, blank flash or not
    load_err = -5;
    assert(boot().state == LR_REBIND && !(lr_owner_flags() & LR_OWNER_REBIND));
    assert(find_unauth_blocked());  // legacy / unreadable NVS (REBIND_PENDING) still rejects unauthenticated FIND
    load_err = 0;
    nvs.anchor[0] ^= 1;
    assert(boot().state == LR_REBIND && !owner.version);
}

int main(void)
{
    int n = vectors();
    assert(n == 10 && n_bad == 4);
    frames();
    signatures();
    owners();
    links();
    printf("auth_check ok: %d shared vectors, frames, signatures, owner states, power cuts, whole connections\n", n);
    return 0;
}
