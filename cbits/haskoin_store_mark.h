/*
 * The mark kernel of haskoin-store: marks each funding record of a
 * bucket whose output is unspent.
 *
 * Why: step 4 of the first build writes, for each address, the outputs
 * that nothing spends. A funding record of step 2 names its output by
 * the number of its transaction and by its position among the outputs
 * of its block, and step 3 leaves one bit for each output number. The
 * output number is the number of the first output of the block, plus the
 * position. So each of the 3.7 billion funding records of mainnet needs
 * the block of its transaction, then one bit among 4 billion.
 *
 * The contract. A record is HASKOIN_STORE_MARK_RECORD bytes, as the
 * scanner writes it (struct haskoin_store_scan_funding): the address
 * key, the transaction number, the position, the amount, each number
 * with its most significant byte first, and the rest of the hash of the
 * script, which the kernel does not read. Two arrays say where the blocks
 * are: "first_txs" has the number of the first transaction of each
 * block, in the order of the heights, and "first_outputs" the number of
 * its first output, then the count of the outputs of the chain. The bit
 * of output number N is bit N modulo 8 of byte N divided by 8 of "bits",
 * where bit 0 is the least significant: the layout of the file of step
 * 3. The kernel sets the most significant bit of the amount of each
 * record whose bit is set: HASKOIN_STORE_MARK_BIT of the byte at
 * HASKOIN_STORE_MARK_BYTE. No amount of a chain has that bit: all the
 * coins of Bitcoin are below 2^51 satoshis. A record that has it already
 * is refused, so a mark is never mistaken for an amount.
 *
 * The mark is in the record because the record is then sorted: the sort
 * kernel moves the records, and the mark moves with its record. The key
 * of that sort ends before the amount, so the mark changes no order.
 *
 * Why before the sort, and why this is cheap. The records of a bucket
 * file are in the order in which the scans of step 2 wrote them: a few
 * thousand records of one block file, then those of another. Records
 * that follow each other are of the same block or of a block near it. So
 * the kernel keeps the block of the last record, and tries it and the
 * few blocks after it before it searches by halves in "first_txs". And
 * the bits that it reads are near the bits that it has just read: the
 * processor has them already. After the sort, the records are in the
 * order of a hash, and each one would wait for a search of 20 steps and
 * for a bit that is anywhere in 0.5 GB of memory.
 *
 * Any order of the records gives the same marks: a bucket in another
 * order is only slower.
 *
 * The code is plain C11 for any processor: a number of a record is read
 * byte by byte, so neither the byte order nor an alignment matters. The
 * function allocates no memory, keeps no state and does no input or
 * output: several threads can mark at once, each its own records, with
 * the same arrays and the same bits.
 *
 * Haskoin.Store.Settled.Kernel.Mark is the Haskell binding, and
 * Haskoin.Store.Settled.Build.UnspentMark the same rules in Haskell.
 */

#ifndef HASKOIN_STORE_MARK_H
#define HASKOIN_STORE_MARK_H

#include <stddef.h>
#include <stdint.h>

/* Bytes of a funding record. */
#define HASKOIN_STORE_MARK_RECORD 48

/* Where the mark is in a record: the first byte of the amount. */
#define HASKOIN_STORE_MARK_BYTE 20

/* The mark: the most significant bit of the amount. */
#define HASKOIN_STORE_MARK_BIT 0x80

/* What a call answers. */
enum haskoin_store_mark_status {
    HASKOIN_STORE_MARK_OK = 0,
    /* The chain has no block. Nothing was read. */
    HASKOIN_STORE_MARK_NO_BLOCK = 1,
    /* The call stopped at a record whose transaction number is not below
     * the count of the transactions of the chain. */
    HASKOIN_STORE_MARK_NO_TRANSACTION = 2,
    /* The call stopped at a record whose position is not below the count
     * of the outputs of the block of its transaction. */
    HASKOIN_STORE_MARK_NO_OUTPUT = 3,
    /* The call stopped at a record whose amount has its most significant
     * bit set: it is marked already, or it is no amount. */
    HASKOIN_STORE_MARK_MARKED = 4,
};

/*
 * Marks each of the "count" records at "records" whose output has its
 * bit set in "bits". The chain has "block_count" blocks and "tx_count"
 * transactions. "first_txs" has "block_count" numbers, which start at 0
 * and rise, and "first_outputs" has "block_count" + 1 numbers, which
 * start at 0 and do not fall. "bits" has one bit for each output of the
 * chain: the last number of "first_outputs", divided by 8 and rounded
 * up, in bytes.
 *
 * Sets "done" to the count of the records that were read, which are the
 * first ones: all of them, unless the call stopped at a record that it
 * refuses, which is then the record at that rank, and is left as it was.
 * The records before it are marked. Sets "marked" to the count of the
 * records that the call marked.
 *
 * "records" may be NULL when "count" is 0.
 */
int haskoin_store_mark_unspent(uint8_t *records, size_t count,
                                 const uint32_t *first_txs,
                                 const uint64_t *first_outputs,
                                 size_t block_count, uint64_t tx_count,
                                 const uint8_t *bits, size_t *done,
                                 size_t *marked);

#endif
