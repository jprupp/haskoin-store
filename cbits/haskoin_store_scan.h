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
 * format of the index: Haskell alone writes the files of the index.
 * Haskoin.Store.Settled.Kernel.Scan is the Haskell binding, and
 * Haskoin.Store.Settled.Scan.Reference is the slow Haskell function that says
 * what the right result is.
 *
 * There are two scans, which share the walk of a block.
 * haskoin_store_scan_blocks gives the record of each transaction with
 * its whole id, and reads no undo data. haskoin_store_scan_records is
 * the scan of step 2 of the first build: it reads each block with its undo
 * record, which has the outputs that the block spends, and fills five
 * arrays with what the index is built from. See "The scan with records"
 * below.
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
 * One transaction of a block. 52 bytes, with no gap between the fields.
 * The weight of the transaction is 3 * base_size + size.
 */
struct haskoin_store_scan_tx {
    /* the id: the double SHA-256 of the transaction without its witness,
     * in the byte order of the hash */
    uint8_t id[HASKOIN_STORE_SCAN_HASH];
    /* the offset of the first byte of the transaction in the block */
    uint32_t offset;
    /* bytes of the transaction, as it is in the block */
    uint32_t size;
    /* bytes of the transaction without the marker, the flags and the
     * witness. Equal to size when it has no witness. */
    uint32_t base_size;
    uint32_t input_count;
    uint32_t output_count;
};

/*
 * The result for one block. 88 bytes, with no gap between the fields.
 * When status is not HASKOIN_STORE_SCAN_OK, every other field but
 * stopped_at is 0, and the block has no record in any array of
 * haskoin_store_scan_records. The records of its transactions in the
 * array of haskoin_store_scan_blocks then hold nothing of use.
 */
