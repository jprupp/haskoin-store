/*
 * The kernel of the address step of the first build of haskoin-store: puts
 * the address records of a bucket in the order of the database, and finds
 * the coins among them.
 *
 * Why: the first build of Bitcoin has over 7 billion address records, two for
 * each output that is spent. The scan leaves them in buckets by the key of
 * the address, packed in blocks (Haskoin.Store.Settled.Build.Packed), and
 * the step needs them by key, and the newest transaction first for each key.
 * A sort would compare or move each record several times. These functions
 * move it three times, by what is known of the records:
 *
 * - The keys are hashes, evenly spread. So a record can go at once to the
 *   small group of its first bits: the groups have about the same size, which
 *   the caches of the processor hold.
 * - An address has several records. So the records of a group are not
 *   sorted: a table finds the address of each, and only the addresses are.
 * - The records of a block are in the order of the chain, and so are most
 *   blocks, once they are ordered by their first record. So the records of an
 *   address come out in their order, or in a few runs that only need to be
 *   merged.
 *
 * No result depends on this but the time: keys that are not spread, or
 * blocks in another order, give the same records.
 *
 * The caller makes three passes: haskoin_store_addresses_count on every
 * block, which gives the size of each group; haskoin_store_addresses_place
 * on every block, which moves the records to their groups; and
 * haskoin_store_addresses_sort, once.
 *
 * An address record is 28 bytes: the key of 12 bytes; the number of the
 * transaction, inverted, so that the newest is the least; the amount in 8
 * bytes; and the position of the output in its block, or all ones for an
 * input. Every number has its most significant byte first.
 *
 * The code is plain C11 for any processor: numbers are read and written byte
 * by byte or through memcpy. The functions allocate no memory, keep no
 * state and do no input or output: several threads can work at once, each on
 * its own bucket. The stack takes a few KB.
 *
 * Haskoin.Store.Settled.Kernel.Addresses is the Haskell binding.
 */

#ifndef HASKOIN_STORE_ADDRESSES_H
#define HASKOIN_STORE_ADDRESSES_H

#include <stddef.h>
#include <stdint.h>

/* The bytes that the caller can read, and that mean nothing, after the last
 * block: numbers are read 8 bytes at a time. */
#define HASKOIN_STORE_ADDRESSES_PADDING 32

/* The groups are at most 2^HASKOIN_STORE_ADDRESSES_MOST_BITS. */
#define HASKOIN_STORE_ADDRESSES_MOST_BITS 11

enum haskoin_store_addresses_status {
    HASKOIN_STORE_ADDRESSES_OK = 0,
    /* the records of the block do not take the bytes that it says */
    HASKOIN_STORE_ADDRESSES_CUT = 1,
    /* a key is not of this bucket */
    HASKOIN_STORE_ADDRESSES_OTHER_BUCKET = 2,
    /* an output is of a transaction past those of the chain */
    HASKOIN_STORE_ADDRESSES_NO_TRANSACTION = 3,
    /* an output is past those of the chain */
    HASKOIN_STORE_ADDRESSES_NO_OUTPUT = 4,
};

/*
 * Adds the records of a packed block, without its head, to the count of the
 * group of each. The keys are of the bucket "bucket" of "buckets" even parts
 * of the keys, by their first 4 bytes, as haskoin_store_route_even deals
 * them. The bucket has 2^bits groups, even parts of it in the same way.
 */
int haskoin_store_addresses_count(const uint8_t *packed, size_t size,
                                  uint32_t records, uint32_t buckets,
                                  uint32_t bucket, uint32_t bits,
                                  uint32_t *counts);

/*
 * Unpacks the records of a block that haskoin_store_addresses_count took: to
 * "plain", in their order, and each to its group in "bucket_records", before
 * those that are there. "places" has the place of the last record that went
 * to each group, or at first the end of the group, as an index of records.
 * After the last block it has the start of each group. A caller that gives
 * the oldest block first has the newest records first.
 */
void haskoin_store_addresses_place(const uint8_t *packed, uint32_t records,
                                   uint32_t buckets, uint32_t bits,
                                   uint32_t *places, uint8_t *plain,
                                   uint8_t *bucket_records);

/*
 * Sorts the records of a bucket, once they are in their groups, by the key
 * and the inverted number of the transaction. "starts" is what the calls of
 * haskoin_store_addresses_place left. Several records of an address in one
 * transaction come out in an order that is not specified.
 *
 * "spare" is memory that the call may write anything to, at an address that
 * is a multiple of 8. A group that it does not hold, at up to 84 bytes a
 * record, is sorted by haskoin_store_sort_spare, more slowly.
 */
void haskoin_store_addresses_sort(uint8_t *bucket_records, uint32_t records,
                                  uint32_t buckets, uint32_t bits,
                                  const uint32_t *starts, uint8_t *spare,
                                  size_t spare_size);

/* The outputs of the chain, and which of them nothing spends. */
struct haskoin_store_addresses_outputs {
    /* a bit for each output, the least significant one of a byte first: 1
     * when nothing spends it */
    const uint8_t *unspent;
    size_t unspent_size;
    /* The number of the first output and of the first transaction of each
     * height, then the counts of the chain: heights + 1 numbers each. */
    const uint64_t *first_outputs;
    const uint64_t *first_txs;
    size_t heights;
};

/*
 * Writes a record of 28 bytes to "coins" for each output among the address
 * records that nothing spends: the number of the transaction, the position of
 * the output in its block, the amount, and the key of the address. "coins"
 * has room for as many as there are records. Puts the count in "found".
 *
 * The bits are read in the order of the records: in that of the chain, those
 * of one record are near those of the one before.
 */
int haskoin_store_addresses_coins(
    const uint8_t *plain, size_t records,
    const struct haskoin_store_addresses_outputs *outputs, uint8_t *coins,
    size_t *found);

#endif
