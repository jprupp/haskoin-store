/*
 * The spend kernel of haskoin-store: the join of step 3 of the first
 * build, which gives each output of a range of heights the transaction
 * that spends it, and the input of that transaction.
 *
 * Why: step 2 leaves one spend record for each input. A record names the
 * output that an input spends by the height of the block that made it,
 * the first 8 bytes of the id of its transaction and its index in that
 * transaction. The file of spenders wants the number of the output in
 * the chain. Each record costs a search for its transaction and a write
 * at the place of its output, both at places of memory that the
 * processor cannot guess. The same loop in Haskell, on the same memory,
 * waits for the memory at each record. Here the loop asks for the memory
 * of the next records while it works on the present ones.
 *
 * The work is done for one range of heights at a time. Two arrays say
 * where the blocks of the range are: "tx_starts" has, for each block in
 * the order of the heights, the rank of its first transaction among the
 * transactions of the range, and "output_starts" the rank of its first
 * output among the outputs of the range. Each has "block_count" + 1
 * numbers: the last one is the count of the whole range. The numbers
 * start at 0 and rise.
 *
 * The index. haskoin_store_spend_index fills a table with open
 * addressing, of one slot of HASKOIN_STORE_SPEND_SLOT bytes for each
 * transaction of the range that has an output. A slot is two numbers of
 * 8 bytes, as the processor has them:
 *
 *   - the first 8 bytes of the id of the transaction;
 *   - in the low 23 bits the count of its outputs, in bit 23 the mark of
 *     a twin, and in the 40 bits above the rank of its first output
 *     among the outputs of the range.
 *
 * A slot of zeros is free. The slot where the search of an id starts is
 * its last 4 bytes, as the processor reads them, times the count of the
 * slots, divided by 2^32: an id is a hash, so no hash is computed. The
 * search goes from slot to slot, and from the last to the first, until
 * it finds its transaction or a free slot. The caller gives more slots
 * than the range has transactions, so one slot at least is free: 3 for 2
 * keep the search at 2 slots for a transaction that is there. The table
 * lives in memory only, for the time of one range: its layout is no
 * format, and may differ from one processor to another.
 *
 * The join. haskoin_store_spend_join goes through the spend records of a
 * packed block, as step 2 leaves them on the drive
 * (Haskoin.Store.Settled.Build.Packed says how each is written): the
 * height, the 8 bytes of the id, the index of the output, the number of
 * the spender and the index of its input. It unpacks 16 at a time, so
 * the records are never in memory whole. For
 * each, it finds the transaction with these 8 bytes whose first output
 * is one of the block of that height, and writes the spender at the rank
 * of the output in "part": HASKOIN_STORE_SPEND_PART bytes for each output
 * of the range, the number of the spender then the index of its input,
 * each of 4 bytes, the least significant first. An output that no record
 * spent yet holds HASKOIN_STORE_SPEND_NONE, ffffffff, as its spender;
 * its input is not read. It checks every record, and stops at the first
 * one that is wrong.
 *
 * Twins. Two transactions of one block with the same 8 bytes of id are
 * twins: the record does not say which one is spent. The index marks
 * them, and the join stops at a record that names twins and places
 * nothing for it. The caller settles that record with the whole ids,
 * and calls again with the records after it. Two transactions of two
 * blocks with the same 8 bytes are told apart by the height, with no
 * mark.
 *
 * The order of the checks of a record, which decides what the join
 * answers for a record that is wrong in several ways: its height, the
 * number of its spender, its transaction, twins, the index of its
 * output, and the spender that the output has already.
 *
 * The code is plain C11 for any processor: a number of a record is read
 * byte by byte, and a slot through memcpy, so neither the byte order nor
 * an alignment matters. The request for memory ahead is a hint of GCC
 * and Clang, and is left out with another compiler. No function
 * allocates memory, keeps a state or does input or output: several
 * threads can work at once, each on a range of its own.
 *
 * Haskoin.Store.Settled.Kernel.Spend is the Haskell binding, and
 * Haskoin.Store.Settled.Build.SpendJoin says in Haskell what the kernel must
 * answer.
 */

#ifndef HASKOIN_STORE_SPEND_H
#define HASKOIN_STORE_SPEND_H

#include <stddef.h>
#include <stdint.h>

/* Bytes of a slot of the index. */
#define HASKOIN_STORE_SPEND_SLOT 16

/* Bytes of a spend record, as the scanner writes it
 * (struct haskoin_store_scan_spend), each number with its most
 * significant byte first. */
#define HASKOIN_STORE_SPEND_RECORD 24

/* Bytes of the spender of an output in the part of a range: the number of
 * its transaction, then the index of its input. */
