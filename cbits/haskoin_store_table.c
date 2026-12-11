/* The table writer of haskoin-store: see haskoin_store_table.h. */

#include "haskoin_store_table.h"
#include "haskoin_store_merge.h"

#include <rocksdb/c.h>
#include <stdlib.h>
#include <string.h>

/* A file that is opened at its first row, so that nothing is created for
 * a bucket or a range with no row. */
struct sink {
    const char *path;
    const struct haskoin_store_table_options *options;
    rocksdb_options_t *rocks;
    rocksdb_envoptions_t *env;
    rocksdb_sstfilewriter_t *writer;
    size_t rows;
    char *error;
};

static void sink_init(struct sink *s, const char *path,
                      const struct haskoin_store_table_options *options)
{
    memset(s, 0, sizeof *s);
    s->path = path;
    s->options = options;
}

/* The options of the file: those that the store gives its family. */
static rocksdb_options_t *family_options(const struct haskoin_store_table_options *o)
{
    rocksdb_options_t *rocks = rocksdb_options_create();
    if (o->bloom || o->partitioned) {
        rocksdb_block_based_table_options_t *table = rocksdb_block_based_options_create();
        if (o->bloom)
            rocksdb_block_based_options_set_filter_policy(table, rocksdb_filterpolicy_create_bloom_full(10));
        if (o->partitioned) {
            rocksdb_block_based_options_set_index_type(
                table, rocksdb_block_based_table_index_type_two_level_index_search);
            rocksdb_block_based_options_set_partition_filters(table, 1);
            rocksdb_block_based_options_set_metadata_block_size(table, 4096);
        }
        /* the factory copies the options and keeps the filter policy */
        rocksdb_options_set_block_based_table_factory(rocks, table);
        rocksdb_block_based_options_destroy(table);
    }
    if (o->prefix_length > 0)
        rocksdb_options_set_prefix_extractor(rocks, rocksdb_slicetransform_create_fixed_prefix(o->prefix_length));
    return rocks;
}

/* Adds a row, opening the file first if it is not. 0, or 1 with the
 * error in the sink. */
static int sink_put(struct sink *s, const uint8_t *key, size_t key_size,
                    const uint8_t *value, size_t value_size)
{
    if (s->error != NULL)
        return 1;
    if (s->writer == NULL) {
        s->rocks = family_options(s->options);
        s->env = rocksdb_envoptions_create();
        s->writer = rocksdb_sstfilewriter_create(s->env, s->rocks);
        rocksdb_sstfilewriter_open(s->writer, s->path, &s->error);
        if (s->error != NULL)
            return 1;
    }
    rocksdb_sstfilewriter_put(s->writer, (const char *)key, key_size,
                              (const char *)value, value_size, &s->error);
    if (s->error != NULL)
        return 1;
    s->rows++;
    return 0;
}

/* Finishes the file, if it was opened, and frees the writer. 0, or 1
 * with the error in "error": the sink's or the one of the finish. */
static int sink_close(struct sink *s, char **error)
{
    if (s->writer != NULL && s->error == NULL)
        rocksdb_sstfilewriter_finish(s->writer, &s->error);
    if (s->writer != NULL)
        rocksdb_sstfilewriter_destroy(s->writer);
    if (s->env != NULL)
        rocksdb_envoptions_destroy(s->env);
    if (s->rocks != NULL)
        rocksdb_options_destroy(s->rocks);
    if (s->error != NULL) {
        *error = s->error;
        return 1;
    }
    return 0;
}

/* An error of this file, in memory that haskoin_store_table_free frees. */
static int fail(char **error, const char *text)
{
    *error = strdup(text);
    return 1;
}

void haskoin_store_table_free(char *error)
{
    /* librocksdb gives its errors from malloc, as strdup does */
    free(error);
}

static void put_be32(uint8_t *at, uint32_t n)
{
    at[0] = (uint8_t)(n >> 24);
    at[1] = (uint8_t)(n >> 16);
    at[2] = (uint8_t)(n >> 8);
    at[3] = (uint8_t)n;
}

static void put_be64(uint8_t *at, uint64_t n)
{
    put_be32(at, (uint32_t)(n >> 32));
    put_be32(at + 4, (uint32_t)n);
}

static uint32_t get_be32(const uint8_t *at)
{
    return (uint32_t)at[0] << 24 | (uint32_t)at[1] << 16 | (uint32_t)at[2] << 8 | at[3];
}

static uint64_t get_be64(const uint8_t *at)
{
    return (uint64_t)get_be32(at) << 32 | get_be32(at + 4);
}

static uint32_t get_le32(const uint8_t *at)
{
    return (uint32_t)at[3] << 24 | (uint32_t)at[2] << 16 | (uint32_t)at[1] << 8 | at[0];
}

