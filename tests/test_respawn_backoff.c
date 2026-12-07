/*
 * test_respawn_backoff.c -- unit test for the T8D respawn backoff curve.
 *
 * The first crash after a start waits RESPAWN_DELAY (2s); every following
 * consecutive crash doubles the delay up to BACKOFF_MAX (32s). The curve is
 * the contract locked here: 2, 4, 8, 16, 32, 32, ...
 *
 * This test includes ninit_core.c directly: it is the unity-phase home of the
 * constants and of the pure helper, so no PID 1 process or root privilege is
 * needed to exercise the calculation.
 */
#include <stdio.h>
#include <sys/types.h>
#include <signal.h>   /* sig_atomic_t, consumed by the included ninit_core.c */

#include "../ninit_core.c"

int main(void)
{
    static const struct {
        int crash_count;
        int expected;
    #ifdef CUSTOM_BACKOFF_CAP
    } cases[] = {
        { 1, 20 }, { 2, 32 }, { 3, 32 }, { 4, 32 }, { 0, 20 }, { -1, 20 },
    };
#else
    } cases[] = {
        { 1, 2 }, { 2, 4 }, { 3, 8 }, { 4, 16 }, { 5, 32 },
        { 6, 32 }, { 7, 32 }, { 0, 2 }, { -1, 2 },
    };
#endif

    int failed = 0;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        int got = respawn_backoff_seconds(cases[i].crash_count);
        if (got != cases[i].expected) {
            fprintf(stderr,
                    "FAIL: respawn_backoff_seconds(%d) = %d, expected %d\n",
                    cases[i].crash_count, got, cases[i].expected);
            failed = 1;
        }
    }

    if (failed)
        return 1;

    #ifdef CUSTOM_BACKOFF_CAP
    printf("PASS: custom respawn backoff cap 20,32,32 (cap 32)\n");
#else
    printf("PASS: respawn backoff curve 2,4,8,16,32 (capped at 32)\n");
#endif
    return 0;
}
