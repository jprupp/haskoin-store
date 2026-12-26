/*
 * The address records of a bucket in the order of the database, and the coins
 * among them. haskoin_store_addresses.h says why and how to use it.
 */

#include <string.h>

#include "haskoin_store_addresses.h"
#include "haskoin_store_sort.h"

#define RECORD 28
#define KEY 12

/* This many entries or fewer are sorted by insertion alone. */
#define SMALL 24

static inline uint32_t be32(const uint8_t *p)
{
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 |
           p[3];
}

static inline void put_be32(uint8_t *p, uint32_t n)
{
    p[0] = (uint8_t)(n >> 24);
    p[1] = (uint8_t)(n >> 16);
    p[2] = (uint8_t)(n >> 8);
    p[3] = (uint8_t)n;
}

static inline uint64_t le64(const uint8_t *p)
{
    return (uint64_t)p[0] | (uint64_t)p[1] << 8 | (uint64_t)p[2] << 16 |
           (uint64_t)p[3] << 24 | (uint64_t)p[4] << 32 | (uint64_t)p[5] << 40 |
           (uint64_t)p[6] << 48 | (uint64_t)p[7] << 56;
}

/* --- The packed numbers ---------------------------------------------- */

/* The high bit of each of 8 bytes. It is 0 in the last byte of a number. */
#define HIGH_BITS 0x8080808080808080u

/* The index of the byte whose high bit is the lowest one that is set. */
static inline unsigned byte_of(uint64_t bits)
{
    return (unsigned)__builtin_ctzll(bits) >> 3;
}

/* The number at "p", of any size, and the place after it. */
static const uint8_t *long_number(const uint8_t *p, uint64_t *number)
{
    uint64_t n = 0;
    unsigned shift = 0;
    do {
        if (shift < 64)
            n |= (uint64_t)(*p & 0x7f) << shift;
        shift += 7;
    } while (*p++ & 0x80 && shift < 70);
    *number = n;
    return p;
}

/* The same without a branch on the size, for numbers of up to 8 bytes: the
 * sizes follow no pattern that a processor could guess. The three last steps
 * put the 7 bits of each byte beside those of the byte before. */
static inline const uint8_t *number(const uint8_t *p, uint64_t *n)
{
    uint64_t bytes = le64(p), ends = ~bytes & HIGH_BITS;
    if (__builtin_expect(ends == 0, 0))
        return long_number(p, n);
    uint64_t x = bytes & (ends ^ (ends - 1)) & ~HIGH_BITS;
    x = (x & 0x007f007f007f007fu) | (x & 0x7f007f007f007f00u) >> 1;
    x = (x & 0x00003fff00003fffu) | (x & 0x3fff00003fff0000u) >> 2;
    x = (x & 0x000000000fffffffu) | (x & 0x0fffffff00000000u) >> 4;
    *n = x;
    return p + byte_of(ends) + 1;
}

/* The place after three numbers. */
static inline const uint8_t *after_three(const uint8_t *p)
{
    uint64_t ends = ~le64(p) & HIGH_BITS;
    ends &= ends - 1;
    ends &= ends - 1;
    if (__builtin_expect(ends != 0, 1))
        return p + byte_of(ends) + 1;
    uint64_t n;
    return number(number(number(p, &n), &n), &n);
}

/* --- The groups ------------------------------------------------------- */

/* The place of a key among the even parts of the keys: the bucket in the
 * high half, and the place in the bucket in the low half. It rises with the
 * first 4 bytes of the key. */
static inline uint64_t place_of(const uint8_t *key, uint32_t buckets)
{
    return (uint64_t)be32(key) * buckets;
}

static inline uint32_t group_of(uint64_t place, uint32_t bits)
{
    return (uint32_t)((place & UINT32_MAX) >> (32 - bits));
}

int haskoin_store_addresses_count(const uint8_t *packed, size_t size,
                                  uint32_t records, uint32_t buckets,
                                  uint32_t bucket, uint32_t bits,
                                  uint32_t *counts)
{
    const uint8_t *p = packed, *end = packed + size;
    for (uint32_t i = 0; i < records; i++) {
        /* a record takes 15 bytes at least */
        if (end - p < KEY + 3)
            return HASKOIN_STORE_ADDRESSES_CUT;
        uint64_t place = place_of(p, buckets);
        if (place >> 32 != bucket)
            return HASKOIN_STORE_ADDRESSES_OTHER_BUCKET;
        counts[group_of(place, bits)]++;
        p = after_three(p + KEY);
    }
    return p == end ? HASKOIN_STORE_ADDRESSES_OK : HASKOIN_STORE_ADDRESSES_CUT;
}

