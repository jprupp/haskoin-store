/*
 * The join of the spend records of a range of heights with the
 * transactions of the range. haskoin_store_spend.h says why and how to
 * use it.
 *
 * Both loops work on BATCH items at a time, in passes. A pass computes
 * where each item of the batch will read or write and asks the processor
 * for that memory. The next pass, which uses it, comes when the requests
 * of the whole batch are on their way: the processor then waits for 16
 * places of memory at once and not for one after the other. The last
 * pass of a batch writes in the order of the items, so the result is the
 * one of a loop that takes one item at a time.
 */

#include <string.h>

#include "haskoin_store_spend.h"

#define SLOT HASKOIN_STORE_SPEND_SLOT
#define PART HASKOIN_STORE_SPEND_PART
#define NONE HASKOIN_STORE_SPEND_NONE
#define MOST_OUTPUTS ((uint64_t)HASKOIN_STORE_SPEND_MOST_OUTPUTS)

/* The mark of a twin, and where the rank of the first output starts. */
#define TWIN ((uint64_t)1 << 23)
#define FIRST_SHIFT 24
/* The ranks of first outputs that a slot holds: 40 bits. */
#define MOST_FIRST ((uint64_t)1 << 40)

/* The items that are worked on together. */
#define BATCH 16

_Static_assert(HASKOIN_STORE_SPEND_RECORD == 24, "a spend record is the 8 bytes of an id and four numbers");
_Static_assert(SLOT == 2 * sizeof(uint64_t), "a slot is two numbers of 8 bytes");

#if defined(__GNUC__) || defined(__clang__)
#define FETCH_TO_READ(address) __builtin_prefetch((address), 0)
#define FETCH_TO_WRITE(address) __builtin_prefetch((address), 1)
#else
#define FETCH_TO_READ(address) ((void)(address))
#define FETCH_TO_WRITE(address) ((void)(address))
#endif

static inline void put_big32(uint8_t *bytes, uint32_t number)
{
    bytes[0] = (uint8_t)(number >> 24);
    bytes[1] = (uint8_t)(number >> 16);
    bytes[2] = (uint8_t)(number >> 8);
    bytes[3] = (uint8_t)number;
}

/* A number of 4 bytes, least significant byte first. */
static inline uint32_t little32(const uint8_t *bytes)
{
    return (uint32_t)bytes[3] << 24 | (uint32_t)bytes[2] << 16 |
           (uint32_t)bytes[1] << 8 | bytes[0];
}

static inline void put_little32(uint8_t *bytes, uint32_t number)
{
    bytes[0] = (uint8_t)number;
    bytes[1] = (uint8_t)(number >> 8);
    bytes[2] = (uint8_t)(number >> 16);
    bytes[3] = (uint8_t)(number >> 24);
}

/* 8 bytes of an id as a number, as the processor reads them. */
static inline uint64_t key_of(const uint8_t *bytes)
{
    uint64_t key;
    memcpy(&key, bytes, 8);
    return key;
}

/* A number of a packed record, 7 bits in a byte, the least significant
 * ones first. Moves the pointer after it. */
static inline uint64_t packed_number(const uint8_t **from)
{
    uint64_t number = 0;
    unsigned shift = 0;
    uint8_t byte;
    do {
        byte = *(*from)++;
        number |= (uint64_t)(byte & 0x7f) << (shift & 63);
        shift += 7;
    } while (byte & 0x80);
    return number;
}

/* A number that is packed as a step from the one before: twice the
 * difference, or for a negative one, twice its size less 1. */
static inline uint32_t packed_step(const uint8_t **from, uint32_t before)
{
    const uint64_t step = packed_number(from);
    const uint32_t half = (uint32_t)(step >> 1);
    return step & 1 ? before + ~half : before + half;
}

/* A spend record in numbers. */
struct spend {
    uint64_t key;
    uint32_t height, output, spender, input;
};

/* Unpacks the record at a place, and moves the place after it. */
static inline struct spend next_spend(struct haskoin_store_spend_place *place)
{
    struct spend spend;
    spend.height = place->height = packed_step(&place->next, place->height);
    spend.key = key_of(place->next);
    place->next += 8;
    spend.output = (uint32_t)packed_number(&place->next);
    spend.spender = place->spender = packed_step(&place->next, place->spender);
    spend.input = (uint32_t)packed_number(&place->next);
    return spend;
}

