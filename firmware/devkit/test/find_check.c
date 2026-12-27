/* lr_find_logic.h: payload parsing, duration clamping, unauth rate limit, and alert cadence safety */
#include <assert.h>
#include <stdio.h>

#include "../src/lr_find_logic.h"

int main(void)
{
    uint8_t sec = 99;

    /* Empty payload -> defaults */
    assert(lr_find_parse(true, NULL, 0, &sec) && sec == 30);
    assert(lr_find_parse(false, NULL, 0, &sec) && sec == 3);

    /* Explicit stop (0) */
    uint8_t b0 = 0;
    assert(lr_find_parse(true, &b0, 1, &sec) && sec == 0);
    assert(lr_find_parse(false, &b0, 1, &sec) && sec == 0);

    /* Valid durations & upper clamp */
    uint8_t b1 = 1, b5 = 5, b25 = 25, b90 = 90;
    assert(lr_find_parse(true, &b1, 1, &sec) && sec == 1);
    assert(lr_find_parse(false, &b1, 1, &sec) && sec == 1);
    assert(lr_find_parse(false, &b5, 1, &sec) && sec == 5);
    assert(lr_find_parse(false, &b25, 1, &sec) && sec == 10);
    assert(lr_find_parse(true, &b25, 1, &sec) && sec == 25);
    assert(lr_find_parse(true, &b90, 1, &sec) && sec == 60);

    /* Invalid lengths / null pointers */
    uint8_t b2[2] = {1, 2};
    assert(!lr_find_parse(true, b2, 2, &sec));
    assert(!lr_find_parse(false, NULL, 1, &sec));
    assert(!lr_find_parse(true, &b1, 1, NULL));

    /* Unauthenticated rate limit (3000 ms) */
    assert(lr_find_allow_unauth(100, 0, false));
    assert(!lr_find_allow_unauth(1000, 100, true));
    assert(!lr_find_allow_unauth(3099, 100, true));
    assert(lr_find_allow_unauth(3100, 100, true));
    assert(lr_find_allow_unauth(9000, 100, true));

    /* Step table safety invariants */
    unsigned total_ms = 0, beep_ms = 0, red_cnt = 0, grn_cnt = 0;
    for (unsigned i = 0; i < LR_FIND_STEP_COUNT; i++) {
        assert(lr_find_steps[i].beep_ms <= 60);
        assert(!(lr_find_steps[i].red && lr_find_steps[i].green));
        total_ms += lr_find_steps[i].beep_ms + lr_find_steps[i].next_ms;
        beep_ms += lr_find_steps[i].beep_ms;
        red_cnt += lr_find_steps[i].red ? 1 : 0;
        grn_cnt += lr_find_steps[i].green ? 1 : 0;
    }
    assert(total_ms >= 1000 && total_ms <= 1500);
    assert(beep_ms == 180);  /* 3 x 60 ms triple-beep */
    assert(red_cnt >= 3 && grn_cnt >= 3);
    /* Thermal duty at 20% PWM cap must stay <= 5% */
    assert(beep_ms * 20 <= total_ms * 5);

    puts("find_check: ok");
    return 0;
}
