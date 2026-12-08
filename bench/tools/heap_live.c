/* What a server's live heap blocks are, by size: for finding what a held
 * connection keeps (bench/README.md, "What a held connection keeps").
 * Development only; its counters and table slow every allocation, so time
 * nothing with it loaded, and its table (256 MiB of address space, touched as
 * blocks come) is in the process's memory: read the container's figure from a
 * run without it.
 *
 *   gcc -O2 -shared -fPIC -o heap_live.so heap_live.c -lpthread -ldl
 *   LD_PRELOAD=heap_live.so MHIST=/path/prefix server ...
 *
 * Every two seconds the process writes PREFIX.PID (the blocks live now) and,
 * when live bytes are at their highest so far, PREFIX.PID.peak. Linux only.
 *
 *   SIZE LIVE BYTES EVER     glibc's blocks (AWS-LC's allocations): the usable
 *                            size (the request rounded up to 16n+8), blocks
 *                            live, their bytes, blocks ever allocated
 *   K SIZE LIVE BYTES EVER   the Mojo runtime's (KGEN_CompilerRT_AlignedAlloc,
 *                            a TCMalloc of its own): the size asked for, in
 *                            steps of 8 bytes
 *   A ALIGNMENT COUNT        the alignments asked of the runtime's
 *
 * Sizes are exact up to 64 KiB and by power of two above. A size with as many
 * live blocks as there are connections is something each connection holds.
 * The snapshot is not taken under a lock: a line can be a block or two off
 * while the server runs. bench/tools/alloc_census.c counts allocations a
 * request (and where they come from); this one says what stays.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <malloc.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern void *__libc_malloc(size_t);
extern void __libc_free(void *);
extern void *__libc_calloc(size_t, size_t);
extern void *__libc_realloc(void *, size_t);
extern void *__libc_memalign(size_t, size_t);

#define EXACT 4096 /* buckets of 16 bytes up to 64 KiB */
#define NB (EXACT + 48)
static _Atomic long live[NB], ever[NB], live_bytes[NB];
static _Atomic long total_bytes;

static int bucket(size_t n) {
    if (n < (size_t)EXACT * 16) return (int)(n / 16);
    int b = 0;
    while (n >>= 1) b++;
    return EXACT + b - 16;
}

static void add(void *p) {
    if (!p) return;
    size_t n = malloc_usable_size(p);
    int b = bucket(n);
    atomic_fetch_add_explicit(&live[b], 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&ever[b], 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&live_bytes[b], (long)n, memory_order_relaxed);
    atomic_fetch_add_explicit(&total_bytes, (long)n, memory_order_relaxed);
}

static void sub(void *p) {
    if (!p) return;
    size_t n = malloc_usable_size(p);
    int b = bucket(n);
    atomic_fetch_sub_explicit(&live[b], 1, memory_order_relaxed);
    atomic_fetch_sub_explicit(&live_bytes[b], (long)n, memory_order_relaxed);
    atomic_fetch_sub_explicit(&total_bytes, (long)n, memory_order_relaxed);
}

void *malloc(size_t n) { void *p = __libc_malloc(n); add(p); return p; }
void free(void *p) { sub(p); __libc_free(p); }
void *calloc(size_t a, size_t b) { void *p = __libc_calloc(a, b); add(p); return p; }
void *realloc(void *o, size_t n) {
    sub(o);
    void *p = __libc_realloc(o, n);
    if (p) add(p); else if (n) add(o);
    return p;
}
void *memalign(size_t a, size_t n) { void *p = __libc_memalign(a, n); add(p); return p; }
void *aligned_alloc(size_t a, size_t n) { void *p = __libc_memalign(a, n); add(p); return p; }
int posix_memalign(void **out, size_t a, size_t n) {
    void *p = __libc_memalign(a, n);
    if (!p) return ENOMEM;
    add(p);
    *out = p;
    return 0;
}

// Mojo's allocator. Its free has no size, so each live block's is kept in a table.
#include <dlfcn.h>
#include <sys/types.h>
#define KEXACT 8192 /* buckets of 8 bytes up to 64 KiB */
#define KNB (KEXACT + 48)
static _Atomic long klive[KNB], kever[KNB], klive_bytes[KNB], ktotal, kalign[32];
#define SLOTS (1UL << 24)
static struct slot { _Atomic unsigned long key; unsigned long size; } table[SLOTS];
static void *(*real_alloc)(ssize_t, ssize_t);
static void (*real_free)(void *);

static int kbucket(size_t n) {
    if (n < (size_t)KEXACT * 8) return (int)((n + 7) / 8);
    int b = 0;
    while (n >>= 1) b++;
    return KEXACT + b - 16;
}
static unsigned long hash(unsigned long p) { p >>= 3; p *= 0x9E3779B97F4A7C15UL; return p >> 40; }

