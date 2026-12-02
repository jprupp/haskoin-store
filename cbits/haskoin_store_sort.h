/*
 * The sort kernel of haskoin-store: sorts an array of fixed-size records
 * in place, by a key that is a range of bytes of each record.
 *
 * Why: steps 4 and 5 of the first build sort buckets of records in memory.
 * Step 5 sorts about 1.5 billion records of 12 bytes: the first 8 bytes of
 * a transaction id, then a transaction number. Step 4 sorts about 7.5
 * billion records that start with an address key of 12 bytes and a
 * transaction number. A bucket holds from tens to hundreds of MB, and one
 * task sorts one bucket on one thread.
 *
 * The contract. A key is "key_size" bytes of each record, from
 * "key_offset". Keys are compared as unsigned bytes, from the first byte
 * to the last, as memcmp compares them. A record whose key compares lower
 * comes first. So the writer of a record stores a number in the key with
 * its most significant byte first: "8 bytes of id, then the transaction
 * number in 4 bytes, big-endian" is one key of 12 bytes. One contract then
 * fits every record and every key, and the kernel needs to know no format.
 * A contract with fields and their byte orders was rejected: it adds
 * parameters and cases, for no gain over a writer that chooses the order
 * of its bytes.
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
 * group also clears and walks 256 counts. Groups of 33 records that share
 * 61 bytes of a 64-byte key were sorted 3.6 times slower than random
 * keys. Keys that begin with hash bytes are spread
 * evenly, so about log256 of the count of records passes sort them: three
 * passes for the 14 million records of a bucket of 170 MB.
 *
 * Each digit is 8 bits of the key. The first is the 8 bits after those
 * that every key of the array shares, which a first pass over the keys
 * finds: the keys of a bucket share their first bits, and a pass on
 * them would move records for nothing. A group of records that fits in
 * a spare of memory that the caller gives (haskoin_store_sort_spare) is
 * sorted out of place: each pass copies the group to the spare, or
 * back, in the order of the digits, where a pass in place follows a
 * chain of swaps. haskoin_store_sort.c has the measures.
 *
 * Speed, on one core of an Intel Core Ultra 9 275HX, with GCC 15 at -O2,
 * before the digits at a bit offset and the spare:
 * 29 to 42 million records a second on random keys, and 28 to 37 million
 * on keys whose first 12 bits are the same, as in a bucket, for records
 * of 12 bytes with keys of 8 and 12 bytes and records of 24 bytes with
 * keys of 16 bytes, on arrays of 16 MB to 1 GB. Equal, sorted, reversed
 * and few distinct keys sort at 28 to 90 million records a second.
 *
 * Alternatives rejected. qsort of the C library compares through a
 * function pointer, n log2 n times: 4.3 to 5.7 million records a second
 * on the same random keys, 5 to 9 times slower. A radix sort from the
 * last byte of the key needs a pass for every byte of the key and a
 * second buffer as large as the array. A radix sort from the first byte
 * into a second buffer was 1.0 to 1.3 times as fast on 170 MB and 1 GB,
 * and 0.6 to 1.1 times on 16 MB, but the memory of a task would double:
 * on a machine with 8 GB, that memory is better spent on buckets twice
 * as large.
 *
 * Memory: the kernel allocates nothing. The spare, when the caller
 * gives one, is memory of the caller. Its stack is about 6 KB for a
 * pass, and 80 bytes for each byte of the key, with GCC 15 at -O2. The key
 * is at most HASKOIN_STORE_SORT_MAX_KEY bytes, twice the 32 bytes of the
 * largest record that the first build plans, so the stack stays under 12
 * KB. A bound matters: the GHC runtime creates its threads with the
 * default stack of the C library, which is only 128 KB with musl.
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
 * Returns HASKOIN_STORE_SORT_OK, or another status of the enum when the
 * arguments are wrong, and then leaves the array as it was.
 */
int haskoin_store_sort(void *records, size_t size, size_t record_size,
                         size_t key_offset, size_t key_size);

/*
 * The same sort, faster, with "spare_size" bytes of memory at "spare"
 * that the call may write anything to: a few MiB are enough
 * (haskoin_store_sort.c). The same array and the same size of spare
 * give the same result. Records with equal keys and other bytes may
 * come out in another order with another size: a caller whose keys
 * are unique, or are the whole record, gets one result whatever the
 * spare. "spare" may be NULL, and then the call is haskoin_store_sort.
 * The spare must not overlap the records.
 */
int haskoin_store_sort_spare(void *records, size_t size, size_t record_size,
                             size_t key_offset, size_t key_size, void *spare,
                             size_t spare_size);

#endif