void haskoin_store_addresses_place(const uint8_t *packed, uint32_t records,
                                   uint32_t buckets, uint32_t bits,
                                   uint32_t *places, uint8_t *plain,
                                   uint8_t *bucket_records)
{
    const uint8_t *p = packed;
    uint32_t tx = 0;
    for (uint32_t i = 0; i < records; i++, plain += RECORD) {
        uint64_t step, amount, position;
        memcpy(plain, p, KEY);
        p = number(number(number(p + KEY, &step), &amount), &position);
        uint32_t half = (uint32_t)(step >> 1);
        tx += step & 1 ? ~half : half;
        put_be32(plain + 12, tx);
        put_be32(plain + 16, (uint32_t)(amount >> 32));
        put_be32(plain + 20, (uint32_t)amount);
        /* one more than the position, and 0 for an input */
        put_be32(plain + 24, (uint32_t)position - 1);
        uint32_t to = --places[group_of(place_of(plain, buckets), bits)];
        memcpy(bucket_records + (size_t)to * RECORD, plain, RECORD);
    }
}

/* --- The order of a group --------------------------------------------- */

/* An address of a group: its key, with the first 4 bytes as their place in
 * the bucket, which has its first bits where the keys differ. */
struct entry {
    uint64_t start;
    uint32_t end;
    /* the count of the addresses found before it */
    uint32_t index;
};

static inline int is_above(const struct entry *a, const struct entry *b)
{
    return a->start > b->start || (a->start == b->start && a->end > b->end);
}

/* Sorts the addresses of a group of 2^bits, with room for as many at
 * "other". The keys are evenly spread: a pass over the bits after those of
 * the group leaves each near its place. */
static void sort_entries(struct entry *entries, struct entry *other,
                         uint32_t count, uint32_t bits)
{
    enum { MOST = 10 };
    if (count > SMALL) {
        unsigned digit = 5;
        while (digit < MOST && (uint32_t)2 << digit < count)
            digit++;
        uint32_t places[(1 << MOST) + 1];
        memset(places, 0, sizeof places);
#define DIGIT(e) ((uint32_t)((e).start << bits >> (64 - digit)))
        for (uint32_t i = 0; i < count; i++)
            places[DIGIT(entries[i]) + 1]++;
        for (uint32_t d = 1; d < (uint32_t)1 << digit; d++)
            places[d] += places[d - 1];
        for (uint32_t i = 0; i < count; i++)
            other[places[DIGIT(entries[i])]++] = entries[i];
#undef DIGIT
        memcpy(entries, other, count * sizeof *entries);
    }
    for (uint32_t i = 1; i < count; i++) {
        struct entry x = entries[i];
        uint32_t j = i;
        for (; j > 0 && is_above(&entries[j - 1], &x); j--)
            entries[j] = entries[j - 1];
        entries[j] = x;
    }
}

static inline uint32_t tx_of(const uint8_t *records, uint32_t i)
{
    return be32(records + (size_t)i * RECORD + KEY);
}

/* The end of the records from "from" on that are in order. */
static uint32_t run_end(const uint8_t *records, uint32_t from, uint32_t count)
{
    uint32_t end = from + 1;
    uint32_t last = tx_of(records, from);
    for (; end < count; end++) {
        uint32_t tx = tx_of(records, end);
        if (tx < last)
            break;
        last = tx;
    }
    return end;
}

/* Puts the records of one address in the order of their transactions, in
 * "to", from "from", which it may write to: runs that are in order already
 * are merged two by two. Few runs take few passes. */
static void merge_runs(uint8_t *from, uint8_t *to, uint32_t count)
{
    uint8_t *const target = to;
    for (;;) {
        uint32_t start = 0;
        uint8_t *out = to;
        while (start < count) {
            uint32_t a = start, middle = run_end(from, start, count);
            uint32_t b = middle;
            uint32_t end = middle < count ? run_end(from, middle, count) : count;
            while (a < middle && b < end) {
                uint32_t second = tx_of(from, b) < tx_of(from, a);
                memcpy(out, from + (size_t)(second ? b : a) * RECORD, RECORD);
                out += RECORD;
                b += second;
                a += !second;
            }
            memcpy(out, from + (size_t)a * RECORD, (size_t)(middle - a) * RECORD);
            out += (size_t)(middle - a) * RECORD;
            memcpy(out, from + (size_t)b * RECORD, (size_t)(end - b) * RECORD);
            out += (size_t)(end - b) * RECORD;
            if (start == 0 && end == count) {
                if (to != target)
                    memcpy(target, to, (size_t)count * RECORD);
                return;
            }
            start = end;
        }
        uint8_t *was = from;
        from = to;
        to = was;
    }
}