/* The slot where the search of a key starts: below "slots", as the high
 * half of the key is below 2^32. */
static inline size_t home_of(uint64_t key, size_t slots)
{
    return (size_t)((key >> 32) * (uint64_t)slots >> 32);
}

static inline uint64_t slot_key(const uint8_t *table, size_t slot)
{
    return key_of(table + slot * SLOT);
}

static inline uint64_t slot_value(const uint8_t *table, size_t slot)
{
    return key_of(table + slot * SLOT + 8);
}

static inline void put_value(uint8_t *table, size_t slot, uint64_t value)
{
    memcpy(table + slot * SLOT + 8, &value, 8);
}

/* Whether "count" + 1 numbers start at 0 and rise. */
static int rises(const uint64_t *numbers, size_t count)
{
    if (numbers[0] != 0)
        return 0;
    for (size_t i = 0; i < count; i++)
        if (numbers[i] > numbers[i + 1])
            return 0;
    return 1;
}

/* Puts a transaction in the first free slot from its home. A slot on the
 * way that holds the same key for a transaction of the same block, whose
 * first output is "base", is a twin: both get the mark. Says whether
 * there was one. */
static inline int insert(uint8_t *table, size_t slots, size_t slot,
                         uint64_t key, uint64_t value, uint64_t base)
{
    int twin = 0;
    for (;;) {
        uint64_t held = slot_value(table, slot);
        if (held == 0) {
            memcpy(table + slot * SLOT, &key, 8);
            put_value(table, slot, twin ? value | TWIN : value);
            return twin;
        }
        /* The transactions of the blocks before have their outputs
         * before the first output of this block */
        if (slot_key(table, slot) == key && held >> FIRST_SHIFT >= base) {
            twin = 1;
            if (!(held & TWIN))
                put_value(table, slot, held | TWIN);
        }
        slot = slot + 1 == slots ? 0 : slot + 1;
    }
}

int haskoin_store_spend_index(
    const uint64_t *tx_starts, const uint64_t *output_starts,
    size_t block_count,
    const uint8_t *ids, const uint8_t *places,
    uint8_t *table, size_t slots,
    size_t *twins, size_t *failed)
{
    *twins = 0;
    *failed = 0;
    if (tx_starts == NULL || output_starts == NULL ||
        !rises(tx_starts, block_count) || !rises(output_starts, block_count))
        return HASKOIN_STORE_SPEND_BAD_LAYOUT;
    const uint64_t txs = tx_starts[block_count];
    if ((uint64_t)slots <= txs || (uint64_t)slots >= (uint64_t)1 << 32)
        return HASKOIN_STORE_SPEND_BAD_LAYOUT;
    memset(table, 0, slots * SLOT);

    uint64_t keys[BATCH], values[BATCH], bases[BATCH];
    size_t homes[BATCH];
    size_t held = 0;
    size_t found = 0;
    for (size_t block = 0; block < block_count; block++) {
        const uint64_t base = output_starts[block];
        const uint64_t outputs = output_starts[block + 1] - base;
        const uint64_t end = tx_starts[block + 1];
        for (uint64_t tx = tx_starts[block]; tx < end; tx++) {
            uint64_t position = little32(places + tx * 8 + 4);
            uint64_t next = tx + 1 < end ? little32(places + (tx + 1) * 8 + 4) : outputs;
            if (next < position || next > outputs) {
                *failed = (size_t)tx;
                return HASKOIN_STORE_SPEND_BAD_PLACE;
            }
            uint64_t count = next - position;
            uint64_t first = base + position;
            if (count > MOST_OUTPUTS || first >= MOST_FIRST) {
                *failed = (size_t)tx;
                return HASKOIN_STORE_SPEND_TOO_LARGE;
            }
            if (count == 0)
                continue;
            uint64_t key = key_of(ids + tx * 8);
            keys[held] = key;
            values[held] = first << FIRST_SHIFT | count;
            bases[held] = base;
            homes[held] = home_of(key, slots);
            FETCH_TO_WRITE(table + homes[held] * SLOT);
            if (++held == BATCH) {
                for (size_t i = 0; i < BATCH; i++)
                    found += (size_t)insert(table, slots, homes[i], keys[i], values[i], bases[i]);
                held = 0;
            }
        }
    }
    for (size_t i = 0; i < held; i++)
        found += (size_t)insert(table, slots, homes[i], keys[i], values[i], bases[i]);
    *twins = found;
    return HASKOIN_STORE_SPEND_INDEXED;
}

