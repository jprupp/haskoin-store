/*
 * The room on a drive. haskoin_store_room.h says why and how to use it.
 */

#include <sys/statvfs.h>

#include "haskoin_store_room.h"

int haskoin_store_free_bytes(const char *path, uint64_t *bytes)
{
    struct statvfs drive;
    if (statvfs(path, &drive) != 0)
        return -1;
    *bytes = (uint64_t)drive.f_bavail * (uint64_t)drive.f_frsize;
    return 0;
}
