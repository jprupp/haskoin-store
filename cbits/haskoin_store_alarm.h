#ifndef HASKOIN_STORE_ALARM_H
#define HASKOIN_STORE_ALARM_H

#include <stdint.h>

/* An alarm: a sleep in the system that a ring cuts short
 * (Haskoin.Store.Alarm). NULL if the system has no eventfd to give. */
struct haskoin_alarm;
struct haskoin_alarm *haskoin_alarm_new(void);
/* the finalizer of the alarm: closes its eventfd */
void haskoin_alarm_free(struct haskoin_alarm *a);
/* end the current sleep, or the next one at once */
void haskoin_alarm_ring(struct haskoin_alarm *a);
/* sleep so many microseconds, or until a ring: 1 if rung, 0 if the time
 * ran out, -1 if a signal interrupted it, -2 on another error */
int haskoin_alarm_sleep(struct haskoin_alarm *a, int64_t us);

#endif
