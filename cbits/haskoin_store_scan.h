/*
 * The scanner kernel of haskoin-store: where each transaction of a block
 * starts and ends, and its id, straight from the bytes of a block file of
 * Bitcoin Core.
 *
 * Why: the first build reads every block of the chain once, about 770 GB
 * and 1.4 billion transactions. For each transaction it needs the place,
 * the sizes, the counts of inputs and outputs, and the id. A decoder that
 * builds a value for each transaction, input and script allocates for all
 * of them. The scanner steps over the fields, and hashes the bytes where
 * they are.
 *
 * What it reads is the format that Bitcoin Core reads a block with
 * (UnserializeTransaction and ReadCompactSize, version 32.1), and it
 * refuses what Bitcoin Core refuses there: a size that is not in its
 * shortest form or is above 33,554,432, a witness flag with no witness on
 * any input, and flags that are not known. It also refuses what the node
 * never writes to a block file because the block is not valid: a block
 * with no transaction, a transaction with no input or no output
 * (CheckTransaction), and a block with equal ids side by side in its
 * merkle tree (CheckBlock, "bad-txns-duplicate"). It refuses bytes after
 * the last transaction, and amounts that do not sum in 64 bits, which no
 * valid block has. Nothing else of the rules of Bitcoin is checked here.
 *
 * The merkle root is computed from the ids and returned, and not compared
 * here. It is the proof of a scan: when it is the root of the header,
 * every id of the block is right, since the header commits to them. The
 * header that deserves this trust is the one of the map of the chain,
 * whose hash linked it to the chain, and the caller has it. The 80 bytes
 * at the start of the block are only stepped over. The root covers the
 * ids, so it does not cover the bytes of a witness.
 *
 * The bytes are not trusted: the node can be writing a block while it is
 * read. Every read is checked against the end of the block, a scan takes a
 * time in proportion to the bytes it is given, and no count read from the
 * bytes is used before the bytes it counts were stepped over. A block
 * that is refused gets a status and the place where the scan stopped.
 *
 * The code is plain C11 for any processor: every number is read byte by
 * byte, so neither the byte order nor the alignment of the block matters.
 * No function allocates memory, keeps a state, or does input or output,
 * so several threads can scan at once, each with buffers of its own.
 *
 * The records are plain fixed-size structures for the caller, and not a
 * format of the index: Haskell alone writes the files and the tables of
 * the index. Haskoin.Store.Settled.Kernel.Scan and
 * Haskoin.Store.Settled.Kernel.ScanRecords are the Haskell bindings, and
 * Haskoin.Store.Settled.Scan.Reference of the tests is the slow Haskell
 * function that says what the right result is.
 *
 * haskoin_store_scan_records is the scan of the bootstrap: it reads each
 * block with its undo record, which has the outputs that the block
 * spends, and fills seven arrays with what the database is built from. See
 * "The scan with records" below. haskoin_store_scan_tx_id and
 * haskoin_store_scan_tx_size step over one transaction, for the answers of
 * the store.
 */

#ifndef HASKOIN_STORE_SCAN_H
#define HASKOIN_STORE_SCAN_H

#include <stddef.h>
#include <stdint.h>

/* Bytes of the id of a transaction and of a merkle root. */
#define HASKOIN_STORE_SCAN_HASH 32

/* Bytes of the key of xor.dat. */
#define HASKOIN_STORE_SCAN_KEY 8

