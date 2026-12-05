/*
 * The most arenas of malloc that the process may have, for the bootstrap
 * that the store runs in its own process (Haskoin.Store.Prepare,
 * withOneArena): one for the length of the bootstrap, as the program of
 * the bootstrap has for its whole life (haskoin_store_one_arena.c), and
 * the default of glibc after it. Returns what mallopt returns, or 0 where
 * the C library is not glibc and the call does nothing.
 */

#ifdef __GLIBC__
#include <malloc.h>
#endif

int haskoin_store_arena_max(int arenas)
{
#ifdef __GLIBC__
    return mallopt(M_ARENA_MAX, arenas);
#else
    (void)arenas;
    return 0;
#endif
}
