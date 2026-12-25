/* SPDX-License-Identifier: Apache-2.0 */
/* libdispatch timers: dispatch_after, a repeating timer source, a semaphore wait with a
   timeout, and dispatch_after on a serial queue while the main thread waits. */
#include <dispatch/dispatch.h>
#include <stdio.h>
#include <unistd.h>

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ dispatch_semaphore_signal(done); });
    long r = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    printf("dispatch_after: %s\n", r == 0 ? "fired" : "timed out");

    __block int ticks = 0;
    dispatch_queue_t q = dispatch_queue_create("timers", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), 100 * NSEC_PER_MSEC, 0);
    dispatch_source_set_event_handler(t, ^{ if (++ticks == 5) dispatch_semaphore_signal(done); });
    dispatch_resume(t);
    r = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    dispatch_source_cancel(t);
    printf("repeating timer: %s\n", r == 0 ? "5 ticks" : "timed out");

    dispatch_time_t t0 = dispatch_time(DISPATCH_TIME_NOW, 0);
    r = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC));
    long ms = (long)((dispatch_time(DISPATCH_TIME_NOW, 0) - t0) / 1000000);
    printf("semaphore timeout: %s, about half a second: %s\n", r ? "timed out" : "signalled", ms >= 450 && ms < 3000 ? "yes" : "no");

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), q, ^{ dispatch_semaphore_signal(done); });
    r = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    printf("dispatch_after on a serial queue: %s\n", r == 0 ? "fired" : "timed out");
    printf("timers done\n");
    return 0;
}