/* Why a block is refused. */
enum haskoin_store_scan_status {
    HASKOIN_STORE_SCAN_OK = 0,
    /* the block ends inside a field */
    HASKOIN_STORE_SCAN_TRUNCATED = 1,
    /* a compact size is not in its shortest form, or is above 33,554,432 */
    HASKOIN_STORE_SCAN_BAD_SIZE = 2,
    /* the count of transactions is 0, or is not the one the caller gave */
    HASKOIN_STORE_SCAN_TX_COUNT = 3,
    /* a transaction has no input */
    HASKOIN_STORE_SCAN_NO_INPUT = 4,
    /* a transaction has no output */
    HASKOIN_STORE_SCAN_NO_OUTPUT = 5,
    /* a transaction has the witness flag and no witness on any input */
    HASKOIN_STORE_SCAN_NO_WITNESS = 6,
    /* a transaction has flags that Bitcoin Core does not know */
    HASKOIN_STORE_SCAN_BAD_FLAGS = 7,
    /* bytes are left after the last transaction */
    HASKOIN_STORE_SCAN_TRAILING = 8,
    /* two equal ids, or two equal nodes, side by side in the merkle tree */
    HASKOIN_STORE_SCAN_MUTATED = 9,
    /* the amounts of the outputs of the block, or its fees, do not sum in
     * 64 bits */
    HASKOIN_STORE_SCAN_AMOUNT = 10,
    /* the place of the block is not inside the buffer */
    HASKOIN_STORE_SCAN_OUTSIDE = 11,
    /* the records of the block do not fit in the array of the caller */
    HASKOIN_STORE_SCAN_NO_ROOM = 12,

    /* From here to HASKOIN_STORE_SCAN_UNDO_AMOUNT, the undo record is
     * what is wrong, and stopped_at is an offset in the undo data. Only
     * haskoin_store_scan_records gives these and the statuses after
     * them. */

    /* the place of the undo record, with its checksum, is not inside the
     * buffer of the undo file */
    HASKOIN_STORE_SCAN_UNDO_OUTSIDE = 13,
    /* the checksum of the undo record is not the one of its undo data
     * after the hash of the block before: a record that is damaged, or
     * that the node is writing, or the record of another block */
    HASKOIN_STORE_SCAN_UNDO_CHECKSUM = 14,
    /* the undo data ends inside a field */
    HASKOIN_STORE_SCAN_UNDO_TRUNCATED = 15,
    /* a number of the undo data does not fit in its field, or a compact
     * size is not in its shortest form or is above 33,554,432 */
    HASKOIN_STORE_SCAN_UNDO_BAD_NUMBER = 16,
    /* the undo data has not one entry for each transaction but the
     * coinbase, or a block with such transactions has no undo record */
    HASKOIN_STORE_SCAN_UNDO_TX_COUNT = 17,
    /* an entry of the undo data has not one output for each input of its
     * transaction */
    HASKOIN_STORE_SCAN_UNDO_INPUT_COUNT = 18,
    /* bytes are left after the last entry of the undo data */
    HASKOIN_STORE_SCAN_UNDO_TRAILING = 19,
    /* a spent output has a height of 0: undo data that Bitcoin Core wrote
     * before version 0.15, which gives no height for most outputs */
    HASKOIN_STORE_SCAN_UNDO_NO_HEIGHT = 20,
    /* a spent output has a height above the one of the block */
    HASKOIN_STORE_SCAN_UNDO_HEIGHT = 21,
    /* the amounts of the outputs that a transaction spends do not sum in
     * 64 bits */
    HASKOIN_STORE_SCAN_UNDO_AMOUNT = 22,

    /* a transaction pays more than the outputs that it spends */
    HASKOIN_STORE_SCAN_NEGATIVE_FEE = 23,
    /* A transaction of the block would have a number above 4,294,967,294.
     * The largest number of 32 bits is kept free, for a caller that needs
     * a value that is no transaction. */
    HASKOIN_STORE_SCAN_TX_NUMBER = 24,
    /* The merkle root of the ids is not the one that the caller gave: a
     * byte of a transaction is not the one that the header commits to. */
    HASKOIN_STORE_SCAN_ROOT = 25,
};

/*
 * A block to scan: where it is in the buffer, and the count of its
 * transactions, both from the map of the chain. 16 bytes, with no gap
 * between the fields.
 */
struct haskoin_store_scan_place {
    /* the offset of the first byte of the block, its header, in the buffer */
    uint64_t offset;
    /* bytes of the block */
    uint32_t size;
    /* the count of transactions that the block must have */
    uint32_t tx_count;
};

