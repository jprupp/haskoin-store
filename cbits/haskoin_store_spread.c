/* The spread of the fundings of the bootstrap: see haskoin_store_spread.h. */

#include "haskoin_store_spread.h"

#include <stdlib.h>
#include <string.h>

static int fail(const char **error, const char *text)
{
    *error = text;
    return 1;
}

static void put_be32(uint8_t *at, uint32_t n)
{
    at[0] = (uint8_t)(n >> 24);
    at[1] = (uint8_t)(n >> 16);
    at[2] = (uint8_t)(n >> 8);
    at[3] = (uint8_t)n;
}

static uint32_t get_be32(const uint8_t *at)
{
    return (uint32_t)at[0] << 24 | (uint32_t)at[1] << 16 | (uint32_t)at[2] << 8 | at[3];
}

static uint32_t get_le32(const uint8_t *at)
{
    return (uint32_t)at[3] << 24 | (uint32_t)at[2] << 16 | (uint32_t)at[1] << 8 | at[0];
}

/* The block of a transaction number: the last height whose first
 * transaction is not above it. */
static size_t block_of(const uint64_t *first_txs, size_t heights, uint64_t number)
{
    size_t low = 0, high = heights;
    while (high - low > 1) {
        size_t middle = low + (high - low) / 2;
        if (first_txs[middle] <= number)
            low = middle;
        else
            high = middle;
    }
    return low;
}

int haskoin_store_spread(
    const uint8_t *fundings, size_t count,
    const uint8_t *part, uint64_t part_first, uint64_t part_outputs,
    const uint64_t *first_outputs, size_t heights,
    const uint64_t *chain_first_txs, size_t chain_heights,
    uint32_t buckets, uint8_t *out, uint64_t *bucket_counts, const char **error)
{
    uint64_t *next;
    if (buckets == 0)
        return fail(error, "no bucket to spread the fundings to");
    next = calloc(buckets, sizeof *next);
    if (next == NULL)
        return fail(error, "no memory to spread the fundings");
    memset(bucket_counts, 0, buckets * sizeof *bucket_counts);
    for (size_t i = 0; i < count; i++) {
        const uint8_t *f = fundings + i * HASKOIN_STORE_SPREAD_RECORD;
        bucket_counts[(uint64_t)get_be32(f) * buckets >> 32]++;
    }
    for (uint32_t k = 1; k < buckets; k++)
        next[k] = next[k - 1] + bucket_counts[k - 1];
    for (size_t i = 0; i < count; i++) {
        const uint8_t *f = fundings + i * HASKOIN_STORE_SPREAD_RECORD;
        const uint8_t *place = f + 4 + HASKOIN_STORE_SPREAD_COMPACT;
        uint32_t bucket = (uint32_t)((uint64_t)get_be32(f) * buckets >> 32);
        uint32_t height = 0xffffffffu - get_be32(place);
        uint8_t *o;
        uint64_t n;
        uint32_t spender;
        if (height >= heights) {
            free(next);
            return fail(error, "a funding has a height past the chain");
        }
        n = first_outputs[height] + get_be32(place + 16);
        if (n < part_first || n - part_first >= part_outputs) {
            free(next);
            return fail(error, "a funding is outside the part of the join that was given");
        }
        o = out + next[bucket]++ * HASKOIN_STORE_SPREAD_RECORD;
        /* the compact address, the place and the amount, as they are */
        memcpy(o, f + 4, HASKOIN_STORE_SPREAD_COMPACT + 16);
        spender = get_le32(part + 8 * (n - part_first));
        if (spender == HASKOIN_STORE_SPREAD_NO_SPENDER) {
            memset(o + HASKOIN_STORE_SPREAD_COMPACT + 16, 0xff, 8);
        } else if (spender >= chain_first_txs[chain_heights]) {
            free(next);
            return fail(error, "a spender is past the transactions of the chain");
        } else {
            size_t h = block_of(chain_first_txs, chain_heights, spender);
            put_be32(o + HASKOIN_STORE_SPREAD_COMPACT + 16, 0xffffffffu - (uint32_t)h);
            put_be32(o + HASKOIN_STORE_SPREAD_COMPACT + 20,
                     0xffffffffu - (uint32_t)(spender - chain_first_txs[h]));
        }
    }
    free(next);
    return 0;
}
