/*
 * The SHA-256 kernel of haskoin-store: SHA-256 and the double SHA-256 of
 * Bitcoin, with the SHA instructions of x86-64 processors when the
 * processor has them.
 *
 * Why: the first build hashes every transaction of the chain twice to get
 * its id, and also hashes output scripts and undo records. The crypton
 * library that haskoin-core hashes with has no code for the SHA
 * instructions, which make SHA-256 several times faster.
 *
 * There are two implementations of the compression function of SHA-256:
 * one with the SHA instructions, and a portable one in plain C. The first
 * is compiled with a function attribute, not with a compiler flag, so the
 * program still runs on a processor without the instructions. The
 * processor is asked once (cpuid) which one it can run. A context can also
 * be made with a given implementation, so that a test checks both on the
 * same machine.
 *
 * Several threads can hash at once, each with contexts of its own: the
 * only state shared between calls is the answer of the processor, which is
 * the same for every thread. No function allocates memory.
 *
 * Haskoin.Store.Settled.Kernel.Sha256 is the Haskell binding. The scanner of
 * blocks, in C, calls these functions directly.
 */

#ifndef HASKOIN_STORE_SHA256_H
#define HASKOIN_STORE_SHA256_H

#include <stddef.h>
#include <stdint.h>

/* Bytes of a digest. */
#define HASKOIN_STORE_SHA256_SIZE 32

/* Bytes of a block, the unit of the compression function. */
#define HASKOIN_STORE_SHA256_BLOCK 64

/* The implementations of the compression function. */
enum haskoin_store_sha256_impl {
    /* plain C, on every processor */
    HASKOIN_STORE_SHA256_PORTABLE = 0,
    /* the SHA instructions of x86-64, with SSSE3 and SSE4.1 */
    HASKOIN_STORE_SHA256_SHANI = 1,
};

/* A compression function: hashes "count" blocks of 64 bytes into
 * "state". */
typedef void (*haskoin_store_sha256_compress)(uint32_t state[8],
                                                const uint8_t *blocks,
                                                size_t count);

/*
 * The state of a hash that is given its message in parts. The fields are
 * private to haskoin_store_sha256.c: use the functions below. A context
 * holds no pointer to memory, so it can be copied with memcpy, for
 * example to hash two messages that start with the same bytes.
 */
typedef struct haskoin_store_sha256_ctx {
    uint32_t state[8];
    /* bytes of the message given so far */
    uint64_t size;
    /* the last bytes of the message, size % 64 of them, that do not make
     * a whole block yet */
    uint8_t pending[HASKOIN_STORE_SHA256_BLOCK];
    haskoin_store_sha256_compress compress;
} haskoin_store_sha256_ctx;

/* A range of memory, one part of a message. "data" may be NULL when
 * "size" is 0. */
struct haskoin_store_sha256_range {
    const void *data;
    size_t size;
};

/* 1 when this processor can run the implementation "impl", else 0. */
int haskoin_store_sha256_available(int impl);

/* The fastest implementation this processor can run. */
int haskoin_store_sha256_best(void);

/* sizeof(haskoin_store_sha256_ctx), for a caller that cannot read this
 * file, such as Haskell. Its alignment is at most 16. */
size_t haskoin_store_sha256_ctx_size(void);

/* Starts a hash with the fastest implementation. */
void haskoin_store_sha256_init(haskoin_store_sha256_ctx *ctx);

/* Starts a hash with the implementation "impl". Returns 1, or 0 when this
 * processor cannot run it, and then leaves "ctx" as it was. */
int haskoin_store_sha256_init_impl(haskoin_store_sha256_ctx *ctx,
                                     int impl);

/* Adds "size" bytes at "data" to the message. */
void haskoin_store_sha256_update(haskoin_store_sha256_ctx *ctx,
                                   const void *data, size_t size);

/* Writes the SHA-256 of the message to "out". The context is then spent:
 * start it again before another hash. */
void haskoin_store_sha256_final(haskoin_store_sha256_ctx *ctx,
                                  uint8_t out[HASKOIN_STORE_SHA256_SIZE]);

/* Writes the SHA-256 of the SHA-256 of the message to "out", as Bitcoin
 * hashes. The context is then spent. */
void haskoin_store_sha256d_final(haskoin_store_sha256_ctx *ctx,
                                   uint8_t out[HASKOIN_STORE_SHA256_SIZE]);

/*
 * One call for a whole message, with the fastest implementation. The
 * "_ranges" functions hash "count" ranges of memory as one message, in
 * their order, without copying them together: the id of a SegWit
 * transaction is the double hash of its version, its inputs and outputs,
 * and its lock time, which are three ranges of the block. "out" may be
 * one of the inputs.
 */
void haskoin_store_sha256(uint8_t out[HASKOIN_STORE_SHA256_SIZE],
                            const void *data, size_t size);
void haskoin_store_sha256d(uint8_t out[HASKOIN_STORE_SHA256_SIZE],
                             const void *data, size_t size);
void haskoin_store_sha256_ranges(
    uint8_t out[HASKOIN_STORE_SHA256_SIZE],
    const struct haskoin_store_sha256_range *ranges, size_t count);
void haskoin_store_sha256d_ranges(
    uint8_t out[HASKOIN_STORE_SHA256_SIZE],
    const struct haskoin_store_sha256_range *ranges, size_t count);

#endif