/*
 * The result for one block. 96 bytes, with no gap between the fields.
 * When status is not HASKOIN_STORE_SCAN_OK, every other field but
 * stopped_at is 0, and the block has no record in any array of
 * haskoin_store_scan_records.
 */
struct haskoin_store_scan_block {
    /* the merkle root of the ids, in the byte order of the header */
    uint8_t merkle_root[HASKOIN_STORE_SCAN_HASH];
    /* the sum of the amounts of the outputs, in satoshis */
    uint64_t amount;
    /* The sum of the amounts of the outputs of the coinbase, in satoshis:
     * the rest of "amount" is what the other transactions pay. */
    uint64_t coinbase_amount;
    /* The sum of the fees of the transactions but the coinbase, in
     * satoshis: for each, the amounts of the outputs that it spends less
     * the amounts of its outputs. */
    uint64_t fees;
    /* bytes of the block without the witness data: its weight is
     * 3 * base_size + its size */
    uint32_t base_size;
    uint32_t tx_count;
    /* the transactions that have a witness: those whose size is not
     * their size without the witness */
    uint32_t witness_tx_count;
    /* the inputs of all the transactions, those of the coinbase too */
    uint32_t input_count;
    uint32_t output_count;
    /* The spend and address records of the block. The block has
     * tx_count records in each array of transactions. Its spend records
     * are one for each input but those of its first transaction, which
     * has one input in a block of a chain. */
    uint32_t spend_count;
    uint32_t address_count;
    /* the kept outputs of the block: struct haskoin_store_scan_kept */
    uint32_t kept_count;
    /* enum haskoin_store_scan_status */
    uint32_t status;
    /* When the block is refused: the offset of what is wrong, in the
     * block, or in the undo data for a status that names the undo data.
     * The field that is cut or wrong, in most cases. The transaction that
     * has no input or no output, or that pays more than it spends. The
     * size of the block for HASKOIN_STORE_SCAN_MUTATED and
     * HASKOIN_STORE_SCAN_ROOT. The count of an
     * entry of the undo data for HASKOIN_STORE_SCAN_UNDO_INPUT_COUNT,
     * and the spent output for the statuses of a height and of
     * HASKOIN_STORE_SCAN_UNDO_AMOUNT. 0 when the block was not read: a
     * place outside the buffer, no room for its records, a tx_count that
     * no block of this size has, numbers of transactions above 32 bits,
     * and a wrong checksum. */
    uint32_t stopped_at;
};

/* ---- The scan with records ---- */

/*
 * The scan of the bootstrap. For each block, with its undo record:
 *
 *   - for each transaction, four records in four arrays with the same
 *     indices: its place (struct haskoin_store_scan_tx_place), the start
 *     of its id (struct haskoin_store_scan_tx_id), its id with where it
 *     is in the chain (struct haskoin_store_scan_tx_row), and where its
 *     coins start in the undo data (struct haskoin_store_scan_undo_offset);
 *   - for each input but the one of the coinbase, a spend record;
 *   - for each output whose script has an address, an address record;
 *   - for each output that its address record does not say all of, or
 *     that has none and can be spent, a kept output;
 *   - the totals of the block, with its fees.
 *
 * The undo data has the outputs that a block spends, in the order of its
 * inputs: for each, the height of the block that made it, its amount and
 * its script. So a block is complete by itself, and nothing is looked up
 * in another block.
 *
 * The ids of a block must have the merkle root that the caller gives,
 * from the header of the map of the chain: the records of a block are in
 * the arrays before its root is known, and a block with a wrong byte
 * must leave none.
 *
 * The undo record is trusted as the ordinary import of a block trusts
 * it: its checksum must be the one of its data after the hash of the
 * block before, which the caller has from the map of the chain, and the
 * node wrote it when it validated the block. Nothing checks that an
 * amount or a script that it gives is the one of the output that it
 * names. It must have one entry for each transaction but the coinbase,
 * and each entry one output for each input. A height must be above 0
 * and not above the one of the block. Each disagreement is a status of
 * its own, since the map can give a block the record of a rival block
 * with the same parent: the caller then tries another record.
 *
 * The format of the undo data is the one of Bitcoin Core 32.1
 * (CBlockUndo, TxInUndoFormatter, ScriptCompression), which
 * Haskoin.Store.NodeFiles describes. A spent output is read for its
 * height and its amount, and its script is stepped over: the address
 * records are those of the outputs, which the block has. So nothing here
 * computes on the curve, and a public key of a short form is not
 * checked.
 *
 * A record is a plain structure with no gap between its fields, and not a
 * format of the database.
 *
 * The places of the transactions, the starts of their ids and their
 * offsets in the undo data are read back by their place: their numbers
 * have the least significant byte first, as every number of the node's
 * files has.
 *
 * The rows of the transactions, the spend records and the address
 * records are sorted later, by the sort kernel or by the database, which
 * compare keys as unsigned bytes. So every number of these records is
 * bytes, with its most significant byte first, and each record starts
 * with what it is sorted by. The chain has billions of these records: a
 * later pass that only turned their bytes would be waste. The router
 * kernel (haskoin_store_route.h) puts the spend records of an array in
 * buckets by the number that their first 4 bytes are, the height. An
 * address record starts with its route, which keeps the order of the
 * addresses.
 */

