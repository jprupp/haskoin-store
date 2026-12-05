/*
 * A radix sort of fixed-size records in place, from the first byte of the
 * key to the last. haskoin_store_sort.h says why and how to use it.
 *
 * The record size is known only at run time, so a record is moved by
 * swaps of 8, 4 and 1 bytes, each through memcpy of a fixed size, which
 * the compiler turns into plain loads and stores.
 *
 * Keys are compared byte by byte, in a loop of this file: the small
 * groups are sorted by insertion, and there a call of memcmp of the C
 * library for each comparison made the whole sort of 16 MB twice as slow.
 * The keys of a small group differ in their first bytes, so the loop
 * stops early: it was as fast as reading 8 bytes at a time as one
 * big-endian number, or faster. The small helpers are "inline" because
 * GCC 15 at -O2 did not inline them otherwise, even in the loops that call
 * them for each record.
 *
 * Digits at a bit offset. A first pass reads the first 8 bytes of every
 * key, and the bits that the least and the greatest of them share are
 * the bits that every key shares: the first digit is the 8 bits after
 * them. The keys of a bucket of step 4 share their first 7 bits, so the
 * first byte splits a bucket in two, and a pass on it moved half of the
 * bucket for one bit. Each digit after the first is the 8 bits after
 * the one before, wherever they fall in the bytes.
 *
 * The spare. A group that fits in "spare" is sorted out of place: each
 * pass moves its records from the group to the spare, or back, in the
 * order of their digits, with no swap. A pass in place follows a chain
 * of swaps where each record decides the next place to read; a pass
 * out of place reads the group from start to end and writes at 256
 * places that each move forward. Measured on the development machine
 * (AMD Ryzen 9 3900X), four sorts at once on four cores, each with a
 * spare of 1 MiB, on records whose keys are random but for their first
 * bits: 1 GB of funding records of step 4 (28 bytes, keys of 20 that
 * share 7 bits) went from 55 to 49 ns a record, 64 MB of records of
 * step 5 (12 bytes, keys that share 5 bits) from 38 to 33, and 550 MB of
 * history records (16 bytes) stayed at 44. The buckets of the made-up
 * chain of the bench (45 MB of funding records) went from 37.5 to 35 ns
 * a record on one core.
 *
 * Rejected: a spare as large as the array, for every pass out of place:
 * 37 ns a record for the funding records on one core, against 47, for
 * memory that a task of step 4 does not have. A spare of 8 MiB: faster
 * for one sort alone, no faster with four at once.
 */

#include <stdint.h>
#include <string.h>

#include "haskoin_store_sort.h"

/* A group of this many records or fewer is sorted by insertion, which is
 * faster than a pass that clears and walks 256 counts for a few records. */
#define SMALL 32

/* The values of one byte. */
#define RADIX 256

/* For a function that must keep its frame to itself. sort_from calls
 * itself once for each byte of the key, and its frame is small. A compiler
 * that put split inside it would add the counts of a pass, 6 KB, to each
 * nested frame, and the stack of the kernel would no longer be bounded as
 * the header says. */
#if defined(__GNUC__) || defined(__clang__)
#define NOINLINE __attribute__((noinline))
#else
#define NOINLINE
#endif

/* The records ahead of the place being filled in a group whose memory a
 * pass in place asks for. It gained a twentieth on a bucket of 1 GB. */
#define AHEAD 16

#if defined(__GNUC__) || defined(__clang__)
#define FETCH_TO_WRITE(address) __builtin_prefetch((address), 1)
#else
#define FETCH_TO_WRITE(address) ((void)(address))
#endif

/* Where the key is in a record. */
struct layout {
    size_t record_size;
    size_t key_offset;
    size_t key_size;
};

static inline void swap_records(uint8_t *a, uint8_t *b, size_t size)
{
    size_t i = 0;
    for (; i + 8 <= size; i += 8) {
        uint64_t x, y;
        memcpy(&x, a + i, 8);
        memcpy(&y, b + i, 8);
        memcpy(a + i, &y, 8);
        memcpy(b + i, &x, 8);
    }
    if (i + 4 <= size) {
        uint32_t x, y;
        memcpy(&x, a + i, 4);
        memcpy(&y, b + i, 4);
        memcpy(a + i, &y, 4);
        memcpy(b + i, &x, 4);
        i += 4;
    }
    for (; i < size; i++) {
        uint8_t x = a[i];
        a[i] = b[i];
        b[i] = x;
    }
}

