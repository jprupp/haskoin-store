/* A copy of a file that shares its blocks where it can.
 * haskoin_store_copy.h says why and how to use it. */

#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#ifdef __linux__
#include <linux/fs.h>
#endif

#include "haskoin_store_copy.h"

/* Copies what is left of "in" to "out" with read and write. */
static int copy_bytes(int in, int out)
{
    static _Thread_local char buffer[1 << 20];
    for (;;) {
        ssize_t got = read(in, buffer, sizeof buffer);
        if (got == 0)
            return 0;
        if (got < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        for (ssize_t done = 0; done < got;) {
            ssize_t put = write(out, buffer + done, (size_t)(got - done));
            if (put < 0) {
                if (errno == EINTR)
                    continue;
                return -1;
            }
            done += put;
        }
    }
}

/* Copies "in" to "out" in the kernel. Gives 0 when all of it is copied,
 * and 1 when the kernel cannot do it for these files and nothing, or only
 * a part, was copied: the caller then copies the rest by hand, from where
 * both descriptors stand. */
static int copy_in_kernel(int in, int out)
{
#ifdef __linux__
    for (;;) {
        ssize_t got = copy_file_range(in, NULL, out, NULL, 1 << 30, 0);
        if (got == 0)
            return 0;
        if (got < 0)
            return errno == EINTR ? -1 : 1;
    }
#else
    (void)in;
    (void)out;
    return 1;
#endif
}

int haskoin_store_copy_file(const char *source, const char *target, int sync)
{
    int shared = 0, failed = 0, saved;
    int in = open(source, O_RDONLY | O_CLOEXEC);
    if (in < 0)
        return -1;
    int out = open(target, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (out < 0) {
        saved = errno;
        close(in);
        errno = saved;
        return -1;
    }
#ifdef FICLONE
    shared = ioctl(out, FICLONE, in) == 0;
#endif
    if (!shared) {
        int kernel;
        do {
            kernel = copy_in_kernel(in, out);
        } while (kernel < 0);
        if (kernel == 1)
            failed = copy_bytes(in, out) != 0;
    }
    if (!failed && sync)
        failed = fsync(out) != 0;
    saved = errno;
    close(in);
    if (close(out) != 0 && !failed) {
        failed = 1;
        saved = errno;
    }
    if (failed) {
        unlink(target);
        errno = saved;
        return -1;
    }
    return shared;
}