/* Bytes of the start of an id that a record keeps. */
#define HASKOIN_STORE_SCAN_ID_PREFIX 8

/* Bytes of a compact address: the longest is 43, and the rest is zeros. */
#define HASKOIN_STORE_SCAN_COMPACT_ADDRESS 44

/*
 * The kinds of script that have an address on a network, besides the two
 * that every network has: a key hash (OP_DUP OP_HASH160, 20 bytes,
 * OP_EQUALVERIFY OP_CHECKSIG) and a script hash (OP_HASH160, 20 bytes,
 * OP_EQUAL). Bits to combine.
 */
enum haskoin_store_scan_address_kinds {
    /* A witness program, on a network with SegWit: OP_0 and 20 or 32
     * bytes, or OP_1 to OP_16 and 2 to 40 bytes. */
    HASKOIN_STORE_SCAN_WITNESS = 1,
    /* A script hash of 256 bits, on Bitcoin Cash: OP_HASH256, 32 bytes,
     * OP_EQUAL. */
    HASKOIN_STORE_SCAN_SCRIPT32 = 2,
};

/*
 * The compact address of an output script, when the script has an
 * address on a network with these kinds. Writes the 44 bytes and gives
 * 1, or gives 0 and writes nothing.
 *
 * "Has an address" is what haskoin-core answers (scriptToAddressBS): the
 * script is one of the kinds above, byte for byte, with its hash or
 * program pushed by a direct push. A script that pays to a bare public
 * key has none, nor has a multisig or a data output. On Bitcoin Cash
 * (the kind HASKOIN_STORE_SCAN_SCRIPT32), an output that holds tokens
 * starts with a token prefix (the byte ef), and its address is the one of
 * the script after the prefix, as in haskoin-core; a field that starts
 * with ef and has no valid prefix has no address.
 *
 * The compact address is the serialization of the address in
 * haskoin-core (Serial Address), with one change, and zeros after it up
 * to 44 bytes. A tag byte, then:
 *
 *   00  a key hash: its 20 bytes
 *   01  a script hash: its 20 bytes
 *   02  a witness program of version 0 and 20 bytes: the program
 *   03  a witness program of version 0 and 32 bytes: the program
 *   04  a witness program of version 1 to 16: the version, one byte of
 *       the length of the program (2 to 40), and the program
 *   05  a script hash of 256 bits: its 32 bytes
 *
 * The change: haskoin-core writes the length of a program of tag 04 in 8
 * bytes, most significant first, and this form in one. The order of the
 * bytes of two compact addresses is then the order of the bytes of their
 * serializations: the tag comes first, the addresses of a tag other than
 * 04 have one length, and two lengths compare in one byte as in eight.
 * So the address records sort as the keys of the database that the
 * caller writes from them, with the length of 8 bytes put back.
 *
 * Why not the serialization itself: its longest is 50 bytes, and a
 * record of fixed size would carry 6 more bytes that are always zeros.
 * Why not the script: its bytes do not sort as the keys of the database.
 *
 * "script" may be NULL when "size" is 0.
 */
