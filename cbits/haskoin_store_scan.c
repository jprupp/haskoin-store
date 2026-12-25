/*
 * The scanner of blocks. haskoin_store_scan.h says what it does, what it
 * refuses and why.
 *
 * A scan is one pass over a block with a cursor, and a second cursor
 * over the undo data of the block, which moves with the inputs. The two
 * share the first refusal, and after it nothing is read: a function that
 * reads then gives 0. So the functions that step
 * over the fields need no test after each read, and the loops stop at the
 * refusal. This keeps the walk of a transaction as short as the format
 * is.
 *
 * Nothing is read through a pointer that take() did not check, and
 * take() never moves a cursor past the end of its bytes. Nothing is
 * written to an array of records without a test of its capacity.
 *
 * The inputs and the outputs are stepped over in skip_inputs and
 * skip_outputs, which also write the records.
 */

#include <string.h>

#include "haskoin_store_scan.h"
#include "haskoin_sha256.h"

#define HASH HASKOIN_STORE_SCAN_HASH
#define KEY HASKOIN_STORE_SCAN_KEY
#define ID_PREFIX HASKOIN_STORE_SCAN_ID_PREFIX
#define COMPACT HASKOIN_STORE_SCAN_COMPACT_ADDRESS

/*
 * One transaction of a block, as the scan steps over it. The weight of
 * the transaction is 3 * base_size + size.
 */
