/*
 * The counts of the starts of the ids by bucket, and their records in the
 * arrays of their buckets. haskoin_store_ids.h says why and how to use
 * it.
 */

#include <string.h>

#include "haskoin_store_ids.h"

#define START HASKOIN_STORE_IDS_START
#define RECORD HASKOIN_STORE_IDS_RECORD

/* The most buckets: one for each value of the first 4 bytes. */
#define MOST_BUCKETS ((uint64_t)1 << 32)

/* The bucket of a start: its first 4 bytes, most significant first, times
 * the count of buckets, divided by 2^32, as the router has it. */
static inline size_t bucket_of(const uint8_t *start, uint64_t bucket_count)
{
    uint64_t number = (uint32_t)start[0] << 24 | (uint32_t)start[1] << 16 |
                      (uint32_t)start[2] << 8 | start[3];
    return (size_t)(number * bucket_count >> 32);
}

int haskoin_store_ids_count(const uint8_t *starts, size_t count,
                              size_t bucket_count, uint64_t *counts)
{
    if (bucket_count == 0 || bucket_count > MOST_BUCKETS)
        return HASKOIN_STORE_IDS_BAD_LAYOUT;
    for (size_t i = 0; i < count; i++)
        counts[bucket_of(starts + i * START, bucket_count)]++;
    return HASKOIN_STORE_IDS_OK;
}

int haskoin_store_ids_spread(const uint8_t *starts, size_t count,
                               uint32_t first_number, size_t bucket_count,
                               size_t first_bucket, size_t end_bucket,
                               uint8_t *records, uint64_t *cursors,
                               const uint64_t *limits, size_t *done)
{
    *done = 0;
    if (bucket_count == 0 || bucket_count > MOST_BUCKETS ||
        first_bucket > end_bucket || end_bucket > bucket_count ||
        (uint64_t)count > MOST_BUCKETS - first_number)
        return HASKOIN_STORE_IDS_BAD_LAYOUT;
    for (size_t i = 0; i < count; i++) {
        const uint8_t *start = starts + i * START;
        size_t bucket = bucket_of(start, bucket_count);
        if (bucket < first_bucket || bucket >= end_bucket)
            continue;
        size_t at = bucket - first_bucket;
        uint64_t place = cursors[at];
        if (place >= limits[at]) {
            *done = i;
            return HASKOIN_STORE_IDS_FULL;
        }
        cursors[at] = place + 1;
        uint8_t *record = records + place * RECORD;
        /* Below 2^32, as the check above says */
        uint32_t number = first_number + (uint32_t)i;
        memcpy(record, start, START);
        record[8] = (uint8_t)(number >> 24);
        record[9] = (uint8_t)(number >> 16);
        record[10] = (uint8_t)(number >> 8);
        record[11] = (uint8_t)number;
    }
    *done = count;
    return HASKOIN_STORE_IDS_OK;
}
