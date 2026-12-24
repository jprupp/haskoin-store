/* Files mapped in memory: see haskoin_store_map.h. */

#include "haskoin_store_map.h"

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

const uint8_t *haskoin_store_map_file(const char *path, size_t size, int fits)
{
    struct stat info;
    void *memory;
    int fd = open(path, O_RDONLY);
    if (fd < 0)
        return NULL;
    if (fstat(fd, &info) != 0 || (uint64_t)info.st_size != size) {
        close(fd);
        return NULL;
    }
    memory = mmap(NULL, size, PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (memory == MAP_FAILED)
        return NULL;
    /* Only advice: see the header for what it costs a file that fits. */
    if (!fits)
        (void)madvise(memory, size, MADV_RANDOM);
    return memory;
}

void haskoin_store_unmap_file(const uint8_t *bytes, size_t size)
{
    munmap((void *)bytes, size);
}