struct haskoin_store_scan_tx {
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

/* The layout that the Haskell binding reads and writes, field by field. */
_Static_assert(sizeof(struct haskoin_store_scan_place) == 16 &&
                   offsetof(struct haskoin_store_scan_place, size) == 8 &&
                   offsetof(struct haskoin_store_scan_place, tx_count) == 12,
               "the place of a block is 16 bytes with no gap");
_Static_assert(sizeof(struct haskoin_store_scan_block) == 96 &&
                   offsetof(struct haskoin_store_scan_block, amount) == 32 &&
                   offsetof(struct haskoin_store_scan_block, coinbase_amount) == 40 &&
                   offsetof(struct haskoin_store_scan_block, fees) == 48 &&
                   offsetof(struct haskoin_store_scan_block, base_size) == 56 &&
                   offsetof(struct haskoin_store_scan_block, tx_count) == 60 &&
                   offsetof(struct haskoin_store_scan_block, witness_tx_count) == 64 &&
                   offsetof(struct haskoin_store_scan_block, input_count) == 68 &&
                   offsetof(struct haskoin_store_scan_block, output_count) == 72 &&
                   offsetof(struct haskoin_store_scan_block, spend_count) == 76 &&
                   offsetof(struct haskoin_store_scan_block, address_count) == 80 &&
                   offsetof(struct haskoin_store_scan_block, kept_count) == 84 &&
                   offsetof(struct haskoin_store_scan_block, status) == 88 &&
                   offsetof(struct haskoin_store_scan_block, stopped_at) == 92,
               "the result of a block is 96 bytes with no gap");
_Static_assert(sizeof(struct haskoin_store_scan_job) == 104 &&
                   offsetof(struct haskoin_store_scan_job, undo_offset) == 16 &&
                   offsetof(struct haskoin_store_scan_job, undo_size) == 24 &&
                   offsetof(struct haskoin_store_scan_job, has_undo) == 28 &&
                   offsetof(struct haskoin_store_scan_job, height) == 32 &&
                   offsetof(struct haskoin_store_scan_job, first_tx) == 36 &&
                   offsetof(struct haskoin_store_scan_job, previous) == 40 &&
                   offsetof(struct haskoin_store_scan_job, merkle_root) == 72,
               "a job is 104 bytes with no gap");
_Static_assert(sizeof(struct haskoin_store_scan_tx_place) == 8 &&
                   offsetof(struct haskoin_store_scan_tx_place, first_output) == 4,
               "the place of a transaction is 8 bytes with no gap");
_Static_assert(sizeof(struct haskoin_store_scan_tx_id) == 8,
               "the start of an id is 8 bytes");
_Static_assert(sizeof(struct haskoin_store_scan_tx_row) == 40 &&
                   offsetof(struct haskoin_store_scan_tx_row, height_inv) == 32 &&
                   offsetof(struct haskoin_store_scan_tx_row, position_inv) == 36,
               "the row of a transaction is 40 bytes with no gap");
_Static_assert(sizeof(struct haskoin_store_scan_undo_offset) == 4,
               "the offset of the coins of a transaction is 4 bytes");
_Static_assert(sizeof(struct haskoin_store_scan_spend) == 24 &&
                   offsetof(struct haskoin_store_scan_spend, id) == 4 &&
                   offsetof(struct haskoin_store_scan_spend, output) == 12 &&
                   offsetof(struct haskoin_store_scan_spend, spender) == 16 &&
                   offsetof(struct haskoin_store_scan_spend, input) == 20,
               "a spend record is 24 bytes with no gap");
_Static_assert(sizeof(struct haskoin_store_scan_address) == 68 &&
                   offsetof(struct haskoin_store_scan_address, address) == 4 &&
                   offsetof(struct haskoin_store_scan_address, height_inv) == 48 &&
                   offsetof(struct haskoin_store_scan_address, position_inv) == 52 &&
                   offsetof(struct haskoin_store_scan_address, amount) == 56 &&
                   offsetof(struct haskoin_store_scan_address, output) == 64,
               "an address record is 68 bytes with no gap");
_Static_assert(sizeof(struct haskoin_store_scan_kept) == 28 &&
                   offsetof(struct haskoin_store_scan_kept, position) == 4 &&
                   offsetof(struct haskoin_store_scan_kept, amount) == 8 &&
                   offsetof(struct haskoin_store_scan_kept, output) == 16 &&
                   offsetof(struct haskoin_store_scan_kept, script_offset) == 20 &&
                   offsetof(struct haskoin_store_scan_kept, script_size) == 24,
               "a kept output is 28 bytes with no gap");
/* The binding reads and writes the arrays of a scan as 15 numbers of the
 * size of a pointer. */
_Static_assert(sizeof(size_t) == sizeof(void *) &&
                   sizeof(struct haskoin_store_scan_counts) == 4 * sizeof(size_t) &&
                   sizeof(struct haskoin_store_scan_records) == 15 * sizeof(void *) &&
                   offsetof(struct haskoin_store_scan_records, capacity) == 7 * sizeof(void *) &&
                   offsetof(struct haskoin_store_scan_records, count) == 11 * sizeof(void *),
               "the arrays of a scan are 15 words with no gap");

/* Bytes of a block header. */
#define HEADER_SIZE 80

/* The largest size that Bitcoin Core reads as a compact size: MAX_SIZE. */
#define MAX_COMPACT_SIZE 0x02000000u

/* The fewest bytes of a transaction in a block: a version, one input, one
 * output with an empty script and a lock time. 4 + 1 + 41 + 1 + 9 + 4. */
#define SMALLEST_TX 60

/* The fewest bytes of an input: an outpoint, the size of an empty script
 * and a sequence number. 36 + 1 + 4. */
#define SMALLEST_INPUT 41

/* The fewest bytes of an output that has an address: an amount, a size
 * and the shortest witness program, of 4 bytes. 8 + 1 + 4. */
#define SMALLEST_FUNDING 13

/* The fewest bytes of an output that is kept: an amount and the size of
 * an empty script. 8 + 1. */
#define SMALLEST_KEPT 9

/* The most bytes of a script that can be spent: MAX_SCRIPT_SIZE of
 * Bitcoin Core. */
#define MAX_SCRIPT 10000

/* The first byte of a script that nothing can spend. */
#define OP_RETURN 0x6a

/* Bytes of the checksum that follows the undo data of a record. */
#define CHECKSUM_SIZE 32

/* ---- The cursor ---- */

/* Why a block is refused, and where. The cursors of a block share one. */
struct refusal {
    /* the first refusal, or HASKOIN_STORE_SCAN_OK */
    uint32_t status;
    /* the offset of what is wrong, in the bytes of the cursor that
     * refused */
    uint32_t at;
};

/* Where a scan is in the bytes of a block, or of its undo data. */
struct cursor {
    /* the next byte to read */
    const uint8_t *at;
    /* the end of the bytes: one past the last */
    const uint8_t *end;
    /* the first byte, which the place of a refusal is counted from */
    const uint8_t *start;
    /* the status of a read past the end */
    uint32_t cut;
    /* the status of a number that is not well written */
    uint32_t bad_number;
    /* Once its status is set, nothing more is read. */
    struct refusal *refusal;
};

static int ok(const struct cursor *c)
{
    return c->refusal->status == HASKOIN_STORE_SCAN_OK;
}

/* A count of bytes between two places of one block or of one undo
 * record, which has fewer than 2^32 bytes. */
static uint32_t distance(const uint8_t *from, const uint8_t *to)
{
    return (uint32_t)(to - from);
}

/* Refuses the block for what is at "at". Only the first refusal counts. */
static void refuse(struct cursor *c, uint32_t status, const uint8_t *at)
{
    if (ok(c)) {
        c->refusal->status = status;
        c->refusal->at = distance(c->start, at);
    }
}

/* Steps over "count" bytes and gives their place, or refuses the block and
 * gives NULL when the cursor has fewer bytes left. */
static const uint8_t *take(struct cursor *c, uint64_t count)
{
    if (!ok(c))
        return NULL;
    if (count > (uint64_t)(c->end - c->at)) {
        refuse(c, c->cut, c->at);
        return NULL;
    }
    const uint8_t *bytes = c->at;
    c->at += count;
    return bytes;
}

/*
 * The numbers of the files, read and written. Byte by byte is right for
 * any byte order and any alignment, but GCC makes a loop of it, a byte
 * at a time, and the scan reads and writes several numbers for each
 * input and output: on a processor whose order is the files' order, the
 * bytes are copied with memcpy, which compiles to one load or store for
 * a width that is known where the function is inlined.
 */
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ && \
    (defined(__GNUC__) || defined(__clang__))
#define LITTLE_ENDIAN_HOST 1
#endif

/* A little-endian number of "width" bytes, 1 to 8. */
static inline uint64_t little_endian(const uint8_t *bytes, unsigned width)
{
    uint64_t number = 0;
#ifdef LITTLE_ENDIAN_HOST
    memcpy(&number, bytes, width);
#else
    for (unsigned i = 0; i < width; i++)
        number |= (uint64_t)bytes[i] << (8 * i);
#endif
    return number;
}

/* Writes a number in "width" bytes, 1 to 8, with its least significant
 * byte first: the order of the numbers of the node's files, and of the
 * flat files of the index. */
static inline void write_little_endian(uint8_t *bytes, uint64_t number,
                                       unsigned width)
{
#ifdef LITTLE_ENDIAN_HOST
    memcpy(bytes, &number, width);
#else
    for (unsigned i = 0; i < width; i++)
        bytes[i] = (uint8_t)(number >> (8 * i));
#endif
}

/* Writes a number in "width" bytes, 1 to 8, with its most significant
 * byte first: the order of the numbers of a record of a bucket file,
 * which a sort by bytes then sorts as numbers. */
static inline void write_big_endian(uint8_t *bytes, uint64_t number,
                                    unsigned width)
{
#ifdef LITTLE_ENDIAN_HOST
    /* The number at the top of 64 bits, its bytes reversed: its most
     * significant byte is then the first in memory */
    uint64_t reversed = __builtin_bswap64(number << (8 * (8 - width)));
    memcpy(bytes, &reversed, width);
#else
    for (unsigned i = 0; i < width; i++)
        bytes[i] = (uint8_t)(number >> (8 * (width - 1 - i)));
#endif
}

/* The next "width" bytes as a little-endian number, or 0 after a refusal. */
static uint64_t read_number(struct cursor *c, unsigned width)
{
    const uint8_t *bytes = take(c, width);
    return bytes ? little_endian(bytes, width) : 0;
}

/*
 * A compact size, as ReadCompactSize of Bitcoin Core reads it: one byte
 * below 253, else a byte that says how many bytes follow, 2, 4 or 8.
 * Refused when it is not in its shortest form or is above MAX_SIZE. The
 * answer is then 0, as after any refusal, so it never counts a loop.
 */
static uint32_t read_compact_size(struct cursor *c)
{
    const uint8_t *start = c->at;
    uint64_t first = read_number(c, 1);
    uint64_t size, least;
    switch (first) {
    case 0xfd:
        size = read_number(c, 2);
        least = 0xfd;
        break;
    case 0xfe:
        size = read_number(c, 4);
        least = 0x10000;
        break;
    case 0xff:
        size = read_number(c, 8);
        least = 0x100000000;
        break;
    default:
        return (uint32_t)first;
    }
    if (size < least || size > MAX_COMPACT_SIZE)
        refuse(c, c->bad_number, start);
    return ok(c) ? (uint32_t)size : 0;
}

/* Steps over bytes that start with their count, a script or an item of
 * a witness, and gives their place and their count. */
static const uint8_t *take_sized(struct cursor *c, uint32_t *size)
{
    *size = read_compact_size(c);
    return take(c, *size);
}

/* ---- The address ---- */

/* Whether a script has an address on a network with these kinds: the
 * header says which scripts have one. The first byte tells the kinds
 * apart. */
static int has_address(const uint8_t *script, size_t size, uint32_t kinds)
{
    if (size < 4)
        return 0;
    switch (script[0]) {
    case 0x76: /* OP_DUP OP_HASH160, 20 bytes, OP_EQUALVERIFY OP_CHECKSIG */
        return size == 25 && script[1] == 0xa9 && script[2] == 20 &&
               script[23] == 0x88 && script[24] == 0xac;
    case 0xa9: /* OP_HASH160, 20 bytes, OP_EQUAL */
        return size == 23 && script[1] == 20 && script[22] == 0x87;
    case 0xaa: /* OP_HASH256, 32 bytes, OP_EQUAL */
        return (kinds & HASKOIN_STORE_SCAN_SCRIPT32) && size == 35 &&
               script[1] == 32 && script[34] == 0x87;
    case 0x00: /* OP_0, 20 or 32 bytes */
        return (kinds & HASKOIN_STORE_SCAN_WITNESS) &&
               ((size == 22 && script[1] == 20) ||
                (size == 34 && script[1] == 32));
    default: /* OP_1 to OP_16, 2 to 40 bytes */
        return (kinds & HASKOIN_STORE_SCAN_WITNESS) && script[0] >= 0x51 &&
               script[0] <= 0x60 && size <= 42 && script[1] == size - 2;
    }
}

/* A compact size of a token prefix, in any of its forms: writes the
 * number and gives the count of its bytes, or 0 when the bytes end
 * first. */
static size_t token_number(const uint8_t *at, size_t left, uint64_t *number)
{
    size_t width;
    if (left < 1)
        return 0;
    if (at[0] < 0xfd) {
        *number = at[0];
        return 1;
    }
    width = at[0] == 0xfd ? 2 : at[0] == 0xfe ? 4 : 8;
    if (left < 1 + width)
        return 0;
    *number = 0;
    for (size_t i = 0; i < width; i++)
        *number |= (uint64_t)at[1 + i] << (8 * i);
    return 1 + width;
}

/* The count of the bytes of the token prefix that starts a script field
 * of Bitcoin Cash (CashTokens: the byte ef, a category of 32 bytes, a byte
 * of flags, then a commitment and an amount when the flags say so), or 0
 * when the bytes do not start with a valid one. It refuses what
 * haskoin-core refuses (Haskoin.Script.CashToken): a reserved bit, no
 * token at all, a capability above 2, a capability or a commitment
 * without a non-fungible token, an empty commitment, an amount of 0 or
 * above the largest signed number of 64 bits. */
static size_t token_prefix(const uint8_t *script, size_t size)
{
    size_t at = 34, read;
    uint64_t number;
    uint8_t flags;
    if (size < 34 || script[0] != 0xef)
        return 0;
    flags = script[33];
    if ((flags & 0x80) || !(flags & 0x30) || (flags & 0x0f) > 2)
        return 0;
    if (!(flags & 0x20) && ((flags & 0x0f) || (flags & 0x40)))
        return 0;
    if (flags & 0x40) {
        read = token_number(script + at, size - at, &number);
        if (read == 0 || number == 0 || number > size - at - read)
            return 0;
        at += read + (size_t)number;
    }
    if (flags & 0x10) {
        read = token_number(script + at, size - at, &number);
        if (read == 0 || number == 0 || number > UINT64_C(0x7fffffffffffffff))
            return 0;
        at += read;
    }
    return at;
}

/* Whether the script of an output has an address, and then the bytes of
 * the script of that address: "script" and "size" are moved to them. */
static int address_script(const uint8_t **script, size_t *size, uint32_t kinds)
{
    /* On Bitcoin Cash, the address of an output that holds tokens is the
     * one of the script after its token prefix. A field that starts with
     * ef and has no valid prefix has no address. */
    if ((kinds & HASKOIN_STORE_SCAN_SCRIPT32) && *size > 0 && (*script)[0] == 0xef) {
        size_t prefix = token_prefix(*script, *size);
        if (prefix == 0)
            return 0;
        *script += prefix;
        *size -= prefix;
    }
    return has_address(*script, *size, kinds);
}

/* Writes the compact address of a script that has an address: "script"
 * and "size" are the bytes that address_script gave, and has_address is
 * true of them. The header says what each tag holds. */
static void compact_of(const uint8_t *script, size_t size, uint8_t out[COMPACT])
{
    memset(out, 0, COMPACT);
    switch (script[0]) {
    case 0x76: /* OP_DUP OP_HASH160, 20 bytes, ... */
        out[0] = 0x00;
        memcpy(out + 1, script + 3, 20);
        break;
    case 0xa9: /* OP_HASH160, 20 bytes, OP_EQUAL */
        out[0] = 0x01;
        memcpy(out + 1, script + 2, 20);
        break;
    case 0xaa: /* OP_HASH256, 32 bytes, OP_EQUAL */
        out[0] = 0x05;
        memcpy(out + 1, script + 2, 32);
        break;
    case 0x00: /* OP_0, 20 or 32 bytes */
        out[0] = size == 22 ? 0x02 : 0x03;
        memcpy(out + 1, script + 2, size - 2);
        break;
    default: /* OP_1 to OP_16, 2 to 40 bytes */
        out[0] = 0x04;
        out[1] = (uint8_t)(script[0] - 0x50);
        out[2] = (uint8_t)(size - 2);
        memcpy(out + 3, script + 2, size - 2);
        break;
    }
}

int haskoin_store_scan_compact_address(const uint8_t *script, size_t size,
                                       uint32_t kinds, uint8_t out[COMPACT])
{
    if (!address_script(&script, &size, kinds))
        return 0;
    compact_of(script, size, out);
    return 1;
}

/* ---- The route of an address ---- */

/* The classes of the compact addresses, in the order of their bytes:
 * the header has their table. */
enum {
    CLASS_KEY_HASH,
    CLASS_SCRIPT_HASH,
    CLASS_WITNESS_20,
    CLASS_WITNESS_32,
    CLASS_BELOW_TAPROOT,
    CLASS_TAPROOT,
    CLASS_ABOVE_TAPROOT,
    CLASS_SCRIPT_HASH_32,
    CLASSES
};

/* The start of a range, for a share of the 2^32 numbers in thousandths
 * that the classes before it have together: a constant expression. */
#define RANGE_START(thousandths) (((uint64_t)(thousandths) << 32) / 1000)

/* The range of a class: its start, and its width, which is the start of
 * the next range less its own, the last range ending at 2^32. "spread"
 * is 0 for a rare class, whose addresses all have the start as route. */
struct route_class {
    uint32_t start;
    uint32_t width;
    int spread;
};

/* The range of a class whose share is "share" thousandths, after classes
 * of "before" thousandths. */
#define RANGE(before, share, spread)                                    \
    {(uint32_t)RANGE_START(before),                                     \
     (uint32_t)(RANGE_START((before) + (share)) - RANGE_START(before)), \
     spread}

/* Bitcoin: key hashes 30 %, script hashes 20 %, witness programs of
 * version 0 of 20 bytes 22 % and of 32 bytes 6 %, Taproot 19 %, the two
 * rare classes of tag 04 and the script hashes of 256 bits 1 % each. */
static const struct route_class bitcoin_classes[CLASSES] = {
    RANGE(0, 300, 1), RANGE(300, 200, 1), RANGE(500, 220, 1), RANGE(720, 60, 1),
    RANGE(780, 10, 0), RANGE(790, 190, 1), RANGE(980, 10, 0), RANGE(990, 10, 1),
};

/* Bitcoin Cash: key hashes 80 %, script hashes 15 %, script hashes of 256
 * bits 3 %, and 0.4 % for each class of a witness program, which has no
 * address there and keeps a range so that the table is one of the same
 * classes. */
static const struct route_class bitcoin_cash_classes[CLASSES] = {
    RANGE(0, 800, 1), RANGE(800, 150, 1), RANGE(950, 4, 1), RANGE(954, 4, 1),
    RANGE(958, 4, 0), RANGE(962, 4, 1), RANGE(966, 4, 0), RANGE(970, 30, 1),
};

_Static_assert(RANGE_START(1000) == (uint64_t)1 << 32,
               "the ranges of the classes end at 2^32");

/* The class of a compact address. A witness program of tag 04 is in the
 * class of Taproot when its version is 1 and its length 32, and below
 * or above it by its version, then its length, which is the order of its
 * bytes. */
static unsigned address_class(const uint8_t compact[COMPACT])
{
    switch (compact[0]) {
    case 0x00:
        return CLASS_KEY_HASH;
    case 0x01:
        return CLASS_SCRIPT_HASH;
    case 0x02:
        return CLASS_WITNESS_20;
    case 0x03:
        return CLASS_WITNESS_32;
    case 0x04: {
        unsigned program = (unsigned)compact[1] << 8 | compact[2];
        return program < 0x0120 ? CLASS_BELOW_TAPROOT
               : program == 0x0120 ? CLASS_TAPROOT
                                   : CLASS_ABOVE_TAPROOT;
    }
    default:
        return CLASS_SCRIPT_HASH_32;
    }
}

uint32_t haskoin_store_scan_address_route(const uint8_t compact[COMPACT],
                                          uint32_t kinds)
{
    const struct route_class *classes = (kinds & HASKOIN_STORE_SCAN_WITNESS)
                                            ? bitcoin_classes
                                            : bitcoin_cash_classes;
    unsigned which = address_class(compact);
    const struct route_class *range = &classes[which];
    if (!range->spread)
        return range->start;
    /* The hash or the program: after the version and the length of a
     * program of tag 04, else right after the tag */
    const uint8_t *hash = compact + (which == CLASS_TAPROOT ? 3 : 1);
    uint64_t prefix = (uint64_t)hash[0] << 16 | (uint64_t)hash[1] << 8 | hash[2];
    return range->start + (uint32_t)(((uint64_t)range->width * prefix) >> 24);
}

/* ---- The ids that wait ---- */

/*
 * How many ids of transactions wait to be computed together. A
 * processor without the SHA instructions hashes eight messages at once
 * far faster than one (haskoin_sha256.h, "Many messages at once"),
 * so the scan does not hash where it reads: it notes what is to be
 * hashed and where the result goes, and hashes when so many wait.
 *
 * A power of two: a whole window of ids is a whole subtree of the merkle
 * tree, of WINDOW_LEVELS levels.
 */
#define WINDOW 64
#define WINDOW_LEVELS 6

/* ---- The undo data ---- */

/*
 * A number in the VARINT of Bitcoin Core, as ReadVarInt reads it into a
 * field whose largest number is "most": base 128, the most significant
 * byte first, each byte but the last with its high bit set, and one added
 * after each byte but the last. Refused when it does not fit in the
 * field. The answer is then 0, as after any refusal.
 */
static uint64_t read_varint(struct cursor *c, uint64_t most)
{
    const uint8_t *start = c->at;
    uint64_t number = 0;
    for (;;) {
        const uint8_t *byte = take(c, 1);
        if (byte == NULL)
            return 0;
        if (number > most >> 7)
            break;
        number = number << 7 | (*byte & 0x7f);
        if (!(*byte & 0x80))
            return number;
        if (number == most)
            break;
        number++;
    }
    refuse(c, c->bad_number, start);
    return 0;
}

/* The amount in satoshis from its compressed form: DecompressAmount of
 * Bitcoin Core, with its arithmetic of 64 bits, which wraps. */
static uint64_t decompress_amount(uint64_t compressed)
{
    if (compressed == 0)
        return 0;
    compressed--;
    /* The count of zeros at the end of the amount, 9 at most, then the
     * digits before them */
    unsigned zeros = (unsigned)(compressed % 10);
    compressed /= 10;
    uint64_t amount;
    if (zeros < 9) {
        uint64_t last = compressed % 9 + 1;
        amount = compressed / 9 * 10 + last;
    } else {
        amount = compressed + 1;
    }
    for (; zeros > 0; zeros--)
        amount *= 10;
    return amount;
}

/*
 * Steps over the script of a spent output, as ScriptCompression of
 * Bitcoin Core wrote it: a VARINT that is its form, then its bytes.
 *
 * Forms 0 and 1 are the 20 bytes of a key hash and of a script hash, and
 * forms 2 to 5 the 32 bytes of the x of a public key. Any other form is
 * the size of the script plus 6, and the script follows as it is. The
 * script is not read: the records of an address are those of the
 * outputs that pay to it, which the block has.
 */
static void skip_spent_script(struct cursor *c)
{
    uint32_t form = (uint32_t)read_varint(c, UINT32_MAX);
    switch (form) {
    case 0:
    case 1:
        take(c, 20);
        break;
    case 2:
    case 3:
    case 4:
    case 5:
        take(c, 32);
        break;
    default:
        take(c, form - 6);
    }
}

/* ---- The records ---- */

/*
 * What a scan with records adds to the walk of a block: the cursor of its
 * undo data, the arrays of the records, and what the records of the
 * transaction at the cursor need.
 */
struct emitter {
    /* The undo data of the block: the outputs that its inputs spend, in
     * the order of the inputs. It shares the refusal of the block. */
    struct cursor undo;
    /* 0 for a block with no undo record, which must have a coinbase
     * only: nothing is then read from the undo data */
    int has_undo;
    struct haskoin_store_scan_records *out;
    /* enum haskoin_store_scan_address_kinds */
    uint32_t kinds;
    /* the height of the block */
    uint32_t height;
    /* the number of the transaction at the cursor */
    uint32_t tx;
    /* the position of the transaction at the cursor in its block */
    uint32_t position;
    /* the count of the outputs of the block before the transaction at the
     * cursor */
    uint32_t first_output;
    /* The transaction at the cursor is the first of its block: its input
     * spends nothing, and the undo data has no entry for it. */
    int coinbase;
    /* the sum of the amounts that the transaction at the cursor spends */
    uint64_t spent;
};

/* Whether an array with "count" records of "capacity" has room for one
 * more. Refuses the block when it has not: haskoin_store_scan_records
 * asks for the room of a whole block before it scans it, so this guards
 * against a mistake in that room, and nothing is ever written past a
 * capacity. */
static int has_room(struct cursor *c, size_t count, size_t capacity)
{
    if (count >= capacity)
        refuse(c, HASKOIN_STORE_SCAN_NO_ROOM, c->start);
    return ok(c);
}

/* Writes where a transaction of a block is: 0xffffffff less the height of
 * the block, then less the position of the transaction, each with its
 * most significant byte first. */
static void write_place_inverted(uint8_t height_inv[4], uint8_t position_inv[4],
                                 uint32_t height, uint32_t position)
{
    write_big_endian(height_inv, UINT32_MAX - height, 4);
    write_big_endian(position_inv, UINT32_MAX - position, 4);
}

/* Keeps output "index" of the transaction at the cursor, with where its
 * script is in the block, or zeros. */
static void keep_output(struct cursor *c, struct emitter *e, uint32_t index,
                        uint64_t amount, uint32_t script_offset,
                        uint32_t script_size)
{
    struct haskoin_store_scan_records *out = e->out;
    if (!has_room(c, out->count.kept, out->capacity.kept))
        return;
    struct haskoin_store_scan_kept *kept = &out->kept[out->count.kept++];
    write_big_endian(kept->height, e->height, sizeof kept->height);
    write_big_endian(kept->position, e->position, sizeof kept->position);
    write_big_endian(kept->amount, amount, sizeof kept->amount);
    write_big_endian(kept->output, e->first_output + index, sizeof kept->output);
    write_big_endian(kept->script_offset, script_offset,
                     sizeof kept->script_offset);
    write_big_endian(kept->script_size, script_size, sizeof kept->script_size);
}

/* Writes the address record of output "index" of the transaction at the
 * cursor, when its script has an address, and keeps the output when the
 * header says so. The position of the output in its block fits in 32
 * bits, as the count of the outputs of a block does. */
static void emit_output(struct cursor *c, struct emitter *e, uint32_t index,
                         uint64_t amount, const uint8_t *script, uint32_t size)
{
    struct haskoin_store_scan_records *out = e->out;
    const uint8_t *field = script;
    size_t address_size = size;
    /* Moves both past a token prefix, also when there is no address */
    int pays = address_script(&script, &address_size, e->kinds);
    if (!pays) {
        if (address_size <= MAX_SCRIPT &&
            (address_size == 0 || script[0] != OP_RETURN))
            keep_output(c, e, index, amount, 0, 0);
        return;
    }
    if (address_size != size)
        keep_output(c, e, index, amount, distance(c->start, field), size);
    if (!has_room(c, out->count.addresses, out->capacity.addresses))
        return;
    struct haskoin_store_scan_address *record =
        &out->addresses[out->count.addresses++];
    compact_of(script, address_size, record->address);
    write_big_endian(record->route,
                     haskoin_store_scan_address_route(record->address, e->kinds),
                     sizeof record->route);
    write_place_inverted(record->height_inv, record->position_inv, e->height,
                         e->position);
    write_big_endian(record->amount, amount, sizeof record->amount);
    write_big_endian(record->output, e->first_output + index,
                     sizeof record->output);
}

/*
 * Reads from the undo data the output that input "input", at "outpoint",
 * spends: TxInUndoFormatter of Bitcoin Core. Adds its amount to the
 * amounts that the transaction spends, and writes the spend record of the
 * input.
 *
 * A spent output is its height times 2, plus 1 for an output of a
 * coinbase, as a VARINT. Then a VARINT that means nothing, when the height
 * is not 0. Then its amount, compressed, as a VARINT, and its script.
 */
static void emit_spend(struct emitter *e, const uint8_t *outpoint,
                       uint32_t input)
{
    struct cursor *c = &e->undo;
    struct haskoin_store_scan_records *out = e->out;
    const uint8_t *start = c->at;
    uint32_t code = (uint32_t)read_varint(c, UINT32_MAX);
    uint32_t height = code >> 1;
    if (height > 0)
        read_varint(c, UINT32_MAX);
    uint64_t amount = decompress_amount(read_varint(c, UINT64_MAX));
    skip_spent_script(c);

    if (height == 0)
        refuse(c, HASKOIN_STORE_SCAN_UNDO_NO_HEIGHT, start);
    if (height > e->height)
        refuse(c, HASKOIN_STORE_SCAN_UNDO_HEIGHT, start);
    if (amount > UINT64_MAX - e->spent)
        refuse(c, HASKOIN_STORE_SCAN_UNDO_AMOUNT, start);
    if (!has_room(c, out->count.spends, out->capacity.spends))
        return;
    e->spent += amount;

    struct haskoin_store_scan_spend *spend = &out->spends[out->count.spends++];
    write_big_endian(spend->height, height, sizeof spend->height);
    memcpy(spend->id, outpoint, ID_PREFIX);
    write_big_endian(spend->output, little_endian(outpoint + HASH, 4),
                     sizeof spend->output);
    write_big_endian(spend->spender, e->tx, sizeof spend->spender);
    write_big_endian(spend->input, input, sizeof spend->input);
}

/* Where the id of a transaction goes once it is hashed: its start in the
 * array of the starts, and the whole of it in the array of the rows. */
struct id_places {
    uint8_t *prefix;
    uint8_t *row;
};

/* Writes the records of a transaction that was scanned, but for its id,
 * and gives where its id goes, or NULLs when the arrays have no room.
 * "first_output" is the count of the outputs of its block before it, and
 * "undo_offset" the offset of its coins in the undo data. */
static struct id_places emit_tx(struct cursor *c, struct emitter *e,
                                const struct haskoin_store_scan_tx *tx,
                                uint32_t first_output, uint32_t undo_offset)
{
    struct haskoin_store_scan_records *out = e->out;
    struct id_places places = {NULL, NULL};
    if (!has_room(c, out->count.txs, out->capacity.txs))
        return places;
    size_t at = out->count.txs++;
    struct haskoin_store_scan_tx_place *place = &out->tx_places[at];
    write_little_endian(place->offset, tx->offset, sizeof place->offset);
    write_little_endian(place->first_output, first_output,
                        sizeof place->first_output);
    struct haskoin_store_scan_tx_row *row = &out->txs[at];
    write_place_inverted(row->height_inv, row->position_inv, e->height,
                         e->position);
    write_little_endian(out->undo_offsets[at].offset, undo_offset,
                        sizeof out->undo_offsets[at].offset);
    places.prefix = out->tx_ids[at].prefix;
    places.row = row->id;
    return places;
}

/* Adds to "fees" the fee of the transaction at "tx", which spends "spent"
 * and pays "paid": what it spends less what it pays. Refuses a transaction
 * that pays more than it spends, and fees that do not sum in 64 bits. */
static void add_fee(struct cursor *c, const uint8_t *tx, uint64_t spent,
                    uint64_t paid, uint64_t *fees)
{
    if (paid > spent) {
        refuse(c, HASKOIN_STORE_SCAN_NEGATIVE_FEE, tx);
        return;
    }
    if (spent - paid > UINT64_MAX - *fees) {
        refuse(c, HASKOIN_STORE_SCAN_AMOUNT, tx);
        return;
    }
    *fees += spent - paid;
}

/* ---- A transaction ---- */

/* A transaction that was scanned and whose id is not hashed yet. */
struct waiting_tx {
    /* the bytes that the id is the double hash of */
    struct haskoin_sha256_message message;
    /* where the id goes in the records, or NULLs */
    struct id_places places;
};

/*
 * Steps over the inputs of a transaction, their count first, and gives
 * the count. An input is an outpoint of 36 bytes, a script and a sequence
 * number of 4 bytes.
 *
 * With an emitter, for a transaction that is not a coinbase, each input
 * takes the output that it spends from the entry of the transaction in
 * the undo data, which must have as many outputs as the transaction has
 * inputs. A count of 0 is not a list of inputs: it is the marker of the
 * extended format, or a transaction that is refused.
 */
static uint32_t skip_inputs(struct cursor *c, struct emitter *e)
{
    uint32_t count = read_compact_size(c);
    int spends = e != NULL && !e->coinbase && count > 0;
    if (spends) {
        const uint8_t *entry = e->undo.at;
        if (read_compact_size(&e->undo) != count)
            refuse(&e->undo, HASKOIN_STORE_SCAN_UNDO_INPUT_COUNT, entry);
    }
    for (uint32_t i = 0; i < count && ok(c); i++) {
        const uint8_t *outpoint = take(c, 36);
        uint32_t size;
        take_sized(c, &size);
        take(c, 4);
        if (spends && ok(c))
            emit_spend(e, outpoint, i);
    }
    return ok(c) ? count : 0;
}

/*
 * Steps over the outputs of a transaction, their count first, gives the
 * count and adds their amounts to "amount". An output is an amount of 8
 * bytes and a script.
 *
 * With an emitter, each output whose script has an address gets its
 * address record, and the outputs to keep are kept.
 */
static uint32_t skip_outputs(struct cursor *c, uint64_t *amount,
                             struct emitter *e)
{
    uint32_t count = read_compact_size(c);
    for (uint32_t i = 0; i < count && ok(c); i++) {
        const uint8_t *start = c->at;
        uint64_t value = read_number(c, 8);
        if (value > UINT64_MAX - *amount)
            refuse(c, HASKOIN_STORE_SCAN_AMOUNT, start);
        else
            *amount += value;
        uint32_t size;
        const uint8_t *script = take_sized(c, &size);
        if (script != NULL && e != NULL)
            emit_output(c, e, i, value, script, size);
    }
    return ok(c) ? count : 0;
}

/* Steps over the witness of a transaction: for each input, a count of
 * items, then the items. Gives 1 when an input has an item. */
static int skip_witness(struct cursor *c, uint32_t input_count)
{
    int found = 0;
    for (uint32_t i = 0; i < input_count && ok(c); i++) {
        uint32_t items = read_compact_size(c);
        found |= items > 0;
        for (uint32_t j = 0; j < items && ok(c); j++) {
            uint32_t size;
            take_sized(c, &size);
        }
    }
    return found;
}

/*
 * Scans the transaction at the cursor, as UnserializeTransaction of
 * Bitcoin Core reads it, and fills its record. Adds the amounts of its
 * outputs to "amount". With an emitter, also writes the records of its
 * inputs and of its outputs.
 *
 * A transaction is a version, the inputs, the outputs and a lock time.
 * In the extended format of BIP 144, the version is followed by a marker,
 * which is the byte 00 and reads as a count of no input, and by a byte of
 * flags. The inputs and the outputs then follow, and when the flags have
 * bit 0, a witness for each input comes before the lock time. The id is
 * the hash of the transaction in the first format: here, of the bytes of
 * the block but the marker, the flags and the witness.
 *
 * The id is not written here: "waiting" gets the bytes that it is the
 * hash of, for the hashes of a window of transactions together
 * (hash_window).
 */
static void scan_tx(struct cursor *c, const uint8_t *block,
                    struct haskoin_store_scan_tx *tx, uint64_t *amount,
                    struct emitter *e, struct waiting_tx *waiting)
{
    const uint8_t *start = c->at;
    take(c, 4);
    /* The inputs and the outputs, with their counts */
    const uint8_t *body = c->at;
    uint32_t input_count = skip_inputs(c, e);
    uint32_t output_count = 0;
    uint64_t flags = 0;
    if (input_count == 0) {
        flags = read_number(c, 1);
        if (flags != 0) {
            body = c->at;
            input_count = skip_inputs(c, e);
            output_count = skip_outputs(c, amount, e);
        }
    } else {
        output_count = skip_outputs(c, amount, e);
    }
    const uint8_t *body_end = c->at;

