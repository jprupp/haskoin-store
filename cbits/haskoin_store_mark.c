/*
 * The marks of the funding records whose output is unspent.
 * haskoin_store_mark.h says why and how to use it.
 */

#include "haskoin_store_mark.h"
#include "haskoin_store_scan.h"

#include <stddef.h>

/* The records are those that the scanner writes. */
_Static_assert(HASKOIN_STORE_MARK_RECORD == sizeof(struct haskoin_store_scan_funding) &&
                   HASKOIN_STORE_MARK_BYTE == offsetof(struct haskoin_store_scan_funding, amount),
               "the mark kernel reads the funding records of the scanner");

#define RECORD HASKOIN_STORE_MARK_RECORD
#define MARK_BYTE HASKOIN_STORE_MARK_BYTE
#define MARK_BIT HASKOIN_STORE_MARK_BIT

/* Where the transaction number and the position are in a record. */
#define TX_AT 12
#define POSITION_AT 16

/* The blocks after the block of the last record that are tried before
 * the search by halves. */
#define NEAR 4

/* A number of 4 bytes, most significant byte first. */
static inline uint32_t number_at(const uint8_t *bytes)
{
    return (uint32_t)bytes[0] << 24 | (uint32_t)bytes[1] << 16 |
           (uint32_t)bytes[2] << 8 | bytes[3];
}

/* Whether a transaction number is one of a block. */
static inline int in_block(const uint32_t *first_txs, size_t block_count,
                           size_t block, uint32_t tx)
{
    return first_txs[block] <= tx &&
           (block + 1 == block_count || tx < first_txs[block + 1]);
}

/* The block of a transaction number of the chain: the last block whose
 * first transaction is not above it. "near" is the block of the record
 * before, which is tried first, with the blocks after it. */
static size_t block_of(const uint32_t *first_txs, size_t block_count,
                       size_t near, uint32_t tx)
{
    for (size_t block = near; block < block_count && block <= near + NEAR;
         block++)
        if (in_block(first_txs, block_count, block, tx))
            return block;
    /* The block is from "low", whose first transaction is not above the
     * number, to before "high" */
    size_t low = 0, high = block_count;
    while (high - low > 1) {
        size_t middle = low + (high - low) / 2;
        if (first_txs[middle] <= tx)
            low = middle;
        else
            high = middle;
    }
    return low;
}

int haskoin_store_mark_unspent(uint8_t *records, size_t count,
                                 const uint32_t *first_txs,
                                 const uint64_t *first_outputs,
                                 size_t block_count, uint64_t tx_count,
                                 const uint8_t *bits, size_t *done,
                                 size_t *marked)
{
    *done = 0;
    *marked = 0;
    if (block_count == 0)
        return HASKOIN_STORE_MARK_NO_BLOCK;
    size_t block = 0, set = 0;
    for (size_t i = 0; i < count; i++) {
        uint8_t *record = records + i * RECORD;
        uint32_t tx = number_at(record + TX_AT);
        int status = HASKOIN_STORE_MARK_OK;
        if (tx >= tx_count) {
            status = HASKOIN_STORE_MARK_NO_TRANSACTION;
        } else {
            block = block_of(first_txs, block_count, block, tx);
            uint64_t position = number_at(record + POSITION_AT);
            if (position >= first_outputs[block + 1] - first_outputs[block])
                status = HASKOIN_STORE_MARK_NO_OUTPUT;
            else if (record[MARK_BYTE] & MARK_BIT)
                status = HASKOIN_STORE_MARK_MARKED;
            else {
                uint64_t output = first_outputs[block] + position;
                if (bits[output >> 3] >> (output & 7) & 1) {
                    record[MARK_BYTE] |= MARK_BIT;
                    set++;
                }
            }
        }
        if (status != HASKOIN_STORE_MARK_OK) {
            *done = i;
            *marked = set;
            return status;
        }
    }
    *done = count;
    *marked = set;
    return HASKOIN_STORE_MARK_OK;
}
