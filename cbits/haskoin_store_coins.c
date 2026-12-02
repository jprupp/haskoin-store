/*
 * The unspent outputs of a block: haskoin_store_coins.h says why and how
 * to use it.
 *
 * A block is walked once. A transaction whose outputs have no bit set is
 * stepped over without a look at its bytes. One with a bit set is read,
 * its unspent outputs are written without their id, and the bytes that
 * its id is the hash of wait with those of the transactions after it:
 * the ids of a window are hashed together, and written to the outputs.
 */

#include <string.h>

#include "haskoin_store_coins.h"
#include "haskoin_store_sha256.h"

_Static_assert(sizeof(struct haskoin_store_coins_output) == 56,
               "the Haskell binding reads records of 56 bytes");

/* How many ids wait to be hashed together. */
#define WINDOW 64

static uint32_t le32(const uint8_t *bytes)
{
    return (uint32_t)bytes[0] | (uint32_t)bytes[1] << 8 |
           (uint32_t)bytes[2] << 16 | (uint32_t)bytes[3] << 24;
}

static uint64_t le64(const uint8_t *bytes)
{
    return (uint64_t)le32(bytes) | (uint64_t)le32(bytes + 4) << 32;
}

static int is_set(const uint8_t *bits, uint64_t bits_size, uint64_t number)
{
    return number / 8 < bits_size && (bits[number / 8] >> (number % 8) & 1);
}

size_t haskoin_store_coins_count(const uint8_t *bits, uint64_t bits_size,
                                   uint64_t first, uint64_t count)
{
    size_t set = 0;
    uint64_t number = first, end = first + count;
    if (end < first || end > bits_size * 8)
        end = bits_size * 8;
    /* bit by bit to a whole byte, whole bytes, then bit by bit */
    for (; number < end && number % 8 != 0; number++)
        set += is_set(bits, bits_size, number);
    for (; number + 8 <= end; number += 8)
        set += (size_t)__builtin_popcount(bits[number / 8]);
    for (; number < end; number++)
        set += is_set(bits, bits_size, number);
    return set;
}

/* The bytes of one transaction, and how far they are read. Once "failed"
 * is set, nothing more is read. */
struct reader {
    const uint8_t *bytes;
    size_t size, at;
    int failed;
};

/* Steps over "count" bytes, and gives where they start, or NULL when the
 * transaction has fewer left. */
static const uint8_t *take(struct reader *r, uint64_t count)
{
    if (r->failed || count > r->size - r->at) {
        r->failed = 1;
        return NULL;
    }
    const uint8_t *start = r->bytes + r->at;
    r->at += (size_t)count;
    return start;
}

/* A compact size, in any of its forms: the step over a transaction that
 * the scan accepted asks no more. */
static uint64_t compact_size(struct reader *r)
{
    const uint8_t *first = take(r, 1), *more;
    if (first == NULL)
        return 0;
    switch (*first) {
    case 0xfd:
        more = take(r, 2);
        return more != NULL ? (uint64_t)more[0] | (uint64_t)more[1] << 8 : 0;
    case 0xfe:
        more = take(r, 4);
        return more != NULL ? le32(more) : 0;
    case 0xff:
        more = take(r, 8);
        return more != NULL ? le64(more) : 0;
    default:
        return *first;
    }
}

/* Steps over "count" inputs: an outpoint of 36 bytes, a script, a
 * sequence number of 4 bytes. */
static void skip_inputs(struct reader *r, uint64_t count)
{
    for (uint64_t i = 0; i < count && !r->failed; i++) {
        take(r, 36);
        take(r, compact_size(r));
        take(r, 4);
    }
}

/* Steps over the witness of "count" inputs: for each, a count of items,
 * then the items with their sizes. */
static void skip_witness(struct reader *r, uint64_t count)
{
    for (uint64_t i = 0; i < count && !r->failed; i++) {
        uint64_t items = compact_size(r);
        for (uint64_t j = 0; j < items && !r->failed; j++)
            take(r, compact_size(r));
    }
}

/* An id that waits: the bytes that it is the hash of, and the outputs
 * that it goes to. */
struct waiting {
    struct haskoin_store_sha256_message messages[WINDOW];
    size_t first[WINDOW], count[WINDOW];
    unsigned ids;
};

