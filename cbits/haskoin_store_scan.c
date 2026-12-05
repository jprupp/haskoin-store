/*
 * The scanner of blocks. haskoin_store_scan.h says what it does, what it
 * refuses and why.
 *
 * A scan is one pass over a block with a cursor, and, for the scan with
 * records, a second cursor over the undo data of the block, which moves
 * with the inputs. The two share the first refusal, and after it nothing
 * is read: a function that reads then gives 0. So the functions that step
 * over the fields need no test after each read, and the loops stop at the
 * refusal. This keeps the walk of a transaction as short as the format
 * is.
 *
 * Nothing is read through a pointer that take() did not check, and
 * take() never moves a cursor past the end of its bytes. Nothing is
 * written to an array of records without a test of its capacity.
 *
 * The two scans are one walk. The inputs and the outputs are stepped over
 * in skip_inputs and skip_outputs, which also write the records when they
 * are given an emitter.
 */

#include <string.h>

#include "haskoin_store_scan.h"
#include "haskoin_store_sha256.h"

#define HASH HASKOIN_STORE_SCAN_HASH
#define KEY HASKOIN_STORE_SCAN_KEY
#define ID_PREFIX HASKOIN_STORE_SCAN_ID_PREFIX
#define ADDRESS_KEY HASKOIN_STORE_SCAN_ADDRESS_KEY

/* The layout that the Haskell binding reads and writes, field by field. */
_Static_assert(sizeof(struct haskoin_store_scan_place) == 16 &&
                   offsetof(struct haskoin_store_scan_place, size) == 8 &&
                   offsetof(struct haskoin_store_scan_place, tx_count) == 12,
               "the place of a block is 16 bytes with no gap");
_Static_assert(sizeof(struct haskoin_store_scan_tx) == 52 &&
                   offsetof(struct haskoin_store_scan_tx, offset) == 32 &&
                   offsetof(struct haskoin_store_scan_tx, size) == 36 &&
                   offsetof(struct haskoin_store_scan_tx, base_size) == 40 &&
                   offsetof(struct haskoin_store_scan_tx, input_count) == 44 &&
                   offsetof(struct haskoin_store_scan_tx, output_count) == 48,
               "the record of a transaction is 52 bytes with no gap");
_Static_assert(sizeof(struct haskoin_store_scan_block) == 88 &&
                   offsetof(struct haskoin_store_scan_block, amount) == 32 &&
                   offsetof(struct haskoin_store_scan_block, fees) == 40 &&
                   offsetof(struct haskoin_store_scan_block, base_size) == 48 &&
                   offsetof(struct haskoin_store_scan_block, tx_count) == 52 &&
                   offsetof(struct haskoin_store_scan_block, witness_tx_count) == 56 &&
                   offsetof(struct haskoin_store_scan_block, input_count) == 60 &&
                   offsetof(struct haskoin_store_scan_block, output_count) == 64 &&
                   offsetof(struct haskoin_store_scan_block, spend_count) == 68 &&
                   offsetof(struct haskoin_store_scan_block, funding_count) == 72 &&
                   offsetof(struct haskoin_store_scan_block, history_count) == 76 &&
                   offsetof(struct haskoin_store_scan_block, status) == 80 &&
                   offsetof(struct haskoin_store_scan_block, stopped_at) == 84,
               "the result of a block is 88 bytes with no gap");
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
_Static_assert(sizeof(struct haskoin_store_scan_spend) == 20 &&
                   offsetof(struct haskoin_store_scan_spend, id) == 4 &&
                   offsetof(struct haskoin_store_scan_spend, output) == 12 &&
                   offsetof(struct haskoin_store_scan_spend, spender) == 16,
               "a spend record is 20 bytes with no gap");
_Static_assert(sizeof(struct haskoin_store_scan_funding) == 48 &&
                   offsetof(struct haskoin_store_scan_funding, tx) == 12 &&
                   offsetof(struct haskoin_store_scan_funding, position) == 16 &&
                   offsetof(struct haskoin_store_scan_funding, amount) == 20 &&
                   offsetof(struct haskoin_store_scan_funding, digest_rest) == 28,
               "a funding record is 48 bytes with no gap");
_Static_assert(sizeof(struct haskoin_store_scan_history) == 16 &&
                   offsetof(struct haskoin_store_scan_history, tx) == 12,
               "a history record is 16 bytes with no gap");
/* The binding reads and writes the arrays of a scan as 13 numbers of the
 * size of a pointer. */
