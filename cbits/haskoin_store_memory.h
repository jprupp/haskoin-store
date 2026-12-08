/*
 * The memory that malloc holds free, for haskoin-store: not a kernel,
 * but two calls of the C library that the Haskell libraries of the
 * package do not give.
 *
 * Why: the steps of the first build take their buffers with malloc, from
 * many threads at once, and free them at the end of each task. By
 * default, the C library of GNU gives each thread an arena of its own,
 * up to 8 for each processor, and keeps what a thread frees at the end
 * of its arena for its next malloc. The program serves after the build,
 * and held that memory as long as it ran: after a whole build of
 * testnet4, 1,414 MiB on 24 cores and 721 MiB on 4, where a start on the
 * built index holds 329 MiB. malloc_trim gives back the free blocks
 * inside every arena, but it shrinks the end of the main arena only:
 * after it, the program still held 1,119 and 720 MiB.
 *
 * So the program of the bootstrap build had one arena, the main one,
 * which every thread shared: a constructor in C, which that program alone
 * linked, set it when the program loaded, before the Haskell runtime
 * started its threads (the program and the constructor are deleted). The setting must come that
 * early, as a thread keeps the arena that it takes at its first malloc:
 * set at the start of the build, the program still held 1,266 MiB after
 * it. The server does not link that file: its database and its web server
 * are faster with an arena for a few threads. Then the build gives back
 * what malloc holds free at its end
 * (haskoin_store_give_back_free_memory). After a whole build of testnet4
 * by haskoin-indexer, where these measures were made, the program held
 * 375 MiB on 24 cores and 241 MiB on 4, and the build took the same time.
 * Between the steps, the buffers that a step frees are still there for
 * the next step to take again.
 *
 * Rejected: the limits of malloc fixed at 128 KiB (mallopt with
 * M_MMAP_THRESHOLD), so that each freed buffer goes back to the system at
 * once. It left as little memory after the build, but in a program of 4
 * threads that take, fill and free 25 MB buffers, it made each round 6
 * times slower, as every buffer is new memory that the system must give
 * and clear. One arena made those rounds no slower, and rounds of 1 to 24
 * MB on 16 threads 20% slower at most, as the threads wait for each
 * other in malloc and free.
 *
 * The contract. In a process of one arena, as the program of the
 * bootstrap, haskoin_store_give_back_free_memory gives the system every
 * whole page that malloc holds free, with malloc_trim(0); the memory
 * stays the process's to take again with malloc. With more arenas, it
 * gives back the free blocks inside each arena but not the free end of
 * an arena other than the main one, which free() keeps up to the trim
 * threshold, 32 MiB after a block of 16 MiB: in a test process with an
 * arena that other threads had used, 16 blocks of 1 MiB freed at its end
 * gave back nothing, and 16 MiB with one arena. With a C library other
 * than the one of GNU, the call does nothing: musl, which the static
 * build of docs/nix.md links, has no malloc_trim. That build's malloc is
 * mimalloc, which gives the system back the pages it holds free on its
 * own, a second or a few after they are freed (its option purge_delay).
 *
 * Haskoin.Store.Settled.Build.Machine.giveBackFreeMemory is the Haskell
 * binding.
 */

#ifndef HASKOIN_STORE_MEMORY_H
#define HASKOIN_STORE_MEMORY_H

void haskoin_store_give_back_free_memory(void);

#endif