int haskoin_store_spend_join(
    uint32_t first_height, const uint64_t *output_starts, size_t block_count,
    uint32_t chain_txs,
    const uint8_t *table, size_t slots,
    struct haskoin_store_spend_place *place, size_t count,
    uint8_t *part,
    size_t *done, uint32_t *earlier, uint8_t *stopped)
{
    *done = 0;
    *earlier = 0;

    /* What the passes of a batch hand on, for each record: what is wrong
     * with it so far, where its search starts, the outputs of its block,
     * and then the place of its output in the part */
    int status[BATCH];
    uint64_t keys[BATCH], lows[BATCH], highs[BATCH];
    size_t homes[BATCH];
    uint32_t outputs[BATCH], spenders[BATCH], inputs[BATCH];
    uint8_t *places[BATCH];

    for (size_t from = 0; from < count; from += BATCH) {
        const size_t batch = count - from < BATCH ? count - from : BATCH;

        const struct haskoin_store_spend_place start = *place;

        /* The fields of each record, and the slot of its search */
        for (size_t i = 0; i < batch; i++) {
            const struct spend spend = next_spend(place);
            const uint32_t height = spend.height;
            outputs[i] = spend.output;
            spenders[i] = spend.spender;
            inputs[i] = spend.input;
            if (height < first_height || height - first_height >= block_count) {
                status[i] = HASKOIN_STORE_SPEND_HEIGHT_OUTSIDE;
                continue;
            }
            if (spenders[i] >= chain_txs) {
                status[i] = HASKOIN_STORE_SPEND_UNKNOWN_SPENDER;
                continue;
            }
            status[i] = HASKOIN_STORE_SPEND_JOINED;
            keys[i] = spend.key;
            lows[i] = output_starts[height - first_height];
            highs[i] = output_starts[height - first_height + 1];
            homes[i] = home_of(keys[i], slots);
            FETCH_TO_READ(table + homes[i] * SLOT);
        }

        /* The transaction of each record, and the place of its output */
        for (size_t i = 0; i < batch; i++) {
            if (status[i] != HASKOIN_STORE_SPEND_JOINED)
                continue;
            size_t slot = homes[i];
            uint64_t value;
            for (;;) {
                value = slot_value(table, slot);
                if (value == 0)
                    break;
                const uint64_t first = value >> FIRST_SHIFT;
                if (slot_key(table, slot) == keys[i] && first >= lows[i] && first < highs[i])
                    break;
                slot = slot + 1 == slots ? 0 : slot + 1;
            }
            if (value == 0) {
                status[i] = HASKOIN_STORE_SPEND_NO_TRANSACTION;
            } else if (value & TWIN) {
                status[i] = HASKOIN_STORE_SPEND_TWINS;
            } else if (outputs[i] >= (value & MOST_OUTPUTS)) {
                status[i] = HASKOIN_STORE_SPEND_NO_OUTPUT;
            } else {
                places[i] = part + ((value >> FIRST_SHIFT) + outputs[i]) * PART;
                FETCH_TO_WRITE(places[i]);
            }
        }

        /* The spenders, in the order of the records */
        for (size_t i = 0; i < batch; i++) {
            if (status[i] == HASKOIN_STORE_SPEND_JOINED) {
                const uint32_t held = little32(places[i]);
                if (held == NONE) {
                    put_little32(places[i], spenders[i]);
                    put_little32(places[i] + 4, inputs[i]);
                    continue;
                }
                *earlier = held;
                status[i] = HASKOIN_STORE_SPEND_SPENT_TWICE;
            }
            /* The record again, for the caller, and the place after it */
            *place = start;
            struct spend spend = next_spend(place);
            for (size_t before = 0; before < i; before++)
                spend = next_spend(place);
            put_big32(stopped, spend.height);
            memcpy(stopped + 4, &spend.key, 8);
            put_big32(stopped + 12, spend.output);
            put_big32(stopped + 16, spend.spender);
            put_big32(stopped + 20, spend.input);
            *done = from + i;
            return status[i];
        }
    }
    *done = count;
    return HASKOIN_STORE_SPEND_JOINED;
}
