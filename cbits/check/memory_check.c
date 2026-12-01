/*
 * A check of the release of the memory that malloc holds free, for
 * run.sh, which compiles it with the address and undefined-behaviour
 * sanitizers. The call leaves the blocks in use as they were, and malloc
 * still works after it: blocks freed before it and taken again after it
 * can be written whole. That the pages go back to the system is checked
 * by Haskoin.Store.Settled.Build.MachineSpec, on the malloc of the C library,
 * which the sanitizers replace here.
 *
 * Prints what failed and the count of failures, and exits with 0 when
 * there is none.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_store_memory.h"

enum { BLOCKS = 64, SIZE = 100 * 1024 };

int main(void)
{
    int failures = 0;
    char *blocks[BLOCKS];
    for (int i = 0; i < BLOCKS; i++) {
        blocks[i] = malloc(SIZE);
        memset(blocks[i], i, SIZE);
    }
    /* Every other block, so that the free ones are between used ones */
    for (int i = 0; i < BLOCKS; i += 2)
        free(blocks[i]);
    haskoin_store_give_back_free_memory();
    for (int i = 1; i < BLOCKS; i += 2)
        if (blocks[i][0] != (char)i || blocks[i][SIZE - 1] != (char)i) {
            printf("FAIL block %d changed\n", i);
            failures++;
        }
    for (int i = 0; i < BLOCKS; i += 2) {
        blocks[i] = malloc(SIZE);
        memset(blocks[i], 7, SIZE);
    }
    for (int i = 0; i < BLOCKS; i++)
        free(blocks[i]);
    printf("memory: %d failures\n", failures);
    return failures == 0 ? 0 : 1;
}
