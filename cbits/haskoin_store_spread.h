/*
 * The spread of haskoin-store: the fundings of the scan of a bootstrap,
 * made address records and put in the order of the buckets of the
 * addresses. A bootstrap of Bitcoin has billions of them, so they are made
 * here and not one by one in Haskell.
 *
 * Haskoin.Store.Bootstrap.Spread is the Haskell binding.
 */

#ifndef HASKOIN_STORE_SPREAD_H
#define HASKOIN_STORE_SPREAD_H

#include <stddef.h>
#include <stdint.h>

/* Bytes of a funding of the scan, and of an address record of the spread. */
#define HASKOIN_STORE_SPREAD_RECORD 68

/* Bytes of the compact address in both. */
#define HASKOIN_STORE_SPREAD_COMPACT 44

/* What a part of the join holds for an output that nothing spends. */
#define HASKOIN_STORE_SPREAD_NO_SPENDER 0xffffffffu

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
 * "part" is the join for "part_outputs" outputs of the chain, from the
 * output "part_first": 8 bytes for each, the number of the transaction
 * that spends it, then the index of its input, each least significant
 * first, or HASKOIN_STORE_SPREAD_NO_SPENDER for an output that nothing
 * spends. The number of an output is first_outputs[height] plus its
 * position in the block. The place of a spender comes from
 * "chain_first_txs": the number of the first transaction of each height of
 * the chain, "chain_heights" numbers, then the count of the chain.
 *
 * Every funding is kept. The two coinbases of Bitcoin that a later one with
 * the same id replaced (heights 91722 and 91812) pay to a public key, which
 * has no address, so the scan writes no funding for them.
 *
 * Gives 0; else 1, and in "error" a text that is not to be freed.
 */
int haskoin_store_spread(
    const uint8_t *fundings, size_t count,
    const uint8_t *part, uint64_t part_first, uint64_t part_outputs,
    const uint64_t *first_outputs, size_t heights,
    const uint64_t *chain_first_txs, size_t chain_heights,
    uint32_t buckets, uint8_t *out, uint64_t *bucket_counts, const char **error);

#endif