/* Sorts a group in the spare, which holds it (group_memory). */
static void sort_group(uint8_t *records, uint32_t count, uint32_t buckets,
                       uint32_t bits, uint32_t slots, uint8_t *spare)
{
    struct entry *entries = (struct entry *)(void *)spare;
    struct entry *other = entries + count;
    /* the address of each record; how many records each has, then where the
     * next one goes; and the table: one more than an address, or 0 */
    uint32_t *address = (uint32_t *)(void *)(other + count);
    uint32_t *places = address + count;
    uint32_t *table = places + count;
    uint8_t *sorted = (uint8_t *)(table + slots);
    uint32_t addresses = 0;
    memset(table, 0, slots * sizeof *table);
    for (uint32_t i = 0; i < count; i++) {
        const uint8_t *key = records + (size_t)i * RECORD;
        uint64_t start = place_of(key, buckets) << 32 | be32(key + 4);
        uint32_t end = be32(key + 8), slot = end & (slots - 1), found;
        while ((found = table[slot]) != 0 && (entries[found - 1].end != end ||
                                              entries[found - 1].start != start))
            slot = (slot + 1) & (slots - 1);
        if (found == 0) {
            entries[addresses] = (struct entry){start, end, addresses};
            places[addresses] = 0;
            table[slot] = found = ++addresses;
        }
        address[i] = found - 1;
        places[found - 1]++;
    }
    sort_entries(entries, other, addresses, bits);
    for (uint32_t i = 0, at = 0; i < addresses; i++) {
        uint32_t *place = &places[entries[i].index], size = *place;
        *place = at;
        at += size;
    }
    for (uint32_t i = 0; i < count; i++)
        memcpy(sorted + (size_t)places[address[i]]++ * RECORD,
               records + (size_t)i * RECORD, RECORD);
    /* The place of an address is now the end of its records */
    for (uint32_t i = 0, at = 0; i < addresses; i++) {
        uint32_t end = places[entries[i].index];
        merge_runs(sorted + (size_t)at * RECORD, records + (size_t)at * RECORD,
                   end - at);
        at = end;
    }
}

void haskoin_store_addresses_sort(uint8_t *bucket_records, uint32_t records,
                                  uint32_t buckets, uint32_t bits,
                                  const uint32_t *starts, uint8_t *spare,
                                  size_t spare_size)
{
    uint32_t groups = (uint32_t)1 << bits;
    for (uint32_t g = 0; g < groups; g++) {
        uint32_t end = g + 1 < groups ? starts[g + 1] : records;
        uint32_t count = end - starts[g];
        uint8_t *group = bucket_records + (size_t)starts[g] * RECORD;
        if (count < 2)
            continue;
        /* a table that is half full at most, so that a search ends soon */
        uint64_t slots = 4;
        while (slots < (uint64_t)count * 2)
            slots *= 2;
        uint64_t needed =
            (uint64_t)count * (2 * sizeof(struct entry) + 2 * sizeof(uint32_t) + RECORD) +
            slots * sizeof(uint32_t);
        if (needed <= spare_size)
            sort_group(group, count, buckets, bits, (uint32_t)slots, spare);
        else
            haskoin_store_sort_spare(group, (size_t)count * RECORD, RECORD, 0,
                                     KEY + 4, spare, spare_size);
    }
}

/* --- The coins -------------------------------------------------------- */

/* The height of the block of a transaction that the chain has: the last one
 * whose first transaction is not above it. The search starts at a height
 * that is likely near. */
static size_t height_of(const uint64_t *first_txs, size_t heights, size_t near,
                        uint32_t tx)
{
    if (first_txs[near] <= tx) {
        for (int i = 0; i < 8; i++, near++)
            if (tx < first_txs[near + 1])
                return near;
    }
    size_t low = 0, high = heights;
    while (high - low > 1) {
        size_t middle = low + (high - low) / 2;
        if (first_txs[middle] <= tx)
            low = middle;
        else
            high = middle;
    }
    return low;
}

int haskoin_store_addresses_coins(
    const uint8_t *plain, size_t records,
    const struct haskoin_store_addresses_outputs *outputs, uint8_t *coins,
    size_t *found)
{
    const uint64_t *first_txs = outputs->first_txs;
    size_t height = 0;
    uint8_t *to = coins;
    *found = 0;
    for (size_t i = 0; i < records; i++, plain += RECORD) {
        uint32_t position = be32(plain + 24);
        if (position == UINT32_MAX)
            continue;
        uint32_t tx = ~be32(plain + 12);
        if (tx < first_txs[height] || tx >= first_txs[height + 1]) {
            if (tx >= first_txs[outputs->heights])
                return HASKOIN_STORE_ADDRESSES_NO_TRANSACTION;
            height = height_of(first_txs, outputs->heights, height, tx);
        }
        uint64_t output = outputs->first_outputs[height] + position;
        if (output >> 3 >= outputs->unspent_size)
            return HASKOIN_STORE_ADDRESSES_NO_OUTPUT;
        /* The record is written whether it is a coin or not, and kept only
         * if it is: no pattern says which are */
        put_be32(to, tx);
        memcpy(to + 4, plain + 24, 4);
        memcpy(to + 8, plain + 16, 8);
        memcpy(to + 16, plain, KEY);
        to += RECORD * (size_t)(outputs->unspent[output >> 3] >> (output & 7) & 1);
    }
    *found = (size_t)(to - coins) / RECORD;
    return HASKOIN_STORE_ADDRESSES_OK;
}