struct haskoin_store_scan_block {
    /* the merkle root of the ids, in the byte order of the header */
    uint8_t merkle_root[HASKOIN_STORE_SCAN_HASH];
    /* the sum of the amounts of the outputs, in satoshis */
    uint64_t amount;
    /* The sum of the fees of the transactions but the coinbase, in
     * satoshis: for each, the amounts of the outputs that it spends less
     * the amounts of its outputs. 0 from haskoin_store_scan_blocks,
     * which does not read the undo data. */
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
    /* The spend, funding and history records of the block. 0 from
     * haskoin_store_scan_blocks. The block has tx_count places and
     * starts of ids. Its spend records are one for each input but those
     * of its first transaction, which has one input in a block of a
     * chain. */
    uint32_t spend_count;
    uint32_t funding_count;
    uint32_t history_count;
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

/*
 * Scans "block_count" blocks of one buffer: the bytes of a block file,
 * unmasked, or of one block.
 *
 * "blocks" has one result for each place, in the order of the places.
 * "txs" has room for "tx_capacity" records. The records of a block are in
 * the order of its transactions, and start after those of the places
 * before it: at the sum of their tx_count. A block whose records do not
 * fit is refused, and so is every block after it.
 *
 * The blocks are independent: a block that is refused changes nothing for
 * the others. Returns the count of blocks that were refused.
 *
 * "txs" and "blocks" must not overlap "data". No pointer may be NULL
 * unless its count is 0.
 */
size_t haskoin_store_scan_blocks(
    const uint8_t *data, size_t size,
    const struct haskoin_store_scan_place *places, size_t block_count,
    struct haskoin_store_scan_tx *txs, size_t tx_capacity,
    struct haskoin_store_scan_block *blocks);

/* ---- The scan with records ---- */

/*
 * Step 2 of the first build. For each block, with its undo record:
 *
 *   - for each transaction, its place (struct haskoin_store_scan_tx_place)
 *     and the start of its id (struct haskoin_store_scan_tx_id), in two
 *     arrays with the same indices;
 *   - for each input but the one of the coinbase, a spend record;
 *   - for each output whose script has an address, a funding record;
 *   - for each input but the one of the coinbase that spends an output
 *     whose script has an address, a history record;
 *   - the totals of the block, with its fees.
 *
 * The undo data has the outputs that a block spends, in the order of its
 * inputs: for each, the height of the block that made it, its amount and
 * its script. So a block is complete by itself, and nothing is looked up
 * in another block.
 *
 * The ids of a block must have the merkle root that the caller gives,
 * from the header of the map of the chain. The scan of the ids leaves
 * that comparison to its caller. This one cannot: the records of a block
 * are in the arrays before its root is known, and a block with a wrong
 * byte must leave none.
 *
 * The undo record is not trusted more than the block. Its checksum must
 * be the one of its data after the hash of the block before, which the
 * caller has from the map of the chain. It must have one entry for each
 * transaction but the coinbase, and each entry one output for each input.
 * A height must be above 0 and not above the one of the block. Each
 * disagreement is a status of its own, since the map can give a block the
 * record of a rival block with the same parent: the caller then tries
 * another record.
 *
 * The format of the undo data is the one of Bitcoin Core 32.1
 * (CBlockUndo, TxInUndoFormatter, ScriptCompression), which
 * Haskoin.Store.NodeFiles describes. The short forms of a script
 * are read as far as the address key needs: forms 0 and 1 give the script
 * of a key hash and of a script hash, and forms 2 to 5 are a script that
 * pays to a bare public key, which has no address. So nothing here
 * computes on the curve, and a public key of these forms is not checked.
 *
 * A record is a plain structure with no gap between its fields, and not a
 * format of the index.
 *
 * The places of the transactions are the records of a flat file of the
 * index, read back by their place: their numbers have the least
 * significant byte first, as every number of the node's files has.
 *
 * The spend, funding and history records go to bucket files, and each
 * bucket is sorted later by the sort kernel, which compares keys as
 * unsigned bytes. So every number of these three records is bytes, with
 * its most significant byte first, and each record starts with what it is
 * sorted by: the first 12 bytes of a spend record, the first 16 of a
 * history record and the first 20 of a funding record are a sort key as
 * they are. The chain has 11 billion of these records: a later pass that
 * only turned their bytes would be waste. The router kernel
 * (haskoin_store_route.h) puts the records of an array in buckets by
 * the number that their first 4 bytes are: the height of a spend record,
 * and the start of the key of the two others.
 */

/* Bytes of the start of an id that a record keeps. */
#define HASKOIN_STORE_SCAN_ID_PREFIX 8

/* Bytes of an address key. */
#define HASKOIN_STORE_SCAN_ADDRESS_KEY 12

/* Bytes of the SHA-256 of a script after its address key. */
#define HASKOIN_STORE_SCAN_DIGEST_REST 20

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
 * The address key of an output script: the first 12 bytes of its SHA-256,
 * when the script has an address on a network with these kinds. Writes
 * the key and gives 1, or gives 0 and writes nothing.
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
 * "script" may be NULL when "size" is 0.
 */
int haskoin_store_scan_address_key(
    const uint8_t *script, size_t size, uint32_t kinds,
    uint8_t key[HASKOIN_STORE_SCAN_ADDRESS_KEY]);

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
 * The place of a transaction: the record of the file of transactions of
 * the index, which the first build writes from this array as it is. 8
 * bytes, with no gap between the fields, and each number with its least
 * significant byte first, on any processor.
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

/* Bytes of a number of 32 bits in a record of a bucket file. */
#define HASKOIN_STORE_SCAN_NUMBER 4

/*
 * An input that spends an output: which output, and who spends it. 20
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
};

/*
 * An output that pays to an address. 48 bytes, with no gap between the
 * fields, and each number with its most significant byte first. The first
 * 20 bytes are its sort key: the outputs of an address in the order of
 * the chain. The last 20 are the rest of the SHA-256 of the script of the
 * address, after the 12 of the key: two scripts that share a key differ
 * there, and step 4 lists the key for the exact path of the readers.
 */
struct haskoin_store_scan_funding {
    uint8_t key[HASKOIN_STORE_SCAN_ADDRESS_KEY];
    /* the number of the transaction of the output */
    uint8_t tx[HASKOIN_STORE_SCAN_NUMBER];
    /* The position of the output among the outputs of its block: the
     * count of the outputs of the transactions before, plus its index in
     * its transaction. With the number of the first output of the block,
     * it is the number of the output in the chain. */
    uint8_t position[HASKOIN_STORE_SCAN_NUMBER];
    /* the amount in satoshis, a number of 64 bits */
    uint8_t amount[8];
    /* bytes 12 to 31 of the SHA-256 of the script of the address */
    uint8_t digest_rest[HASKOIN_STORE_SCAN_DIGEST_REST];
};

/*
 * A transaction that spends an output of an address. 16 bytes, with no
 * gap between the fields: the first 16 bytes of a funding record, and a
 * sort key as they are. An address that a transaction spends from with
 * several inputs has one record for each input.
 */
struct haskoin_store_scan_history {
    uint8_t key[HASKOIN_STORE_SCAN_ADDRESS_KEY];
    /* the number of the transaction of the input, with its most
     * significant byte first */
    uint8_t tx[HASKOIN_STORE_SCAN_NUMBER];
};

/* A count of records for each array of a scan with records. */
struct haskoin_store_scan_counts {
    /* the places of the transactions, and the starts of their ids */
    size_t txs;
    size_t spends;
    size_t fundings;
    size_t histories;
};

/*
 * The arrays that a scan with records fills. 13 fields of the size of a
 * pointer, with no gap between them. tx_places and tx_ids both have room
 * for capacity.txs records. A pointer may be NULL when its capacity is 0.
 */
struct haskoin_store_scan_records {
    struct haskoin_store_scan_tx_place *tx_places;
    struct haskoin_store_scan_tx_id *tx_ids;
    struct haskoin_store_scan_spend *spends;
    struct haskoin_store_scan_funding *fundings;
    struct haskoin_store_scan_history *histories;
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
 * of 4 bytes or more.
 */
void haskoin_store_scan_room(uint32_t block_size,
                               struct haskoin_store_scan_counts *room);

/*
 * Scans blocks of one block file with their undo records: step 2 of the
 * first build.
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
 * The buffers and the arrays must not overlap. No pointer may be NULL
 * unless its size, its count or its capacity is 0.
 */
size_t haskoin_store_scan_records(
    const uint8_t *block_data, size_t block_size,
    const uint8_t *undo_data, size_t undo_size,
    const struct haskoin_store_scan_job *jobs, size_t job_count,
    uint32_t kinds,
    struct haskoin_store_scan_records *records,
    struct haskoin_store_scan_block *results);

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

/* ---- The digests of the outputs ---- */

/*
 * The check of what an undo record says of each output that a block
 * spends: its amount, its script, and whether a coinbase made it. The
 * undo record is the node's word, and nothing in a block covers it.
 *
 * Each output has a digest: a keyed hash of 128 bits (SipHash-2-4) of its
 * outpoint, its amount, the coinbase flag and its script. The scan adds
 * the digest of every output that a block makes to the sum of the range
 * of heights of that block ("made"), and the digest of every output that
 * an undo record describes to the sum of the range of the height that
 * the record gives ("taken"). The outputs that are never spent are added
 * later by the caller, with haskoin_store_scan_output_digest. For each
 * range, "made" must then be "taken" plus the unspent ones: a record
 * that lies about one output changes one sum and not the other.
 *
 * The join of the next step has already matched each spend with one
 * output, each output with one spend at most, at the height that the
 * record gives: so equal sums mean equal outputs, one by one, unless two
 * digests collide. The key is the caller's, random for each build: a
 * record cannot be made to collide without it.
 *
 * A sum is two words of 64 bits, each added without a carry to the other,
 * so that several threads add to the same sums. A script that pays to a
 * public key of 65 bytes is hashed as the x of the key and the parity of
 * its y, which is how the undo data stores it when the key is a point of
 * the curve: nothing here computes on the curve, and a wrong y of the
 * same parity is not seen.
 */

/* The most ranges of heights of a scan. */
#define HASKOIN_STORE_SCAN_DIGEST_RANGES 1024

/* What a scan with digests is given. 40 bytes on a machine of 64 bits,
 * with no gap between the fields. */
struct haskoin_store_scan_digests {
    /* the key of the hash */
    uint8_t key[16];
    /* a height is in the range of its number shifted right by this */
    uint32_t shift;
    /* the count of the ranges: HASKOIN_STORE_SCAN_DIGEST_RANGES at most.
     * A height past the last range is left out of the sums. */
    uint32_t ranges;
    /* two words for each range: the outputs made there */
    uint64_t *made;
    /* two words for each range: the outputs made there that undo records
     * describe */
    uint64_t *taken;
};

/* The digest of an output: of the 36 bytes of its outpoint, its amount,
 * whether a coinbase made it, and its script as it is in its
 * transaction. "script" may be NULL when "size" is 0. */
void haskoin_store_scan_output_digest(const uint8_t key[16],
                                      const uint8_t outpoint[36],
                                      uint64_t amount, int coinbase,
                                      const uint8_t *script, size_t size,
                                      uint64_t out[2]);

/*
 * haskoin_store_scan_records, which also adds the digests of the blocks
 * that it accepts to the sums of "digests". A block that is refused adds
 * nothing.
 *
 * "checked" is NULL, or an array of one byte for each job, which the
 * caller sets to 0 before the first call and gives again, at the same
 * place as the jobs, to the calls that do the jobs that are left: the
 * call notes there the checksums of the undo records that it checked,
 * many at once, so that a record is hashed once. With NULL, each record
 * is checked alone, when its block is scanned.
 *
 * With "digests" and "checked" NULL, it is haskoin_store_scan_records.
 */
size_t haskoin_store_scan_records_digests(
    const uint8_t *block_data, size_t block_size,
    const uint8_t *undo_data, size_t undo_size,
    const struct haskoin_store_scan_job *jobs, size_t job_count,
    uint32_t kinds,
    struct haskoin_store_scan_records *records,
    const struct haskoin_store_scan_digests *digests,
    uint8_t *checked,
    struct haskoin_store_scan_block *results);

#endif
