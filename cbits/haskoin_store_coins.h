/*
 * The coins kernel of haskoin-store: the unspent outputs of a block, from
 * its bytes, the places of its transactions and the bits that say which
 * outputs of the chain nothing spends.
 *
 * Why: the bootstrap of a store reads every block of the chain a second
 * time to take the coins out of it (docs/bootstrap.md, "Coins"). A main
 * network has 1.5 billion transactions, and nine in ten have no unspent
 * output: the work of the step is to step over those, and to find the id
 * and the unspent outputs of the others. In Haskell that was a few lists
 * for each transaction and a decoder for one in ten, and took most of the
 * step. Here a transaction with no unspent output costs the test of its
 * bits, and the ids of the others are hashed together, eight at once on a
 * processor without the SHA instructions (haskoin_store_sha256.h).
 *
 * The kernel decides nothing about an output: whether it is a coin of
 * the set of a node, its digest, its record and its hash are the caller's
 * (Haskoin.Store.Bootstrap.Coins). It gives each unspent output with the
 * id of its transaction and where its script is in the block.
 *
 * No function allocates memory, and several threads can call at once.
 *
 * Haskoin.Store.Settled.Kernel.Coins is the Haskell binding.
 */

#ifndef HASKOIN_STORE_COINS_H
#define HASKOIN_STORE_COINS_H

#include <stddef.h>
#include <stdint.h>

/* An unspent output of a block: 56 bytes, with no padding, in the byte
 * order of the processor. */
struct haskoin_store_coins_output {
    /* the position of its transaction in the block: 0 is the coinbase */
    uint32_t tx;
    /* its index among the outputs of its transaction */
    uint32_t index;
    /* its amount */
    uint64_t value;
    /* where its script starts in the bytes of the block, and its size */
    uint32_t script;
    uint32_t script_size;
    /* the id of its transaction */
    uint8_t id[32];
};

enum haskoin_store_coins_status {
    HASKOIN_STORE_COINS_OK = 0,
    /* The place of a transaction is outside the block, or before the
     * place of the transaction before it. */
    HASKOIN_STORE_COINS_PLACE = 1,
    /* The bytes at the place of a transaction, up to the place of the
     * next one, are not one transaction. */
    HASKOIN_STORE_COINS_TX = 2,
    /* A transaction has not the count of outputs that the places say. */
    HASKOIN_STORE_COINS_OUTPUTS = 3,
    /* "out" has no room for one more output: the caller counted fewer
     * unspent outputs in the block than it has. */
    HASKOIN_STORE_COINS_ROOM = 4,
};

/*
 * The count of the outputs numbered "first" to "first" + "count" - 1
 * whose bit is set in "bits": bit N modulo 8 of byte N divided by 8,
 * where bit 0 is the least significant. An output past the bits is not
 * counted.
 */
size_t haskoin_store_coins_count(const uint8_t *bits, uint64_t bits_size,
                                   uint64_t first, uint64_t count);

/*
 * Writes to "out" the unspent outputs of a block, in their order.
 *
 * "block" is the "size" bytes of the block, from its header. "places" has
 * 8 bytes for each of its "tx_count" transactions, as the scan wrote them
 * to txs.dat: where the transaction starts in the block, then the count
 * of the outputs of the block before it, each on 4 bytes with the least
 * significant first. The block has "output_count" outputs, and its first
 * output has the number "first_output" in "bits", which are read as
 * haskoin_store_coins_count reads them.
 *
 * A transaction is read only when a bit of its outputs is set. It is read
 * as the scanner reads one, in the format of BIP 144 or not, and must end
 * where the next one starts, or where the block ends.
 *
 * Returns HASKOIN_STORE_COINS_OK with the count of the outputs written in
 * "count", or another status with the position of the transaction that it
 * stopped at in "stopped": "out" then holds nothing to be read.
 */
uint32_t haskoin_store_coins_block(
    const uint8_t *block, uint32_t size, const uint8_t *places,
    uint32_t tx_count, uint32_t output_count, const uint8_t *bits,
    uint64_t bits_size, uint64_t first_output,
    struct haskoin_store_coins_output *out, size_t capacity, size_t *count,
    uint32_t *stopped);

#endif
