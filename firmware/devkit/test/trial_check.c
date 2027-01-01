// when an image on trial confirms itself (src/lr_mcuboot_logic.h): cc -o /tmp/t test/trial_check.c && /tmp/t
#include <assert.h>
#include <stdio.h>

#include "../src/lr_mcuboot_logic.h"

#define W 10000

static int64_t confirmed_at(int64_t bad_from, int64_t bad_to, int64_t stuck_from, int64_t stuck_to)
{
    struct lr_trial t = {0};
    for (int64_t now = 1700; now < 60000; now += 1000) {  // the main loop's second on battery
        if (now >= stuck_from && now < stuck_to) {
            continue;
        }
        if (lr_trial_poll(&t, !(now >= bad_from && now < bad_to), now, W)) {
            return now;
        }
    }
    return -1;
}

int main(void)
{
    assert(confirmed_at(0, 0, 0, 0) == 11700);           // 10 s after the first good poll, not at it
    assert(confirmed_at(0, 5000, 0, 0) == 15700);        // the flash or the radio came up late
    assert(confirmed_at(9000, 9800, 0, 0) == 20700);     // one bad poll at 9.7 s: all over again
    assert(confirmed_at(0, 0, 4000, 12000) == 22700);    // the loop stuck 9 s: the time it was stuck does not count
    assert(confirmed_at(0, 0, 4000, 7000) == 11700);     // a slow turn (4 s) is no hang
    assert(confirmed_at(0, 60000, 0, 0) == -1);          // never healthy: never confirmed
    puts("trial_check ok");
    return 0;
}
