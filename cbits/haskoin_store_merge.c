/*
 * The merge operator of haskoin-store. See haskoin_store_merge.h for what
 * each function is for and the format that it reads and writes.
 */

#include "haskoin_store_merge.h"

#include <stdint.h>
#include <stdlib.h>

/* The numbers that are added: five, for a balance and for a token balance. */
#define SUM_FIELDS 5

/* The numbers of a balance: the five, then the places of the head. */
#define BALANCE_FIELDS (SUM_FIELDS + HASKOIN_STORE_HEAD)

/* Say that a merge failed, the way RocksDB's C API wants it said. */
static char *fail(unsigned char *success, size_t *new_value_length)
{
    *success = 0;
    *new_value_length = 0;
    return NULL;
}

/* A number of 64 bits, most significant byte first. */
static uint64_t read_be64(const unsigned char *bytes)
{
    uint64_t number = 0;
    int i;

    for (i = 0; i < 8; i++) {
        number = (number << 8) | bytes[i];
    }
    return number;
}

static void write_be64(unsigned char *bytes, uint64_t number)
{
    int i;

    for (i = 7; i >= 0; i--) {
        bytes[i] = (unsigned char)(number & 0xff);
        number >>= 8;
    }
}

/*
 * The two newest places of an address: the two largest distinct numbers
 * seen, newest first, 0 where there are fewer. A set of numbers, so that
 * what is seen once or twice, in any order, counts the same.
 */
struct head {
    uint64_t places[HASKOIN_STORE_HEAD];
};

/* Note a place: it goes in if it is among the largest distinct ones. */
static void note_place(struct head *head, uint64_t place)
{
    int i, j;

    for (i = 0; i < HASKOIN_STORE_HEAD; i++) {
        if (place == head->places[i]) {
            return;
        }
        if (place > head->places[i]) {
            for (j = HASKOIN_STORE_HEAD - 1; j > i; j--) {
                head->places[j] = head->places[j - 1];
            }
            head->places[i] = place;
            return;
        }
    }
}

/*
 * Add the numbers of a balance, or of a merge record, to the sums, and
 * note the places of its head. With "with_head" the record is of the size
 * of a balance and has the head after the five numbers; without, it is
 * of forty bytes. With "capped" the last of the five sums stops at 2^64 -
 * 1 instead of wrapping around: the amount received of a token balance.
 * Returns zero if it is not of the size.
 */
static int add_record(
    uint64_t *sums, struct head *head, const char *bytes, size_t length, int with_head, int capped)
{
    uint64_t number;
    int i;

    if (length != (with_head ? HASKOIN_STORE_BALANCE_SIZE : HASKOIN_STORE_TOKEN_SIZE)) {
        return 0;
    }
    for (i = 0; i < SUM_FIELDS; i++) {
        number = read_be64((const unsigned char *)bytes + 8 * i);
        if (capped && i == SUM_FIELDS - 1 && number > UINT64_MAX - sums[i]) {
            sums[i] = UINT64_MAX;
        } else {
            /* unsigned, so that it wraps around at 2^64 */
            sums[i] += number;
        }
    }
    if (with_head) {
        for (; i < BALANCE_FIELDS; i++) {
            note_place(head, read_be64((const unsigned char *)bytes + 8 * i));
        }
    }
    return 1;
}

/*
 * The sum of a first record, if there is one, and of some more.
 */
static char *sum_records(
    int with_head,
    int capped,
    const char *first,
    size_t first_length,
    const char *const *list,
    const size_t *lengths,
    int count,
    unsigned char *success,
    size_t *new_value_length)
{
    uint64_t sums[SUM_FIELDS] = {0, 0, 0, 0, 0};
    struct head head = {{0, 0}};
    size_t size = with_head ? HASKOIN_STORE_BALANCE_SIZE : HASKOIN_STORE_TOKEN_SIZE;
    unsigned char *sum;
    int i;

    if (first != NULL && !add_record(sums, &head, first, first_length, with_head, capped)) {
        return fail(success, new_value_length);
    }
    for (i = 0; i < count; i++) {
        if (!add_record(sums, &head, list[i], lengths[i], with_head, capped)) {
            return fail(success, new_value_length);
        }
    }
    sum = malloc(size);
    if (sum == NULL) {
        return fail(success, new_value_length);
    }
    for (i = 0; i < SUM_FIELDS; i++) {
        write_be64(sum + 8 * i, sums[i]);
    }
    if (with_head) {
        for (i = 0; i < HASKOIN_STORE_HEAD; i++) {
            write_be64(sum + 8 * (SUM_FIELDS + i), head.places[i]);
        }
    }
    *success = 1;
    *new_value_length = size;
    return (char *)sum;
}

char *haskoin_store_balance_full_merge(
    void *state,
    const char *key,
    size_t key_length,
    const char *existing_value,
    size_t existing_value_length,
    const char *const *operands_list,
    const size_t *operands_list_length,
    int num_operands,
    unsigned char *success,
    size_t *new_value_length)
{
    (void)state;
    (void)key;
    (void)key_length;
    return sum_records(
        1,
        0,
        existing_value,
        existing_value_length,
        operands_list,
        operands_list_length,
        num_operands,
        success,
        new_value_length);
}

char *haskoin_store_balance_partial_merge(
    void *state,
    const char *key,
    size_t key_length,
    const char *const *operands_list,
    const size_t *operands_list_length,
    int num_operands,
    unsigned char *success,
    size_t *new_value_length)
{
    (void)state;
    (void)key;
    (void)key_length;
    return sum_records(1, 0, NULL, 0, operands_list, operands_list_length, num_operands, success, new_value_length);
}

char *haskoin_store_token_full_merge(
    void *state,
    const char *key,
    size_t key_length,
    const char *existing_value,
    size_t existing_value_length,
    const char *const *operands_list,
    const size_t *operands_list_length,
    int num_operands,
    unsigned char *success,
    size_t *new_value_length)
{
    (void)state;
    (void)key;
    (void)key_length;
    return sum_records(
        0,
        1,
        existing_value,
        existing_value_length,
        operands_list,
        operands_list_length,
        num_operands,
        success,
        new_value_length);
}

char *haskoin_store_token_partial_merge(
    void *state,
    const char *key,
    size_t key_length,
    const char *const *operands_list,
    const size_t *operands_list_length,
    int num_operands,
    unsigned char *success,
    size_t *new_value_length)
{
    (void)state;
    (void)key;
    (void)key_length;
    return sum_records(0, 1, NULL, 0, operands_list, operands_list_length, num_operands, success, new_value_length);
}