    /* Bitcoin Core reads flags of 0 as a transaction with no input and no
     * output, and CheckTransaction refuses it, as it refuses one without
     * an output */
    if (input_count == 0)
        refuse(c, HASKOIN_STORE_SCAN_NO_INPUT, start);
    else if (output_count == 0)
        refuse(c, HASKOIN_STORE_SCAN_NO_OUTPUT, start);
    if (flags & 1) {
        const uint8_t *witness = c->at;
        if (!skip_witness(c, input_count))
            refuse(c, HASKOIN_STORE_SCAN_NO_WITNESS, witness);
        flags ^= 1;
    }
    if (flags != 0)
        refuse(c, HASKOIN_STORE_SCAN_BAD_FLAGS, body - 1);
    const uint8_t *lock_time = take(c, 4);
    if (!ok(c))
        return;

    tx->offset = distance(block, start);
    tx->size = distance(start, c->at);
    tx->base_size = 4 + distance(body, body_end) + 4;
    tx->input_count = input_count;
    tx->output_count = output_count;
    if (tx->base_size == tx->size) {
        waiting->message = (struct haskoin_sha256_message){
            {{start, tx->size}}, 1};
    } else {
        waiting->message = (struct haskoin_sha256_message){
            {{start, 4}, {body, distance(body, body_end)}, {lock_time, 4}}, 3};
    }
}

/*
 * Scans the transaction that these bytes start with, read alone, and gives
 * the status of the scan: HASKOIN_STORE_SCAN_TRUNCATED when it does not
 * end in them. On a network without SegWit ("witness" is 0), the flags of
 * the extended format are ones that no node of it knows.
 */
static uint32_t scan_alone(const uint8_t *bytes, uint32_t size, int witness,
                           struct haskoin_store_scan_tx *tx,
                           struct waiting_tx *waiting)
{
    struct refusal refusal = {HASKOIN_STORE_SCAN_OK, 0};
    struct cursor c = {bytes,
                       bytes + size,
                       bytes,
                       HASKOIN_STORE_SCAN_TRUNCATED,
                       HASKOIN_STORE_SCAN_BAD_SIZE,
                       &refusal};
    uint64_t amount = 0;
    scan_tx(&c, bytes, tx, &amount, NULL, waiting);
    if (ok(&c) && !witness && tx->base_size != tx->size)
        return HASKOIN_STORE_SCAN_BAD_FLAGS;
    return refusal.status;
}

int haskoin_store_scan_tx_id(const uint8_t *bytes, size_t size, int witness,
                             uint8_t id[HASH])
{
    /* The places of a scan are numbers of 32 bits */
    if (size > UINT32_MAX)
        return 0;
    struct haskoin_store_scan_tx tx;
    struct waiting_tx waiting;
    if (scan_alone(bytes, (uint32_t)size, witness, &tx, &waiting) !=
            HASKOIN_STORE_SCAN_OK ||
        tx.size != size)
        return 0;
    haskoin_sha256d_ranges(id, waiting.message.ranges, waiting.message.count);
    return 1;
}

uint32_t haskoin_store_scan_tx_size(const uint8_t *bytes, size_t size,
                                    int witness, uint32_t *tx_size)
{
    /* The places of a scan are numbers of 32 bits, and no transaction
     * needs more */
    if (size > UINT32_MAX)
        size = UINT32_MAX;
    struct haskoin_store_scan_tx tx;
    struct waiting_tx waiting;
    uint32_t status = scan_alone(bytes, (uint32_t)size, witness, &tx, &waiting);
    if (status == HASKOIN_STORE_SCAN_OK)
        *tx_size = tx.size;
    return status;
}

/* ---- The merkle root ---- */

/*
 * The merkle tree of a block, built one id at a time in the memory of a
 * few hashes, as the count of ids can pass a million.
 *
 * A node of the tree is the double hash of its two children, and the
 * leaves are the ids. After "count" ids, pending[L] holds the root of a
 * whole subtree of 2^L ids for each bit L of "count" that is set, and the
 * other entries hold nothing. Adding an id is adding 1 to that binary
 * number, where a carry hashes two subtrees into one. A count of 32 bits
 * needs 32 entries.
 */
struct merkle {
    uint8_t pending[32][HASH];
    uint32_t count;
    /* two equal nodes were side by side */
    int mutated;
};

/* Writes to "parent" the parent of two nodes, which may be the memory of
 * one of them. */
static void merkle_parent(const uint8_t left[HASH], const uint8_t right[HASH],
                          uint8_t parent[HASH])
{
    uint8_t children[2 * HASH];
    memcpy(children, left, HASH);
    memcpy(children + HASH, right, HASH);
    haskoin_sha256d(parent, children, sizeof children);
}

/* Replaces "node" with its parent, where "left" is the node on its left.
 * Two equal nodes side by side make the tree mutated. */
static void merkle_join(struct merkle *m, const uint8_t left[HASH],
                        uint8_t node[HASH])
{
    m->mutated |= memcmp(left, node, HASH) == 0;
    merkle_parent(left, node, node);
}

/* Adds the next id of the block to the tree. A block of fewer than 2^32
 * bytes has fewer than 2^32 transactions, so "level" stays below 32. */
static void merkle_add(struct merkle *m, const uint8_t id[HASH])
{
    uint8_t node[HASH];
    unsigned level = 0;
    memcpy(node, id, HASH);
    for (; m->count >> level & 1; level++)
        merkle_join(m, m->pending[level], node);
    memcpy(m->pending[level], node, HASH);
    m->count++;
}

/*
 * Adds the next WINDOW ids of the block to the tree, when the count of
 * the ids before them is a multiple of WINDOW: they are then a whole
 * subtree, whose levels are hashed one after the other, each level
 * together, and whose root joins the tree as the carry of merkle_add
 * does. The pairs of nodes that are compared are those that merkle_add
 * compares. The ids are overwritten.
 */
static void merkle_add_window(struct merkle *m, uint8_t ids[WINDOW][HASH])
{
    uint8_t other[WINDOW / 2][HASH];
    uint8_t (*nodes)[HASH] = ids, (*parents)[HASH] = other;
    for (unsigned count = WINDOW; count > 1; count /= 2) {
        for (unsigned i = 0; i < count; i += 2)
            m->mutated |= memcmp(nodes[i], nodes[i + 1], HASH) == 0;
        haskoin_sha256d_pairs(parents, (const uint8_t *)nodes, count / 2);
        uint8_t (*swap)[HASH] = nodes;
        nodes = parents;
        parents = swap;
    }
    uint8_t node[HASH];
    unsigned level = WINDOW_LEVELS;
    memcpy(node, nodes[0], HASH);
    for (; m->count >> level & 1; level++)
        merkle_join(m, m->pending[level], node);
    memcpy(m->pending[level], node, HASH);
    m->count += WINDOW;
}

/*
 * Writes the root of the tree to "root". The tree must have an id.
 *
 * The walk goes up the right edge of the tree, from the lowest pending
 * subtree, which is the last node of its level. At each level, the last
 * node has a neighbour on its left when the level has an even count of
 * nodes: the pending subtree of that level. Else it is alone at the end
 * of its level, and Bitcoin hashes it with itself.
 *
 * Two equal nodes side by side make the tree mutated, which the node
 * refuses (CVE-2012-2459): a block with its last transactions twice has
 * the root of the block without the copies. A node hashed with itself is
 * not such a pair: the tree has one node there, and not two.
 */
static void merkle_root(struct merkle *m, uint8_t root[HASH])
{
    unsigned level = 0;
    while (!(m->count >> level & 1))
        level++;
    memcpy(root, m->pending[level], HASH);
    /* nodes: how many the tree has at this level. "root" is the last. */
    for (uint32_t nodes = m->count >> level; nodes > 1;
         nodes = nodes / 2 + nodes % 2, level++) {
        if (nodes % 2 == 0)
            merkle_join(m, m->pending[level], root);
        else
            merkle_parent(root, root, root);
    }
}

/* ---- A block ---- */

/* The transactions of a block that wait for their ids. */
struct window {
    struct waiting_tx txs[WINDOW];
    /* the transactions, as the scan stepped over them */
    struct haskoin_store_scan_tx scanned[WINDOW];
    unsigned count;
};

/*
 * Hashes the ids of the transactions that wait, all together, and does
 * what needs an id, in the order of the block: the id in the records,
 * the merkle tree.
 */
static void hash_window(struct merkle *tree, struct window *w)
{
    struct haskoin_sha256_message messages[WINDOW];
    uint8_t ids[WINDOW][HASH];
    for (unsigned i = 0; i < w->count; i++)
        messages[i] = w->txs[i].message;
    haskoin_sha256d_many(ids, messages, w->count);
    for (unsigned i = 0; i < w->count; i++) {
        const struct waiting_tx *tx = &w->txs[i];
        if (tx->places.prefix != NULL)
            memcpy(tx->places.prefix, ids[i], ID_PREFIX);
        if (tx->places.row != NULL)
            memcpy(tx->places.row, ids[i], HASH);
    }
    if (w->count == WINDOW && tree->count % WINDOW == 0) {
        merkle_add_window(tree, ids);
    } else {
        for (unsigned i = 0; i < w->count; i++)
            merkle_add(tree, ids[i]);
    }
    w->count = 0;
}

/* Refuses a block: every field of its result is 0 but these two. */
static void refuse_block(struct haskoin_store_scan_block *result,
                         uint32_t status, uint32_t stopped_at)
{
    memset(result, 0, sizeof *result);
    result->status = status;
    result->stopped_at = stopped_at;
}

/*
 * Scans one block of "size" bytes that must have "tx_count" transactions,
 * one at least.
 *
 * The emitter has the undo data of the block, an entry for each
 * transaction but the first, and "first_tx" is the number of the first
 * transaction, with numbers of 32 bits left for the others. The caller
 * takes back the records of a block that is refused.
 *
 * A block is a header of 80 bytes, the count of its transactions and the
 * transactions. The counts of the result fit in 32 bits: every input,
 * output and transaction that is counted was stepped over, and takes more
 * than one byte of a block of fewer than 2^32 bytes.
 */
static void scan_block(const uint8_t *block, uint32_t size, uint32_t tx_count,
                       struct emitter *e, uint32_t first_tx,
                       struct haskoin_store_scan_block *result)
{
    struct refusal refusal = {HASKOIN_STORE_SCAN_OK, 0};
    struct cursor c = {block,
                       block + size,
                       block,
                       HASKOIN_STORE_SCAN_TRUNCATED,
                       HASKOIN_STORE_SCAN_BAD_SIZE,
                       &refusal};
    struct merkle tree = {.count = 0, .mutated = 0};
    struct window window;
    window.count = 0;
    uint64_t amount = 0, coinbase_amount = 0, fees = 0;
    uint32_t base_size, witness_tx_count = 0, input_count = 0, output_count = 0;