/* ---- Rows one by one ---- */

struct haskoin_store_table_writer {
    struct sink sink;
    char *path;
    struct haskoin_store_table_options options;
};

struct haskoin_store_table_writer *haskoin_store_table_open(
    const char *path, const struct haskoin_store_table_options *options)
{
    struct haskoin_store_table_writer *w = malloc(sizeof *w);
    if (w == NULL)
        return NULL;
    w->path = strdup(path);
    w->options = *options;
    if (w->path == NULL) {
        free(w);
        return NULL;
    }
    sink_init(&w->sink, w->path, &w->options);
    return w;
}

int haskoin_store_table_put(struct haskoin_store_table_writer *writer,
                            const uint8_t *key, size_t key_size,
                            const uint8_t *value, size_t value_size)
{
    return sink_put(&writer->sink, key, key_size, value, value_size);
}

int haskoin_store_table_close(struct haskoin_store_table_writer *writer,
                              size_t *rows, char **error)
{
    int status = sink_close(&writer->sink, error);
    *rows = writer->sink.rows;
    free(writer->path);
    free(writer);
    return status;
}

/* ---- The transactions ---- */

int haskoin_store_table_txs(
    const char *path, const struct haskoin_store_table_options *options,
    const uint8_t *records, size_t count,
    size_t *rows, char **error)
{
    struct sink s;
    uint8_t key[33], value[9];
    sink_init(&s, path, options);
    key[0] = 0x02;
    value[0] = 0x01;
    for (size_t i = 0; i < count; i++) {
        const uint8_t *r = records + i * HASKOIN_STORE_TABLE_TX_RECORD;
        /* the same id as the record before: the later transaction, which
         * sorted first, is kept */
        if (i > 0 && memcmp(r, r - HASKOIN_STORE_TABLE_TX_RECORD, 32) == 0)
            continue;
        memcpy(key + 1, r, 32);
        memcpy(value + 1, r + 32, 8);
        if (sink_put(&s, key, sizeof key, value, sizeof value))
            break;
    }
    *rows = s.rows;
    return sink_close(&s, error);
}

/* ---- The addresses ---- */

/* The serialisation of an address of haskoin-core from its compact form:
 * gives its size, or 0 for a tag that no script has. */
static size_t expand_address(const uint8_t *compact, uint8_t *out)
{
    out[0] = compact[0];
    switch (compact[0]) {
    case 0x00:
    case 0x01:
    case 0x02:
        memcpy(out + 1, compact + 1, 20);
        return 21;
    case 0x03:
    case 0x05:
        memcpy(out + 1, compact + 1, 32);
        return 33;
    case 0x04: {
        /* the version, then the length in 8 bytes, then the program */
        size_t length = compact[2];
        if (length < 2 || length > 40)
            return 0;
        out[1] = compact[1];
        memset(out + 2, 0, 7);
        out[9] = (uint8_t)length;
        memcpy(out + 10, compact + 3, length);
        return 10 + length;
    }
    default:
        return 0;
    }
}

/* The balance of an address so far. */
struct balance {
    uint64_t confirmed, utxo, txs, received;
    /* the head: the places of its two newest transactions, 0 for none */
    uint64_t newest, second;
};

static int put_balance(struct sink *s, const uint8_t *address, size_t size,
                       const struct balance *b)
{
    uint8_t key[1 + 64], value[HASKOIN_STORE_BALANCE_SIZE];
    key[0] = 0x04;
    memcpy(key + 1, address, size);
    put_be64(value, b->confirmed);
    put_be64(value + 8, 0);
    put_be64(value + 16, b->utxo);
    put_be64(value + 24, b->txs);
    put_be64(value + 32, b->received);
    put_be64(value + 40, b->newest);
    put_be64(value + 48, b->second);
    return sink_put(s, key, 1 + size, value, sizeof value);
}

static int compare_places(const void *a, const void *b)
{
    return memcmp(a, b, 8);
}

/* The places of the transactions of one address, funding or spending. */
struct places {
    uint8_t *at;
    size_t count, room;
};

static int add_place(struct places *p, const uint8_t *place)
{
    if (p->count == p->room) {
        size_t room = p->room ? 2 * p->room : 1024;
        uint8_t *at = realloc(p->at, room * 8);
        if (at == NULL)
            return 1;
        p->at = at;
        p->room = room;
    }
    memcpy(p->at + 8 * p->count++, place, 8);
    return 0;
}

/* The rows of one address: its transactions in the order of the keys,
 * each once, then its balance. */
