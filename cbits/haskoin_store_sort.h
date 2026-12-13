/*
 * The sort kernel of haskoin-store: sorts an array of fixed-size records
 * in place, by a key that is a range of bytes of each record.
 *
 * Why: steps 4 and 5 of the first build sort buckets of records in memory.
 * Step 5 sorts records of 12 bytes: the first 8 bytes of a transaction
 * id, then a transaction number. Step 4 sorts address records of 68
 * bytes by their first 56: the route and the compact address, then the
 * height and the position of the transaction. One task sorts one bucket
 * on one thread.
 *
 * The contract. A key is "key_size" bytes of each record, from
 * "key_offset". Keys are compared as unsigned bytes, from the first byte
 * to the last, as memcmp compares them. A record whose key compares lower
 * comes first. So the writer of a record stores a number in the key with
 * its most significant byte first: "8 bytes of id, then the transaction
 * number in 4 bytes, big-endian" is one key of 12 bytes. One contract then
 * fits every record and every key, and the kernel needs to know no format.
 *
 * The sort is not stable: records with equal keys come out in an order
 * that is not specified. A caller that needs an order among them makes the
 * key longer, up to the whole record. The sort is deterministic: the same
 * array always gives the same result.
 *
 * The algorithm is a radix sort from the first byte of the key to the
 * last (an "American flag sort"). Each pass counts the records of each of
 * the 256 values of one byte, then moves each record to the place of its
 * value by swaps, in place. Then each group of equal bytes is sorted the
 * same way by the next byte. A group of 32 records or fewer is sorted by
 * insertion. A pass where every record has the same byte, such as the
 * first bits of the keys of one bucket, moves nothing and goes to the next
 * byte. The time grows with the count of records times the size of the
 * key, whatever the keys: equal, sorted, reversed or few distinct ones.
 * It is never quadratic. The slowest keys are those that leave groups of
 * a few tens of records for many bytes of the key: each pass over such a
 * group also clears and walks 256 counts. Keys that begin with hash bytes
 * are spread evenly, so about log256 of the count of records passes sort
 * them.
 *
 * Each digit is 8 bits of the key. The first is the 8 bits after those
 * that every key of the array shares, which a first pass over the keys
 * finds: the keys of a bucket share their first bits, and a pass on
 * them would move records for nothing. A group of records that fits in
 * a spare of memory that the caller gives (haskoin_store_sort_spare) is
 * sorted out of place: each pass copies the group to the spare, or
 * back, in the order of the digits, where a pass in place follows a
 * chain of swaps.
 *
 * Memory: the kernel allocates nothing. The spare, when the caller
 * gives one, is memory of the caller. The stack is a few KB for a pass
 * and a few bytes more for each byte of the key, and the key is at most
 * HASKOIN_STORE_SORT_MAX_KEY bytes, so the stack is bounded. A bound
 * matters: the GHC runtime creates its threads with the default stack of
 * the C library, which is small with musl.
 *
 * The code is plain C11 for any processor. Records are read byte by byte
 * and through memcpy, so neither their alignment nor the byte order of
 * the processor matters. No function keeps a state or does input or
 * output: several threads can sort at once, each its own array.
 *
 * Haskoin.Store.Settled.Kernel.Sort is the Haskell binding.
 */

#ifndef HASKOIN_STORE_SORT_H
#define HASKOIN_STORE_SORT_H

#include <stddef.h>

/* The longest key, in bytes. */
#define HASKOIN_STORE_SORT_MAX_KEY 64

/* What a sort answers. */
enum haskoin_store_sort_status {
    HASKOIN_STORE_SORT_OK = 0,
    /* The record size is 0, the key does not lie inside the record, or the
     * key is longer than HASKOIN_STORE_SORT_MAX_KEY. */
    HASKOIN_STORE_SORT_BAD_LAYOUT = 1,
    /* the size of the array is not a whole number of records */
    HASKOIN_STORE_SORT_PARTIAL_RECORD = 2,
};

/*
 * Sorts the "size" bytes at "records", which are records of "record_size"
 * bytes one after the other, by their keys: the "key_size" bytes from
 * "key_offset" of each record. "records" may be NULL when "size" is 0. An
 * empty key leaves the array as it is.
 *
 * The call may write anything to the "spare_size" bytes of memory at
 * "spare", which make it faster: a few MiB are enough. The same array and the same size of spare
 * give the same result. Records with equal keys and other bytes may
 * come out in another order with another size: a caller whose keys
 * are unique, or are the whole record, gets one result whatever the
 * spare. "spare" may be NULL, and then the sort is in place alone.
 * The spare must not overlap the records.
 *
 * Returns HASKOIN_STORE_SORT_OK, or another status of the enum when the
 * arguments are wrong, and then leaves the array as it was.
 */
int haskoin_store_sort_spare(void *records, size_t size, size_t record_size,
                             size_t key_offset, size_t key_size, void *spare,
                             size_t spare_size);

#endif
