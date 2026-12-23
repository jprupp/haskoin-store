/*
 * The JSON of a transaction in the history of an address: its id and its
 * place in the chain, as haskoin-client writes a TxRef. A long history has
 * hundreds of thousands of them, so each is written here in one call and
 * not field by field in Haskell.
 *
 * Haskoin.Store.Database.RefPage is the Haskell binding.
 */

#ifndef HASKOIN_STORE_REFS_H
#define HASKOIN_STORE_REFS_H

#include <stddef.h>
#include <stdint.h>

/* The most bytes that a reference takes: both numbers of ten digits. */
#define HASKOIN_STORE_REF_JSON_MOST 127

/*
 * Writes {"txid":"...","block":{"height":...,"position":...}} at "out",
 * which has room for HASKOIN_STORE_REF_JSON_MOST bytes, and gives the
 * count of the bytes written. "id" is the 32 bytes of the id as the store
 * keeps them: its text is their hexadecimal from the last to the first.
 */
size_t haskoin_store_ref_json(const uint8_t *id, uint32_t height, uint32_t position, uint8_t *out);

#endif