    take(&c, HEADER_SIZE);
    const uint8_t *count_start = c.at;
    uint32_t count = read_compact_size(&c);
    if (count != tx_count)
        refuse(&c, HASKOIN_STORE_SCAN_TX_COUNT, count_start);
    e->undo.refusal = &refusal;
    const uint8_t *entries = e->undo.at;
    uint32_t entry_count = e->has_undo ? read_compact_size(&e->undo) : 0;
    if (entry_count != tx_count - 1)
        refuse(&e->undo, HASKOIN_STORE_SCAN_UNDO_TX_COUNT, entries);
    base_size = distance(block, c.at);
    for (uint32_t i = 0; i < tx_count && ok(&c); i++) {
        /* The records keep the start of an id only */
        struct waiting_tx *waiting = &window.txs[window.count];
        struct haskoin_store_scan_tx *tx = &window.scanned[window.count];
        uint64_t before = amount;
        e->tx = first_tx + i;
        e->position = i;
        e->first_output = output_count;
        e->coinbase = i == 0;
        e->spent = 0;
        /* Where the coins of the transaction start in the undo data: for
         * the coinbase, which reads none, where the next list starts */
        uint32_t undo_at = distance(e->undo.start, e->undo.at);
        scan_tx(&c, block, tx, &amount, e, waiting);
        if (!ok(&c))
            break;
        if (i == 0)
            coinbase_amount = amount;
        if (!e->coinbase)
            add_fee(&c, block + tx->offset, e->spent, amount - before, &fees);
        waiting->places = emit_tx(&c, e, tx, output_count, undo_at);
        base_size += tx->base_size;
        witness_tx_count += tx->base_size != tx->size;
        input_count += tx->input_count;
        output_count += tx->output_count;
        /* A block that is refused by now has ids that nobody reads */
        if (++window.count == WINDOW && ok(&c))
            hash_window(&tree, &window);
    }
    if (ok(&c) && window.count > 0)
        hash_window(&tree, &window);
    if (c.at != c.end)
        refuse(&c, HASKOIN_STORE_SCAN_TRAILING, c.at);
    if (e->undo.at != e->undo.end)
        refuse(&e->undo, HASKOIN_STORE_SCAN_UNDO_TRAILING, e->undo.at);
    /* The emitter is the caller's and outlives this call: it must keep no
     * pointer to the refusal, a local, once the undo data is read */
    e->undo.refusal = NULL;
    if (!ok(&c)) {
        refuse_block(result, refusal.status, refusal.at);
        return;
    }

