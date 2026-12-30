/*
 * The table writer of haskoin-store: the rows of the bootstrap, written as
 * table files of RocksDB that the database then takes in whole.
 *
 * Why: a bootstrap of Bitcoin writes about 12 billion rows. Through the
 * write path of the database each row would go to the log, to a memtable,
 * to a file of the first level and through the compactions that carry it
 * down. A table file written from start to end, in the order of the keys,
 * skips all of that: the database moves it to its last level as it is
 * (ingestFilesCF of rocksdb-haskell), if no other file overlaps its keys.
 * And the rows must not go through Haskell one by one: the binding's
 * sstPut costs a call and two pinned strings for each row, which for 12
 * billion rows is most of an hour. So the rows are made here, from sorted
 * arrays of fixed records, and given to librocksdb's own writer.
 *
 * Each function writes one file from one array: a bucket of records that
 * the caller sorted (haskoin_store_sort.h), or the spenders of one range
 * of heights. The buckets and ranges follow each other in the order of
 * the keys, so the files of a family do not overlap. A function that has
 * no row to write creates no file: RocksDB refuses a table file with
 * nothing in it.
 *
 * The rows are byte for byte those that the import of a block writes
 * (Haskoin.Store.Logic, Haskoin.Store.Database.Types): the property test
 * of the bootstrap compares a bootstrapped database with a followed one,
 * key for key and value for value. The layouts are written out at each
 * function.
 *
 * The options of a file are those of its column family, as the store
 * opens it (Haskoin.Store.Database.Reader.columnFamilyConfig): the length
 * of the prefix, the Bloom filter and the partitioned index. A file made
 * with other options is still read, but without a filter that its family
 * has.
 *
 * Haskoin.Store.Bootstrap.Table is the Haskell binding. On an error the
 * functions give its text in "error", which the caller frees with
 * haskoin_store_table_free.
 */

#ifndef HASKOIN_STORE_TABLE_H
#define HASKOIN_STORE_TABLE_H

#include <stddef.h>
#include <stdint.h>

/* The options of the column family of a file. 12 bytes, no gap. */
struct haskoin_store_table_options {
    /* bytes of the fixed prefix of the family's keys, or 0 for none */
    uint32_t prefix_length;
    /* 1 for a full Bloom filter of 10 bits a key */
    uint32_t bloom;
    /* 1 for an index and filter in partitions */
    uint32_t partitioned;
};

/* Bytes of a row of the transactions, from the scan. */
#define HASKOIN_STORE_TABLE_TX_RECORD 40

/* Bytes of a funding of the scan, and of an address record of the spread. */
#define HASKOIN_STORE_TABLE_ADDRESS_RECORD 68

/* Bytes of the compact address in both. */
#define HASKOIN_STORE_TABLE_COMPACT 44

/* What a part of the join holds for an output that nothing spends. */
#define HASKOIN_STORE_TABLE_NO_SPENDER 0xffffffffu

/*
 * The spread: the fundings of a chunk of the scan, each made an address
 * record with the place of the transaction that spends it, and put in the
 * order of its bucket in "out" (room for "count" records), with the count
 * of each bucket in "bucket_counts" ("buckets" numbers).
 *
 * A funding (haskoin_store_scan.h) is 68 bytes: route (4), the compact
 * address (44), the inverted height and position of its transaction (4
 * and 4), its amount (8), the position of the output among the outputs of
 * its block (4), all numbers most significant first. Its bucket is
 * route * buckets / 2^32: the route is monotone in the compact address,
 * so the buckets follow each other in the order of the addresses.
 *
 * An address record is 68 bytes: the compact address (44), the inverted
 * height and position of the funding transaction (8), the amount (8),
 * then the inverted height and position of the spender (8), or eight
 * bytes 0xff when nothing spends the output: the place of the coinbase of
 * the genesis block, which spends nothing.
 *
 * The spender of output N of the chain, N = first_outputs[height] plus
 * the position of the output, is in "part" (the join, 8 bytes an output,
 * haskoin_store_table_spenders) at N - "part_first"; the part holds
 * "part_outputs" outputs. Its place comes from "chain_first_txs", as for
 * the spenders. A funding whose place is one of the "dropped_count"
 * places of "dropped" (8 bytes each, inverted as above, sorted) is left
 * out: the earlier of two transactions with the same id, which the
 * later one replaced.
 *
 * Gives 0; else 1 and "error".
 */
int haskoin_store_table_spread(
    const uint8_t *fundings, size_t count,
    const uint8_t *part, uint64_t part_first, uint64_t part_outputs,
    const uint64_t *first_outputs, size_t heights,
    const uint64_t *chain_first_txs, size_t chain_heights,
    const uint8_t *dropped, size_t dropped_count,
    uint32_t buckets, uint8_t *out, uint64_t *bucket_counts, char **error);

/*
 * The rows of the family "tx" from "count" transaction rows of the scan
 * (struct haskoin_store_scan_tx_row, HASKOIN_STORE_TABLE_TX_RECORD bytes
 * each), sorted by their bytes: the id, then the place of the
 * transaction, the newest first.
 *
 *   key   0x02 . id                       33 bytes
 *   value 0x01 . ~height . ~position       9 bytes
 *
 * Of records with the same id, the first is kept: the later transaction,
 * which sorted first.
 *
 * Gives 0, and the rows written in "rows"; else 1 and "error".
 */
int haskoin_store_table_txs(
    const char *path, const struct haskoin_store_table_options *options,
    const uint8_t *records, size_t count,
    size_t *rows, char **error);

