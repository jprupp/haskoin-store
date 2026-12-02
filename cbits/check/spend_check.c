/*
 * A check of the spend kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers. It makes ranges of blocks
 * with transactions of 0 to a few outputs, where some transactions have
 * the same 8 bytes of id, in one block and in two. It fills the index of
 * each range and joins spend records with it, most of them right and
 * some wrong in each way that the header names. It does what a caller
 * does: when the join stops at a record, it calls again with the
 * records after it.
 *
 * The ids, the places, the table, the records and the part are each an
 * allocation of its exact size, so that an access outside one is caught.
 * The table has one slot more than the range has transactions, or half
 * as many again, so the searches also go around its end.
 *
 * Each call is checked against the definition, written here as a search
 * through the transactions of the block of each record, one record at a
 * time: the status, the count of the records that were placed, the
 * earlier spender, and every byte of the part.
 *
 * Prints what failed and exits with 1, or exits with 0 after a line
 * that counts the joins by the status that they ended with.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_store_spend.h"

#define RECORD HASKOIN_STORE_SPEND_RECORD
#define NONE HASKOIN_STORE_SPEND_NONE
/* The ids that the transactions of a case share. */
#define POOL 6
/* The count of the transactions of the chain: a spender is below it. */
#define CHAIN_TXS 1000

static int failures = 0;

/* The joins that ended with each status, to show what the cases cover. */
static size_t ended[7];

static void fail(const char *what, size_t number)
{
    if (failures++ < 20)
        printf("FAIL %s (%zu)\n", what, number);
}

/* splitmix64: a fixed sequence of numbers that look random */
static uint64_t seed = 0x243f6a8885a308d3u;

static uint64_t next_random(void)
{
    uint64_t z = (seed += 0x9e3779b97f4a7c15u);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9u;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebu;
    return z ^ (z >> 31);
}

static size_t below(size_t limit)
{
    return (size_t)(next_random() % limit);
}

/* An allocation of exactly "size" bytes, to be freed with free(). */
static void *exact(size_t size)
{
    void *memory = malloc(size + (size == 0));
    if (memory == NULL) {
        printf("no memory\n");
        exit(1);
    }
    return memory;
}

static void put_big32(uint8_t *bytes, uint32_t number)
{
    bytes[0] = (uint8_t)(number >> 24);
    bytes[1] = (uint8_t)(number >> 16);
    bytes[2] = (uint8_t)(number >> 8);
    bytes[3] = (uint8_t)number;
}

static uint32_t big32(const uint8_t *bytes)
{
    return (uint32_t)bytes[0] << 24 | (uint32_t)bytes[1] << 16 |
           (uint32_t)bytes[2] << 8 | bytes[3];
}

static void put_little32(uint8_t *bytes, uint32_t number)
{
    bytes[0] = (uint8_t)number;
    bytes[1] = (uint8_t)(number >> 8);
    bytes[2] = (uint8_t)(number >> 16);
    bytes[3] = (uint8_t)(number >> 24);
}

static uint32_t little32(const uint8_t *bytes)
{
    return (uint32_t)bytes[3] << 24 | (uint32_t)bytes[2] << 16 |
           (uint32_t)bytes[1] << 8 | bytes[0];
}

/* A range of blocks, as the kernel takes it. */
typedef struct {
    uint32_t first_height;
    size_t blocks, txs, outputs;
    uint64_t *tx_starts, *output_starts;
    uint8_t *ids, *places;
} range_t;

/* The count of the outputs of a transaction of a block, and the rank of
 * its first output in the range. */
static uint64_t outputs_of(const range_t *r, size_t block, uint64_t tx,
                           uint64_t *first)
{
    uint64_t base = r->output_starts[block];
    uint64_t position = little32(r->places + tx * 8 + 4);
    uint64_t next = tx + 1 < r->tx_starts[block + 1]
                        ? little32(r->places + (tx + 1) * 8 + 4)
                        : r->output_starts[block + 1] - base;
    *first = base + position;
    return next - position;
}

/* A range with "blocks" blocks of up to "most_txs" transactions of up to
 * "most_outputs" outputs each. About half of the transactions take their
 * id from a pool, so some share it. */
