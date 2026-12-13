/*
 * The memory that malloc holds free, for haskoin-store: not a kernel,
 * but a call of the C library that the Haskell libraries of the package
 * do not give.
 *
 * Why: the steps of the first build take their buffers with malloc, from
 * many threads at once, and free them at the end of each task. The C
 * library of GNU gives each thread an arena of its own and keeps what a
 * thread frees in its arena for its next malloc. The program serves after
 * the build, and would hold that memory as long as it ran. So the build
 * gives back what malloc holds free at its end
 * (haskoin_store_give_back_free_memory). Between the steps, the buffers
 * that a step frees are still there for the next step to take again.
 *
 * The contract. haskoin_store_give_back_free_memory gives the system the
 * pages that malloc holds free, with malloc_trim(0); the memory stays the
 * process's to take again with malloc. malloc_trim gives back the free
 * blocks inside every arena, but not the free end of an arena other than
 * the main one, which free() keeps up to the trim threshold. With a C
 * library other than the one of GNU, the call does nothing: musl, which
 * the static build of docs/nix.md links, has no malloc_trim. That build's
 * malloc is mimalloc, which gives the system back the pages it holds free
 * on its own, shortly after they are freed.
 *
 * Haskoin.Store.Settled.Build.Machine.giveBackFreeMemory is the Haskell
 * binding.
 */

#ifndef HASKOIN_STORE_MEMORY_H
#define HASKOIN_STORE_MEMORY_H

void haskoin_store_give_back_free_memory(void);

#endif