/* Copies a record. The sizes of the records of the first build are
 * copies of a fixed size, which the compiler makes plain loads and
 * stores. */
static inline void copy_record(uint8_t *to, const uint8_t *from, size_t size)
{
    switch (size) {
    case 12:
        memcpy(to, from, 12);
        break;
    case 16:
        memcpy(to, from, 16);
        break;
    case 28:
        memcpy(to, from, 28);
        break;
    case 40:
        memcpy(to, from, 40);
        break;
    case 48:
        memcpy(to, from, 48);
        break;
    default:
        memcpy(to, from, size);
    }
}

/* The order of the "length" bytes at "a" and at "b", as memcmp gives it:
 * below 0, 0 or above 0. */
static inline int compare_keys(const uint8_t *a, const uint8_t *b,
                               size_t length)
{
    for (size_t i = 0; i < length; i++)
        if (a[i] != b[i])
            return a[i] < b[i] ? -1 : 1;
    return 0;
}

/* The 8 bits of a key from bit "bit", counted from the most significant
 * bit of its first byte. Bits past the end of the key are 0: they are
 * the same in every key. "bit" is below 8 times the key size. */
static inline unsigned digit_at(const uint8_t *key, size_t key_size,
                                size_t bit)
{
    size_t byte = bit >> 3;
    unsigned shift = (unsigned)(bit & 7);
    unsigned high = key[byte];
    if (shift == 0)
        return high;
    unsigned low = byte + 1 < key_size ? key[byte + 1] : 0;
    return ((high << 8 | low) >> (8 - shift)) & 0xff;
}

static inline unsigned digit_of(const uint8_t *record, const struct layout *l,
                                size_t bit)
{
    return digit_at(record + l->key_offset, l->key_size, bit);
}

/* Sorts "count" records by their keys from byte "from" of the key, the
 * bytes before it being equal in all of them. */
static void insertion_sort(uint8_t *records, size_t count,
                           const struct layout *l, size_t from)
{
    size_t rs = l->record_size;
    size_t at = l->key_offset + from;
    size_t length = l->key_size - from;
    for (size_t i = 1; i < count; i++)
        for (size_t j = i; j > 0; j--) {
            uint8_t *before = records + (j - 1) * rs;
            uint8_t *after = records + j * rs;
            if (compare_keys(before + at, after + at, length) <= 0)
                break;
            swap_records(before, after, rs);
        }
}

/* Counts the records of each value of the digit at "bit". */
static void count_values(const uint8_t *records, size_t count,
                         const struct layout *l, size_t bit,
                         size_t counts[RADIX])
{
    memset(counts, 0, RADIX * sizeof counts[0]);
    for (size_t i = 0; i < count; i++)
        counts[digit_of(records + i * l->record_size, l, bit)]++;
}

/* Moves each record to the group of the value of its digit at "bit", the
 * groups in the order of the values, with "counts" records in each. A
 * record is swapped to the next free place of its group until the place
 * being filled holds a record of its own group. */
static void move_to_groups(uint8_t *records, const struct layout *l,
                           size_t bit, const size_t counts[RADIX])
{
    size_t rs = l->record_size;
    size_t next[RADIX], end[RADIX];
    size_t start = 0;
    for (int v = 0; v < RADIX; v++) {
        next[v] = start;
        start += counts[v];
        end[v] = start;
    }
    for (unsigned v = 0; v < RADIX; v++)
        while (next[v] < end[v]) {
            uint8_t *here = records + next[v] * rs;
            unsigned other = digit_of(here, l, bit);
            if (other == v) {
                next[v]++;
            } else {
                swap_records(here, records + next[other]++ * rs, rs);
                /* the group moves forward: ask for its next records */
                FETCH_TO_WRITE(records + (next[other] + AHEAD) * rs);
            }
        }
}

/* The same, out of place: copies each record of "from" to the group of
 * its digit in "to", which has room for as many records. */
static void copy_to_groups(const uint8_t *from, uint8_t *to, size_t count,
                           const struct layout *l, size_t bit,
                           const size_t counts[RADIX])
{
    size_t rs = l->record_size;
    uint8_t *next[RADIX];
    size_t start = 0;
    for (int v = 0; v < RADIX; v++) {
        next[v] = to + start * rs;
        start += counts[v];
    }
    for (size_t i = 0; i < count; i++) {
        const uint8_t *record = from + i * rs;
        unsigned v = digit_of(record, l, bit);
        copy_record(next[v], record, rs);
        next[v] += rs;
    }
}