void *KGEN_CompilerRT_AlignedAlloc(ssize_t alignment, ssize_t size) {
    if (!real_alloc) real_alloc = dlsym(RTLD_NEXT, "KGEN_CompilerRT_AlignedAlloc");
    void *p = real_alloc(alignment, size);
    if (!p) return p;
    int b = kbucket((size_t)size), a = 0;
    for (ssize_t x = alignment; x > 1; x >>= 1) a++;
    atomic_fetch_add_explicit(&kalign[alignment <= 0 ? 31 : a], 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&klive[b], 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&kever[b], 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&klive_bytes[b], size, memory_order_relaxed);
    atomic_fetch_add_explicit(&ktotal, size, memory_order_relaxed);
    for (unsigned long i = hash((unsigned long)p);; i = (i + 1) & (SLOTS - 1)) {
        unsigned long k = atomic_load_explicit(&table[i].key, memory_order_relaxed);
        if (k > 1) continue;
        if (atomic_compare_exchange_strong(&table[i].key, &k, 2)) {  /* 2: being filled */
            table[i].size = (unsigned long)size;
            atomic_store(&table[i].key, (unsigned long)p);
            break;
        }
    }
    return p;
}

void KGEN_CompilerRT_AlignedFree(void *p) {
    if (!real_free) real_free = dlsym(RTLD_NEXT, "KGEN_CompilerRT_AlignedFree");
    if (p) {
        for (unsigned long i = hash((unsigned long)p), n = 0; n < SLOTS; i = (i + 1) & (SLOTS - 1), n++) {
            unsigned long k = atomic_load(&table[i].key);
            if (k == 0) break;  /* not one of ours (allocated before the shim was reached) */
            if (k != (unsigned long)p) continue;
            long size = (long)table[i].size;
            atomic_store(&table[i].key, 1);  /* a tombstone, reused by the next insertion */
            int b = kbucket((size_t)size);
            atomic_fetch_sub_explicit(&klive[b], 1, memory_order_relaxed);
            atomic_fetch_sub_explicit(&klive_bytes[b], size, memory_order_relaxed);
            atomic_fetch_sub_explicit(&ktotal, size, memory_order_relaxed);
            break;
        }
    }
    real_free(p);
}

static void dump(const char *path) {
    char tmp[600];
    snprintf(tmp, sizeof tmp, "%s.tmp", path);
    FILE *f = fopen(tmp, "w");
    if (!f) return;
    fprintf(f, "# total live bytes %ld\n", atomic_load(&total_bytes));
    for (int b = 0; b < NB; b++) {
        long l = atomic_load(&live[b]), e = atomic_load(&ever[b]);
        if (!e) continue;
        if (b < EXACT)
            fprintf(f, "%d %ld %ld %ld\n", b * 16 + 8, l, atomic_load(&live_bytes[b]), e);
        else
            fprintf(f, ">=%ld %ld %ld %ld\n", 1L << (b - EXACT + 16), l, atomic_load(&live_bytes[b]), e);
    }
    fprintf(f, "# K total live bytes asked for %ld\n", atomic_load(&ktotal));
    for (int b = 0; b < KNB; b++) {
        long l = atomic_load(&klive[b]), e = atomic_load(&kever[b]);
        if (!e) continue;
        if (b < KEXACT)
            fprintf(f, "K %d %ld %ld %ld\n", b * 8, l, atomic_load(&klive_bytes[b]), e);
        else
            fprintf(f, "K >=%ld %ld %ld %ld\n", 1L << (b - KEXACT + 16), l, atomic_load(&klive_bytes[b]), e);
    }
    for (int a = 0; a < 32; a++)
        if (atomic_load(&kalign[a])) fprintf(f, "A %ld %ld\n", a == 31 ? 0L : 1L << a, atomic_load(&kalign[a]));
    fclose(f);
    rename(tmp, path);
}

static void *writer(void *arg) {
    const char *prefix = arg;
    char now[512], peak[520];
    snprintf(now, sizeof now, "%s.%d", prefix, (int)getpid());
    snprintf(peak, sizeof peak, "%s.peak", now);
    long best = 0;
    for (;;) {
        sleep(2);
        dump(now);
        long t = atomic_load(&total_bytes) + atomic_load(&ktotal);
        if (t > best) { best = t; dump(peak); }
    }
    return 0;
}

__attribute__((constructor)) static void start(void) {
    const char *prefix = getenv("MHIST");
    if (!prefix || !*prefix) return;
    pthread_t t;
    pthread_create(&t, 0, writer, strdup(prefix));
}