int haskoin_store_scan_compact_address(
    const uint8_t *script, size_t size, uint32_t kinds,
    uint8_t out[HASKOIN_STORE_SCAN_COMPACT_ADDRESS]);

/*
 * The route of a compact address on a network with these kinds: a number
 * of 32 bits at the start of its record, which cuts the addresses into
 * ranges.
 *
 * It must keep the order of the addresses: when the bytes of one compact
 * address are below those of another, its route is not above the other
 * one's. Ranges of routes in their order then hold the addresses in their
 * order, and the sorted ranges one after the other are the sorted
 * records. And it must spread the records evenly enough over the 2^32
 * numbers that ranges of the same width hold about as much.
 *
 * The first bytes of a compact address keep the order, and spread
 * badly: the tag is one of six values, and most addresses have one or
 * two tags. So the addresses are cut into classes, in the order of their
 * bytes, and each class has a range of numbers of the width of its
 * share of the addresses of the chain:
 *
 *   class                         Bitcoin   Bitcoin Cash
 *   00 key hash                     30 %       80 %
 *   01 script hash                  20 %       15 %
 *   02 witness, 20 bytes            22 %       0.4 %
 *   03 witness, 32 bytes             6 %       0.4 %
 *   04 below version 1, 32 bytes     1 %       0.4 %
 *   04 version 1, 32 bytes          19 %       0.4 %
 *   04 above version 1, 32 bytes     1 %       0.4 %
 *   05 script hash of 256 bits       1 %        3 %
 *
 * The ranges follow each other in the order of the classes, from 0. In
 * the range of a class, an address goes by the first 3 bytes of its hash
 * or program, read as a number P below 2^24: the route is the start of
 * the range plus its width times P divided by 2^24. A hash is evenly
 * spread, so the class fills its range evenly. The two rare classes of
 * tag 04 are not spread: each of their addresses has the start of the
 * range as its route. Version 1 and 32 bytes is Taproot; the versions
 * below and above it, the anchor of version 1 and 2 bytes among them,
 * are a few addresses and outputs.
 *
 * The table of Bitcoin is for a network with
 * HASKOIN_STORE_SCAN_WITNESS, and the table of Bitcoin Cash for any
 * other. The shares are in round figures: a share that is wrong makes
 * ranges of unequal sizes, and nothing worse.
 */
uint32_t haskoin_store_scan_address_route(
    const uint8_t compact[HASKOIN_STORE_SCAN_COMPACT_ADDRESS], uint32_t kinds);

/*
 * A block to scan with its undo record. 104 bytes, with no gap between
 * the fields. All of it comes from the map of the chain.
 */
struct haskoin_store_scan_job {
    /* where the block is in the buffer of the block file, and the count
     * of its transactions */
    struct haskoin_store_scan_place block;
    /* the offset of the undo data in the buffer of the undo file */
    uint64_t undo_offset;
    /* bytes of the undo data, without the checksum of 32 bytes that
     * follows it in the buffer */
    uint32_t undo_size;
    /* 0 for a block with no undo record, which the first block of a chain
     * is: it must then have a coinbase only. Else 1. */
    uint32_t has_undo;
    /* the height of the block */
    uint32_t height;
    /* the number of the first transaction of the block: the count of the
     * transactions of the chain before it */
    uint32_t first_tx;
    /* the hash of the block before, in the byte order of a header: the
     * checksum of the undo record covers it */
    uint8_t previous[HASKOIN_STORE_SCAN_HASH];
    /* The merkle root of the header of the block, in the byte order of
     * the header. The ids of the block must have this root, or the block
     * is refused: its records are written before the root is known, so
     * the scan compares it, and takes the records back. */
    uint8_t merkle_root[HASKOIN_STORE_SCAN_HASH];
};