/* What a pass over a group left: where its digit is, or the end of the
 * key when nothing is left to do. */
static size_t done_at(const struct layout *l)
{
    return 8 * l->key_size;
}

/* One pass over "count" records whose keys are equal before bit "bit":
 * puts them in groups by the digit at the first place, from "bit", where
 * they are not all equal, in place, and answers that place. A digit that
 * every record has moves nothing. Answers the end of the key when
 * nothing is left to do: the keys are equal, or the records were few and
 * are now sorted by insertion. */
static NOINLINE size_t split(uint8_t *records, size_t count,
                             const struct layout *l, size_t bit)
{
    size_t counts[RADIX];
    for (; bit < done_at(l); bit += 8) {
        if (count <= SMALL) {
            insertion_sort(records, count, l, bit >> 3);
            return done_at(l);
        }
        count_values(records, count, l, bit, counts);
        if (counts[digit_of(records, l, bit)] != count) {
            move_to_groups(records, l, bit, counts);
            return bit;
        }
    }
    return done_at(l);
}

/* The same pass out of place, for records that fit the spare: copies
 * the records of "from" to "to" in groups, and answers the place of the
 * digit. Answers the end of the key, and leaves the records where they
 * are, when their keys are equal: then they are sorted, in "from". */
static NOINLINE size_t split_copy(uint8_t *from, uint8_t *to, size_t count,
                                  const struct layout *l, size_t bit)
{
    size_t counts[RADIX];
    for (; bit < done_at(l); bit += 8) {
        count_values(from, count, l, bit, counts);
        if (counts[digit_of(from, l, bit)] != count) {
            copy_to_groups(from, to, count, l, bit, counts);
            return bit;
        }
    }
    return done_at(l);
}

/* The rank after the last record, from "start", whose digit at "bit" is
 * the one of the record at "start". */
static inline size_t group_end(const uint8_t *records, size_t start,
                               size_t count, const struct layout *l,
                               size_t bit)
{
    unsigned value = digit_of(records + start * l->record_size, l, bit);
    size_t end = start + 1;
    while (end < count &&
           digit_of(records + end * l->record_size, l, bit) == value)
        end++;
    return end;
}

/* The 8 bytes of a key from byte "from", as a number that orders as
 * they do: the first byte most significant, bytes past the key 0. */
static inline uint64_t key_number(const uint8_t *key, size_t key_size,
                                  size_t from)
{
    uint64_t number = 0;
    if (from + 8 <= key_size) {
        for (size_t i = 0; i < 8; i++)
            number = number << 8 | key[from + i];
        return number;
    }
    for (size_t i = 0; i < 8; i++)
        number = number << 8 | (from + i < key_size ? key[from + i] : 0);
    return number;
}

/* A few records, sorted out of place: "count" records at "here", at most
 * SMALL, whose keys are equal before byte "from". Their order is found
 * on pairs of the next 8 bytes of each key and its rank, by insertion,
 * with the rest of the keys for pairs that are equal; then each record
 * is copied once, to its place in "there". The records end in "here"
 * when "back" is 0, and in "there" when it is 1. An insertion that moves
 * whole records moved records of 28 bytes 6 times each, in groups of 25,
 * which is what a pass of 8 bits leaves of a group that fits the spare:
 * the sort was slower with the spare than without. */
static NOINLINE void sort_few(uint8_t *here, uint8_t *there, size_t count,
                              const struct layout *l, size_t from, int back)
{
    size_t rs = l->record_size;
    const uint8_t *keys = here + l->key_offset;
    uint64_t numbers[SMALL];
    unsigned ranks[SMALL];
    for (size_t i = 0; i < count; i++) {
        numbers[i] = key_number(keys + i * rs, l->key_size, from);
        ranks[i] = (unsigned)i;
    }
    for (size_t i = 1; i < count; i++) {
        uint64_t number = numbers[i];
        unsigned rank = ranks[i];
        size_t j = i;
        while (j > 0) {
            uint64_t before = numbers[j - 1];
            if (before < number)
                break;
            if (before == number &&
                (from + 8 >= l->key_size ||
                 compare_keys(keys + ranks[j - 1] * rs + from + 8,
                              keys + rank * rs + from + 8,
                              l->key_size - from - 8) <= 0))
                break;
            numbers[j] = before;
            ranks[j] = ranks[j - 1];
            j--;
        }
        numbers[j] = number;
        ranks[j] = rank;
    }
    for (size_t i = 0; i < count; i++)
        copy_record(there + i * rs, here + ranks[i] * rs, rs);
    if (!back)
        memcpy(here, there, count * rs);
}

