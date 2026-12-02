/*
 * A check of the sort kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers. It sorts arrays of every
 * record size from 1 to MAX_RECORD bytes, with keys at several places, of
 * counts on both sides of the size where the kernel stops its passes and
 * sorts by insertion, and of bytes from alphabets of 256, 2 and 1 values,
 * so that keys are spread, often equal, or all equal. It also sorts the
 * hard inputs at a larger count, and a key of the longest size that makes
 * the kernel nest one level for each of its bytes. Each array lies at the
 * very end of its own allocation, so that an access past its end is
 * caught.
 *
 * The kernel is not stable, so its result is checked by two rules: the
 * keys come out in order, and the records are those that went in. The
 * second rule sorts both arrays by the whole record with qsort and
 * compares them.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_store_sort.h"

#define MAX_RECORD 40
#define MAX_KEY HASKOIN_STORE_SORT_MAX_KEY

static int failures = 0;

static void fail(const char *what, size_t record_size, size_t key_offset,
                 size_t key_size, size_t count)
{
    if (failures++ < 20)
        printf("FAIL %s: %zu records of %zu bytes, key of %zu bytes at %zu\n",
               what, count, record_size, key_size, key_offset);
}

/* splitmix64: a fixed sequence of numbers that look random */
static uint64_t seed = 0x243f6a8885a308d3u;

static uint64_t next_random(void)
{
    uint64_t z = (seed += 0x9e3779b97f4a7c15u);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9u;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebu;
    return z ^ (z >> 31);
}

/* A byte from the first "values" of the alphabet {0, 255, 1, 2, ...}: 0
 * and 255 first, the two ends of the order of unsigned bytes. */
static uint8_t random_byte(int values)
{
    unsigned v = (unsigned)(next_random() % (unsigned)values);
    return (uint8_t)(v == 0 ? 0 : v == 1 ? 255 : v - 1);
}

/* "size" bytes at the end of an allocation of exactly that many. Free
 * them with free(). */
static uint8_t *array_at_end(size_t size)
{
    return malloc(size + (size == 0));
}

static size_t whole_size;

static int compare_whole(const void *a, const void *b)
{
    return memcmp(a, b, whole_size);
}

/* 1 when the keys of "records" are in order, and the records are those
 * of "original": the two rules of a sort. */
static int is_sort_of(const uint8_t *records, const uint8_t *original,
                      size_t count, size_t rs, size_t ko, size_t ks,
                      const char **broken)
{
    for (size_t i = 1; i < count; i++)
        if (memcmp(records + (i - 1) * rs + ko, records + i * rs + ko, ks) >
            0) {
            *broken = "the keys are not in order";
            return 0;
        }
    size_t size = count * rs;
    uint8_t *a = malloc(size + 1), *b = malloc(size + 1);
    memcpy(a, records, size);
    memcpy(b, original, size);
    whole_size = rs;
    qsort(a, count, rs, compare_whole);
    qsort(b, count, rs, compare_whole);
    int same = memcmp(a, b, size) == 0;
    free(a);
    free(b);
    if (!same)
        *broken = "the records are not those that went in";
    return same;
}

/* Sorts a copy of "original" with a spare of "spare_size" bytes, none
 * when it is SIZE_MAX, checks the result, and gives the sorted copy. */
static uint8_t *sorted_copy(const uint8_t *original, size_t count, size_t rs,
                            size_t ko, size_t ks, size_t spare_size)
{
    size_t size = count * rs;
    uint8_t *records = array_at_end(size);
    if (size)
        memcpy(records, original, size);
    const char *broken = "";
    int status;
    if (spare_size == SIZE_MAX) {
        status = haskoin_store_sort(records, size, rs, ko, ks);
    } else {
        uint8_t *spare = array_at_end(spare_size);
        status = haskoin_store_sort_spare(records, size, rs, ko, ks, spare,
                                          spare_size);
        free(spare);
    }
    if (status != HASKOIN_STORE_SORT_OK)
        fail("refused", rs, ko, ks, count);
    else if (!is_sort_of(records, original, count, rs, ko, ks, &broken))
        fail(broken, rs, ko, ks, count);
    return records;
}

/* Sorts a copy of "original" without a spare and with spares of several
 * sizes, from none to the whole array, and checks each result. A key
 * that is the whole record gives one result whatever the spare. */
static void check_sort(const uint8_t *original, size_t count, size_t rs,
                       size_t ko, size_t ks)
{
    size_t size = count * rs;
    const size_t spares[] = {0, rs, 3 * rs + 1, size / 7, size / 2, size};
    uint8_t *alone = sorted_copy(original, count, rs, ko, ks, SIZE_MAX);
    for (size_t i = 0; i < sizeof spares / sizeof spares[0]; i++) {
        uint8_t *with = sorted_copy(original, count, rs, ko, ks, spares[i]);
        if (ko == 0 && ks == rs && size && memcmp(alone, with, size) != 0)
            fail("a spare changed the result", rs, ko, ks, count);
        free(with);
    }
    free(alone);
}

