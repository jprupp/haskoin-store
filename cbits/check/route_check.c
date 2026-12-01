/*
 * A check of the router kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers. It routes arrays of records
 * of every size from 4 to MAX_RECORD bytes to 1 to MAX_BUCKETS buckets,
 * with buffers from the size of one record to a few records, both ways:
 * by ranges of the same width and by a table. It does what a caller
 * does: when a call says that a buffer is full, it takes the bytes of
 * that buffer out, and calls again.
 *
 * The records, the buffers, their counts and the table are each an
 * allocation of its exact size, so that an access outside one is caught.
 * The result is checked by its definition: each bucket holds the records
 * of its numbers, in the order in which they were given, and no record
 * is lost or made.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_store_route.h"

#define MAX_RECORD 33
#define MAX_BUCKETS 9
#define MAX_COUNT 70
/* The numbers that a table has a bucket for. */
#define TABLE_SIZE 50

typedef struct haskoin_store_route_buckets buckets_t;

static int failures = 0;

static void fail(const char *what, size_t record_size, size_t bucket_count,
                 size_t capacity, size_t count)
{
    if (failures++ < 20)
        printf("FAIL %s: %zu records of %zu bytes, %zu buckets of %zu bytes\n",
               what, count, record_size, bucket_count, capacity);
}

/* splitmix64: a fixed sequence of numbers that look random */
static uint64_t seed = 0x13198a2e03707344u;

static uint64_t next_random(void)
{
    uint64_t z = (seed += 0x9e3779b97f4a7c15u);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9u;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebu;
    return z ^ (z >> 31);
}

/* An allocation of exactly "size" bytes, to be freed with free(). */
static void *exact(size_t size)
{
    void *memory = malloc(size + (size == 0));
    if (memory == NULL) {
        printf("no memory\n");
        exit(1);
    }
    return memory;
}

static uint32_t number_of(const uint8_t *record)
{
    return (uint32_t)record[0] << 24 | (uint32_t)record[1] << 16 |
           (uint32_t)record[2] << 8 | record[3];
}

/* The bucket that the header gives a number, with or without a table. */
static size_t bucket_of(uint32_t number, const uint32_t *table,
                        size_t bucket_count)
{
    if (table != NULL)
        return table[number];
    return (size_t)((uint64_t)number * bucket_count >> 32);
}

/* Routes the records as a caller does, and collects what leaves each
 * buffer in "out", "count" records of room for each bucket, with the
 * count of the records of each in "out_count". Gives the last status. */
static int route_all(const uint8_t *records, size_t count, size_t rs,
                     const uint32_t *table, buckets_t *b, uint8_t *out,
                     size_t *out_count)
{
    size_t from = 0;
    for (;;) {
        size_t done = 0, full = 0;
        int status =
            table != NULL
                ? haskoin_store_route_table(records + from * rs, count - from,
                                              rs, table, TABLE_SIZE, b, &done,
                                              &full)
                : haskoin_store_route_even(records + from * rs, count - from,
                                             rs, b, &done, &full);
        from += done;
        if (status != HASKOIN_STORE_ROUTE_FULL)
            return status;
        /* The caller writes the full buffer out, and empties it */
        memcpy(out + (full * count + out_count[full]) * rs,
               b->buffers + full * b->capacity, b->filled[full]);
        out_count[full] += b->filled[full] / rs;
        b->filled[full] = 0;
    }
}

/* One case: "count" records of "rs" bytes to "bucket_count" buckets with
 * buffers of "capacity" bytes. */
static void check_case(size_t rs, size_t bucket_count, size_t capacity,
                       size_t count, int with_table)
{
    uint8_t *records = exact(count * rs);
    uint8_t *buffers = exact(bucket_count * capacity);
    size_t *filled = exact(bucket_count * sizeof *filled);
    uint8_t *out = exact(bucket_count * count * rs);
    size_t *out_count = exact(bucket_count * sizeof *out_count);
    uint32_t *table = with_table ? exact(TABLE_SIZE * sizeof *table) : NULL;
    buckets_t b = {buffers, filled, bucket_count, capacity};

    memset(filled, 0, bucket_count * sizeof *filled);
    memset(out_count, 0, bucket_count * sizeof *out_count);
    for (size_t i = 0; table != NULL && i < TABLE_SIZE; i++)
        table[i] = (uint32_t)(next_random() % bucket_count);
    for (size_t i = 0; i < count * rs; i++)
        records[i] = (uint8_t)next_random();
    /* With a table, a number below its size. Else numbers of both ends of
     * the range among the others. */
    for (size_t i = 0; i < count; i++) {
        uint64_t r = next_random();
        uint32_t number = with_table       ? (uint32_t)(r % TABLE_SIZE)
                          : r % 8 == 0     ? 0
                          : r % 8 == 1     ? UINT32_MAX
                                           : (uint32_t)(r >> 32);
        records[i * rs] = (uint8_t)(number >> 24);
        records[i * rs + 1] = (uint8_t)(number >> 16);
        records[i * rs + 2] = (uint8_t)(number >> 8);
        records[i * rs + 3] = (uint8_t)number;
    }

    int status = route_all(records, count, rs, table, &b, out, out_count);
    if (status != HASKOIN_STORE_ROUTE_DONE)
        fail("not done", rs, bucket_count, capacity, count);
    /* What is left in the buffers */
    for (size_t k = 0; k < bucket_count; k++) {
        if (filled[k] > capacity || filled[k] % rs != 0) {
            fail("a count of bytes", rs, bucket_count, capacity, count);
            filled[k] = 0;
        }
        memcpy(out + (k * count + out_count[k]) * rs, buffers + k * capacity,
               filled[k]);
        out_count[k] += filled[k] / rs;
    }
    /* Each bucket holds its records, in the order of the input */
    size_t total = 0;
    for (size_t k = 0; k < bucket_count; k++) {
        size_t next = 0;
        for (size_t i = 0; i < count; i++) {
            const uint8_t *record = records + i * rs;
            if (bucket_of(number_of(record), table, bucket_count) != k)
                continue;
            if (next >= out_count[k] ||
                memcmp(out + (k * count + next) * rs, record, rs) != 0) {
                fail("a bucket", rs, bucket_count, capacity, count);
                break;
            }
            next++;
        }
        if (next != out_count[k])
            fail("a record too many", rs, bucket_count, capacity, count);
        total += out_count[k];
    }
    if (total != count)
        fail("the count of records", rs, bucket_count, capacity, count);

    free(records);
    free(buffers);
    free(filled);
    free(out);
    free(out_count);
    free(table);
}

