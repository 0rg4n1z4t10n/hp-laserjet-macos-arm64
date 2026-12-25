/* SPDX-License-Identifier: Apache-2.0 */
/* Signals for Intel handlers: one the program sends itself, one that interrupts a read,
   and one that interrupts a read the handler asks to restart (SA_RESTART). */
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static volatile sig_atomic_t usr1, from_self, alrm;
static volatile double fp = 1.25;

static void on_usr1(int s, siginfo_t *si, void *uc)
{
    (void)uc;
    usr1 = s;
    from_self = si->si_pid == getpid();
    fp = fp * 3.0;          /* the handler's own floating point must not leak into the program */
    double scratch = 7.0;
    fp = fp + scratch - 7.0;
}

static void on_alrm(int s) { (void)s; alrm++; }

static int fds[2];
static void *writer(void *arg) { (void)arg; sleep(3); write(fds[1], "x", 1); return NULL; }

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_usr1;
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGUSR1, &sa, NULL);
    double before = 2.5;
    kill(getpid(), SIGUSR1);
    for (volatile int i = 0; i < 1000000 && !usr1; i++) {}
    printf("usr1: %d, from itself: %d, fp %.2f, own fp %.2f\n", usr1, from_self, fp, before);

    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_alrm;
    sigaction(SIGALRM, &sa, NULL);
    pipe(fds);
    char c;
    alarm(1);
    ssize_t n = read(fds[0], &c, 1);
    printf("interrupted read: %zd, EINTR: %d, alarms: %d\n", n, n < 0 && errno == EINTR, alrm);

    sa.sa_flags = SA_RESTART;
    sigaction(SIGALRM, &sa, NULL);
    pthread_t t;
    pthread_create(&t, NULL, writer, NULL);
    alarm(1);
    n = read(fds[0], &c, 1);
    printf("restarted read: %zd, byte %c, alarms: %d\n", n, n == 1 ? c : '-', alrm);
    pthread_join(t, NULL);
    printf("signals done\n");
    return 0;
}
