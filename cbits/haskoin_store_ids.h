/*
 * The id kernel of haskoin-store: counts the starts of the transaction
 * ids by bucket, and writes the record of the file of transaction ids of
 * each one at its place in the array of its bucket.
 *
 * Why: step 2 of the first build leaves txids.dat, the first 8 bytes of
 * the id of each transaction at 8 times its number: 1.49 billion of them
 * on mainnet. Step 5 makes of each a record of 12 bytes, the 8 bytes then
 * the transaction number, and sorts the records by bucket in memory. The
 * number of a start is its place in txids.dat, so a record is made where
 * the start is read. Nothing may be done for one record in Haskell.
 *
 * The contract. A start is 8 bytes, the starts of a call are one after
 * the other, and the first has the number "first_number". The bucket of
 * a start is the one that haskoin_store_route_even gives a record that
 * starts with it: its first 4 bytes as a number, most significant byte
 * first, times the count of buckets, divided by 2^32. So the buckets in
 * their order hold the starts in their order.
 *
 *   - haskoin_store_ids_count adds to the count of each bucket the
 *     starts that are in it.
 *   - haskoin_store_ids_spread writes the record of each start whose
 *     bucket is in a window of buckets: the 8 bytes of the start, then
 *     its number in 4 bytes, most significant byte first, so that the
 *     sort kernel orders the records by their 12 bytes. A record goes to
 *     the array of the caller, at the place that the cursor of its bucket
 *     names, and moves the cursor one record on. A start outside the
 *     window is skipped. A cursor that is at its limit stops the call:
 *     the caller planned the places from a count, and a start that has no
 *     place says that the count is not the one of these starts.
 *
 * The caller counts the starts of each part of txids.dat first, so the
 * place of each bucket, and of each part inside it, is known before a
 * record is written: several threads then spread parts at once into one
 * array, each with cursors of its own, with no lock. A window is the
 * buckets that fit in memory at once.
 *
 * Rejected: a first loop that makes the records of 12 bytes, then the
 * router kernel. The router copies each record to a buffer of its bucket,
 * which the caller then copies to the array of the bucket: two copies of
 * every record where one is enough, and buffers for every bucket of the
 * window.
 *
 * The code is plain C11 for any processor: a start is read byte by byte
 * and a record written through memcpy, so neither the byte order nor an
 * alignment matters. No function allocates memory, keeps a state or does
 * input or output.
 *
 * Haskoin.Store.Settled.Kernel.Ids is the Haskell binding.
 */

#ifndef HASKOIN_STORE_IDS_H
#define HASKOIN_STORE_IDS_H

#include <stddef.h>
#include <stdint.h>

/* Bytes of a start of an id. */
#define HASKOIN_STORE_IDS_START 8

/* Bytes of a record: the start, then the number. */
#define HASKOIN_STORE_IDS_RECORD 12

/* What a call answers. */
enum haskoin_store_ids_status {
    HASKOIN_STORE_IDS_OK = 0,
    /* There is no bucket or more than 2^32, the window is not inside the
     * buckets, or the numbers of the starts pass 2^32 - 1. Nothing was
     * counted or written. */
    HASKOIN_STORE_IDS_BAD_LAYOUT = 1,
    /* The call stopped before a start whose cursor is at its limit. The
     * records of the starts before it are written. */
    HASKOIN_STORE_IDS_FULL = 2,
};

/*
 * Adds to "counts[b]" the count of the "count" starts at "starts" that
 * are in bucket b, for each of the "bucket_count" buckets. "starts" may
 * be NULL when "count" is 0.
 */
int haskoin_store_ids_count(const uint8_t *starts, size_t count,
                              size_t bucket_count, uint64_t *counts);

/*
 * Writes the record of each of the "count" starts at "starts", the first
 * of which has the number "first_number", whose bucket b is at or above
 * "first_bucket" and below "end_bucket", among "bucket_count" buckets.
 * The record goes at "records" plus 12 times "cursors[b - first_bucket]",
 * which then rises by one. A cursor that is not below
 * "limits[b - first_bucket]" stops the call with
 * HASKOIN_STORE_IDS_FULL. Sets "done" to the count of the starts that
 * were read, which are the first ones: all of them, unless the call
 * stopped.
 *
 * The cursors and the limits have one number for each bucket of the
 * window. The records must not overlap the starts.
 */
int haskoin_store_ids_spread(const uint8_t *starts, size_t count,
                               uint32_t first_number, size_t bucket_count,
                               size_t first_bucket, size_t end_bucket,
                               uint8_t *records, uint64_t *cursors,
                               const uint64_t *limits, size_t *done);

#endif
