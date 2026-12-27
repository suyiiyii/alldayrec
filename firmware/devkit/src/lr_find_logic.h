#ifndef LR_FIND_LOGIC_H
#define LR_FIND_LOGIC_H

#include <stdbool.h>
#include <stdint.h>

#define LR_FIND_DEFAULT_S 30u
#define LR_FIND_MAX_S 60u
#define LR_IDENTIFY_DEFAULT_S 3u
#define LR_IDENTIFY_MAX_S 10u
#define LR_IDENTIFY_COOLDOWN_MS 3000LL

struct lr_find_step {
    bool red;
    bool green;
    uint8_t beep_ms;
    uint16_t next_ms;
};

/* Distinct from USB plug/unplug (1/2 beeps) and charging breath:
 * ~1.1 s cycle = rapid triple-beep ("di-di-di") + high-contrast alternating red/green flashes.
 * Average buzzer coil duty = (180 / 1100) * 20% = ~3.3%, strictly via 20 ms hardware-stopped segments. */
static const struct lr_find_step lr_find_steps[] = {
    {.red = true,  .green = false, .beep_ms = 60, .next_ms = 60},
    {.red = false, .green = true,  .beep_ms = 60, .next_ms = 60},
    {.red = true,  .green = false, .beep_ms = 60, .next_ms = 100},
    {.red = false, .green = true,  .beep_ms = 0,  .next_ms = 160},
    {.red = true,  .green = false, .beep_ms = 0,  .next_ms = 160},
    {.red = false, .green = true,  .beep_ms = 0,  .next_ms = 160},
    {.red = false, .green = false, .beep_ms = 0,  .next_ms = 220},
};

#define LR_FIND_STEP_COUNT ((unsigned)(sizeof(lr_find_steps) / sizeof(lr_find_steps[0])))

/* Parse duration payload (0 or 1 byte).
 *   len == 0: default (30 s encrypted, 3 s unencrypted)
 *   b[0] == 0: stop immediately
 *   b[0] >= 1: clamped to max (60 s encrypted, 10 s unencrypted)
 * Returns false if len > 1 or (len == 1 && !buf). */
static inline bool lr_find_parse(bool encrypted, const uint8_t *buf, uint16_t len, uint8_t *out_sec)
{
    if (!out_sec || len > 1 || (len == 1 && !buf)) {
        return false;
    }
    uint8_t def = encrypted ? LR_FIND_DEFAULT_S : LR_IDENTIFY_DEFAULT_S;
    uint8_t cap = encrypted ? LR_FIND_MAX_S : LR_IDENTIFY_MAX_S;
    if (len == 0) {
        *out_sec = def;
        return true;
    }
    uint8_t v = buf[0];
    *out_sec = v > cap ? cap : v;
    return true;
}

static inline bool lr_find_allow_unauth(int64_t now_ms, int64_t last_unauth_ms, bool has_prev)
{
    return !has_prev || (now_ms - last_unauth_ms) >= LR_IDENTIFY_COOLDOWN_MS;
}

#endif