static uint8_t *random_records(size_t count, size_t rs, int values)
{
    uint8_t *records = array_at_end(count * rs);
    for (size_t i = 0; i < count * rs; i++)
        records[i] = random_byte(values);
    return records;
}

/* Every record size, with the key at the start, at the end, in the
 * middle and over the whole record, and an empty key. */
static void check_layouts(void)
{
    static const size_t counts[] = {0, 1, 2, 3, 31, 32, 33, 100, 600, 3000};
    static const int alphabets[] = {256, 2, 1};
    for (size_t rs = 1; rs <= MAX_RECORD; rs++)
        for (size_t c = 0; c < sizeof counts / sizeof counts[0]; c++)
            for (size_t a = 0; a < sizeof alphabets / sizeof alphabets[0];
                 a++) {
                size_t count = counts[c];
                uint8_t *records = random_records(count, rs, alphabets[a]);
                size_t half = rs / 2;
                check_sort(records, count, rs, 0, rs);
                check_sort(records, count, rs, 0, half);
                check_sort(records, count, rs, half, rs - half);
                check_sort(records, count, rs, rs / 3, (rs + 2) / 3);
                check_sort(records, count, rs, rs, 0);
                free(records);
            }
}

/* 100,000 records of 12 bytes, keyed by 12 bytes, whose keys are equal,
 * sorted, reversed or of 4 values only. */
static void check_hard_inputs(void)
{
    const size_t count = 100000, rs = 12;
    uint8_t *records = array_at_end(count * rs);
    for (int kind = 0; kind < 4; kind++) {
        for (size_t i = 0; i < count; i++) {
            uint8_t *r = records + i * rs;
            memset(r, 0x5a, rs);
            size_t n = kind == 1 ? i : kind == 2 ? count - 1 - i : 0;
            if (kind == 3)
                n = (size_t)(next_random() % 4) * 0x01000001u;
            for (int b = 0; b < 4; b++)
                r[rs - 1 - b] = (uint8_t)(n >> (8 * b));
        }
        check_sort(records, count, rs, 0, rs);
    }
    free(records);
}

/* Keys of the longest size where record i has zeros before byte i % 64
 * of its key, and a byte that is not 0 there: at each byte of the key,
 * the group of zeros is large and is split again, so the kernel nests
 * once for each byte of the key, its deepest case. */
static void check_deepest_nesting(void)
{
    const size_t count = 64 * 64, rs = MAX_KEY + 3, ko = 3;
    uint8_t *records = array_at_end(count * rs);
    for (size_t i = 0; i < count; i++) {
        uint8_t *r = records + i * rs;
        for (size_t j = 0; j < rs; j++)
            r[j] = random_byte(256);
        size_t d = i % MAX_KEY;
        memset(r + ko, 0, d);
        r[ko + d] = (uint8_t)(1 + next_random() % 255);
    }
    check_sort(records, count, rs, ko, MAX_KEY);
    free(records);
}

/* A wrong argument is refused with its status, and the array is left as
 * it was. */
static void check_refusal(const char *what, size_t size, size_t rs,
                          size_t ko, size_t ks, int expected)
{
    uint8_t *records = random_records(size, 1, 256);
    uint8_t *copy = malloc(size + 1);
    memcpy(copy, records, size);
    int status = haskoin_store_sort(records, size, rs, ko, ks);
    if (status != expected) {
        printf("FAIL %s: status %d, expected %d\n", what, status, expected);
        failures++;
    } else if (memcmp(records, copy, size) != 0) {
        printf("FAIL %s: the array changed\n", what);
        failures++;
    }
    free(records);
    free(copy);
}

static void check_refusals(void)
{
    const int layout = HASKOIN_STORE_SORT_BAD_LAYOUT;
    const int partial = HASKOIN_STORE_SORT_PARTIAL_RECORD;
    check_refusal("record size 0", 24, 0, 0, 0, layout);
    check_refusal("key past the record", 24, 12, 8, 5, layout);
    check_refusal("key offset past the record", 24, 12, 13, 0, layout);
    check_refusal("key end that wraps around", 24, 12, 4, SIZE_MAX, layout);
    check_refusal("key of 65 bytes", 200, 100, 0, 65, layout);
    check_refusal("size of 25 bytes for records of 12", 25, 12, 0, 12,
                  partial);
    check_refusal("size of 11 bytes for records of 12", 11, 12, 0, 12,
                  partial);
    if (haskoin_store_sort(NULL, 0, 12, 0, 12) != HASKOIN_STORE_SORT_OK) {
        printf("FAIL no array of size 0\n");
        failures++;
    }
}

int main(void)
{
    check_layouts();
    check_hard_inputs();
    check_deepest_nesting();
    check_refusals();
    if (failures) {
        printf("%d failures\n", failures);
        return 1;
    }
    printf("sort: all checks passed\n");
    return 0;
}