/*
 * The rows of the families "addr-tx" and "balance" from "count" address
 * records of the spread, sorted by their first 52 bytes: the compact
 * address, then the place of the funding transaction.
 *
 *   addr-tx key   0x05 . address . ~span                 3 bytes of span
 *           value entries, in the order of their numbers
 *   balance key   0x04 . address
 *           value confirmed, unconfirmed (0), utxo, txs, received:
 *                 8 bytes each, most significant first (BalVal)
 *
 * "address" is the serialisation of haskoin-core: the compact address
 * with the one byte of the length of a program of tag 0x04 written as 8.
 * A transaction is named by its number, the count of transactions before
 * it in the chain: "chain_first_txs" has the number of the first
 * transaction of each height ("chain_heights" numbers), then the count of
 * the chain. The span of a number is the number shifted right by
 * "span_bits"; an address has a row for each span that holds one of its
 * numbers, the newest span first, which is the order of the keys, and
 * in a row the newest entry first.
 *
 * An entry is what one transaction does at the address: the low
 * "span_bits" bits of its number (2 bytes), one byte with the length of
 * the amount paid in its high four bits and of the amount spent in its low
 * four, then the two amounts, most significant byte first, without leading
 * zeros, then, when the amount spent is not 0, the fee of the transaction:
 * one byte of its length, and the fee in the same way
 * (Haskoin.Store.Database.Types.encodeEntries). "fees_path" is the file of
 * the fees of the scan: 8 bytes for each transaction of the chain, by
 * number, least significant byte first. The amount paid sums
 * the fundings of the transaction to the address, the amount spent the
 * fundings that it spends; "txs" counts the entries. "received" sums the
 * amounts of the fundings; "confirmed" and "utxo" those that nothing
 * spends.
 *
 * Gives 0, and the rows written in "rows" (addr-tx) and "balances";
 * else 1 and "error".
 */
int haskoin_store_table_addresses(
    const char *addr_tx_path, const struct haskoin_store_table_options *addr_tx_options,
    const char *balance_path, const struct haskoin_store_table_options *balance_options,
    const uint8_t *records, size_t count, const char *fees_path,
    const uint64_t *chain_first_txs, size_t chain_heights, uint32_t span_bits,
    size_t *rows, size_t *balances, char **error);

/*
 * The rows of the family "spender" for one range of heights, from the
 * part of the join: 8 bytes for each output of the range, in the order
 * of the chain, the number of the spender's transaction then the index
 * of its input, each least significant first, and
 * HASKOIN_STORE_TABLE_NO_SPENDER for an output that nothing spends.
 *
 *   key   0x10 . 0x01 . ~height . ~position . output       14 bytes
 *   value 0x01 . ~height . ~position . input                13 bytes
 *
 * The key holds where the transaction of the output is, the value where
 * the spender is. Keys sort the highest block first and, in a block, the
 * last transaction first: the rows are written in that order.
 *
 * The range has "block_count" blocks from "first_height". "tx_starts"
 * and "output_starts" have "block_count" + 1 numbers: the rank of the
 * first transaction and of the first output of each block in the range,
 * then the counts of the range. "places" has 8 bytes for each
 * transaction of the range, of which the second 4, least significant
 * first, are the position of its first output in its block. The number of
 * a spender is placed with "chain_first_txs": the number of the first
 * transaction of each height of the chain, "chain_heights" numbers,
 * then the count of the chain.
 *
 * Gives 0, and the rows written in "rows"; else 1 and "error".
 */
int haskoin_store_table_spenders(
    const char *path, const struct haskoin_store_table_options *options,
    const uint8_t *part, uint32_t first_height, size_t block_count,
    const uint64_t *tx_starts, const uint64_t *output_starts,
    const uint8_t *places,
    const uint64_t *chain_first_txs, size_t chain_heights,
    size_t *rows, char **error);

/* Status code from haskoin_store_table_addr_outs when the buffer ends
 * inside a record rather than at a record boundary. */
#define HASKOIN_STORE_TABLE_BAD_BUCKET 2

/*
 * The rows of the family "addr-out" from a bucket file held in memory:
 * "size" bytes of records, each the key length in 4 bytes, the key, the
 * value length in 4 bytes, and the value, both lengths most significant
 * first. Validates every record, sorts them by key in lexicographical
 * byte order, and writes one table file.
 *
 * Gives 0 and the rows written in "rows"; HASKOIN_STORE_TABLE_BAD_BUCKET
 * when the bytes end inside a record; or 1 and "error" on an allocation
 * or RocksDB failure.
 */
int haskoin_store_table_addr_outs(
    const char *path, const struct haskoin_store_table_options *options,
    const uint8_t *bytes, size_t size,
    size_t *rows, char **error);

/*
 * Any rows, one by one, for the families of a few million rows (the
 * blocks, the coins): a file opened at its first row, as above.
 * haskoin_store_table_put gives 0, or 1 when the row was refused, and the
 * error then comes from haskoin_store_table_close, which finishes the
 * file, frees the writer, and gives the count of rows.
 */
struct haskoin_store_table_writer;

struct haskoin_store_table_writer *haskoin_store_table_open(
    const char *path, const struct haskoin_store_table_options *options);

int haskoin_store_table_put(struct haskoin_store_table_writer *writer,
                            const uint8_t *key, size_t key_size,
                            const uint8_t *value, size_t value_size);

int haskoin_store_table_close(struct haskoin_store_table_writer *writer,
                              size_t *rows, char **error);

/* Frees the text of an error. */
void haskoin_store_table_free(char *error);

#endif
