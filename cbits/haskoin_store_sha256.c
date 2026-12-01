/*
 * SHA-256 as FIPS 180-4 defines it, with two implementations of its
 * compression function: the SHA instructions of x86-64 and plain C.
 * haskoin_store_sha256.h says why and how to use it.
 *
 * The padding, the contexts and the double hash are written once, over a
 * pointer to the compression function that the context holds. The choice
 * of implementation is then made once for each hash, when the context
 * starts, and costs one indirect call for each run of blocks.
 */

#include <stdatomic.h>
#include <string.h>

#include "haskoin_store_sha256.h"

#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
#define HAVE_SHANI 1
#include <cpuid.h>
#include <immintrin.h>
#endif

_Static_assert(_Alignof(haskoin_store_sha256_ctx) <= 16,
               "the Haskell binding allocates contexts aligned to 16");

/* The first 32 bits of the fractional parts of the square roots of the
 * first 8 primes (FIPS 180-4, 5.3.3). */
static const uint32_t initial_state[8] = {
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
};

/* The first 32 bits of the fractional parts of the cube roots of the
 * first 64 primes (FIPS 180-4, 4.2.2). Aligned so that the SHA
 * instructions load four of them at once. */
static _Alignas(16) const uint32_t round_constants[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

static uint32_t load_be32(const uint8_t *p)
{
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 |
           (uint32_t)p[3];
}

static void store_be32(uint8_t *p, uint32_t x)
{
    p[0] = (uint8_t)(x >> 24);
    p[1] = (uint8_t)(x >> 16);
    p[2] = (uint8_t)(x >> 8);
    p[3] = (uint8_t)x;
}

static void store_be64(uint8_t *p, uint64_t x)
{
    store_be32(p, (uint32_t)(x >> 32));
    store_be32(p + 4, (uint32_t)x);
}

/* ---- The portable implementation (FIPS 180-4, 6.2.2) ---- */

static uint32_t rotr(uint32_t x, int n) { return x >> n | x << (32 - n); }
static uint32_t big_sigma0(uint32_t x) { return rotr(x, 2) ^ rotr(x, 13) ^ rotr(x, 22); }
static uint32_t big_sigma1(uint32_t x) { return rotr(x, 6) ^ rotr(x, 11) ^ rotr(x, 25); }
static uint32_t small_sigma0(uint32_t x) { return rotr(x, 7) ^ rotr(x, 18) ^ x >> 3; }
static uint32_t small_sigma1(uint32_t x) { return rotr(x, 17) ^ rotr(x, 19) ^ x >> 10; }
static uint32_t choose(uint32_t x, uint32_t y, uint32_t z) { return (x & y) ^ (~x & z); }
static uint32_t majority(uint32_t x, uint32_t y, uint32_t z) { return (x & y) ^ (x & z) ^ (y & z); }

static void compress_portable(uint32_t state[8], const uint8_t *blocks,
                              size_t count)
{
    for (; count > 0; count--, blocks += HASKOIN_STORE_SHA256_BLOCK) {
        uint32_t w[64];
        for (int t = 0; t < 16; t++)
            w[t] = load_be32(blocks + 4 * t);
        for (int t = 16; t < 64; t++)
            w[t] = small_sigma1(w[t - 2]) + w[t - 7] + small_sigma0(w[t - 15]) +
                   w[t - 16];

        uint32_t a = state[0], b = state[1], c = state[2], d = state[3];
        uint32_t e = state[4], f = state[5], g = state[6], h = state[7];
        for (int t = 0; t < 64; t++) {
            uint32_t t1 = h + big_sigma1(e) + choose(e, f, g) +
                          round_constants[t] + w[t];
            uint32_t t2 = big_sigma0(a) + majority(a, b, c);
            h = g;
            g = f;
            f = e;
            e = d + t1;
            d = c;
            c = b;
            b = a;
            a = t1 + t2;
        }
        state[0] += a;
        state[1] += b;
        state[2] += c;
        state[3] += d;
        state[4] += e;
        state[5] += f;
        state[6] += g;
        state[7] += h;
    }
}

/* ---- The implementation with the SHA instructions of x86-64 ----
 *
 * The sequence of instructions is the one of the white paper of Intel,
 * "Intel SHA Extensions: New Instructions Supporting the Secure Hash
 * Algorithm on Intel Architecture Processors" (Gulley et al., 2013), as
 * the public-domain code of Jeffrey Walton (github.com/noloader/
 * SHA-Intrinsics, sha256-x86.c) writes it with intrinsics. This code was
 * written from that description, with a loop where that code repeats
 * itself.
 *
 * The instructions keep the eight words of the state in two registers,
 * named by their words from the highest to the lowest: ABEF and CDGH.
 * Each sha256rnds2 makes two rounds and turns (CDGH, ABEF) into the new
 * ABEF, while the old ABEF becomes the new CDGH.
 */
#ifdef HAVE_SHANI

#define SHANI_TARGET __attribute__((target("sha,sse4.1,ssse3")))

/* Four rounds from four words of the message schedule, from the "group"
 * of four rounds that it is, 0 to 15. */
SHANI_TARGET static inline void four_rounds(__m128i *abef, __m128i *cdgh,
                                            __m128i words, int group)
{
    __m128i k = _mm_load_si128((const __m128i *)&round_constants[4 * group]);
    __m128i wk = _mm_add_epi32(words, k);
    *cdgh = _mm_sha256rnds2_epu32(*cdgh, *abef, wk);
    /* the two higher words, for the next two rounds */
    *abef = _mm_sha256rnds2_epu32(*abef, *cdgh, _mm_shuffle_epi32(wk, 0x0E));
}

/* The next four words of the message schedule, from the last sixteen:
 * w0 holds the oldest four and w3 the newest. */
SHANI_TARGET static inline __m128i next_words(__m128i w0, __m128i w1,
                                              __m128i w2, __m128i w3)
{
    __m128i partial = _mm_sha256msg1_epu32(w0, w1);
    /* the words 7 back from each new one */
    partial = _mm_add_epi32(partial, _mm_alignr_epi8(w3, w2, 4));
    return _mm_sha256msg2_epu32(partial, w3);
}

SHANI_TARGET static void compress_shani(uint32_t state[8],
                                        const uint8_t *blocks, size_t count)
{
    /* Reverses the bytes of each 32-bit word: the message is big-endian */
    const __m128i byteswap =
        _mm_set_epi64x(0x0c0d0e0f08090a0bULL, 0x0405060700010203ULL);

    __m128i dcba = _mm_loadu_si128((const __m128i *)&state[0]);
    __m128i hgfe = _mm_loadu_si128((const __m128i *)&state[4]);
    __m128i cdab = _mm_shuffle_epi32(dcba, 0xB1);
    __m128i efgh = _mm_shuffle_epi32(hgfe, 0x1B);
    __m128i abef = _mm_alignr_epi8(cdab, efgh, 8);
    __m128i cdgh = _mm_blend_epi16(efgh, cdab, 0xF0);

    for (; count > 0; count--, blocks += HASKOIN_STORE_SHA256_BLOCK) {
        __m128i abef_start = abef, cdgh_start = cdgh;
        /* the last sixteen words of the schedule, four in each register;
         * group g of rounds uses w[g % 4] */
        __m128i w[4];
        for (int i = 0; i < 4; i++)
            w[i] = _mm_shuffle_epi8(
                _mm_loadu_si128((const __m128i *)(blocks + 16 * i)), byteswap);
        /* unrolled, so that w stays in registers */
#pragma GCC unroll 16
        for (int g = 0; g < 16; g++) {
            if (g >= 4)
                w[g % 4] = next_words(w[g % 4], w[(g + 1) % 4],
                                      w[(g + 2) % 4], w[(g + 3) % 4]);
            four_rounds(&abef, &cdgh, w[g % 4], g);
        }
        abef = _mm_add_epi32(abef, abef_start);
        cdgh = _mm_add_epi32(cdgh, cdgh_start);
    }

    __m128i feba = _mm_shuffle_epi32(abef, 0x1B);
    __m128i dchg = _mm_shuffle_epi32(cdgh, 0xB1);
    _mm_storeu_si128((__m128i *)&state[0], _mm_blend_epi16(feba, dchg, 0xF0));
    _mm_storeu_si128((__m128i *)&state[4], _mm_alignr_epi8(dchg, feba, 8));
}

/* Whether the processor has the SHA instructions and the SSSE3 and
 * SSE4.1 instructions that go with them. */
static int ask_processor(void)
{
    unsigned int eax, ebx, ecx, edx;
    if (!__get_cpuid(1, &eax, &ebx, &ecx, &edx))
        return 0;
    if (!(ecx & bit_SSSE3) || !(ecx & bit_SSE4_1))
        return 0;
    if (!__get_cpuid_count(7, 0, &eax, &ebx, &ecx, &edx))
        return 0;
    return (ebx & bit_SHA) != 0;
}

/* The answer of the processor, asked once: cpuid is slow, and much slower
 * in a virtual machine. -1 until asked. Two threads that ask at once
 * store the same answer. */
static atomic_int has_shani = -1;

static int processor_has_shani(void)
{
    int known = atomic_load_explicit(&has_shani, memory_order_relaxed);
    if (known < 0) {
        known = ask_processor();
        atomic_store_explicit(&has_shani, known, memory_order_relaxed);
    }
    return known;
}

#endif /* HAVE_SHANI */

/* An implementation with the SHA-256 instructions of 64-bit ARM
 * (vsha256hq_u32 and the others of arm_neon.h), asked for with
 * getauxval(AT_HWCAP) & HWCAP_SHA2, would go here and in compressor(). */

/* ---- The choice of implementation ---- */

/* The compression function of "impl", or NULL when this processor cannot
 * run it. */
static haskoin_store_sha256_compress compressor(int impl)
{
    switch (impl) {
    case HASKOIN_STORE_SHA256_PORTABLE:
        return compress_portable;
#ifdef HAVE_SHANI
    case HASKOIN_STORE_SHA256_SHANI:
        return processor_has_shani() ? compress_shani : NULL;
#endif
    default:
        return NULL;
    }
}

int haskoin_store_sha256_available(int impl)
{
    return compressor(impl) != NULL;
}

int haskoin_store_sha256_best(void)
{
    return haskoin_store_sha256_available(HASKOIN_STORE_SHA256_SHANI)
               ? HASKOIN_STORE_SHA256_SHANI
               : HASKOIN_STORE_SHA256_PORTABLE;
}

/* ---- Contexts ---- */

size_t haskoin_store_sha256_ctx_size(void)
{
    return sizeof(haskoin_store_sha256_ctx);
}

int haskoin_store_sha256_init_impl(haskoin_store_sha256_ctx *ctx,
                                     int impl)
{
    haskoin_store_sha256_compress compress = compressor(impl);
    if (compress == NULL)
        return 0;
    memcpy(ctx->state, initial_state, sizeof initial_state);
    ctx->size = 0;
    ctx->compress = compress;
    return 1;
}

void haskoin_store_sha256_init(haskoin_store_sha256_ctx *ctx)
{
    haskoin_store_sha256_init_impl(ctx, haskoin_store_sha256_best());
}

void haskoin_store_sha256_update(haskoin_store_sha256_ctx *ctx,
                                   const void *data, size_t size)
{
    /* Also keeps NULL out of memcpy and of pointer arithmetic */
    if (size == 0)
        return;
    const uint8_t *p = data;
    size_t used = ctx->size % HASKOIN_STORE_SHA256_BLOCK;
    ctx->size += size;

    /* Completes the pending block first */
    if (used > 0) {
        size_t room = HASKOIN_STORE_SHA256_BLOCK - used;
        size_t take = size < room ? size : room;
        memcpy(ctx->pending + used, p, take);
        if (take < room)
            return;
        ctx->compress(ctx->state, ctx->pending, 1);
        p += take;
        size -= take;
    }

    /* Then the whole blocks, where they are */
    size_t whole = size / HASKOIN_STORE_SHA256_BLOCK;
    if (whole > 0)
        ctx->compress(ctx->state, p, whole);
    size_t rest = size % HASKOIN_STORE_SHA256_BLOCK;
    if (rest > 0)
        memcpy(ctx->pending, p + whole * HASKOIN_STORE_SHA256_BLOCK, rest);
}

static void store_state(const uint32_t state[8],
                        uint8_t out[HASKOIN_STORE_SHA256_SIZE])
{
    for (int i = 0; i < 8; i++)
        store_be32(out + 4 * i, state[i]);
}

void haskoin_store_sha256_final(haskoin_store_sha256_ctx *ctx,
                                  uint8_t out[HASKOIN_STORE_SHA256_SIZE])
{
    /* The padding: the byte 0x80, zeros, and the size of the message in
     * bits on the last 8 bytes of a block. It takes a second block when
     * fewer than 9 bytes are left in the first. Messages of 2^61 bytes or
     * more, which SHA-256 does not define, are not checked. */
    size_t used = ctx->size % HASKOIN_STORE_SHA256_BLOCK;
    size_t blocks = used < HASKOIN_STORE_SHA256_BLOCK - 8 ? 1 : 2;
    uint8_t tail[2 * HASKOIN_STORE_SHA256_BLOCK] = {0};
    memcpy(tail, ctx->pending, used);
    tail[used] = 0x80;
    store_be64(tail + blocks * HASKOIN_STORE_SHA256_BLOCK - 8, ctx->size * 8);
    ctx->compress(ctx->state, tail, blocks);
    store_state(ctx->state, out);
}

void haskoin_store_sha256d_final(haskoin_store_sha256_ctx *ctx,
                                   uint8_t out[HASKOIN_STORE_SHA256_SIZE])
{
    /* The second hash is of 32 bytes: one block with a padding that is
     * always the same, so it is written here at once. */
    uint8_t block[HASKOIN_STORE_SHA256_BLOCK] = {0};
    haskoin_store_sha256_final(ctx, block);
    block[HASKOIN_STORE_SHA256_SIZE] = 0x80;
    store_be64(block + HASKOIN_STORE_SHA256_BLOCK - 8,
               HASKOIN_STORE_SHA256_SIZE * 8);
    uint32_t state[8];
    memcpy(state, initial_state, sizeof initial_state);
    ctx->compress(state, block, 1);
    store_state(state, out);
}

/* ---- One call for a whole message ---- */

static void update_ranges(haskoin_store_sha256_ctx *ctx,
                          const struct haskoin_store_sha256_range *ranges,
                          size_t count)
{
    for (size_t i = 0; i < count; i++)
        haskoin_store_sha256_update(ctx, ranges[i].data, ranges[i].size);
}

void haskoin_store_sha256_ranges(
    uint8_t out[HASKOIN_STORE_SHA256_SIZE],
    const struct haskoin_store_sha256_range *ranges, size_t count)
{
    haskoin_store_sha256_ctx ctx;
    haskoin_store_sha256_init(&ctx);
    update_ranges(&ctx, ranges, count);
    haskoin_store_sha256_final(&ctx, out);
}

void haskoin_store_sha256d_ranges(
    uint8_t out[HASKOIN_STORE_SHA256_SIZE],
    const struct haskoin_store_sha256_range *ranges, size_t count)
{
    haskoin_store_sha256_ctx ctx;
    haskoin_store_sha256_init(&ctx);
    update_ranges(&ctx, ranges, count);
    haskoin_store_sha256d_final(&ctx, out);
}

void haskoin_store_sha256(uint8_t out[HASKOIN_STORE_SHA256_SIZE],
                            const void *data, size_t size)
{
    struct haskoin_store_sha256_range range = {data, size};
    haskoin_store_sha256_ranges(out, &range, 1);
}

void haskoin_store_sha256d(uint8_t out[HASKOIN_STORE_SHA256_SIZE],
                             const void *data, size_t size)
{
    struct haskoin_store_sha256_range range = {data, size};
    haskoin_store_sha256d_ranges(out, &range, 1);
}