/*
 * The place of a transaction, for a flat file read back by the number of
 * the transaction. 8 bytes, with no gap between the fields, and each
 * number with its least significant byte first, on any processor.
 */
struct haskoin_store_scan_tx_place {
    /* the offset of the first byte of the transaction in its block */
    uint8_t offset[4];
    /* the position of its first output among the outputs of its block:
     * the count of the outputs of the transactions before it */
    uint8_t first_output[4];
};

/* The first 8 bytes of the id of a transaction, in the byte order of the
 * hash, which is the order of an outpoint. 8 bytes. */
struct haskoin_store_scan_tx_id {
    uint8_t prefix[HASKOIN_STORE_SCAN_ID_PREFIX];
};

/* Bytes of a number of 32 bits in a record. */
#define HASKOIN_STORE_SCAN_NUMBER 4

/*
 * A transaction and where it is in the chain. 40 bytes, with no gap
 * between the fields.
 *
 * The two numbers are inverted, each 0xffffffff less the number, with
 * the most significant byte first: the bytes that haskoin-core writes
 * for them in a BlockRef (Haskoin.Store.Data), after its tag. So the
 * record is the end of the key of a transaction in the database, the id,
 * and the end of its value, where it is, as they are; and the newest
 * transactions sort first, which is the order of the histories that the
 * database answers.
 */
struct haskoin_store_scan_tx_row {
    /* the id, in the byte order of the hash, as an outpoint has it */
    uint8_t id[HASKOIN_STORE_SCAN_HASH];
    /* 0xffffffff less the height of the block */
    uint8_t height_inv[HASKOIN_STORE_SCAN_NUMBER];
    /* 0xffffffff less the position of the transaction in its block, from
     * 0 for the coinbase */
    uint8_t position_inv[HASKOIN_STORE_SCAN_NUMBER];
};

/*
 * Where the coins that a transaction spends start in the undo data of
 * its block: the offset of the compact size that counts them, from the
 * first byte of the undo data. 4 bytes, the least significant first: a
 * read of the coins of one transaction starts there and ends at the next
 * one, or at the end of the undo data.
 *
 * The coinbase spends nothing, and its list ends where it starts: its
 * offset is the one of the list of the second transaction, or the size
 * of the undo data in a block of a coinbase only, or 0 in a block with
 * no undo record. These are the offsets of undoListOffsets of
 * Haskoin.Store.NodeFiles, with the one of the coinbase as
 * blockTxPlaces of Haskoin.Store.Database.Bodies gives it.
 */
struct haskoin_store_scan_undo_offset {
    uint8_t offset[HASKOIN_STORE_SCAN_NUMBER];
};

/*
 * An input that spends an output: which output, and who spends it. 24
 * bytes, with no gap between the fields, and each number with its most
 * significant byte first. The next step finds the number of the output
 * from the height and the start of the id: the first 12 bytes are its
 * sort key.
 */
struct haskoin_store_scan_spend {
    /* The height of the block that made the output, from the undo data:
     * above 0, and at most the height of the block of the input. */
    uint8_t height[HASKOIN_STORE_SCAN_NUMBER];
    /* the first 8 bytes of the id of the transaction that made the
     * output, as the outpoint of the input has them */
    uint8_t id[HASKOIN_STORE_SCAN_ID_PREFIX];
    /* the index of the output in the transaction that made it */
    uint8_t output[HASKOIN_STORE_SCAN_NUMBER];
    /* the number of the transaction of the input */
    uint8_t spender[HASKOIN_STORE_SCAN_NUMBER];
    /* the index of the input in its transaction */
    uint8_t input[HASKOIN_STORE_SCAN_NUMBER];
};

/*
 * An output that pays to an address. 68 bytes, with no gap between the
 * fields, and each number with its most significant byte first. The
 * first 56 bytes are its sort key: the transactions that pay to an
 * address, the newest first.
 *
 * Only the outputs have records here. Whoever needs the transactions that
 * spend from an address finds them from the spenders of these outputs,
 * which the join of the spend records gives.
 */
