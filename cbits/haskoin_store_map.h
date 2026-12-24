/*
 * Files mapped in memory, for reads at random places.
 * Haskoin.Store.Bootstrap.Rows is the Haskell binding.
 */

#ifndef HASKOIN_STORE_MAP_H
#define HASKOIN_STORE_MAP_H

#include <stddef.h>
#include <stdint.h>

/* Maps a file of exactly "size" bytes (more than 0) read only. Gives the
 * bytes, or NULL when the file cannot be opened, is not that size or cannot
 * be mapped. The pages belong to the page cache: the system can reclaim
 * them, and they are not counted in the memory of the process.
 *
 * "fits" says whether the page cache can hold the whole file (1) or not (0).
 * If not, a page that is missing is read alone. If so, the pages around it
 * are read too, and the system keeps the pages that are used: it counts no
 * use of the pages of a map that is advised as read at random, and drops
 * them first, even when there is room for all. */
const uint8_t *haskoin_store_map_file(const char *path, size_t size, int fits);

/* Unmaps what haskoin_store_map_file gave. */
void haskoin_store_unmap_file(const uint8_t *bytes, size_t size);

#endif
