/* SPDX-License-Identifier: Apache-2.0 */
/* A small Intel program for hpv1-x86: C library, files, memory, time. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <mach/mach_time.h>

int main(int argc, char **argv)
{
    printf("hello from Intel code, %d argument(s), first %s\n", argc, argv[0]);
    char *big = malloc(64 << 20);
    memset(big, 7, 64 << 20);
    long sum = 0;
    for (int i = 0; i < (64 << 20); i += 4096) sum += big[i];
    free(big);
    printf("malloc 64 MB: sum %ld\n", sum);
    FILE *f = fopen("/etc/hosts", "r");
    char line[256];
    int n = 0;
    while (f && fgets(line, sizeof line, f)) n++;
    if (f) fclose(f);
    printf("/etc/hosts: %d lines\n", n);
    uint64_t t0 = mach_absolute_time();
    time_t now = time(NULL);
    printf("time: %s", ctime(&now));
    printf("mach_absolute_time step: %llu\n", (unsigned long long)(mach_absolute_time() - t0));
    printf("HOME=%s\n", getenv("HOME"));
    return 3;
}