/* Sorts "count" records at "here" whose keys are equal before bit "bit",
 * out of place with "there", which has room for as many: the sorted
 * records end in "here" when "back" is 0, and in "there" when it is 1.
 *
 * It calls itself for each group, nested once for each digit of the key
 * at most. So the frame of a call holds no counts: the end of each group
 * is found by reading the digit of its records again, which the pass
 * over the group needs in the cache right after. */
static void sort_copy(uint8_t *here, uint8_t *there, size_t count,
                      const struct layout *l, size_t bit, int back)
{
    size_t rs = l->record_size;
    if (count <= SMALL) {
        sort_few(here, there, count, l, bit >> 3, back);
        return;
    }
    bit = split_copy(here, there, count, l, bit);
    if (bit == done_at(l)) {
        if (back)
            memcpy(there, here, count * rs);
        return;
    }
    /* the records are now in "there", in groups */
    size_t start = 0;
    while (start < count) {
        size_t end = group_end(there, start, count, l, bit);
        uint8_t *group = there + start * rs;
        uint8_t *other = here + start * rs;
        if (end - start == 1) {
            if (!back)
                copy_record(other, group, rs);
        } else {
            sort_copy(group, other, end - start, l, bit + 8, !back);
        }
        start = end;
    }
}

/* Sorts "count" records whose keys are equal before bit "bit": in place
 * while they are more than the spare holds, and then out of place with
 * the spare. Nested as sort_copy is. */
static void sort_from(uint8_t *records, size_t count, const struct layout *l,
                      size_t bit, uint8_t *spare, size_t spare_size)
{
    size_t rs = l->record_size;
    if (count * rs <= spare_size) {
        sort_copy(records, spare, count, l, bit, 0);
        return;
    }
    bit = split(records, count, l, bit);
    if (bit == done_at(l))
        return;
    size_t start = 0;
    while (start < count) {
        size_t end = group_end(records, start, count, l, bit);
        if (end - start > 1)
            sort_from(records + start * rs, end - start, l, bit + 8, spare,
                      spare_size);
        start = end;
    }
}

/* The bits that every key shares at its start: those that the least and
 * the greatest of the first 8 bytes of the keys share, read as numbers
 * with the first byte most significant. Bytes past the end of a key
 * shorter than 8 bytes count as 0. */
static size_t shared_bits(const uint8_t *records, size_t count,
                          const struct layout *l)
{
    size_t first = l->key_size < 8 ? l->key_size : 8;
    uint64_t least = UINT64_MAX, greatest = 0;
    for (size_t i = 0; i < count; i++) {
        const uint8_t *key = records + i * l->record_size + l->key_offset;
        uint64_t number = 0;
        for (size_t j = 0; j < 8; j++)
            number = number << 8 | (j < first ? key[j] : 0);
        least = number < least ? number : least;
        greatest = number > greatest ? number : greatest;
    }
    if (least == greatest)
        return 8 * first;
    size_t shared = 0;
    for (uint64_t differ = least ^ greatest; !(differ >> 63); differ <<= 1)
        shared++;
    return shared;
}

int haskoin_store_sort_spare(void *records, size_t size, size_t record_size,
                             size_t key_offset, size_t key_size, void *spare,
                             size_t spare_size)
{
    if (record_size == 0 || key_offset > record_size ||
        key_size > record_size - key_offset ||
        key_size > HASKOIN_STORE_SORT_MAX_KEY)
        return HASKOIN_STORE_SORT_BAD_LAYOUT;
    if (size % record_size != 0)
        return HASKOIN_STORE_SORT_PARTIAL_RECORD;
    if (size == 0 || key_size == 0)
        return HASKOIN_STORE_SORT_OK;
    struct layout l = {record_size, key_offset, key_size};
    size_t count = size / record_size;
    if (spare == NULL)
        spare_size = 0;
    sort_from(records, count, &l, shared_bits(records, count, &l), spare,
              spare_size);
    return HASKOIN_STORE_SORT_OK;
}

int haskoin_store_sort(void *records, size_t size, size_t record_size,
                       size_t key_offset, size_t key_size)
{
    return haskoin_store_sort_spare(records, size, record_size, key_offset,
                                    key_size, NULL, 0);
}