    merkle_root(&tree, result->merkle_root);
    if (tree.mutated) {
        refuse_block(result, HASKOIN_STORE_SCAN_MUTATED, size);
        return;
    }
    result->amount = amount;
    result->coinbase_amount = coinbase_amount;
    result->fees = fees;
    result->base_size = base_size;
    result->tx_count = tx_count;
    result->witness_tx_count = witness_tx_count;
    result->input_count = input_count;
    result->output_count = output_count;
    result->spend_count = 0;
    result->address_count = 0;
    result->kept_count = 0;
    result->status = HASKOIN_STORE_SCAN_OK;
    result->stopped_at = 0;
}

/* Why the block at a place of a buffer of "size" bytes cannot be read, or
 * HASKOIN_STORE_SCAN_OK. */
static uint32_t place_status(const struct haskoin_store_scan_place *place,
                             size_t size)
{
    if (place->offset > size || place->size > size - place->offset)
        return HASKOIN_STORE_SCAN_OUTSIDE;
    /* A block has at least its coinbase */
    if (place->tx_count == 0)
        return HASKOIN_STORE_SCAN_TX_COUNT;
    /* Also keeps the buffer out of pointer arithmetic when it is NULL, as
     * an empty buffer can be */
    if (place->size == 0)
        return HASKOIN_STORE_SCAN_TRUNCATED;
    return HASKOIN_STORE_SCAN_OK;
}

/* ---- The scan with records ---- */

void haskoin_store_scan_room(uint32_t block_size,
                               struct haskoin_store_scan_counts *room)
{
    room->txs = block_size / SMALLEST_TX;
    room->spends = block_size / SMALLEST_INPUT;
    room->addresses = block_size / SMALLEST_FUNDING;
    room->kept = block_size / SMALLEST_KEPT;
}

/* Whether each array has the room left that a block of this size can
 * need. */
static int fits(const struct haskoin_store_scan_records *records,
                uint32_t block_size)
{
    struct haskoin_store_scan_counts room;
    haskoin_store_scan_room(block_size, &room);
    const struct haskoin_store_scan_counts *capacity = &records->capacity,
                                             *count = &records->count;
    /* A count is never above its capacity */
    return room.txs <= capacity->txs - count->txs &&
           room.spends <= capacity->spends - count->spends &&
           room.addresses <= capacity->addresses - count->addresses &&
           room.kept <= capacity->kept - count->kept;
}

/* Why a job cannot be scanned in buffers of these sizes, or
 * HASKOIN_STORE_SCAN_OK. */
static uint32_t job_status(const struct haskoin_store_scan_job *job,
                           size_t block_size, size_t undo_size)
{
    uint32_t status = place_status(&job->block, block_size);
    if (status != HASKOIN_STORE_SCAN_OK)
        return status;
    /* A count that no block of this size has would ask for room that no
     * array has, and the scan of the file would never go past it */
    if (job->block.tx_count > job->block.size / SMALLEST_TX)
        return HASKOIN_STORE_SCAN_TX_COUNT;
    /* The largest number of 32 bits is kept free */
    if (job->block.tx_count > UINT32_MAX - job->first_tx)
        return HASKOIN_STORE_SCAN_TX_NUMBER;
    if (job->has_undo &&
        (job->undo_offset > undo_size ||
         undo_size - job->undo_offset < CHECKSUM_SIZE ||
         job->undo_size > undo_size - job->undo_offset - CHECKSUM_SIZE))
        return HASKOIN_STORE_SCAN_UNDO_OUTSIDE;
    return HASKOIN_STORE_SCAN_OK;
}

/* Whether the checksum that follows "size" bytes of undo data is the
 * double SHA-256 of the hash of the block before, then the undo data. */
static int checksum_is_right(const uint8_t previous[HASH], const uint8_t *undo,
                             uint32_t size)
{
    uint8_t checksum[CHECKSUM_SIZE];
    struct haskoin_sha256_range ranges[] = {{previous, HASH},
                                                    {undo, size}};
    haskoin_sha256d_ranges(checksum, ranges, 2);
    return memcmp(checksum, undo + size, CHECKSUM_SIZE) == 0;
}

/*
 * The checksums of the undo records, many at once. Each is the double
 * SHA-256 of one long message, about an eighth of the bytes of its
 * block. A processor without the SHA instructions hashes eight messages
 * at once far faster than one (haskoin_sha256.h). So the scan checks the records of
 * the next CHECK_AHEAD jobs together, and notes the answers in an array
 * of the caller ("checked"), which outlives a call that stops for room:
 * a record is never hashed twice.
 */
#define CHECK_AHEAD 32

/* What "checked" says of the undo record of a job. */
enum { UNDO_UNCHECKED = 0, UNDO_RIGHT = 1, UNDO_WRONG = 2 };

/* Checks together the undo records of the jobs from "from" on that are
 * not checked yet, CHECK_AHEAD at most, and notes the answers. A job
 * with no undo record, or that job_status refuses, is left as it is. */
static void check_ahead(const uint8_t *undo_data, size_t block_size,
                        size_t undo_size,
                        const struct haskoin_store_scan_job *jobs,
                        size_t from, size_t job_count, uint8_t *checked)
{
    struct haskoin_sha256_message messages[CHECK_AHEAD];
    size_t which[CHECK_AHEAD];
    uint8_t sums[CHECK_AHEAD][CHECKSUM_SIZE];
    size_t count = 0;
    for (size_t i = from; i < job_count && count < CHECK_AHEAD; i++) {
        const struct haskoin_store_scan_job *job = &jobs[i];
        if (checked[i] != UNDO_UNCHECKED || !job->has_undo ||
            job_status(job, block_size, undo_size) != HASKOIN_STORE_SCAN_OK)
            continue;
        messages[count] = (struct haskoin_sha256_message){
            {{job->previous, HASH},
             {undo_data + job->undo_offset, job->undo_size}},
            2};
        which[count++] = i;
    }
    if (count == 0)
        return;
    haskoin_sha256d_many(sums, messages, count);
    for (size_t k = 0; k < count; k++) {
        const struct haskoin_store_scan_job *job = &jobs[which[k]];
        const uint8_t *sum = undo_data + job->undo_offset + job->undo_size;
        checked[which[k]] =
            memcmp(sums[k], sum, CHECKSUM_SIZE) == 0 ? UNDO_RIGHT : UNDO_WRONG;
    }
}

/* Scans the block of a job that job_status accepted, with its undo
 * record, into arrays that have the room of the block left. "checked" is
 * what check_ahead found of its undo record, or UNDO_UNCHECKED, and the
 * checksum is then computed here. A block that is refused leaves the
 * counts of the arrays as they were. */
static void scan_job(const uint8_t *block_data, const uint8_t *undo_data,
                     const struct haskoin_store_scan_job *job,
                     uint32_t kinds,
                     struct haskoin_store_scan_records *records,
                     uint8_t checked,
                     struct haskoin_store_scan_block *result)
{
    const uint8_t *block = block_data + job->block.offset;
    /* A block with no undo record has undo data of no byte, at a place
     * that is never read */
    const uint8_t *undo = job->has_undo ? undo_data + job->undo_offset : block;
    uint32_t undo_size = job->has_undo ? job->undo_size : 0;
    if (checked == UNDO_UNCHECKED && job->has_undo)
        checked = checksum_is_right(job->previous, undo, undo_size)
                      ? UNDO_RIGHT
                      : UNDO_WRONG;
    if (job->has_undo && checked != UNDO_RIGHT) {
        refuse_block(result, HASKOIN_STORE_SCAN_UNDO_CHECKSUM, 0);
        return;
    }