/* A layout that cannot work is refused, and nothing is written. */
static void check_bad_layouts(void)
{
    uint8_t records[8] = {0};
    size_t done = 9, full = 9;
    size_t *filled = exact(sizeof *filled);
    uint8_t *buffers = exact(4);
    filled[0] = 0;
    buckets_t short_record = {buffers, filled, 1, 4};
    buckets_t no_bucket = {buffers, filled, 0, 4};
    buckets_t small_buffer = {buffers, filled, 1, 3};
    if (haskoin_store_route_even(records, 2, 3, &short_record, &done, &full) !=
            HASKOIN_STORE_ROUTE_BAD_LAYOUT ||
        haskoin_store_route_even(records, 2, 4, &no_bucket, &done, &full) !=
            HASKOIN_STORE_ROUTE_BAD_LAYOUT ||
        haskoin_store_route_even(records, 2, 4, &small_buffer, &done, &full) !=
            HASKOIN_STORE_ROUTE_BAD_LAYOUT ||
        done != 0 || filled[0] != 0)
        fail("a bad layout", 0, 0, 0, 0);
    /* No record and no table: nothing to do */
    if (haskoin_store_route_even(NULL, 0, 4, &short_record, &done, &full) !=
            HASKOIN_STORE_ROUTE_DONE ||
        haskoin_store_route_table(NULL, 0, 4, NULL, 0, &short_record, &done,
                                    &full) != HASKOIN_STORE_ROUTE_DONE)
        fail("no record", 0, 0, 0, 0);
    free(filled);
    free(buffers);
}

/* A number that the table has no bucket for stops the call before its
 * record: a number past the table, and a bucket that does not exist. */
static void check_no_bucket(void)
{
    /* Numbers 1, 2 and 1 */
    uint8_t records[12] = {0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 1};
    uint32_t *table = exact(2 * sizeof *table);
    size_t *filled = exact(2 * sizeof *filled);
    uint8_t *buffers = exact(2 * 8);
    buckets_t b = {buffers, filled, 2, 8};
    size_t done = 9, full = 9;

    table[0] = 0;
    table[1] = 1;
    filled[0] = filled[1] = 0;
    if (haskoin_store_route_table(records, 3, 4, table, 2, &b, &done, &full) !=
            HASKOIN_STORE_ROUTE_NO_BUCKET ||
        done != 1 || filled[0] != 0 || filled[1] != 4)
        fail("a number past the table", 4, 2, 8, 3);
    table[1] = 2;
    filled[0] = filled[1] = 0;
    if (haskoin_store_route_table(records, 3, 4, table, 2, &b, &done, &full) !=
            HASKOIN_STORE_ROUTE_NO_BUCKET ||
        done != 0 || filled[0] != 0 || filled[1] != 0)
        fail("a bucket that does not exist", 4, 2, 8, 3);
    if (haskoin_store_route_table(records, 3, 4, NULL, 0, &b, &done, &full) !=
            HASKOIN_STORE_ROUTE_NO_BUCKET ||
        done != 0)
        fail("no table", 4, 2, 8, 3);
    free(table);
    free(filled);
    free(buffers);
}

int main(void)
{
    for (size_t rs = HASKOIN_STORE_ROUTE_NUMBER; rs <= MAX_RECORD; rs++)
        for (size_t bucket_count = 1; bucket_count <= MAX_BUCKETS; bucket_count++)
            for (size_t records = 1; records <= 4; records++)
                for (int with_table = 0; with_table <= 1; with_table++) {
                    /* A buffer of a whole count of records, and one with
                     * bytes to spare, which are never written */
                    size_t count = (size_t)(next_random() % (MAX_COUNT + 1));
                    check_case(rs, bucket_count, records * rs, count, with_table);
                    check_case(rs, bucket_count, records * rs + rs - 1, count,
                               with_table);
                }
    check_bad_layouts();
    check_no_bucket();
    if (failures > 0) {
        printf("%d failures\n", failures);
        return 1;
    }
    printf("route: ok\n");
    return 0;
}
