/*
 * A check of the id kernel, for run.sh, which compiles it with the address
 * and undefined-behaviour sanitizers. It counts and spreads arrays of 0 to
 * MAX_COUNT starts, among 1 to MAX_BUCKETS buckets, for every window of
 * buckets, with starts from alphabets of 256 and of 2 values, so that
 * many starts are equal. It also fills one bucket up to its limit, and
 * gives the kernel the layouts that it must refuse.
 *
 * The starts, the counts, the cursors, the limits and the records are
 * each an allocation of its exact size, so that an access outside one is
 * caught. The result is checked by its definition: each bucket holds the
 * record of each of its starts, in the order of the starts, and nothing
 * else is written.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_store_ids.h"

#define MAX_COUNT 70
#define MAX_BUCKETS 9

static int failures = 0;

static void fail(const char *what, size_t count, size_t buckets,
                 size_t first, size_t end)
{
    if (failures++ < 20)
        printf("FAIL %s: %zu starts, %zu buckets, window %zu to %zu\n", what,
               count, buckets, first, end);
}

/* splitmix64: a fixed sequence of numbers that look random */
static uint64_t seed = 0x452821e638d01377u;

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

/* The bucket that the header gives a start. */
static size_t bucket_of(const uint8_t *start, size_t buckets)
{
    uint64_t number = (uint64_t)start[0] << 24 | (uint64_t)start[1] << 16 |
                      (uint64_t)start[2] << 8 | start[3];
    return (size_t)(number * buckets >> 32);
}

/* The record that the header gives a start and its number. */
static void record_of(uint8_t *record, const uint8_t *start, uint32_t number)
{
    memcpy(record, start, 8);
    for (int i = 0; i < 4; i++)
        record[8 + i] = (uint8_t)(number >> (24 - 8 * i));
}

static void check_case(const uint8_t *starts, size_t count, size_t buckets,
                       uint32_t first_number)
{
    uint64_t *counts = exact(buckets * sizeof *counts);
    memset(counts, 0, buckets * sizeof *counts);
    if (haskoin_store_ids_count(starts, count, buckets, counts) != 0)
        fail("count refused", count, buckets, 0, buckets);
    for (size_t b = 0; b < buckets; b++) {
        size_t expected = 0;
        for (size_t i = 0; i < count; i++)
            expected += bucket_of(starts + 8 * i, buckets) == b;
        if (counts[b] != expected)
            fail("count", count, buckets, b, b + 1);
    }
    for (size_t first = 0; first <= buckets; first++) {
        for (size_t end = first; end <= buckets; end++) {
            size_t width = end - first, total = 0;
            uint64_t *cursors = exact(width * sizeof *cursors);
            uint64_t *limits = exact(width * sizeof *limits);
            for (size_t b = first; b < end; b++) {
                cursors[b - first] = total;
                total += counts[b];
                limits[b - first] = total;
            }
            uint8_t *records = exact(12 * total);
            memset(records, 0xaa, 12 * total);
            size_t done = 1234;
            int status = haskoin_store_ids_spread(
                starts, count, first_number, buckets, first, end, records,
                cursors, limits, &done);
            if (status != 0 || done != count)
                fail("spread refused", count, buckets, first, end);
            /* The expected records, bucket after bucket, each in the order
             * of the starts */
            uint8_t *expected = exact(12 * total);
            size_t at = 0;
            for (size_t b = first; b < end; b++)
                for (size_t i = 0; i < count; i++)
                    if (bucket_of(starts + 8 * i, buckets) == b)
                        record_of(expected + 12 * at++, starts + 8 * i,
                                  first_number + (uint32_t)i);
            if (at != total || memcmp(records, expected, 12 * total) != 0)
                fail("spread records", count, buckets, first, end);
            for (size_t b = 0; b < width; b++)
                if (cursors[b] != limits[b])
                    fail("spread cursors", count, buckets, first, end);
            free(expected);
            free(records);
            free(limits);
            free(cursors);
        }
    }
    free(counts);
}

/* A bucket with room for one record less than its starts. */
static void check_full(void)
{
    uint8_t *starts = exact(8 * 3);
    memset(starts, 0x11, 8 * 3);
    uint64_t *cursors = exact(sizeof *cursors);
    uint64_t *limits = exact(sizeof *limits);
    uint8_t *records = exact(12 * 2);
    *cursors = 0;
    *limits = 2;
    size_t done = 0;
    int status = haskoin_store_ids_spread(starts, 3, 0, 1, 0, 1, records,
                                            cursors, limits, &done);
    if (status != HASKOIN_STORE_IDS_FULL || done != 2 || *cursors != 2)
        fail("full bucket", 3, 1, 0, 1);
    free(records);
    free(limits);
    free(cursors);
    free(starts);
}

/* The layouts that the kernel refuses, before it reads or writes. */
static void check_refusals(void)
{
    uint64_t one = 0;
    size_t done = 99;
    uint8_t start[8] = {0};
    if (haskoin_store_ids_count(NULL, 0, 0, NULL) !=
        HASKOIN_STORE_IDS_BAD_LAYOUT)
        fail("count without a bucket", 0, 0, 0, 0);
    if (haskoin_store_ids_spread(NULL, 0, 0, 0, 0, 0, NULL, NULL, NULL,
                                   &done) != HASKOIN_STORE_IDS_BAD_LAYOUT ||
        done != 0)
        fail("spread without a bucket", 0, 0, 0, 0);
    if (haskoin_store_ids_spread(start, 1, 0, 2, 1, 3, NULL, &one, &one,
                                   &done) != HASKOIN_STORE_IDS_BAD_LAYOUT)
        fail("window past the buckets", 1, 2, 1, 3);
    if (haskoin_store_ids_spread(start, 1, 0, 2, 2, 1, NULL, &one, &one,
                                   &done) != HASKOIN_STORE_IDS_BAD_LAYOUT)
        fail("window that ends before it starts", 1, 2, 2, 1);
    uint8_t two[16] = {0};
    if (haskoin_store_ids_spread(two, 2, UINT32_MAX, 1, 0, 1, NULL, &one,
                                   &one, &done) !=
        HASKOIN_STORE_IDS_BAD_LAYOUT)
        fail("numbers past 2^32 - 1", 2, 1, 0, 1);
}

int main(void)
{
    for (size_t count = 0; count <= MAX_COUNT; count += 1 + count / 8) {
        for (int values = 2; values <= 256; values += 254) {
            uint8_t *starts = exact(8 * count);
            for (size_t i = 0; i < 8 * count; i++) {
                unsigned v = (unsigned)(next_random() % (unsigned)values);
                starts[i] = (uint8_t)(values == 2 ? (v ? 0xc3 : 0x3c) : v);
            }
            for (size_t buckets = 1; buckets <= MAX_BUCKETS; buckets++)
                check_case(starts, count, buckets,
                           (uint32_t)(next_random() % 1000000));
            free(starts);
        }
    }
    check_full();
    check_refusals();
    printf("ids: %d failures\n", failures);
    return failures > 0;
}