static void write_ids(struct waiting *w, struct haskoin_store_coins_output *out)
{
    uint8_t ids[WINDOW][HASKOIN_STORE_SHA256_SIZE];
    haskoin_store_sha256d_many(ids, w->messages, w->ids);
    for (unsigned i = 0; i < w->ids; i++)
        for (size_t j = 0; j < w->count[i]; j++)
            memcpy(out[w->first[i] + j].id, ids[i], sizeof ids[i]);
    w->ids = 0;
}

uint32_t haskoin_store_coins_block(
    const uint8_t *block, uint32_t size, const uint8_t *places,
    uint32_t tx_count, uint32_t output_count, const uint8_t *bits,
    uint64_t bits_size, uint64_t first_output,
    struct haskoin_store_coins_output *out, size_t capacity, size_t *count,
    uint32_t *stopped)
{
    struct waiting waiting;
    size_t written = 0;
    waiting.ids = 0;
    *count = 0;
    *stopped = 0;

    for (uint32_t i = 0; i < tx_count; i++) {
        uint32_t start = le32(places + 8 * (size_t)i);
        uint32_t first = le32(places + 8 * (size_t)i + 4);
        uint32_t end = i + 1 < tx_count ? le32(places + 8 * (size_t)(i + 1)) : size;
        uint32_t next =
            i + 1 < tx_count ? le32(places + 8 * (size_t)(i + 1) + 4) : output_count;
        *stopped = i;

        /* Nine in ten on a main network: no bit, no read */
        int unspent = 0;
        for (uint32_t output = first; output < next && !unspent; output++)
            unspent = is_set(bits, bits_size, first_output + output);
        if (!unspent)
            continue;

        if (start > end || end > size)
            return HASKOIN_STORE_COINS_PLACE;
        struct reader r = {block + start, end - start, 0, 0};
        take(&r, 4);
        /* A count of no input is the marker of the extended format, and
         * the byte after it the flags, which are not 0 */
        size_t body = r.at;
        int extended = 0;
        uint64_t inputs = compact_size(&r);
        if (inputs == 0) {
            const uint8_t *flags = take(&r, 1);
            if (flags == NULL || *flags == 0)
                return HASKOIN_STORE_COINS_TX;
            extended = 1;
            body = r.at;
            inputs = compact_size(&r);
        }
        skip_inputs(&r, inputs);
        uint64_t outputs = compact_size(&r);
        if (r.failed)
            return HASKOIN_STORE_COINS_TX;
        if (outputs != next - first)
            return HASKOIN_STORE_COINS_OUTPUTS;

        size_t before = written;
        for (uint32_t index = 0; index < next - first; index++) {
            const uint8_t *value = take(&r, 8);
            uint64_t script_size = compact_size(&r);
            const uint8_t *script = take(&r, script_size);
            if (script == NULL || value == NULL)
                return HASKOIN_STORE_COINS_TX;
            if (!is_set(bits, bits_size, first_output + first + index))
                continue;
            if (written >= capacity)
                return HASKOIN_STORE_COINS_ROOM;
            struct haskoin_store_coins_output *output = &out[written++];
            output->tx = i;
            output->index = index;
            output->value = le64(value);
            output->script = (uint32_t)(script - block);
            output->script_size = (uint32_t)script_size;
        }
        size_t body_end = r.at;
        if (extended)
            skip_witness(&r, inputs);
        const uint8_t *lock_time = take(&r, 4);
        if (lock_time == NULL || r.at != r.size)
            return HASKOIN_STORE_COINS_TX;

        /* The id is the hash of the transaction without its marker, its
         * flags and its witness */
        struct haskoin_store_sha256_message *message =
            &waiting.messages[waiting.ids];
        if (extended) {
            *message = (struct haskoin_store_sha256_message){
                {{r.bytes, 4}, {r.bytes + body, body_end - body}, {lock_time, 4}},
                3};
        } else {
            *message = (struct haskoin_store_sha256_message){
                {{r.bytes, r.size}}, 1};
        }
        waiting.first[waiting.ids] = before;
        waiting.count[waiting.ids] = written - before;
        if (++waiting.ids == WINDOW)
            write_ids(&waiting, out);
    }
    if (waiting.ids > 0)
        write_ids(&waiting, out);
    *count = written;
    *stopped = 0;
    return HASKOIN_STORE_COINS_OK;
}