static int put_address(struct sink *txs, struct sink *bals, const uint8_t *address, size_t size,
                       struct places *p, struct balance *b)
{
    uint8_t key[1 + 64 + 9];
    qsort(p->at, p->count, 8, compare_places);
    key[0] = 0x05;
    memcpy(key + 1, address, size);
    key[1 + size] = 0x01;
    for (size_t k = 0; k < p->count; k++) {
        if (k > 0 && memcmp(p->at + 8 * k, p->at + 8 * (k - 1), 8) == 0)
            continue;
        memcpy(key + 2 + size, p->at + 8 * k, 8);
        if (sink_put(txs, key, 10 + size, NULL, 0))
            return 1;
        b->txs++;
        /* the places are in the keys complemented, newest first: the
         * first two are the head */
        if (b->txs == 1)
            b->newest = ~get_be64(p->at + 8 * k);
        else if (b->txs == 2)
            b->second = ~get_be64(p->at + 8 * k);
    }
    p->count = 0;
    return put_balance(bals, address, size, b);
}

int haskoin_store_table_addresses(
    const char *addr_tx_path, const struct haskoin_store_table_options *addr_tx_options,
    const char *balance_path, const struct haskoin_store_table_options *balance_options,
    const uint8_t *records, size_t count,
    size_t *rows, size_t *balances, char **error)
{
    static const uint8_t none[8] = {0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff};
    struct sink txs, bals;
    struct balance b = {0, 0, 0, 0, 0, 0};
    struct places places = {NULL, 0, 0};
    uint8_t address[64];
    size_t size = 0;
    int failed = 0, stopped = 0;
    char *closing = NULL;
    sink_init(&txs, addr_tx_path, addr_tx_options);
    sink_init(&bals, balance_path, balance_options);
    for (size_t i = 0; i < count && !failed && !stopped; i++) {
        const uint8_t *r = records + i * HASKOIN_STORE_TABLE_ADDRESS_RECORD;
        const uint8_t *spender = r + HASKOIN_STORE_TABLE_COMPACT + 16;
        uint64_t amount = get_be64(r + HASKOIN_STORE_TABLE_COMPACT + 8);
        if (i == 0 || memcmp(r, r - HASKOIN_STORE_TABLE_ADDRESS_RECORD, HASKOIN_STORE_TABLE_COMPACT) != 0) {
            if (i > 0 && put_address(&txs, &bals, address, size, &places, &b)) {
                stopped = 1;
                break;
            }
            memset(&b, 0, sizeof b);
            size = expand_address(r, address);
            if (size == 0) {
                failed = fail(error, "an address record has a tag that no script has");
                break;
            }
        }
        if (add_place(&places, r + HASKOIN_STORE_TABLE_COMPACT)) {
            failed = fail(error, "no memory for the transactions of an address");
            break;
        }
        b.received += amount;
        if (memcmp(spender, none, 8) == 0) {
            b.confirmed += amount;
            b.utxo++;
        } else if (add_place(&places, spender)) {
            failed = fail(error, "no memory for the transactions of an address");
            break;
        }
    }
    if (count > 0 && !failed && !stopped)
        put_address(&txs, &bals, address, size, &places, &b);
    free(places.at);
    *rows = txs.rows;
    *balances = bals.rows;
    /* both files are closed, whatever failed */
    if (sink_close(&txs, &closing) && !failed) {
        *error = closing;
        failed = 1;
        closing = NULL;
    }
    free(closing);
    closing = NULL;
    if (sink_close(&bals, &closing) && !failed) {
        *error = closing;
        failed = 1;
        closing = NULL;
    }
    free(closing);
    return failed;
}

/* ---- The spenders ---- */

/* The block of a transaction number: the last height whose first
 * transaction is not above it. */
static size_t block_of(const uint64_t *first_txs, size_t heights, uint64_t number)
{
    size_t low = 0, high = heights;
    while (high - low > 1) {
        size_t middle = low + (high - low) / 2;
        if (first_txs[middle] <= number)
            low = middle;
        else
            high = middle;
    }
    return low;
}