static range_t make_range(size_t blocks, size_t most_txs, size_t most_outputs)
{
    range_t r;
    uint8_t pool[POOL][8];
    for (size_t i = 0; i < POOL; i++)
        for (size_t j = 0; j < 8; j++)
            pool[i][j] = (uint8_t)next_random();
    r.first_height = (uint32_t)below(1000);
    r.blocks = blocks;
    r.tx_starts = exact((blocks + 1) * sizeof(uint64_t));
    r.output_starts = exact((blocks + 1) * sizeof(uint64_t));
    /* The counts first, for allocations of the exact size */
    size_t *tx_counts = exact(blocks * sizeof(size_t));
    r.txs = 0;
    for (size_t b = 0; b < blocks; b++) {
        tx_counts[b] = below(most_txs + 1);
        r.tx_starts[b] = r.txs;
        r.txs += tx_counts[b];
    }
    r.tx_starts[blocks] = r.txs;
    r.ids = exact(r.txs * 8);
    r.places = exact(r.txs * 8);
    r.outputs = 0;
    size_t tx = 0;
    for (size_t b = 0; b < blocks; b++) {
        size_t position = 0;
        r.output_starts[b] = r.outputs;
        for (size_t i = 0; i < tx_counts[b]; i++, tx++) {
            if (below(2) == 0)
                memcpy(r.ids + tx * 8, pool[below(POOL)], 8);
            else
                for (size_t j = 0; j < 8; j++)
                    r.ids[tx * 8 + j] = (uint8_t)next_random();
            /* The offset of the transaction in its block is not read */
            put_little32(r.places + tx * 8, (uint32_t)next_random());
            put_little32(r.places + tx * 8 + 4, (uint32_t)position);
            position += below(most_outputs + 1);
        }
        r.outputs += position;
    }
    r.output_starts[blocks] = r.outputs;
    free(tx_counts);
    return r;
}

static void free_range(range_t *r)
{
    free(r->tx_starts);
    free(r->output_starts);
    free(r->ids);
    free(r->places);
}

/* The transactions that have an output and the id of a transaction with
 * an output before them in their block. */
static size_t twins_of(const range_t *r)
{
    size_t twins = 0;
    for (size_t b = 0; b < r->blocks; b++)
        for (uint64_t tx = r->tx_starts[b]; tx < r->tx_starts[b + 1]; tx++) {
            uint64_t first;
            if (outputs_of(r, b, tx, &first) == 0)
                continue;
            for (uint64_t before = r->tx_starts[b]; before < tx; before++)
                if (outputs_of(r, b, before, &first) != 0 &&
                    memcmp(r->ids + before * 8, r->ids + tx * 8, 8) == 0) {
                    twins++;
                    break;
                }
        }
    return twins;
}

/* What the header says of one record, with the part as it is: its
 * status, and the earlier spender. A record that is right is placed. */
static int model_record(const range_t *r, const uint8_t *record,
                        uint8_t *part, uint32_t *earlier)
{
    uint32_t height = big32(record);
    uint32_t output = big32(record + 12);
    uint32_t spender = big32(record + 16);
    if (height < r->first_height || height - r->first_height >= r->blocks)
        return HASKOIN_STORE_SPEND_HEIGHT_OUTSIDE;
    if (spender >= CHAIN_TXS)
        return HASKOIN_STORE_SPEND_UNKNOWN_SPENDER;
    size_t block = height - r->first_height;
    size_t found = 0;
    uint64_t first = 0, count = 0;
    for (uint64_t tx = r->tx_starts[block]; tx < r->tx_starts[block + 1]; tx++) {
        uint64_t its_first;
        uint64_t its_count = outputs_of(r, block, tx, &its_first);
        if (its_count != 0 && memcmp(r->ids + tx * 8, record + 4, 8) == 0) {
            found++;
            first = its_first;
            count = its_count;
        }
    }
    if (found == 0)
        return HASKOIN_STORE_SPEND_NO_TRANSACTION;
    if (found > 1)
        return HASKOIN_STORE_SPEND_TWINS;
    if (output >= count)
        return HASKOIN_STORE_SPEND_NO_OUTPUT;
    uint8_t *place = part + (first + output) * 4;
    if (little32(place) != NONE) {
        *earlier = little32(place);
        return HASKOIN_STORE_SPEND_SPENT_TWICE;
    }
    put_little32(place, spender);
    return HASKOIN_STORE_SPEND_JOINED;
}

/* A spend record: most name an output of the range, and some are wrong
 * in one of the ways of the header. */
