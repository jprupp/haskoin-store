/*
 * The room on a drive, for haskoin-store: not a kernel, but the one
 * call of the system that the Haskell libraries of the package do not
 * give.
 *
 * Why: the join of the base and recent files of the index writes a
 * second copy of them, 67 GB on mainnet, before it deletes the first.
 * Bitcoin Core stops when its drive has less than 50 MB free, and the
 * index is often on the drive of the node. So the join asks the room
 * first, and does not start without room for its files and a margin
 * (Haskoin.Store.Settled.Follow.Join). A reservation of the room with
 * fallocate alone would fill the drive for a moment when the room is
 * not there.
 *
 * The contract. "path" is a file or a folder of the drive, as a string
 * of C. The call writes in "bytes" the bytes that a program without the
 * rights of the system administrator may still take on its drive: the
 * free blocks of statvfs(3) that are available to it, times the size of
 * a block. It answers 0, or -1 when statvfs fails, with errno set, and
 * then writes nothing.
 *
 * Haskoin.Store.Settled.Build.Drive.freeBytes is the Haskell binding.
 */

#ifndef HASKOIN_STORE_ROOM_H
#define HASKOIN_STORE_ROOM_H

#include <stdint.h>

int haskoin_store_free_bytes(const char *path, uint64_t *bytes);

#endif
