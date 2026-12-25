/* SPDX-License-Identifier: Apache-2.0 */
/* Threads that end: create, join, create again, then carry on in the main thread. */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static void *work(void *arg)
{
    long n = (long)arg, sum = 0;
    for (long i = 0; i < 100000 * n; i++) sum += i % 7;
    return (void *)sum;
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    for (long round = 1; round <= 3; round++) {
        pthread_t t[4];
        for (long i = 0; i < 4; i++) pthread_create(&t[i], NULL, work, (void *)(i + 1));
        long total = 0;
        for (int i = 0; i < 4; i++) { void *r; pthread_join(t[i], &r); total += (long)r; }
        printf("round %ld: %ld\n", round, total);
    }
    char *p = malloc(1 << 20);
    p[0] = 1;
    free(p);
    printf("threads done\n");
    return 0;
}