static void make_record(const range_t *r, uint8_t *record)
{
    uint32_t height = r->first_height + (uint32_t)below(r->blocks + 1);
    uint32_t spender = (uint32_t)below(CHAIN_TXS);
    for (size_t j = 0; j < 8; j++)
        record[4 + j] = (uint8_t)next_random();
    if (r->blocks != 0 && below(20) != 0) {
        /* A transaction of a block, by its id. 1 time in 8 with the
         * height of another block. */
        size_t block = below(r->blocks);
        size_t count = (size_t)(r->tx_starts[block + 1] - r->tx_starts[block]);
        if (count != 0)
            memcpy(record + 4, r->ids + (r->tx_starts[block] + below(count)) * 8, 8);
        height = r->first_height + (uint32_t)(below(8) == 0 ? below(r->blocks) : block);
    } else if (below(2) == 0 && r->first_height != 0) {
        height = r->first_height - 1;
    }
    if (below(30) == 0)
        spender = CHAIN_TXS + (uint32_t)below(3);
    put_big32(record, height);
    /* an index that most transactions have, or not */
    put_big32(record + 12, (uint32_t)below(below(4) == 0 ? 8 : 3));
    put_big32(record + 16, spender);
}

/* One case: a range, its index with "slots" slots, and "count" records
 * joined as a caller does. */
static void check_case(size_t number, const range_t *r, size_t slots, size_t count)
{
    uint8_t *table = exact(slots * HASKOIN_STORE_SPEND_SLOT);
    uint8_t *records = exact(count * RECORD);
    uint8_t *part = exact(r->outputs * 4);
    uint8_t *model = exact(r->outputs * 4);
    memset(part, 0xff, r->outputs * 4);
    memset(model, 0xff, r->outputs * 4);
    for (size_t i = 0; i < count; i++)
        make_record(r, records + i * RECORD);

    size_t twins = 99, failed = 99;
    int status = haskoin_store_spend_index(r->tx_starts, r->output_starts, r->blocks,
                                             r->ids, r->places, table, slots,
                                             &twins, &failed);
    if (status != HASKOIN_STORE_SPEND_INDEXED)
        fail("the index refuses a range that is right", number);
    else if (twins != twins_of(r))
        fail("the count of the twins", number);

    size_t from = 0;
    while (status == HASKOIN_STORE_SPEND_INDEXED) {
        size_t done = 99;
        uint32_t earlier = 99, model_earlier = 0;
        int joined = haskoin_store_spend_join(
            r->first_height, r->output_starts, r->blocks, CHAIN_TXS, table, slots,
            count == from ? NULL : records + from * RECORD, count - from, part,
            &done, &earlier);
        size_t model_done = 0;
        int expected = HASKOIN_STORE_SPEND_JOINED;
        while (from + model_done < count) {
            expected = model_record(r, records + (from + model_done) * RECORD,
                                    model, &model_earlier);
            if (expected != HASKOIN_STORE_SPEND_JOINED)
                break;
            model_done++;
        }
        if (joined != expected)
            fail("the status of a join", number);
        if (joined >= 0 && joined < 7)
            ended[joined]++;
        if (done != model_done)
            fail("the count of the records that a join placed", number);
        if (expected == HASKOIN_STORE_SPEND_SPENT_TWICE && earlier != model_earlier)
            fail("the earlier spender of an output", number);
        if (memcmp(part, model, r->outputs * 4) != 0)
            fail("the part after a join", number);
        if (joined != expected || done != model_done ||
            joined == HASKOIN_STORE_SPEND_JOINED)
            break;
        from += done + 1;
    }
    free(table);
    free(records);
    free(part);
    free(model);
}

/* The index of a range that is given whole, with the status and the
 * rank that it must answer. */
static void check_refused(const char *what, const uint64_t *tx_starts,
                          const uint64_t *output_starts, size_t blocks,
                          const uint32_t *positions, size_t txs, size_t slots,
                          int expected, size_t expected_failed)
{
    uint8_t *ids = exact(txs * 8);
    uint8_t *places = exact(txs * 8);
    /* A layout that is refused touches no table */
    uint8_t *table = expected == HASKOIN_STORE_SPEND_BAD_LAYOUT
                         ? NULL
                         : exact(slots * HASKOIN_STORE_SPEND_SLOT);
    for (size_t tx = 0; tx < txs; tx++) {
        memset(ids + tx * 8, (int)(tx + 1), 8);
        put_little32(places + tx * 8, 0);
        put_little32(places + tx * 8 + 4, positions[tx]);
    }
    size_t twins = 99, failed = 99;
    int status = haskoin_store_spend_index(tx_starts, output_starts, blocks, ids, places,
                                             table, slots, &twins, &failed);
    if (status != expected || failed != expected_failed)
        fail(what, (size_t)status);
    free(ids);
    free(places);
    free(table);
}

