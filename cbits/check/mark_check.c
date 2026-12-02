/*
 * A check of the mark kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers. It marks arrays of 0 to
 * MAX_RECORDS funding records of chains of 1 to MAX_BLOCKS blocks, some
 * of them without an output, in the order of the chain, in the reverse
 * order and in a random order, so that the block of a record is the one
 * of the record before, one near it, and one far from it. It also gives
 * the kernel the records that it must refuse, and a chain without a
 * block.
 *
 * The records, the two arrays of the blocks and the bits are each an
 * allocation of its exact size, so that an access outside one is caught.
 * The result is checked by its definition, with a search of the block
 * from the first one: a record is marked when the bit of its output is
 * set, and nothing else of the records is changed.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_store_mark.h"

#define RECORD HASKOIN_STORE_MARK_RECORD
#define MAX_BLOCKS 60
#define MAX_RECORDS 300

static int failures = 0;

static void fail(const char *what, size_t blocks, size_t count)
{
    if (failures++ < 20)
        printf("FAIL %s: %zu blocks, %zu records\n", what, blocks, count);
}

/* splitmix64: a fixed sequence of numbers that look random */
static uint64_t seed = 0x13198a2e03707344u;

static uint64_t next_random(void)
{
    uint64_t z = (seed += 0x9e3779b97f4a7c15u);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9u;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebu;
    return z ^ (z >> 31);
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

/* Writes a record: a key, the transaction, the position and the amount,
 * each number with its most significant byte first. */
static void put_record(uint8_t *record, uint32_t tx, uint32_t position,
                       uint64_t amount)
{
    for (int i = 0; i < 12; i++)
        record[i] = (uint8_t)next_random();
    for (int i = 0; i < 4; i++) {
        record[12 + i] = (uint8_t)(tx >> (24 - 8 * i));
        record[16 + i] = (uint8_t)(position >> (24 - 8 * i));
    }
    for (int i = 0; i < 8; i++)
        record[20 + i] = (uint8_t)(amount >> (56 - 8 * i));
}

/* A chain: the two arrays of its blocks and the bits of its outputs. */
struct chain {
    size_t blocks;
    uint32_t *first_txs;
    uint64_t *first_outputs;
    uint64_t tx_count;
    uint8_t *bits;
};

static struct chain make_chain(size_t blocks)
{
    struct chain chain = {blocks, exact(blocks * sizeof(uint32_t)),
                          exact((blocks + 1) * sizeof(uint64_t)), 0, NULL};
    uint64_t outputs = 0;
    for (size_t b = 0; b < blocks; b++) {
        chain.first_txs[b] = (uint32_t)chain.tx_count;
        chain.first_outputs[b] = outputs;
        chain.tx_count += 1 + next_random() % 4;
        outputs += next_random() % 7;
    }
    chain.first_outputs[blocks] = outputs;
    size_t size = (size_t)((outputs + 7) / 8);
    chain.bits = exact(size);
    for (size_t i = 0; i < size; i++)
        chain.bits[i] = (uint8_t)next_random();
    return chain;
}

static void free_chain(struct chain chain)
{
    free(chain.bits);
    free(chain.first_outputs);
    free(chain.first_txs);
}

/* The block of a transaction of the chain, from the first block on. */
static size_t block_of(const struct chain *chain, uint32_t tx)
{
    size_t block = 0;
    while (block + 1 < chain->blocks && chain->first_txs[block + 1] <= tx)
        block++;
    return block;
}

/* Records of outputs of the chain, as many as asked unless the chain
 * has no output. "order" is 0 for the order of the chain, 1 for the
 * reverse order, 2 for a random order. */
static size_t make_records(const struct chain *chain, uint8_t *records,
                           size_t count, int order)
{
    if (chain->first_outputs[chain->blocks] == 0)
        return 0;
    for (size_t i = 0; i < count; i++) {
        uint32_t tx;
        size_t block;
        uint64_t outputs;
        size_t rank = order == 1 ? count - 1 - i : i;
        int random = order == 2;
        do {
            tx = random ? (uint32_t)(next_random() % chain->tx_count)
                        : (uint32_t)(rank * chain->tx_count / count);
            block = block_of(chain, tx);
            outputs = chain->first_outputs[block + 1] -
                      chain->first_outputs[block];
            /* A block without an output has no record: a random
             * transaction takes the place of this one */
            random = 1;
        } while (outputs == 0);
        put_record(records + i * RECORD, tx,
                   (uint32_t)(next_random() % outputs),
                   next_random() >> 14);
    }
    return count;
}

static void check_case(size_t blocks, size_t wanted, int order)
{
    struct chain chain = make_chain(blocks);
    uint8_t *records = exact(wanted * RECORD);
    size_t count = make_records(&chain, records, wanted, order);
    uint8_t *before = exact(count * RECORD);
    memcpy(before, records, count * RECORD);
    size_t done = 12345, marked = 12345, expected = 0;
    int status = haskoin_store_mark_unspent(
        records, count, chain.first_txs, chain.first_outputs, chain.blocks,
        chain.tx_count, chain.bits, &done, &marked);
    if (status != HASKOIN_STORE_MARK_OK || done != count)
        fail("refused", blocks, count);
    for (size_t i = 0; i < count; i++) {
        const uint8_t *was = before + i * RECORD;
        uint32_t tx = (uint32_t)was[12] << 24 | (uint32_t)was[13] << 16 |
                      (uint32_t)was[14] << 8 | was[15];
        uint32_t position = (uint32_t)was[16] << 24 |
                            (uint32_t)was[17] << 16 |
                            (uint32_t)was[18] << 8 | was[19];
        uint64_t output = chain.first_outputs[block_of(&chain, tx)] + position;
        int unspent = chain.bits[output / 8] >> (output % 8) & 1;
        uint8_t want[RECORD];
        memcpy(want, was, RECORD);
        if (unspent)
            want[HASKOIN_STORE_MARK_BYTE] |= HASKOIN_STORE_MARK_BIT;
        expected += (size_t)unspent;
        if (memcmp(records + i * RECORD, want, RECORD) != 0)
            fail("record", blocks, i);
    }
    if (marked != expected)
        fail("count of the marks", blocks, count);
    free(before);
    free(records);
    free_chain(chain);
}

/* One record that the kernel must refuse, after two that it takes: the
 * status, the rank where it stops, and the records left as they were
 * from that rank. */
static void check_refusal(const char *what, uint32_t tx, uint32_t position,
                          uint64_t amount, int wanted)
{
    /* Blocks of 2, 3 and 1 transactions and of 2, 0 and 4 outputs */
    uint32_t *first_txs = exact(3 * sizeof *first_txs);
    uint64_t *first_outputs = exact(4 * sizeof *first_outputs);
    uint8_t *bits = exact(1);
    uint8_t *records = exact(4 * RECORD);
    uint8_t *before = exact(4 * RECORD);
    first_txs[0] = 0, first_txs[1] = 2, first_txs[2] = 5;
    first_outputs[0] = 0, first_outputs[1] = 2, first_outputs[2] = 2;
    first_outputs[3] = 6;
    bits[0] = 0xff;
    put_record(records, 1, 1, 50);
    put_record(records + RECORD, 5, 3, 60);
    put_record(records + 2 * RECORD, tx, position, amount);
    put_record(records + 3 * RECORD, 0, 0, 70);
    memcpy(before, records, 4 * RECORD);
    size_t done = 99, marked = 99;
    int status = haskoin_store_mark_unspent(records, 4, first_txs,
                                              first_outputs, 3, 6, bits,
                                              &done, &marked);
    if (status != wanted || done != 2 || marked != 2)
        fail(what, 3, 4);
    if (memcmp(records + 2 * RECORD, before + 2 * RECORD, 2 * RECORD) != 0)
        fail("records after a refusal", 3, 4);
    free(before);
    free(records);
    free(bits);
    free(first_outputs);
    free(first_txs);
}

int main(void)
{
    for (size_t blocks = 1; blocks <= MAX_BLOCKS; blocks += 1 + blocks / 6)
        for (size_t count = 0; count <= MAX_RECORDS; count += 1 + count / 3)
            for (int order = 0; order < 3; order++)
                check_case(blocks, count, order);
    check_refusal("a transaction past the chain", 6, 0, 1,
                  HASKOIN_STORE_MARK_NO_TRANSACTION);
    check_refusal("the largest transaction number", UINT32_MAX, 0, 1,
                  HASKOIN_STORE_MARK_NO_TRANSACTION);
    check_refusal("a position past its block", 5, 4, 1,
                  HASKOIN_STORE_MARK_NO_OUTPUT);
    check_refusal("a block without an output", 3, 0, 1,
                  HASKOIN_STORE_MARK_NO_OUTPUT);
    check_refusal("the largest position", 0, UINT32_MAX, 1,
                  HASKOIN_STORE_MARK_NO_OUTPUT);
    check_refusal("an amount with the mark", 5, 0, (uint64_t)1 << 63,
                  HASKOIN_STORE_MARK_MARKED);
    size_t done = 99, marked = 99;
    uint8_t record[RECORD] = {0};
    if (haskoin_store_mark_unspent(record, 1, NULL, NULL, 0, 0, NULL, &done,
                                     &marked) != HASKOIN_STORE_MARK_NO_BLOCK ||
        done != 0 || marked != 0)
        fail("a chain without a block", 0, 1);
    if (haskoin_store_mark_unspent(NULL, 0, NULL, NULL, 0, 0, NULL, &done,
                                     &marked) != HASKOIN_STORE_MARK_NO_BLOCK)
        fail("no record and no block", 0, 0);
    printf("mark: %d failures\n", failures);
    return failures > 0;
}
