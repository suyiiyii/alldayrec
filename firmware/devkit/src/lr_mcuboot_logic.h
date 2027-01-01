#ifndef LR_MCUBOOT_LOGIC_H
#define LR_MCUBOOT_LOGIC_H

#include <stdbool.h>
#include <stdint.h>

/* When a new image on trial has earned its confirm (test/trial_check.c): healthy at every poll for window_ms on end. A
 * bad poll, or none for LR_TRIAL_GAP_MS (the main loop stuck), starts the window over. */
#define LR_TRIAL_GAP_MS 5000

struct lr_trial {
    bool running;
    int64_t since, last;
};

static inline bool lr_trial_poll(struct lr_trial *t, bool healthy, int64_t now, int64_t window_ms)
{
    if (!healthy) {
        t->running = false;
        return false;
    }
    if (!t->running || now - t->last > LR_TRIAL_GAP_MS) {
        t->running = true;
        t->since = now;
    }
    t->last = now;
    return now - t->since >= window_ms;
}

#endif