static void check_refusals(void)
{
    const uint64_t none[] = {0, 0};
    const uint64_t two[] = {0, 2};
    const uint64_t one_each[] = {0, 1, 2};
    const uint64_t five[] = {0, 5};
    const uint64_t five_each[] = {0, 5, 10};
    const uint64_t from_one[] = {1, 2};
    const uint64_t falling[] = {0, 2, 1};
    const uint32_t in_order[] = {0, 3};
    const uint32_t swapped[] = {3, 1};
    const uint32_t past_block[] = {0, 6};

    check_refused("starts of transactions that do not start at 0", from_one,
                  five, 1, in_order, 2, 4, HASKOIN_STORE_SPEND_BAD_LAYOUT, 0);
    check_refused("starts of transactions that fall", falling, five_each, 2,
                  in_order, 2, 4, HASKOIN_STORE_SPEND_BAD_LAYOUT, 0);
    check_refused("starts of outputs that fall", one_each, falling, 2,
                  in_order, 2, 4, HASKOIN_STORE_SPEND_BAD_LAYOUT, 0);
    check_refused("as many slots as transactions", two, five, 1, in_order, 2,
                  2, HASKOIN_STORE_SPEND_BAD_LAYOUT, 0);
#if SIZE_MAX > 0xffffffffu
    check_refused("2^32 slots", two, five, 1, in_order, 2,
                  (size_t)1 << 32, HASKOIN_STORE_SPEND_BAD_LAYOUT, 0);
#endif
    check_refused("a range that is right", two, five, 1, in_order, 2, 3,
                  HASKOIN_STORE_SPEND_INDEXED, 0);
    check_refused("a first output after the one of the next transaction", two,
                  five, 1, swapped, 2, 3, HASKOIN_STORE_SPEND_BAD_PLACE, 0);
    check_refused("a first output after the outputs of the block", two, five,
                  1, past_block, 2, 3, HASKOIN_STORE_SPEND_BAD_PLACE, 0);
    /* The second transaction of the range, alone in the second block:
     * the rank that is answered is the one in the range */
    check_refused("a first output after the outputs of the second block",
                  one_each, five_each, 2, past_block, 2, 3,
                  HASKOIN_STORE_SPEND_BAD_PLACE, 1);
    {
        /* One transaction with one output more than a slot counts */
        const uint64_t many[] = {0, (uint64_t)HASKOIN_STORE_SPEND_MOST_OUTPUTS + 1};
        const uint64_t single[] = {0, 1};
        const uint32_t at_start[] = {0};
        check_refused("more outputs than a slot counts", single, many, 1,
                      at_start, 1, 2, HASKOIN_STORE_SPEND_TOO_LARGE, 0);
        const uint64_t most[] = {0, (uint64_t)HASKOIN_STORE_SPEND_MOST_OUTPUTS};
        check_refused("as many outputs as a slot counts", single, most, 1,
                      at_start, 1, 2, HASKOIN_STORE_SPEND_INDEXED, 0);
        /* A block with no transaction and 2^40 outputs, then one
         * transaction: its first output has the rank 2^40 */
        const uint64_t late[] = {0, 0, 1};
        const uint64_t far[] = {0, (uint64_t)1 << 40, ((uint64_t)1 << 40) + 1};
        check_refused("a first output at the rank 2^40", late, far, 2,
                      at_start, 1, 2, HASKOIN_STORE_SPEND_TOO_LARGE, 0);
    }
    /* No block: nothing to index, and every record is outside */
    check_refused("a range with no block", none, none, 0, in_order, 0, 1,
                  HASKOIN_STORE_SPEND_INDEXED, 0);
}

int main(void)
{
    check_refusals();
    for (size_t number = 0; number < 4000; number++) {
        /* Small ranges, where most records hit an output that is spent,
         * and larger ones, where whole batches are placed */
        int large = below(3) == 0;
        range_t r = make_range(below(large ? 40 : 7), large ? 8 : 5, large ? 6 : 4);
        size_t slots = below(2) == 0 ? r.txs + 1 : r.txs + r.txs / 2 + 1;
        check_case(number, &r, slots, below(large ? 300 : 70));
        free_range(&r);
    }
    if (failures != 0) {
        printf("%d checks of the spend kernel failed\n", failures);
        return 1;
    }
    printf("spend: all checks passed. Joins that ended as placed %zu, twins %zu, "
           "height outside %zu, unknown spender %zu, no transaction %zu, "
           "no output %zu, spent twice %zu\n",
           ended[0], ended[1], ended[2], ended[3], ended[4], ended[5], ended[6]);
    return 0;
}
