// clock_after_sleep US: what reading the monotonic clock costs straight after a sleep of US microseconds, and again at once
// (counter ticks, medians; x86-64). cc -O2 -o clock_after_sleep clock_after_sleep.c; taskset -c N ./clock_after_sleep 1600
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include <x86intrin.h>
static int cmp(const void *a, const void *b) { unsigned long long x = *(unsigned long long *)a, y = *(unsigned long long *)b; return x < y ? -1 : x > y; }
int main(int argc, char **argv) {
    int us = argc > 1 ? atoi(argv[1]) : 1600, n = 1500;
    unsigned long long *c = malloc(n * 8), *w = malloc(n * 8), *e = malloc(n * 8);
    struct timespec ts; unsigned aux;
    for (int i = 0; i < n; i++) {
        if (us) usleep(us);
        unsigned long long a = __rdtscp(&aux); clock_gettime(CLOCK_MONOTONIC, &ts); unsigned long long b = __rdtscp(&aux);
        c[i] = b - a;
        a = __rdtscp(&aux); clock_gettime(CLOCK_MONOTONIC, &ts); b = __rdtscp(&aux);
        w[i] = b - a;
        a = __rdtscp(&aux); b = __rdtscp(&aux);
        e[i] = b - a;
    }
    qsort(c, n, 8, cmp); qsort(w, n, 8, cmp); qsort(e, n, 8, cmp);
    printf("sleep %d us: first read %llu ticks (p25 %llu, p75 %llu), second %llu, empty bracket %llu\n", us, c[n / 2], c[n / 4], c[3 * n / 4], w[n / 2], e[n / 2]);
    return 0;
}