int haskoin_store_table_spenders(
    const char *path, const struct haskoin_store_table_options *options,
    const uint8_t *part, uint32_t first_height, size_t block_count,
    const uint64_t *tx_starts, const uint64_t *output_starts,
    const uint8_t *places,
    const uint64_t *chain_first_txs, size_t chain_heights,
    size_t *rows, char **error)
{
    struct sink s;
    uint8_t key[14], value[13];
    int failed = 0;
    sink_init(&s, path, options);
    key[0] = 0x10;
    key[1] = 0x01;
    value[0] = 0x01;
    /* the highest block first, and in a block the last transaction first:
     * the order of the inverted numbers of the keys */
    for (size_t b = block_count; b-- > 0 && !failed;) {
        uint64_t first_tx = tx_starts[b], end_tx = tx_starts[b + 1];
        uint64_t block_outputs = output_starts[b + 1] - output_starts[b];
        put_be32(key + 2, 0xffffffffu - (first_height + (uint32_t)b));
        for (uint64_t t = end_tx; t-- > first_tx && !failed;) {
            uint64_t from = get_le32(places + 8 * t + 4);
            uint64_t to = t + 1 < end_tx ? get_le32(places + 8 * (t + 1) + 4) : block_outputs;
            if (from > to || to > block_outputs) {
                failed = fail(error, "a transaction has its outputs outside its block");
                break;
            }
            put_be32(key + 6, 0xffffffffu - (uint32_t)(t - first_tx));
            for (uint64_t o = from; o < to; o++) {
                const uint8_t *slot = part + 8 * (output_starts[b] + o);
                uint32_t spender = get_le32(slot);
                size_t height;
                if (spender == HASKOIN_STORE_TABLE_NO_SPENDER)
                    continue;
                if (spender >= chain_first_txs[chain_heights]) {
                    failed = fail(error, "a spender has a number past the chain");
                    break;
                }
                height = block_of(chain_first_txs, chain_heights, spender);
                put_be32(key + 10, (uint32_t)(o - from));
                put_be32(value + 1, 0xffffffffu - (uint32_t)height);
                put_be32(value + 5, 0xffffffffu - (uint32_t)(spender - chain_first_txs[height]));
                put_be32(value + 9, get_le32(slot + 4));
                if (sink_put(&s, key, sizeof key, value, sizeof value)) {
                    failed = 1;
                    break;
                }
            }
        }
    }
    *rows = s.rows;
    if (sink_close(&s, error))
        return 1;
    return failed;
}

/* ---- The spread of the fundings ---- */

int haskoin_store_table_spread(
    const uint8_t *fundings, size_t count,
    const uint8_t *part, uint64_t part_first, uint64_t part_outputs,
    const uint64_t *first_outputs, size_t heights,
    const uint64_t *chain_first_txs, size_t chain_heights,
    const uint8_t *dropped, size_t dropped_count,
    uint32_t buckets, uint8_t *out, uint64_t *bucket_counts, char **error)
{
    uint64_t *next;
    if (buckets == 0)
        return fail(error, "no bucket to spread the fundings to");
    next = calloc(buckets, sizeof *next);
    if (next == NULL)
        return fail(error, "no memory to spread the fundings");
    memset(bucket_counts, 0, buckets * sizeof *bucket_counts);
    for (size_t i = 0; i < count; i++)
        bucket_counts[(uint64_t)get_be32(fundings + i * HASKOIN_STORE_TABLE_ADDRESS_RECORD) * buckets >> 32]++;
    for (uint32_t k = 1; k < buckets; k++)
        next[k] = next[k - 1] + bucket_counts[k - 1];
    for (size_t i = 0; i < count; i++) {
        const uint8_t *f = fundings + i * HASKOIN_STORE_TABLE_ADDRESS_RECORD;
        const uint8_t *place = f + 4 + HASKOIN_STORE_TABLE_COMPACT;
        uint32_t bucket = (uint32_t)((uint64_t)get_be32(f) * buckets >> 32);
        uint32_t height = 0xffffffffu - get_be32(place);
        uint8_t *o;
        uint64_t n;
        uint32_t spender;
        if (dropped_count > 0 && bsearch(place, dropped, dropped_count, 8, compare_places) != NULL) {
            bucket_counts[bucket]--;
            continue;
        }
        if (height >= heights) {
            free(next);
            return fail(error, "a funding has a height past the chain");
        }
        n = first_outputs[height] + get_be32(place + 16);
        if (n < part_first || n - part_first >= part_outputs) {
            free(next);
            return fail(error, "a funding is outside the part of the join that was given");
        }
        o = out + next[bucket]++ * HASKOIN_STORE_TABLE_ADDRESS_RECORD;
        /* the compact address, the place and the amount, as they are */
        memcpy(o, f + 4, HASKOIN_STORE_TABLE_COMPACT + 16);
        spender = get_le32(part + 8 * (n - part_first));
        if (spender == HASKOIN_STORE_TABLE_NO_SPENDER) {
            memset(o + HASKOIN_STORE_TABLE_COMPACT + 16, 0xff, 8);
        } else if (spender >= chain_first_txs[chain_heights]) {
            free(next);
            return fail(error, "a spender is past the transactions of the chain");
        } else {
            size_t h = block_of(chain_first_txs, chain_heights, spender);
            put_be32(o + HASKOIN_STORE_TABLE_COMPACT + 16, 0xffffffffu - (uint32_t)h);
            put_be32(o + HASKOIN_STORE_TABLE_COMPACT + 20,
                     0xffffffffu - (uint32_t)(spender - chain_first_txs[h]));
        }
    }
    free(next);
    return 0;
}
