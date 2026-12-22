#ifndef HASKOIN_STORE_READ_H
#define HASKOIN_STORE_READ_H

#include <stddef.h>
#include <stdint.h>

/* Bytes read from the page cache without waiting, or -1: see the .c file. */
int64_t haskoin_store_cached_read(int fd, void *buffer, size_t size, int64_t at);

#endif
