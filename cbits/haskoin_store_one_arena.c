/*
 * One arena of malloc for the whole program: only the program of the
 * bootstrap build links this file. haskoin_store_memory.h says why. The
 * store itself keeps the arenas of glibc, one for a few threads, which its
 * database and its web server are faster with.
 */

#include <stdlib.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif

/* Runs when the program loads, before the runtime starts any thread */
__attribute__((constructor)) static void one_arena(void)
{
#ifdef __GLIBC__
    mallopt(M_ARENA_MAX, 1);
#endif
}

