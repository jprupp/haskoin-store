/*
 * A check of the room on a drive, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers. The folder of the check
 * has room, and a path that is not there has none: the call answers -1
 * and leaves its answer as it was.
 *
 * Prints what failed and the count of failures, and exits with 0 when
 * there is none.
 */

#include <stdint.h>
#include <stdio.h>

#include "haskoin_store_room.h"

int main(void)
{
    int failures = 0;
    uint64_t bytes = 0;
    if (haskoin_store_free_bytes(".", &bytes) != 0) {
        printf("FAIL the room of the current folder\n");
        failures++;
    }
    uint64_t untouched = 7;
    if (haskoin_store_free_bytes("/a/path/that/is/not/there", &untouched) != -1 || untouched != 7) {
        printf("FAIL a path that is not there\n");
        failures++;
    }
    printf("room: %d failures\n", failures);
    return failures == 0 ? 0 : 1;
}