_Static_assert(sizeof(size_t) == sizeof(void *) &&
                   sizeof(struct haskoin_store_scan_counts) == 4 * sizeof(size_t) &&
                   sizeof(struct haskoin_store_scan_records) == 13 * sizeof(void *) &&
                   offsetof(struct haskoin_store_scan_records, capacity) == 5 * sizeof(void *) &&
                   offsetof(struct haskoin_store_scan_records, count) == 9 * sizeof(void *),
               "the arrays of a scan are 13 words with no gap");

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

/* ---- The address key ---- */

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

/* Writes the address key of a script that has an address: the first 12
 * bytes of its SHA-256. With "rest" not NULL, writes the other 20 bytes
 * there. */
static void key_of(const uint8_t *script, size_t size, uint8_t key[ADDRESS_KEY],
                   uint8_t *rest)
{
    uint8_t digest[HASKOIN_STORE_SHA256_SIZE];
    haskoin_store_sha256(digest, script, size);
    memcpy(key, digest, ADDRESS_KEY);
    if (rest != NULL)
        memcpy(rest, digest + ADDRESS_KEY, HASKOIN_STORE_SCAN_DIGEST_REST);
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

/* Whether the script of an output has an address, and then the bytes that
 * its address key is the hash of: "script" and "size" are moved to them. */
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

int haskoin_store_scan_address_key(const uint8_t *script, size_t size,
                                     uint32_t kinds, uint8_t key[ADDRESS_KEY])
{
    if (!address_script(&script, &size, kinds))
        return 0;
    key_of(script, size, key, NULL);
    return 1;
}

/* ---- The hashes that wait ---- */

/*
 * How many hashes of a kind wait to be computed together: the address
 * keys of the records of a block, and the ids of its transactions. A
 * processor without the SHA instructions hashes eight messages at once
 * far faster than one (haskoin_store_sha256.h, "Many messages at once"),
 * so the scan does not hash where it reads: it notes what is to be
 * hashed and where the result goes, and hashes when so many wait.
 *
 * A power of two: a whole window of ids is a whole subtree of the merkle
 * tree, of WINDOW_LEVELS levels.
 */
#define WINDOW 64
#define WINDOW_LEVELS 6

/* The address keys that wait: the one block of each script, padded, and
 * where its key goes, in a record of the block that is being scanned, and
 * where the rest of its hash goes, or NULL. */
struct waiting_keys {
    uint8_t blocks[WINDOW][HASKOIN_STORE_SHA256_BLOCK];
    uint8_t *keys[WINDOW];
    uint8_t *rests[WINDOW];
    unsigned count;
};

/* Writes the keys that wait. */
static void write_keys(struct waiting_keys *w)
{
    uint8_t digests[WINDOW][HASKOIN_STORE_SHA256_SIZE];
    haskoin_store_sha256_padded(
        digests, (const uint8_t (*)[HASKOIN_STORE_SHA256_BLOCK])w->blocks,
        w->count);
    for (unsigned i = 0; i < w->count; i++) {
        memcpy(w->keys[i], digests[i], ADDRESS_KEY);
        if (w->rests[i] != NULL)
            memcpy(w->rests[i], digests[i] + ADDRESS_KEY,
                   HASKOIN_STORE_SCAN_DIGEST_REST);
    }
    w->count = 0;
}

/* The address key of a script that has an address, written to "key"
 * later: by the next write_keys at the latest, and the rest of its hash
 * to "rest" when it is not NULL. The script is copied, and may change
 * after the call. A script with an address is 42 bytes at most, which is
 * one block. */
static void key_later(struct waiting_keys *w, const uint8_t *script,
                      size_t size, uint8_t key[ADDRESS_KEY], uint8_t *rest)
{
    if (size > HASKOIN_STORE_SHA256_ONE_BLOCK) {
        key_of(script, size, key, rest);
        return;
    }
    haskoin_store_sha256_pad(w->blocks[w->count], script, size);
    w->rests[w->count] = rest;
    w->keys[w->count++] = key;
    if (w->count == WINDOW)
        write_keys(w);
}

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
 * Bitcoin Core wrote it: a VARINT that is its form, then its bytes. Gives
 * 1 when the script has an address, with the bytes that its address key
 * is the hash of, in the undo data or built in "built"; else gives 0.
 *
 * Form 0 is the 20 bytes of a key hash and form 1 those of a script hash:
 * the script is built again to be hashed. Forms 2 to 5 are the 32 bytes
 * of the x of a public key, of a script that pays to that key and has no
 * address. Any other form is the size of the script plus 6, and the
 * script follows as it is.
 */
static int read_spent_script(struct cursor *c, uint32_t kinds,
                             uint8_t built[25], const uint8_t **script,
                             size_t *size)
{
    uint32_t form = (uint32_t)read_varint(c, UINT32_MAX);
    const uint8_t *bytes;
    switch (form) {
    case 0:
        if ((bytes = take(c, 20)) != NULL) {
            built[0] = 0x76, built[1] = 0xa9, built[2] = 20;
            memcpy(built + 3, bytes, 20);
            built[23] = 0x88;
            built[24] = 0xac;
            *script = built;
            *size = 25;
        }
        return bytes != NULL;
    case 1:
        if ((bytes = take(c, 20)) != NULL) {
            built[0] = 0xa9, built[1] = 20;
            memcpy(built + 2, bytes, 20);
            built[22] = 0x87;
            *script = built;
            *size = 23;
        }
        return bytes != NULL;
    case 2:
    case 3:
    case 4:
    case 5:
        take(c, 32);
        return 0;
    default:
        bytes = take(c, form - 6);
        if (bytes == NULL)
            return 0;
        *script = bytes;
        *size = form - 6;
        return address_script(script, size, kinds);
    }
}

/* ---- The digest of an output ---- */

#define ROTL64(x, b) (((x) << (b)) | ((x) >> (64 - (b))))

#define SIPROUND                                                             \
    do {                                                                     \
        v0 += v1; v1 = ROTL64(v1, 13); v1 ^= v0; v0 = ROTL64(v0, 32);        \
        v2 += v3; v3 = ROTL64(v3, 16); v3 ^= v2;                             \
        v0 += v3; v3 = ROTL64(v3, 21); v3 ^= v0;                             \
        v2 += v1; v1 = ROTL64(v1, 17); v1 ^= v2; v2 = ROTL64(v2, 32);        \
    } while (0)

/* SipHash-2-4 with an output of 128 bits (Aumasson and Bernstein), of
 * "size" bytes under a key of 16 bytes: the two words of the hash. */
static void siphash128(const uint8_t key[16], const uint8_t *data, size_t size,
                       uint64_t out[2])
{
    uint64_t k0 = little_endian(key, 8), k1 = little_endian(key + 8, 8);
    uint64_t v0 = UINT64_C(0x736f6d6570736575) ^ k0;
    uint64_t v1 = UINT64_C(0x646f72616e646f6d) ^ k1;
    uint64_t v2 = UINT64_C(0x6c7967656e657261) ^ k0;
    uint64_t v3 = UINT64_C(0x7465646279746573) ^ k1;
    const uint8_t *end = data + (size - size % 8);
    uint64_t last = (uint64_t)size << 56;
    v1 ^= 0xee;
    for (; data != end; data += 8) {
        uint64_t m = little_endian(data, 8);
        v3 ^= m;
        SIPROUND;
        SIPROUND;
        v0 ^= m;
    }
    for (size_t i = 0; i < size % 8; i++)
        last |= (uint64_t)data[i] << (8 * i);
    v3 ^= last;
    SIPROUND;
    SIPROUND;
    v0 ^= last;
    v2 ^= 0xee;
    SIPROUND;
    SIPROUND;
    SIPROUND;
    SIPROUND;
    out[0] = v0 ^ v1 ^ v2 ^ v3;
    v1 ^= 0xdd;
    SIPROUND;
    SIPROUND;
    SIPROUND;
    SIPROUND;
    out[1] = v0 ^ v1 ^ v2 ^ v3;
}

/* The longest script that is hashed where it is, with the rest of its
 * output: a longer one is hashed alone first. */
#define DIGEST_INLINE 200

/* How the script of a digest is written: whole, as its own hash, or as
 * the x and the parity of y of a public key of 65 bytes. */
enum { DIGEST_WHOLE = 0, DIGEST_HASHED = 1, DIGEST_KEY = 2 };

/* Whether a script pays to a public key of 65 bytes that starts with 04:
 * the push of 65 bytes, the key, OP_CHECKSIG. The undo data of a node
 * stores such a script as the x of the key and the parity of its y, when
 * the key is a point of the curve, and nothing here computes on the
 * curve: so both sides of a comparison hash x and that parity only. */
static int pays_to_long_key(const uint8_t *script, size_t size)
{
    return size == 67 && script[0] == 65 && script[1] == 0x04 &&
           script[66] == 0xac;
}

/* The digest of an output from its parts, with the script in one of the
 * three ways above. "outpoint" is the 36 bytes of an outpoint. */
static void digest_parts(const uint8_t key[16], const uint8_t *outpoint,
                         uint64_t amount, int coinbase, int way,
                         const uint8_t *script, size_t size, uint64_t out[2])
{
    uint8_t message[36 + 8 + 1 + 1 + DIGEST_INLINE];
    uint64_t hashed[2];
    size_t at = 0;
    memcpy(message, outpoint, 36);
    at += 36;
    write_little_endian(message + at, amount, 8);
    at += 8;
    message[at++] = coinbase != 0;
    if (way == DIGEST_WHOLE && size > DIGEST_INLINE) {
        siphash128(key, script, size, hashed);
        way = DIGEST_HASHED;
        write_little_endian(message + at + 1, hashed[0], 8);
        write_little_endian(message + at + 9, hashed[1], 8);
        size = 16;
    } else if (size > 0) {
        memcpy(message + at + 1, script, size);
    }
    message[at++] = (uint8_t)way;
    siphash128(key, message, at + size, out);
}

void haskoin_store_scan_output_digest(const uint8_t key[16],
                                      const uint8_t outpoint[36],
                                      uint64_t amount, int coinbase,
                                      const uint8_t *script, size_t size,
                                      uint64_t out[2])
{
    if (pays_to_long_key(script, size)) {
        uint8_t stored[33];
        stored[0] = 4 + (script[65] & 1);
        memcpy(stored + 1, script + 2, 32);
        digest_parts(key, outpoint, amount, coinbase, DIGEST_KEY, stored, 33,
                     out);
    } else {
        digest_parts(key, outpoint, amount, coinbase, DIGEST_WHOLE, script,
                     size, out);
    }
}

/* The digest of an output that an undo record says an input spends: the
 * same number as haskoin_store_scan_output_digest gives for the output
 * itself, when the record says the truth. "stored" is the script as the
 * undo data stores it, from its form to its last byte, which the caller
 * has stepped over already, so it is whole. */
static void spent_digest(const uint8_t key[16], const uint8_t *outpoint,
                         uint64_t amount, int coinbase,
                         const struct cursor *undo, const uint8_t *stored,
                         uint64_t out[2])
{
    /* A cursor of the undo data again, from the form of the script */
    struct cursor c = *undo;
    c.at = stored;
    uint32_t form = (uint32_t)read_varint(&c, UINT32_MAX);
    const uint8_t *bytes = c.at;
    uint8_t script[35];
    switch (form) {
    case 0:
        script[0] = 0x76, script[1] = 0xa9, script[2] = 20;
        memcpy(script + 3, bytes, 20);
        script[23] = 0x88, script[24] = 0xac;
        digest_parts(key, outpoint, amount, coinbase, DIGEST_WHOLE, script, 25,
                     out);
        break;
    case 1:
        script[0] = 0xa9, script[1] = 20;
        memcpy(script + 2, bytes, 20);
        script[22] = 0x87;
        digest_parts(key, outpoint, amount, coinbase, DIGEST_WHOLE, script, 23,
                     out);
        break;
    case 2:
    case 3:
        script[0] = 33, script[1] = (uint8_t)form;
        memcpy(script + 2, bytes, 32);
        script[34] = 0xac;
        digest_parts(key, outpoint, amount, coinbase, DIGEST_WHOLE, script, 35,
                     out);
        break;
    case 4:
    case 5:
        script[0] = (uint8_t)form;
        memcpy(script + 1, bytes, 32);
        digest_parts(key, outpoint, amount, coinbase, DIGEST_KEY, script, 33,
                     out);
        break;
    default:
        haskoin_store_scan_output_digest(key, outpoint, amount, coinbase,
                                         bytes, form - 6, out);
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
    /* the count of the outputs of the block before the transaction at the
     * cursor */
    uint32_t first_output;
    /* The transaction at the cursor is the first of its block: its input
     * spends nothing, and the undo data has no entry for it. */
    int coinbase;
    /* the sum of the amounts that the transaction at the cursor spends */
    uint64_t spent;
    /* The sums of the digests, or NULL for a scan without them. With
     * them: the sum of the digests of the outputs of the block, and for
     * each range of heights the sum of the digests of the outputs made
     * there that the block spends. They join the sums of the caller only
     * when the block is accepted. */
    const struct haskoin_store_scan_digests *digests;
    uint64_t made[2];
    uint64_t *taken;
    /* the address keys of records of the block that are not written yet */
    struct waiting_keys keys;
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

/*
 * Reads from the undo data the output that the input at "outpoint"
 * spends: TxInUndoFormatter of Bitcoin Core. Adds its amount to the
 * amounts that the transaction spends, and writes the spend record of the
 * input, and its history record when the output has an address.
 *
 * A spent output is its height times 2, plus 1 for an output of a
 * coinbase, as a VARINT. Then a VARINT that means nothing, when the height
 * is not 0. Then its amount, compressed, as a VARINT, and its script.
 */
static void emit_spend(struct emitter *e, const uint8_t *outpoint)
{
    struct cursor *c = &e->undo;
    struct haskoin_store_scan_records *out = e->out;
    const uint8_t *start = c->at;
    uint8_t built[25];
    const uint8_t *script = NULL;
    size_t script_size = 0;

    uint32_t code = (uint32_t)read_varint(c, UINT32_MAX);
    uint32_t height = code >> 1;
    if (height > 0)
        read_varint(c, UINT32_MAX);
    uint64_t amount = decompress_amount(read_varint(c, UINT64_MAX));
    const uint8_t *stored = c->at;
    int has_key = read_spent_script(c, e->kinds, built, &script, &script_size);

    if (height == 0)
        refuse(c, HASKOIN_STORE_SCAN_UNDO_NO_HEIGHT, start);
    if (height > e->height)
        refuse(c, HASKOIN_STORE_SCAN_UNDO_HEIGHT, start);
    if (amount > UINT64_MAX - e->spent)
        refuse(c, HASKOIN_STORE_SCAN_UNDO_AMOUNT, start);
    if (!has_room(c, out->count.spends, out->capacity.spends))
        return;
    e->spent += amount;
    if (e->digests != NULL) {
        uint64_t digest[2];
        uint32_t range = height >> e->digests->shift;
        spent_digest(e->digests->key, outpoint, amount, code & 1, c, stored,
                     digest);
        if (range < e->digests->ranges) {
            e->taken[2 * range] += digest[0];
            e->taken[2 * range + 1] += digest[1];
        }
    }

    struct haskoin_store_scan_spend *spend = &out->spends[out->count.spends++];
    write_big_endian(spend->height, height, sizeof spend->height);
    memcpy(spend->id, outpoint, ID_PREFIX);
    write_big_endian(spend->output, little_endian(outpoint + HASH, 4),
                     sizeof spend->output);
    write_big_endian(spend->spender, e->tx, sizeof spend->spender);

    if (has_key && has_room(c, out->count.histories, out->capacity.histories)) {
        struct haskoin_store_scan_history *history =
            &out->histories[out->count.histories++];
        key_later(&e->keys, script, script_size, history->key, NULL);
        write_big_endian(history->tx, e->tx, sizeof history->tx);
    }
}

/* Writes the funding record of output "index" of the transaction at the
 * cursor, when its script has an address. The position of the output in
 * its block fits in 32 bits, as the count of the outputs of a block
 * does. */
static void emit_funding(struct cursor *c, struct emitter *e, uint32_t index,
                         uint64_t amount, const uint8_t *script, uint32_t size)
{
    struct haskoin_store_scan_records *out = e->out;
    size_t hashed = size;
    if (!address_script(&script, &hashed, e->kinds) ||
        !has_room(c, out->count.fundings, out->capacity.fundings))
        return;
    struct haskoin_store_scan_funding *funding =
        &out->fundings[out->count.fundings++];
    key_later(&e->keys, script, hashed, funding->key, funding->digest_rest);
    write_big_endian(funding->tx, e->tx, sizeof funding->tx);
    write_big_endian(funding->position, e->first_output + index,
                     sizeof funding->position);
    write_big_endian(funding->amount, amount, sizeof funding->amount);
}

/* Writes the place of a transaction that was scanned, and gives where
 * the start of its id goes once it is hashed, or NULL when the arrays
 * have no room. "first_output" is the count of the outputs of its block
 * before it. */
static uint8_t *emit_tx(struct cursor *c, struct emitter *e,
                        const struct haskoin_store_scan_tx *tx,
                        uint32_t first_output)
{
    struct haskoin_store_scan_records *out = e->out;
    if (!has_room(c, out->count.txs, out->capacity.txs))
        return NULL;
    struct haskoin_store_scan_tx_place *place = &out->tx_places[out->count.txs];
    write_little_endian(place->offset, tx->offset, sizeof place->offset);
    write_little_endian(place->first_output, first_output,
                        sizeof place->first_output);
    return out->tx_ids[out->count.txs++].prefix;
}

/* Adds to "fees" the fee of the transaction at "tx", which spends "spent"
 * and pays "paid": what it spends less what it pays. Refuses a
 * transaction that pays more than it spends, and fees that do not sum in
 * 64 bits. */
static void add_fee(struct cursor *c, const uint8_t *tx, uint64_t spent,
                    uint64_t paid, uint64_t *fees)
{
    if (paid > spent)
        refuse(c, HASKOIN_STORE_SCAN_NEGATIVE_FEE, tx);
    else if (spent - paid > UINT64_MAX - *fees)
        refuse(c, HASKOIN_STORE_SCAN_AMOUNT, tx);
    else
        *fees += spent - paid;
}

/* Adds the digest of each output of a transaction to the sum of its
 * block, once the id of the transaction is known: a second walk of
 * outputs that the first walk found whole. */
static void digest_outputs(const struct cursor *c, struct emitter *e,
                           const uint8_t id[HASH], const uint8_t *outputs,
                           uint32_t count, int coinbase)
{
    struct cursor again = *c;
    uint8_t outpoint[36];
    again.at = outputs;
    memcpy(outpoint, id, HASH);
    read_compact_size(&again);
    for (uint32_t i = 0; i < count && ok(&again); i++) {
        uint64_t digest[2];
        uint64_t value = read_number(&again, 8);
        uint32_t size;
        const uint8_t *script = take_sized(&again, &size);
        if (script == NULL)
            return;
        write_little_endian(outpoint + HASH, i, 4);
        haskoin_store_scan_output_digest(e->digests->key, outpoint, value,
                                         coinbase, script, size, digest);
        e->made[0] += digest[0];
        e->made[1] += digest[1];
    }
}

/* ---- A transaction ---- */

/* A transaction that was scanned and whose id is not hashed yet. */
struct waiting_tx {
    /* its record, which gets the id */
    struct haskoin_store_scan_tx *tx;
    /* the bytes that the id is the double hash of */
    struct haskoin_store_sha256_message message;
    /* its outputs, from their count, and their count: for their digests */
    const uint8_t *outputs;
    uint32_t output_count;
    /* the first transaction of its block */
    int coinbase;
    /* where the start of the id goes in the records, or NULL */
    uint8_t *prefix;
};

/*
 * Steps over the inputs of a transaction, their count first, and gives
 * the count. An input is an outpoint of 36 bytes, a script and a sequence
 * number of 4 bytes.
 *
 * With an emitter, and for a transaction that is not a coinbase, each
 * input takes the output that it spends from the entry of the transaction
 * in the undo data, which must have as many outputs as the transaction
 * has inputs. A count of 0 is not a list of inputs: it is the marker of
 * the extended format, or a transaction that is refused.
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
            emit_spend(e, outpoint);
    }
    return ok(c) ? count : 0;
}

/*
 * Steps over the outputs of a transaction, their count first, gives the
 * count and adds their amounts to "amount". An output is an amount of 8
 * bytes and a script.
 *
 * With an emitter, each output whose script has an address gets its
 * funding record.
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
        if (e != NULL && script != NULL)
            emit_funding(c, e, i, value, script, size);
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
 * hash of, and the outputs of the transaction, for the hashes of a window
 * of transactions together (hash_window).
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
    const uint8_t *outputs = NULL;
    if (input_count == 0) {
        flags = read_number(c, 1);
        if (flags != 0) {
            body = c->at;
            input_count = skip_inputs(c, e);
            outputs = c->at;
            output_count = skip_outputs(c, amount, e);
        }
    } else {
        outputs = c->at;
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
        waiting->message = (struct haskoin_store_sha256_message){
            {{start, tx->size}}, 1};
    } else {
        waiting->message = (struct haskoin_store_sha256_message){
            {{start, 4}, {body, distance(body, body_end)}, {lock_time, 4}}, 3};
    }
    waiting->tx = tx;
    waiting->outputs = outputs;
    waiting->output_count = output_count;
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
    haskoin_store_sha256d(parent, children, sizeof children);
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
        haskoin_store_sha256d_pairs(parents, (const uint8_t *)nodes, count / 2);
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
    /* the records of the transactions, for a scan that keeps none */
    struct haskoin_store_scan_tx scanned[WINDOW];
    unsigned count;
};

/*
 * Hashes the ids of the transactions that wait, all together, and does
 * what needs an id, in the order of the block: the record of the
 * transaction, the start of the id in the records, the digests of the
 * outputs, the merkle tree.
 */
static void hash_window(const struct cursor *c, struct emitter *e,
                        struct merkle *tree, struct window *w)
{
    struct haskoin_store_sha256_message messages[WINDOW];
    uint8_t ids[WINDOW][HASH];
    for (unsigned i = 0; i < w->count; i++)
        messages[i] = w->txs[i].message;
    haskoin_store_sha256d_many(ids, messages, w->count);
    for (unsigned i = 0; i < w->count; i++) {
        const struct waiting_tx *tx = &w->txs[i];
        memcpy(tx->tx->id, ids[i], HASH);
        if (tx->prefix != NULL)
            memcpy(tx->prefix, ids[i], ID_PREFIX);
        if (e != NULL && e->digests != NULL && tx->outputs != NULL)
            digest_outputs(c, e, ids[i], tx->outputs, tx->output_count,
                           tx->coinbase);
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
 * For the scan of the ids, "txs" has room for that many records and there
 * is no emitter. For the scan with records, "txs" is NULL and the emitter
 * has the undo data of the block, an entry for each transaction but the
 * first, and "first_tx" is the number of the first transaction, with
 * numbers of 32 bits left for the others. The caller takes back the
 * records of a block that is refused.
 *
 * A block is a header of 80 bytes, the count of its transactions and the
 * transactions. The counts of the result fit in 32 bits: every input,
 * output and transaction that is counted was stepped over, and takes more
 * than one byte of a block of fewer than 2^32 bytes.
 */
static void scan_block(const uint8_t *block, uint32_t size, uint32_t tx_count,
                       struct haskoin_store_scan_tx *txs, struct emitter *e,
                       uint32_t first_tx,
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
    uint64_t amount = 0, fees = 0;
    uint32_t base_size, witness_tx_count = 0, input_count = 0, output_count = 0;

    take(&c, HEADER_SIZE);
    const uint8_t *count_start = c.at;
    uint32_t count = read_compact_size(&c);
    if (count != tx_count)
        refuse(&c, HASKOIN_STORE_SCAN_TX_COUNT, count_start);
    if (e != NULL) {
        e->undo.refusal = &refusal;
        const uint8_t *entries = e->undo.at;
        uint32_t entry_count = e->has_undo ? read_compact_size(&e->undo) : 0;
        if (entry_count != tx_count - 1)
            refuse(&e->undo, HASKOIN_STORE_SCAN_UNDO_TX_COUNT, entries);
    }
    base_size = distance(block, c.at);
    for (uint32_t i = 0; i < tx_count && ok(&c); i++) {
        /* The scan with records keeps the start of an id only */
        struct waiting_tx *waiting = &window.txs[window.count];
        struct haskoin_store_scan_tx *tx =
            txs != NULL ? &txs[i] : &window.scanned[window.count];
        uint64_t before = amount;
        if (e != NULL) {
            e->tx = first_tx + i;
            e->first_output = output_count;
            e->coinbase = i == 0;
            e->spent = 0;
        }
        scan_tx(&c, block, tx, &amount, e, waiting);
        if (!ok(&c))
            break;
        waiting->coinbase = i == 0;
        waiting->prefix = NULL;
        if (e != NULL) {
            if (!e->coinbase)
                add_fee(&c, block + tx->offset, e->spent, amount - before,
                        &fees);
            waiting->prefix = emit_tx(&c, e, tx, output_count);
        }
        base_size += tx->base_size;
        witness_tx_count += tx->base_size != tx->size;
        input_count += tx->input_count;
        output_count += tx->output_count;
        /* A block that is refused by now has ids that nobody reads */
        if (++window.count == WINDOW && ok(&c))
            hash_window(&c, e, &tree, &window);
    }
    if (ok(&c) && window.count > 0)
        hash_window(&c, e, &tree, &window);
    if (ok(&c) && e != NULL)
        write_keys(&e->keys);
    if (c.at != c.end)
        refuse(&c, HASKOIN_STORE_SCAN_TRAILING, c.at);
    if (e != NULL && e->undo.at != e->undo.end)
        refuse(&e->undo, HASKOIN_STORE_SCAN_UNDO_TRAILING, e->undo.at);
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
    result->fees = fees;
    result->base_size = base_size;
    result->tx_count = tx_count;
    result->witness_tx_count = witness_tx_count;
    result->input_count = input_count;
    result->output_count = output_count;
    result->spend_count = 0;
    result->funding_count = 0;
    result->history_count = 0;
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

size_t haskoin_store_scan_blocks(
    const uint8_t *data, size_t size,
    const struct haskoin_store_scan_place *places, size_t block_count,
    struct haskoin_store_scan_tx *txs, size_t tx_capacity,
    struct haskoin_store_scan_block *blocks)
{
    size_t refused = 0;
    /* The records of the places so far, tx_capacity at most */
    size_t used = 0;
    for (size_t i = 0; i < block_count; i++) {
        const struct haskoin_store_scan_place *place = &places[i];
        uint32_t status = place_status(place, size);
        size_t first = used;
        if (place->tx_count > tx_capacity - used) {
            /* Nothing fits after this block either: its records would
             * start past the end of the array */
            status = HASKOIN_STORE_SCAN_NO_ROOM;
            used = tx_capacity;
        } else {
            used += place->tx_count;
        }
        if (status == HASKOIN_STORE_SCAN_OK)
            scan_block(data + place->offset, place->size, place->tx_count,
                       txs + first, NULL, 0, &blocks[i]);
        else
            refuse_block(&blocks[i], status, 0);
        refused += blocks[i].status != HASKOIN_STORE_SCAN_OK;
    }
    return refused;
}

/* ---- The scan with records ---- */

void haskoin_store_scan_room(uint32_t block_size,
                               struct haskoin_store_scan_counts *room)
{
    room->txs = block_size / SMALLEST_TX;
    room->spends = block_size / SMALLEST_INPUT;
    room->fundings = block_size / SMALLEST_FUNDING;
    /* A history record is the one of an input */
    room->histories = block_size / SMALLEST_INPUT;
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
           room.fundings <= capacity->fundings - count->fundings &&
           room.histories <= capacity->histories - count->histories;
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
    struct haskoin_store_sha256_range ranges[] = {{previous, HASH},
                                                    {undo, size}};
    haskoin_store_sha256d_ranges(checksum, ranges, 2);
    return memcmp(checksum, undo + size, CHECKSUM_SIZE) == 0;
}

/*
 * The checksums of the undo records, many at once. Each is the double
 * SHA-256 of one long message, about an eighth of the bytes of its
 * block. A processor without the SHA instructions hashes eight messages
 * at once far faster than one (haskoin_store_sha256.h), and one at a time
 * they were a tenth of the scan there. So the scan checks the records of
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
    struct haskoin_store_sha256_message messages[CHECK_AHEAD];
    size_t which[CHECK_AHEAD];
    uint8_t sums[CHECK_AHEAD][CHECKSUM_SIZE];
    size_t count = 0;
    for (size_t i = from; i < job_count && count < CHECK_AHEAD; i++) {
        const struct haskoin_store_scan_job *job = &jobs[i];
        if (checked[i] != UNDO_UNCHECKED || !job->has_undo ||
            job_status(job, block_size, undo_size) != HASKOIN_STORE_SCAN_OK)
            continue;
        messages[count] = (struct haskoin_store_sha256_message){
            {{job->previous, HASH},
             {undo_data + job->undo_offset, job->undo_size}},
            2};
        which[count++] = i;
    }
    if (count == 0)
        return;
    haskoin_store_sha256d_many(sums, messages, count);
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
                     const struct haskoin_store_scan_digests *digests,
                     uint8_t checked,
                     struct haskoin_store_scan_block *result)
{
    /* The sums of the block, until it is accepted */
    uint64_t taken[2 * HASKOIN_STORE_SCAN_DIGEST_RANGES];
    if (digests != NULL)
        memset(taken, 0, 2 * digests->ranges * sizeof taken[0]);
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
                        .height = job->height,
                        .digests = digests,
                        .taken = taken};
    scan_block(block, job->block.size, job->block.tx_count, NULL, &e,
               job->first_tx, result);
    if (result->status == HASKOIN_STORE_SCAN_OK &&
        memcmp(result->merkle_root, job->merkle_root, HASH) != 0)
        refuse_block(result, HASKOIN_STORE_SCAN_ROOT, job->block.size);
    if (result->status != HASKOIN_STORE_SCAN_OK) {
        records->count = before;
        return;
    }
    result->spend_count = (uint32_t)(records->count.spends - before.spends);
    result->funding_count = (uint32_t)(records->count.fundings - before.fundings);
    result->history_count = (uint32_t)(records->count.histories - before.histories);
    if (digests != NULL) {
        /* Each word is a sum of its own, with no carry to another, so that
         * the scans of several threads add to the same sums one word at a
         * time */
        uint32_t range = job->height >> digests->shift;
        if (range < digests->ranges) {
            __atomic_fetch_add(&digests->made[2 * range], e.made[0], __ATOMIC_RELAXED);
            __atomic_fetch_add(&digests->made[2 * range + 1], e.made[1], __ATOMIC_RELAXED);
        }
        for (uint32_t i = 0; i < 2 * digests->ranges; i++)
            if (taken[i] != 0)
                __atomic_fetch_add(&digests->taken[i], taken[i], __ATOMIC_RELAXED);
    }
}

size_t haskoin_store_scan_records(
    const uint8_t *block_data, size_t block_size,
    const uint8_t *undo_data, size_t undo_size,
    const struct haskoin_store_scan_job *jobs, size_t job_count,
    uint32_t kinds,
    struct haskoin_store_scan_records *records,
    struct haskoin_store_scan_block *results)
{
    return haskoin_store_scan_records_digests(block_data, block_size,
                                              undo_data, undo_size, jobs,
                                              job_count, kinds, records, NULL,
                                              NULL, results);
}

size_t haskoin_store_scan_records_digests(
    const uint8_t *block_data, size_t block_size,
    const uint8_t *undo_data, size_t undo_size,
    const struct haskoin_store_scan_job *jobs, size_t job_count,
    uint32_t kinds,
    struct haskoin_store_scan_records *records,
    const struct haskoin_store_scan_digests *digests,
    uint8_t *checked,
    struct haskoin_store_scan_block *results)
{
    if (digests != NULL && digests->ranges > HASKOIN_STORE_SCAN_DIGEST_RANGES)
        digests = NULL;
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
            scan_job(block_data, undo_data, &jobs[i], kinds, records, digests,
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
