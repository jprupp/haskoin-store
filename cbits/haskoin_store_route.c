/*
 * The router of records to the buffers of their buckets.
 * haskoin_store_route.h says why and how to use it.
 *
 * The two ways to name a bucket share one loop, which is compiled twice:
 * route() is "inline" and gets "table" as a constant NULL or not, so the
 * test of the table is not in the loop. A record is copied by loads and
 * stores of 8, 4 and 1 bytes, as its size is known only at run time: a
 * call of memcpy of the C library for each record of 16 to 28 bytes
 * costs more than the copy.
 */

#include <string.h>

#include "haskoin_store_route.h"

_Static_assert(sizeof(size_t) == sizeof(void *) &&
                   sizeof(struct haskoin_store_route_buckets) == 4 * sizeof(void *) &&
                   offsetof(struct haskoin_store_route_buckets, filled) == sizeof(void *) &&
                   offsetof(struct haskoin_store_route_buckets, bucket_count) == 2 * sizeof(void *) &&
                   offsetof(struct haskoin_store_route_buckets, capacity) == 3 * sizeof(void *),
               "the buffers of the buckets are 4 words with no gap");

#define NUMBER HASKOIN_STORE_ROUTE_NUMBER

/* The most buckets: one for each value of the number. */
#define MOST_BUCKETS ((uint64_t)1 << 32)

/* The number at the start of a record: 4 bytes, most significant first. */
static inline uint32_t number_of(const uint8_t *record)
{
    return (uint32_t)record[0] << 24 | (uint32_t)record[1] << 16 |
           (uint32_t)record[2] << 8 | record[3];
}

static inline void copy_record(uint8_t *to, const uint8_t *from, size_t size)
{
    size_t i = 0;
    for (; i + 8 <= size; i += 8) {
        uint64_t x;
        memcpy(&x, from + i, 8);
        memcpy(to + i, &x, 8);
    }
    if (i + 4 <= size) {
        uint32_t x;
        memcpy(&x, from + i, 4);
        memcpy(to + i, &x, 4);
        i += 4;
    }
    for (; i < size; i++)
        to[i] = from[i];
}

/* The loop of both functions of the header: with a table, or with ranges
 * of the same width when "table" is NULL. */
static inline int route(const uint8_t *records, size_t count, size_t record_size,
                        const uint32_t *table, size_t table_size,
                        const struct haskoin_store_route_buckets *buckets,
                        size_t *done, size_t *bucket)
{
    const size_t bucket_count = buckets->bucket_count;
    const size_t capacity = buckets->capacity;
    *done = 0;
    *bucket = 0;
    if (record_size < NUMBER || bucket_count == 0 ||
        bucket_count > MOST_BUCKETS || capacity < record_size)
        return HASKOIN_STORE_ROUTE_BAD_LAYOUT;
    /* A buffer has room for a record when it holds this or less */
    const size_t most = capacity - record_size;
    for (size_t i = 0; i < count; i++) {
        const uint8_t *record = records + i * record_size;
        uint64_t number = number_of(record);
        size_t to;
        if (table != NULL) {
            if (number >= table_size || table[number] >= bucket_count) {
                *done = i;
                return HASKOIN_STORE_ROUTE_NO_BUCKET;
            }
            to = table[number];
        } else {
            /* Below the count of buckets, as the number is below 2^32 */
            to = (size_t)(number * bucket_count >> 32);
        }
        size_t filled = buckets->filled[to];
        if (filled > most) {
            *done = i;
            *bucket = to;
            return HASKOIN_STORE_ROUTE_FULL;
        }
        copy_record(buckets->buffers + to * capacity + filled, record,
                    record_size);
        buckets->filled[to] = filled + record_size;
    }
    *done = count;
    return HASKOIN_STORE_ROUTE_DONE;
}

int haskoin_store_route_even(
    const uint8_t *records, size_t count, size_t record_size,
    const struct haskoin_store_route_buckets *buckets,
    size_t *done, size_t *bucket)
{
    return route(records, count, record_size, NULL, 0, buckets, done, bucket);
}

int haskoin_store_route_table(
    const uint8_t *records, size_t count, size_t record_size,
    const uint32_t *table, size_t table_size,
    const struct haskoin_store_route_buckets *buckets,
    size_t *done, size_t *bucket)
{
    /* A table that is not there has no bucket for any number. The loop
     * takes a table that is NULL as "no table". */
    static const uint32_t no_table[1] = {0};
    if (table == NULL) {
        table = no_table;
        table_size = 0;
    }
    return route(records, count, record_size, table, table_size, buckets, done,
                 bucket);
}
