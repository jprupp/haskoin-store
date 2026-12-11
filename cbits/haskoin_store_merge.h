/*
 * The merge operator of haskoin-store: the C functions that RocksDB calls
 * to work out an address balance from the merge records that the import of
 * a block writes.
 *
 * Why: importing a block changes the balance of every address that it pays
 * or spends from. Each balance was read from the database, changed and
 * written back, and on a store of Bitcoin those reads, with those of the
 * groups of spenders of database versions 22 to 29, were most of the time
 * of a block. A merge record says how a value changes and is written without
 * reading it. RocksDB works out the value later, when it is read or when a
 * compaction brings the records and the value together, with the functions
 * below. They run on the threads of RocksDB, so they are C.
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

/*
 * How many of the newest transactions of an address its balance names:
 * the head. The same number is HEAD in Haskoin.Store.Database.Types.
 */
#define HASKOIN_STORE_HEAD 2

/* Bytes of an address balance: five numbers and the head, of eight bytes. */
#define HASKOIN_STORE_BALANCE_SIZE (8 * (5 + HASKOIN_STORE_HEAD))

/* Bytes of a token balance: five numbers of eight bytes. */
#define HASKOIN_STORE_TOKEN_SIZE 40

/*
 * Address balances: the values of the "balance" column family.
 *
 * A value is seven unsigned numbers of 64 bits, most significant byte
 * first (BalVal): the confirmed balance, the unconfirmed balance, the
 * number of unspent outputs, the number of transactions, the amount
 * received, and then the head: the places in the chain of the two newest
 * transactions of the address, the newest first. A place is the height
 * times 2^32 plus the position in the block. Which of the two are real
 * is told by the number of transactions (the first of the smaller of it
 * and 2): the place 0 is that of the coinbase of the genesis block, so 0
 * alone does not say that there is none.
 *
 * A merge record has the same fifty-six bytes: five differences, each to
 * be added to its number modulo 2^64, so that a number goes down by adding
 * its two's complement, and places. A key without a value counts from
 * seven zeros.
 *
 * The head of the result is the two largest distinct numbers among the
 * heads of the value and of every record, with 0 for what is missing.
 * That is a set of numbers, and a union of sets does not care about order
 * or grouping, as addition modulo 2^64 does not either. So the full merge,
 * which adds the records to the value, and the partial merge, which
 * combines records with each other, give the same result.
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
 * families (TokBalVal). Forty bytes: the five numbers of a balance and
 * the same sums, with no head, but for the last number, the amount of
 * tokens received, which stops at 2^64 - 1 instead of wrapping around.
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

#endif