struct haskoin_store_scan_address {
    /* haskoin_store_scan_address_route of the address */
    uint8_t route[HASKOIN_STORE_SCAN_NUMBER];
    /* haskoin_store_scan_compact_address of the script */
    uint8_t address[HASKOIN_STORE_SCAN_COMPACT_ADDRESS];
    /* where the transaction is, as in struct haskoin_store_scan_tx_row */
    uint8_t height_inv[HASKOIN_STORE_SCAN_NUMBER];
    uint8_t position_inv[HASKOIN_STORE_SCAN_NUMBER];
    /* the amount in satoshis, a number of 64 bits */
    uint8_t amount[8];
    /* The position of the output among the outputs of its block: the
     * count of the outputs of the transactions before, plus its index in
     * its transaction. */
    uint8_t output[HASKOIN_STORE_SCAN_NUMBER];
};

/*
 * What the unspent outputs of the database need of an output besides its
 * address record. 28 bytes, with no gap between the fields, and each
 * number with its most significant byte first. An output is kept when:
 *
 *   - it has no address, and the node counts it among its unspent outputs
 *     until it is spent (IsUnspendable of Bitcoin Core: its script does
 *     not start with OP_RETURN and has 10,000 bytes at most, a token
 *     prefix left out). It counts in the check of the unspent outputs
 *     with those of the node, and the size of its script is 0 here;
 *   - it has an address and a token prefix: its script is not the one
 *     that is made again from its address, so the record says where the
 *     whole field of the script is, with its prefix.
 */
struct haskoin_store_scan_kept {
    uint8_t height[HASKOIN_STORE_SCAN_NUMBER];
    /* the position of its transaction in the block */
    uint8_t position[HASKOIN_STORE_SCAN_NUMBER];
    /* the amount in satoshis, a number of 64 bits */
    uint8_t amount[8];
    /* the position of the output among the outputs of its block, as in
     * struct haskoin_store_scan_address */
    uint8_t output[HASKOIN_STORE_SCAN_NUMBER];
    /* where the script starts in the block, and its bytes: both 0 for an
     * output with no address */
    uint8_t script_offset[HASKOIN_STORE_SCAN_NUMBER];
    uint8_t script_size[HASKOIN_STORE_SCAN_NUMBER];
};

/* A count of records for each array of a scan with records. */
struct haskoin_store_scan_counts {
    /* the records of the transactions: in each of the four arrays */
    size_t txs;
    size_t spends;
    size_t addresses;
    size_t kept;
};

/*
 * The arrays that a scan with records fills. 15 fields of the size of a
 * pointer, with no gap between them. tx_places, tx_ids, txs and
 * undo_offsets all have room for capacity.txs records. A pointer may be
 * NULL when its capacity is 0.
 */
struct haskoin_store_scan_records {
    struct haskoin_store_scan_tx_place *tx_places;
    struct haskoin_store_scan_tx_id *tx_ids;
    struct haskoin_store_scan_tx_row *txs;
    struct haskoin_store_scan_undo_offset *undo_offsets;
    struct haskoin_store_scan_spend *spends;
    struct haskoin_store_scan_address *addresses;
    struct haskoin_store_scan_kept *kept;
    /* the room of each array, from the caller */
    struct haskoin_store_scan_counts capacity;
    /* the records that the call wrote to each array */
    struct haskoin_store_scan_counts count;
};

/*
 * The most records of each kind that a block of "block_size" bytes can
 * have: the room that haskoin_store_scan_records wants before it scans
 * such a block. A transaction takes 60 bytes or more, an input 41, and an
 * output that pays to an address 13: 8 of amount, 1 of size, and a script
 * of 4 bytes or more. A kept output takes 9 bytes or more, as its script
 * can be empty.
 */
void haskoin_store_scan_room(uint32_t block_size,
                               struct haskoin_store_scan_counts *room);

