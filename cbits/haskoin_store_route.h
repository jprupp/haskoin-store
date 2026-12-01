/*
 * The router kernel of haskoin-store: copies each record of an array to
 * the buffer of its bucket.
 *
 * Why: step 2 of the first build gives 7.6 billion funding and history
 * records and 3.6 billion spend records, and each must reach the file of
 * its bucket: a range of address keys, or a range of heights. A bucket
 * file is written from start to end, by large writes. So each task keeps
 * a buffer for each bucket, puts every record in the buffer of its
 * bucket, and writes a buffer when it is full. Nothing may be done for
 * one record in Haskell: one call routes the whole array that the scanner
 * filled.
 *
 * The contract. A record is "record_size" bytes and starts with a number
 * of 4 bytes, most significant byte first: the records of the scanner
 * that go to bucket files start so (haskoin_store_scan.h). That number
 * names the bucket, in one of two ways:
 *
 *   - haskoin_store_route_even: the 2^32 values of the number are cut
 *     into "bucket_count" ranges of the same width, in rising order.
 *     The bucket of a number is its value times the count of buckets,
 *     divided by 2^32. For the start of a hash, which is evenly spread,
 *     the buckets then hold the same amount, and the buckets in their
 *     order hold the keys in their order. Any count of buckets works, not
 *     only a power of two, so the count can follow the memory of the
 *     machine closely.
 *   - haskoin_store_route_table: a table gives the bucket of each
 *     value. For a number that is not evenly spread, such as the height
 *     of a block, with ranges chosen by the caller.
 *
 * The buffers of a caller are one block of memory, "capacity" bytes for
 * each bucket, with the count of bytes that each holds. A call copies the
 * records in their order until one does not fit in its buffer. It then
 * stops before that record and says which buffer is full. The caller
 * writes that buffer out, sets its count to 0 and calls again with the
 * records that are left. So the kernel does no output, and the caller
 * works once for each full buffer, never for a record.
 *
 * Rejected: a first pass that counts the records of each bucket, then a
 * second that copies each to a place that the counts give, into one
 * array as large as the input, with a write of each part. It needs no
 * buffer that lasts, but the size of its writes is the size of the array
 * divided by the count of buckets: 7 kB for the arrays of the scanner and
 * 300 buckets, where a buffer of the same memory for each bucket gives
 * writes of the size that the caller chooses. The arrays of the scanner
 * are sized for the worst block and are a tenth full, so the buffers use
 * the memory about ten times better.
 *
 * Speed, on one core of an Intel Core Ultra 9 275HX, with GCC 15 at -O2,
 * for records of 28 bytes: see the Haskell binding,
 * Haskoin.Store.Settled.Kernel.Route.
 *
 * The code is plain C11 for any processor: the number is read byte by
 * byte and a record is copied through memcpy, so neither the byte order
 * nor an alignment matters. No function allocates memory, keeps a state
 * or does input or output: several threads can route at once, each with
 * buffers of its own.
 */

#ifndef HASKOIN_STORE_ROUTE_H
#define HASKOIN_STORE_ROUTE_H

#include <stddef.h>
#include <stdint.h>

/* Bytes of the number at the start of a record, which names its bucket. */
#define HASKOIN_STORE_ROUTE_NUMBER 4

/* What a call answers. */
enum haskoin_store_route_status {
    /* every record is in the buffer of its bucket */
    HASKOIN_STORE_ROUTE_DONE = 0,
    /* The call stopped before a record whose buffer has no room for it.
     * The records before it are in their buffers. */
    HASKOIN_STORE_ROUTE_FULL = 1,
    /* A record is shorter than its number, there is no bucket or more
     * than 2^32, or a buffer is smaller than a record. Nothing was
     * copied. */
    HASKOIN_STORE_ROUTE_BAD_LAYOUT = 2,
    /* The call stopped before a record whose number is past the end of
     * the table, or has a bucket in the table that does not exist. The
     * records before it are in their buffers. */
    HASKOIN_STORE_ROUTE_NO_BUCKET = 3,
};

/*
 * The buffers of the buckets of one caller. 4 fields of the size of a
 * pointer, with no gap between them.
 */
struct haskoin_store_route_buckets {
    /* "bucket_count" buffers of "capacity" bytes, one after the other:
     * the buffer of bucket N starts at byte N times "capacity" */
    uint8_t *buffers;
    /* The bytes that each buffer holds, "bucket_count" numbers: a call
     * adds to them, and the caller sets one to 0 when it has written the
     * buffer out. None may be above "capacity". */
    size_t *filled;
    size_t bucket_count;
    /* bytes of each buffer */
    size_t capacity;
};

/*
 * Copies "count" records of "record_size" bytes, one after the other at
 * "records", each to the buffer of its bucket: the bucket of a number is
 * the number times the count of buckets, divided by 2^32.
 *
 * Sets "done" to the count of the records that were copied, which are
 * the first ones. When the answer is HASKOIN_STORE_ROUTE_FULL, sets
 * "bucket" to the bucket of the record that was not copied.
 *
 * "records" may be NULL when "count" is 0. The records must not overlap
 * the buffers.
 */
int haskoin_store_route_even(
    const uint8_t *records, size_t count, size_t record_size,
    const struct haskoin_store_route_buckets *buckets,
    size_t *done, size_t *bucket);

/*
 * The same, where the bucket of a number is "table[number]". The table
 * has "table_size" numbers. A record whose number is not below
 * "table_size", or whose bucket in the table is not below the count of
 * buckets, stops the call with HASKOIN_STORE_ROUTE_NO_BUCKET.
 */
int haskoin_store_route_table(
    const uint8_t *records, size_t count, size_t record_size,
    const uint32_t *table, size_t table_size,
    const struct haskoin_store_route_buckets *buckets,
    size_t *done, size_t *bucket);

#endif
