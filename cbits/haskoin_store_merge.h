/*
 * The merge operator of haskoin-store: the C functions that RocksDB calls
 * to work out an address balance, or a row of the history of an address,
 * from the merge records that the import of a block writes.
 *
 * Why: importing a block changes the balance of every address that it pays
 * or spends from. Reading each balance, changing it and writing it back
 * would be most of the time of a block. A merge record says how a value
 * changes and is written without reading it. RocksDB works out the value
 * later, when it is read or when a compaction brings the records and the
 * value together, with the functions below. They run on the threads of
 * RocksDB, so they are C.
 *
 * The format is made so that a merge record looks like a value. Then
 * applying records to a value and combining records with each other are
 * the same operation, and a record that is merged with no value is the
 * value.
 *
 * The functions have the types that rocksdb_mergeoperator_create of
 * rocksdb/c.h asks for. They return memory from malloc(), which RocksDB
 * frees. When their input is not of the format they fail: they store 0 in
 * "*success" and in "*new_value_length" and return NULL. They do nothing
 * else about such input.
 *
 * Haskoin.Store.Database.Merge gives them to RocksDB, and
 * docs/block-import.md has the reasons.
 */

#ifndef HASKOIN_STORE_MERGE_H
#define HASKOIN_STORE_MERGE_H

#include <stddef.h>

/* Bytes of an address balance: five numbers of eight bytes. */
#define HASKOIN_STORE_BALANCE_SIZE 40

/*
 * Address balances: the values of the "balance" column family.
 *
 * A value is five unsigned numbers of 64 bits, most significant byte
 * first: the confirmed balance, the unconfirmed balance, the number of
 * unspent outputs, the number of transactions, and the amount received. It
 * is what the store writes (BalVal).
 *
 * A merge record has the same forty bytes: five differences, each to be
 * added to its number modulo 2^64, so that a number goes down by adding
 * its two's complement. A key without a value counts from five zeros.
 *
 * The full merge adds the records to the value, and the partial merge adds
 * records to each other. Addition modulo 2^64 does not care about order or
 * grouping, so both are the same sum.
 */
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
    size_t *new_value_length);

char *haskoin_store_balance_partial_merge(
    void *state,
    const char *key,
    size_t key_length,
    const char *const *operands_list,
    const size_t *operands_list_length,
    int num_operands,
    unsigned char *success,
    size_t *new_value_length);

/*
 * Token balances: the values of the "tok-bal" and "holder" column
 * families (TokBalVal). The same forty bytes and the same sums as a
 * balance, but for the last number, the amount of tokens received, which
 * stops at 2^64 - 1 instead of wrapping around.
 *
 * Why: a category has at most 2^63 - 1 tokens, but the amount received
 * counts them each time they come back to the address, and can pass 64
 * bits. Stopped at the ceiling, it is exact below it and a lower bound
 * from then on, never a small number that wrapped around.
 *
 * No merge record takes from the amount received (a revert reads the
 * value and puts it whole), so its numbers are all at or above zero, and
 * a sum that stops at a ceiling is then still the same in any order and
 * grouping: the smaller of the true sum and the ceiling.
 */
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
    size_t *new_value_length);

char *haskoin_store_token_partial_merge(
    void *state,
    const char *key,
    size_t key_length,
    const char *const *operands_list,
    const size_t *operands_list_length,
    int num_operands,
    unsigned char *success,
    size_t *new_value_length);

/*
 * Address histories: the values of the "addr-tx" column family.
 *
 * A value is the entries of a row of the history of an address, one span
 * of numbers, newest first (Haskoin.Store.Database.Types.encodeEntries), so
 * that a page of the newest reads only the front of a row. A merge record
 * has the same format: the entries that a batch of blocks adds to the row,
 * all of them newer than those already there.
 *
 * The full merge is the records, the newest first, followed by the value,
 * and the partial merge is the records, the newest first. No input is
 * refused: the functions fail only when malloc() does.
 */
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
    size_t *new_value_length);

char *haskoin_store_history_partial_merge(
    void *state,
    const char *key,
    size_t key_length,
    const char *const *operands_list,
    const size_t *operands_list_length,
    int num_operands,
    unsigned char *success,
    size_t *new_value_length);

#endif
