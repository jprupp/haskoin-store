/*
 * A read of a file that the system's page cache already holds, without
 * waiting for the drive: preadv2 with RWF_NOWAIT (Linux). It is called
 * from Haskell with an unsafe call, which costs no hand-over of the
 * capability to another thread of the system, as a safe call does. When
 * the bytes are not in the cache, or the system cannot read without
 * waiting, it gives -1, and the caller reads with a safe pread, which
 * may wait. Taken from haskoin-indexer (cbits/haskoin_indexer_cached.c).
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stdint.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <unistd.h>

#include "haskoin_store_read.h"

int64_t haskoin_store_cached_read(int fd, void *buffer, size_t size, int64_t at)
{
#if defined(__linux__) && defined(RWF_NOWAIT)
    struct iovec part = {buffer, size};
    for (;;) {
        ssize_t got = preadv2(fd, &part, 1, (off_t)at, RWF_NOWAIT);
        if (got >= 0)
            return got;
        if (errno != EINTR)
            return -1;
    }
#else
    (void)fd;
    (void)buffer;
    (void)size;
    (void)at;
    return -1;
#endif
}
