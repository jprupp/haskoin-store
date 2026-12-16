/*
 * The merge operator of haskoin-store. See haskoin_store_merge.h for what
 * each function is for and the format that it reads and writes.
 */

#include "haskoin_store_merge.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* The numbers of a balance. */
#define BALANCE_FIELDS 5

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
 * Add the five numbers of a balance, or of a merge record, to five sums.
 * With "capped" set, the last sum stops at 2^64 - 1 instead of wrapping
 * around: the amount received of a token balance. Returns zero if it is
 * not of forty bytes.
 */
static int add_balance(uint64_t *sums, const char *bytes, size_t length, int capped)
{
    uint64_t number;
    int i;

    if (length != HASKOIN_STORE_BALANCE_SIZE) {
        return 0;
    }
    for (i = 0; i < BALANCE_FIELDS; i++) {
        number = read_be64((const unsigned char *)bytes + 8 * i);
        if (capped && i == BALANCE_FIELDS - 1 && number > UINT64_MAX - sums[i]) {
            sums[i] = UINT64_MAX;
        } else {
            /* unsigned, so that it wraps around at 2^64 */
            sums[i] += number;
        }
    }
    return 1;
}

/*
 * The sum of a first balance, if there is one, and of some more.
 */
static char *sum_balances(
    int capped,
    const char *first,
    size_t first_length,
    const char *const *list,
    const size_t *lengths,
    int count,
    unsigned char *success,
    size_t *new_value_length)
{
    uint64_t sums[BALANCE_FIELDS] = {0, 0, 0, 0, 0};
    unsigned char *sum;
    int i;

    if (first != NULL && !add_balance(sums, first, first_length, capped)) {
        return fail(success, new_value_length);
    }
    for (i = 0; i < count; i++) {
        if (!add_balance(sums, list[i], lengths[i], capped)) {
            return fail(success, new_value_length);
        }
    }
    sum = malloc(HASKOIN_STORE_BALANCE_SIZE);
    if (sum == NULL) {
        return fail(success, new_value_length);
    }
    for (i = 0; i < BALANCE_FIELDS; i++) {
        write_be64(sum + 8 * i, sums[i]);
    }
    *success = 1;
    *new_value_length = HASKOIN_STORE_BALANCE_SIZE;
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
    return sum_balances(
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
    return sum_balances(0, NULL, 0, operands_list, operands_list_length, num_operands, success, new_value_length);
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
    return sum_balances(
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
    return sum_balances(1, NULL, 0, operands_list, operands_list_length, num_operands, success, new_value_length);
}

/*
 * Some records, the newest first, followed by a first value if there is
 * one: a row of a history with the entries of its merge records in front
 * of it. The records come oldest first, as RocksDB gives them, and each
 * holds the entries of a batch newest first, as the row does.
 */
static char *prepend_entries(
    const char *first,
    size_t first_length,
    const char *const *list,
    const size_t *lengths,
    int count,
    unsigned char *success,
    size_t *new_value_length)
{
    size_t total = first != NULL ? first_length : 0;
    char *joined;
    size_t at = 0;
    int i;

    for (i = 0; i < count; i++) {
        total += lengths[i];
    }
    /* one byte at least: malloc(0) may give NULL, which says failure */
    joined = malloc(total > 0 ? total : 1);
    if (joined == NULL) {
        return fail(success, new_value_length);
    }
    for (i = count - 1; i >= 0; i--) {
        if (lengths[i] > 0) {
            memcpy(joined + at, list[i], lengths[i]);
            at += lengths[i];
        }
    }
    if (first != NULL && first_length > 0) {
        memcpy(joined + at, first, first_length);
    }
    *success = 1;
    *new_value_length = total;
    return joined;
}

char *haskoin_store_history_full_merge(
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
    return prepend_entries(
        existing_value,
        existing_value_length,
        operands_list,
        operands_list_length,
        num_operands,
        success,
        new_value_length);
}

char *haskoin_store_history_partial_merge(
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
    return prepend_entries(NULL, 0, operands_list, operands_list_length, num_operands, success, new_value_length);
}