    struct haskoin_store_scan_counts before = records->count;
    struct emitter e = {.undo = {undo,
                                 undo + undo_size,
                                 undo,
                                 HASKOIN_STORE_SCAN_UNDO_TRUNCATED,
                                 HASKOIN_STORE_SCAN_UNDO_BAD_NUMBER,
                                 NULL},
                        .has_undo = job->has_undo != 0,
                        .out = records,
                        .kinds = kinds,
                        .height = job->height};
    scan_block(block, job->block.size, job->block.tx_count, &e, job->first_tx,
               result);
    if (result->status == HASKOIN_STORE_SCAN_OK &&
        memcmp(result->merkle_root, job->merkle_root, HASH) != 0)
        refuse_block(result, HASKOIN_STORE_SCAN_ROOT, job->block.size);
    if (result->status != HASKOIN_STORE_SCAN_OK) {
        records->count = before;
        return;
    }
    result->spend_count = (uint32_t)(records->count.spends - before.spends);
    result->address_count = (uint32_t)(records->count.addresses - before.addresses);
    result->kept_count = (uint32_t)(records->count.kept - before.kept);
}

size_t haskoin_store_scan_records(
    const uint8_t *block_data, size_t block_size,
    const uint8_t *undo_data, size_t undo_size,
    const struct haskoin_store_scan_job *jobs, size_t job_count,
    uint32_t kinds,
    struct haskoin_store_scan_records *records,
    uint8_t *checked,
    struct haskoin_store_scan_block *results)
{
    memset(&records->count, 0, sizeof records->count);
    for (size_t i = 0; i < job_count; i++) {
        uint32_t status = job_status(&jobs[i], block_size, undo_size);
        if (status == HASKOIN_STORE_SCAN_OK && !fits(records, jobs[i].block.size))
            status = HASKOIN_STORE_SCAN_NO_ROOM;
        if (status == HASKOIN_STORE_SCAN_OK && checked != NULL &&
            jobs[i].has_undo && checked[i] == UNDO_UNCHECKED)
            check_ahead(undo_data, block_size, undo_size, jobs, i, job_count,
                        checked);
        if (status == HASKOIN_STORE_SCAN_OK)
            scan_job(block_data, undo_data, &jobs[i], kinds, records,
                     checked != NULL ? checked[i] : UNDO_UNCHECKED,
                     &results[i]);
        else
            refuse_block(&results[i], status, 0);
        /* The caller empties the arrays and gives this job again */
        if (results[i].status == HASKOIN_STORE_SCAN_NO_ROOM)
            return i;
    }
    return job_count;
}

/* ---- The mask of the files ---- */

void haskoin_store_scan_unmask(uint8_t *data, size_t size,
                                 const uint8_t key[KEY], uint64_t offset)
{
    /* The key, turned so that it starts with the byte of this offset */
    uint8_t turned[KEY];
    for (unsigned i = 0; i < KEY; i++)
        turned[i] = key[(offset + i) % KEY];

    /* Eight bytes at once. The key and the data are loaded the same way,
     * so the byte order of the processor does not matter, and memcpy
     * asks nothing of the alignment of the data. */
    uint64_t mask;
    memcpy(&mask, turned, KEY);
    size_t done = 0;
    for (; size - done >= KEY; done += KEY) {
        uint64_t word;
        memcpy(&word, data + done, KEY);
        word ^= mask;
        memcpy(data + done, &word, KEY);
    }
    for (unsigned i = 0; done < size; done++, i++)
        data[done] ^= turned[i];
}
