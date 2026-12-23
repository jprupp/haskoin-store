/* The JSON of the transactions of a history: see haskoin_store_refs.h. */

#include "haskoin_store_refs.h"

#include <string.h>

/* The two digits of each byte. */
static const char hex_pairs[] =
    "000102030405060708090a0b0c0d0e0f"
    "101112131415161718191a1b1c1d1e1f"
    "202122232425262728292a2b2c2d2e2f"
    "303132333435363738393a3b3c3d3e3f"
    "404142434445464748494a4b4c4d4e4f"
    "505152535455565758595a5b5c5d5e5f"
    "606162636465666768696a6b6c6d6e6f"
    "707172737475767778797a7b7c7d7e7f"
    "808182838485868788898a8b8c8d8e8f"
    "909192939495969798999a9b9c9d9e9f"
    "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf"
    "b0b1b2b3b4b5b6b7b8b9babbbcbdbebf"
    "c0c1c2c3c4c5c6c7c8c9cacbcccdcecf"
    "d0d1d2d3d4d5d6d7d8d9dadbdcdddedf"
    "e0e1e2e3e4e5e6e7e8e9eaebecedeeef"
    "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff";

static uint8_t *put_text(uint8_t *at, const char *text, size_t length)
{
    memcpy(at, text, length);
    return at + length;
}

#define PUT(at, text) put_text(at, text, sizeof(text) - 1)

static uint8_t *put_decimal(uint8_t *at, uint32_t n)
{
    uint8_t digits[10];
    size_t start = sizeof digits;
    do {
        digits[--start] = (uint8_t)('0' + n % 10);
        n /= 10;
    } while (n != 0);
    memcpy(at, digits + start, sizeof digits - start);
    return at + (sizeof digits - start);
}

size_t haskoin_store_ref_json(const uint8_t *id, uint32_t height, uint32_t position, uint8_t *out)
{
    uint8_t *at = PUT(out, "{\"txid\":\"");
    for (int i = 31; i >= 0; i--, at += 2)
        memcpy(at, hex_pairs + 2 * id[i], 2);
    at = PUT(at, "\",\"block\":{\"height\":");
    at = put_decimal(at, height);
    at = PUT(at, ",\"position\":");
    at = put_decimal(at, position);
    at = PUT(at, "}}");
    return (size_t)(at - out);
}