#define HASKOIN_STORE_SPEND_PART 8

/* What the part of a range holds as the spender of an output with no
 * spender. */
#define HASKOIN_STORE_SPEND_NONE 0xffffffffu

/* The most outputs of a transaction that a slot counts. */
#define HASKOIN_STORE_SPEND_MOST_OUTPUTS 0x7fffffu

/* What haskoin_store_spend_index answers. */
enum haskoin_store_spend_index_status {
    /* every transaction of the range that has an output is in the table */
    HASKOIN_STORE_SPEND_INDEXED = 0,
    /* The arrays of the blocks hold no number, do not start at 0 or do
     * not rise, or the slots are not more than the transactions, or are
     * 2^32 or more. Nothing was read or written. */
    HASKOIN_STORE_SPEND_BAD_LAYOUT = 1,
    /* The transaction at rank "failed" has its first output after the
     * one of the next transaction of its block, or after the last output
     * of the block. */
    HASKOIN_STORE_SPEND_BAD_PLACE = 2,
    /* The transaction at rank "failed" has more outputs than
     * HASKOIN_STORE_SPEND_MOST_OUTPUTS, or its first output has a rank
     * of 2^40 or more. */
    HASKOIN_STORE_SPEND_TOO_LARGE = 3,
};

/* A place between two records of a packed block: where the next record
 * starts, and the height and the spender of the record before it, which
 * are 0 at the start of a block. */
struct haskoin_store_spend_place {
    const uint8_t *next;
    uint32_t height;
    uint32_t spender;
};

/* What haskoin_store_spend_join answers. The record at rank "done" is
 * the one that the answer is about, and is not placed. */
enum haskoin_store_spend_join_status {
    /* every record is placed */
    HASKOIN_STORE_SPEND_JOINED = 0,
    /* the block of the record has several transactions with its 8 bytes
     * of id */
    HASKOIN_STORE_SPEND_TWINS = 1,
    /* the height of the record is not one of the range */
    HASKOIN_STORE_SPEND_HEIGHT_OUTSIDE = 2,
    /* the number of the spender is not below "chain_txs" */
    HASKOIN_STORE_SPEND_UNKNOWN_SPENDER = 3,
    /* the block at the height of the record has no transaction with its
     * 8 bytes of id */
    HASKOIN_STORE_SPEND_NO_TRANSACTION = 4,
    /* the transaction has no output with the index of the record */
    HASKOIN_STORE_SPEND_NO_OUTPUT = 5,
    /* The output has a spender already: "earlier" is its number. */
    HASKOIN_STORE_SPEND_SPENT_TWICE = 6,
};

/*
 * Fills the index of the transactions of a range.
 *
 * "ids" has 8 bytes for each transaction of the range, in the order of
 * the chain: the first 8 bytes of its id. "places" has 8 bytes for each:
 * struct haskoin_store_scan_tx_place, of which the second number, 4
 * bytes with the least significant first, is the position of the first
 * output of the transaction among the outputs of its block. "table" is
 * memory for "slots" slots, which the call fills whole.
 *
 * Sets "twins" to the count of the transactions that have the 8 bytes of
 * id of a transaction before them in their block. A transaction with no
 * output is not in the table: nothing spends from it.
 */
int haskoin_store_spend_index(
    const uint64_t *tx_starts, const uint64_t *output_starts,
    size_t block_count,
    const uint8_t *ids, const uint8_t *places,
    uint8_t *table, size_t slots,
    size_t *twins, size_t *failed);

/*
 * Places the spenders of the next "count" spend records of a packed
 * block, from "place" on, in the part of a range.
 *
 * "first_height" is the height of the first block of the range, and
 * "output_starts" and "block_count" are those that the table was filled
 * with. "chain_txs" is the count of the transactions of the whole chain:
 * the number of a spender is below it. "part" has
 * HASKOIN_STORE_SPEND_PART bytes for each output of the range.
 *
 * Sets "done" to the count of the records that were placed, which are
 * the first ones. When the join stops at a record, "stopped" is that
 * record, of HASKOIN_STORE_SPEND_RECORD bytes, and "place" is the place
 * after it: the caller can go on with the "count" - "done" - 1 records
 * that follow. The records must be whole, and not overlap the part.
 */
int haskoin_store_spend_join(
    uint32_t first_height, const uint64_t *output_starts, size_t block_count,
    uint32_t chain_txs,
    const uint8_t *table, size_t slots,
    struct haskoin_store_spend_place *place, size_t count,
    uint8_t *part,
    size_t *done, uint32_t *earlier, uint8_t *stopped);

#endif