/*
 * Scans blocks of one block file with their undo records.
 *
 * "block_data" is the bytes of the block file and "undo_data" those of the
 * undo file with the same number, both unmasked. "kinds" is the kinds of
 * address of the network: enum haskoin_store_scan_address_kinds.
 *
 * The call sets "records->count" to 0, then scans the jobs in their
 * order. The records of a block follow, in each array, those of the
 * blocks before it that were not refused, and "results" gives the counts
 * of each block. Inside a block, the records of each array are in the
 * order of the transactions, then of their inputs or outputs. A block
 * that is refused leaves no record, and changes nothing for the others.
 *
 * The call stops before the first block for which an array has not the
 * room of haskoin_store_scan_room left. It gives that block the status
 * HASKOIN_STORE_SCAN_NO_ROOM and returns its index: the count of the
 * jobs that are done, scanned or refused, each with its result. The
 * caller takes the records out of the arrays and calls again with the
 * jobs that are left. When the call returns 0 with jobs to do, the arrays
 * are too small for the first block, whatever they hold. Returns
 * "job_count" when every job is done.
 *
 * The checksums of the undo records. Each is the double SHA-256 of one
 * long message, about an eighth of the bytes of its block, and a
 * processor without the SHA instructions hashes eight messages at once
 * far faster than one (haskoin_sha256.h). So the call checks the
 * records of the next jobs together, and notes the answers in
 * "checked": NULL, or an array of one byte for each job, which the
 * caller sets to 0 before the first call and gives again, at the same
 * place as the jobs, to the calls that do the jobs that are left. A
 * record is then hashed once, however many calls its block waits for.
 * With NULL, each record is checked alone, when its block is scanned.
 *
 * The buffers and the arrays must not overlap. No pointer may be NULL
 * unless its size, its count or its capacity is 0.
 */
size_t haskoin_store_scan_records(
    const uint8_t *block_data, size_t block_size,
    const uint8_t *undo_data, size_t undo_size,
    const struct haskoin_store_scan_job *jobs, size_t job_count,
    uint32_t kinds,
    struct haskoin_store_scan_records *records,
    uint8_t *checked,
    struct haskoin_store_scan_block *results);

/* ---- One transaction ---- */

/*
 * The id of a transaction read alone from a block file: whether these
 * "size" bytes are one transaction, all of them, as a scan of its block
 * steps over it, and its id, the double SHA-256 of the bytes without the
 * marker, the flags and the witness. Writes the id in the byte order of
 * the hash and gives 1, or gives 0 and writes nothing.
 *
 * "witness" is not 0 on a network with SegWit. On any other, a transaction
 * in the extended format of BIP 144 gives 0.
 *
 * When the id is the one that was looked for, the bytes are the ones of
 * that transaction, but for a witness, which no id covers.
 */
int haskoin_store_scan_tx_id(const uint8_t *bytes, size_t size, int witness,
                             uint8_t id[HASKOIN_STORE_SCAN_HASH]);

/*
 * The size of the transaction that these "size" bytes start with, as a scan
 * of its block steps over it, for a caller that cuts a block, or a part of
 * one, into its transactions. Writes the size and gives HASKOIN_STORE_SCAN_OK,
 * or writes nothing and gives why the scan refused: when it is
 * HASKOIN_STORE_SCAN_TRUNCATED, the transaction does not end in these bytes,
 * and more of the block may have the rest.
 *
 * "witness" is as in haskoin_store_scan_tx_id. On a network without SegWit
 * the extended format gives HASKOIN_STORE_SCAN_BAD_FLAGS.
 */
uint32_t haskoin_store_scan_tx_size(const uint8_t *bytes, size_t size,
                                    int witness, uint32_t *tx_size);

/* ---- The mask of the files ---- */

/*
 * Unmasks, in place, "size" bytes of a block or undo file: byte N of the
 * file is combined by exclusive or with byte N modulo 8 of the key of
 * xor.dat. "offset" is the place in the file of the first byte. Doing it
 * again masks the bytes again.
 */
void haskoin_store_scan_unmask(uint8_t *data, size_t size,
                                 const uint8_t key[HASKOIN_STORE_SCAN_KEY],
                                 uint64_t offset);

#endif
