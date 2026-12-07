/*
 * The alarm of Haskoin.Store.Alarm: a sleep in the system, outside of GHC's
 * timer manager, that another thread can cut short. It is an eventfd: a
 * ring writes to it, and a sleep is a poll of it with a time limit, which
 * the ring ends at once. A ring that comes before the sleep leaves the
 * eventfd readable, and the sleep that follows returns at once: no ring is
 * lost between a thread's decision to sleep and its sleep.
 */
#include <errno.h>
#include <poll.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/eventfd.h>
#include <unistd.h>

#include "haskoin_store_alarm.h"

struct haskoin_alarm {
    int fd;
};

struct haskoin_alarm *haskoin_alarm_new(void)
{
    struct haskoin_alarm *a = malloc(sizeof *a);
    if (a == NULL)
        return NULL;
    a->fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    if (a->fd < 0) {
        free(a);
        return NULL;
    }
    return a;
}

void haskoin_alarm_free(struct haskoin_alarm *a)
{
    close(a->fd);
    free(a);
}

void haskoin_alarm_ring(struct haskoin_alarm *a)
{
    uint64_t one = 1;
    /* the counter only grows: a write fails only when it is about to
     * overflow, and then the alarm has been rung anyway */
    ssize_t r = write(a->fd, &one, sizeof one);
    (void)r;
}

int haskoin_alarm_sleep(struct haskoin_alarm *a, int64_t us)
{
    struct pollfd p = {.fd = a->fd, .events = POLLIN, .revents = 0};
    /* rounded up to a millisecond, so as never to wake before the time */
    int64_t ms = (us + 999) / 1000;
    if (ms < 0)
        ms = 0;
    if (ms > 2000000000)
        ms = 2000000000;
    int r = poll(&p, 1, (int)ms);
    if (r < 0)
        return errno == EINTR ? -1 : -2;
    if (r == 0)
        return 0;
    uint64_t count;
    ssize_t n = read(a->fd, &count, sizeof count);
    (void)n;
    return 1;
}
