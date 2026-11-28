/* Allocation census (bench/alloc_census.py): counts the server's heap
 * allocations, preloaded into it (DYLD_INSERT_LIBRARIES, LD_PRELOAD).
 * Development only, never linked into a server; the atomic counters slow
 * every allocation, so don't time anything with it loaded.
 *
 * Two families, counted apart:
 *   kgen   KGEN_CompilerRT_AlignedAlloc/Free, the Mojo runtime's (every
 *          List, String, ByteBuf and alloc[] in Mojo code);
 *   libc   malloc, calloc, realloc, posix_memalign, aligned_alloc and free,
 *          macOS only (AWS-LC and the system libraries; the kgen calls
 *          don't show up here).
 * SIGUSR2 writes a snapshot, one JSON line appended to $ALLOC_CENSUS_REPORT,
 * so the script can take the difference across N requests in one process,
 * the connection's setup excluded. With ALLOC_CENSUS_TRACE=N set, every
 * kgen allocation of N bytes or more after the first snapshot prints its
 * stack to stderr: where the remaining ones come from (ALLOC_CENSUS_TRACE_MAX
 * bounds the sizes, ALLOC_CENSUS_TRACE_EVERY=K prints one in K). Requested
 * sizes are counted, not what the allocator rounds them to.
 *
 * ALLOC_CENSUS_LIVE=1 (Linux) also keeps every live kgen allocation's size in
 * a table, and each snapshot then adds what's live by size class (powers of
 * two): where memory sits under load. A lock serializes the table: find
 * memory with it, never time anything.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <execinfo.h>
#include <fcntl.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <unwind.h>

static _Atomic uint64_t kgen_calls, kgen_bytes, kgen_frees, libc_calls, libc_bytes, libc_frees;
static _Atomic uint64_t kgen_small, kgen_mid, kgen_large; /* <= 256, <= 4096, more */

static _Atomic int tracing;
static size_t trace_min = (size_t)-1, trace_max = (size_t)-1;
static uint64_t trace_every = 1;
static _Atomic uint64_t trace_seen;
static _Thread_local int in_trace;

/* Live allocations (ALLOC_CENSUS_LIVE): address -> size, open addressing. */
#define LIVE_SLOTS (1u << 22)
#define LIVE_CLASSES 48
static int live_on;
static atomic_flag live_lock = ATOMIC_FLAG_INIT;
static uintptr_t *live_key;
static size_t *live_size;
static uint64_t live_count[LIVE_CLASSES], live_bytes[LIVE_CLASSES];
static int size_class(size_t n) {
    int c = 0;
    while (c < LIVE_CLASSES - 1 && ((size_t)1 << c) < n) c++;
    return c;
}
static void live_add(void *p, size_t n) {
    if (!live_on || !p) return;
    while (atomic_flag_test_and_set_explicit(&live_lock, memory_order_acquire)) {}
    size_t i = ((uintptr_t)p >> 4) & (LIVE_SLOTS - 1);
    while (live_key[i] != 0 && live_key[i] != (uintptr_t)p) i = (i + 1) & (LIVE_SLOTS - 1);
    live_key[i] = (uintptr_t)p;
    live_size[i] = n;
    int c = size_class(n);
    live_count[c] += 1;
    live_bytes[c] += n;
    atomic_flag_clear_explicit(&live_lock, memory_order_release);
}
static void live_remove(void *p) {
    if (!live_on || !p) return;
    while (atomic_flag_test_and_set_explicit(&live_lock, memory_order_acquire)) {}
    size_t i = ((uintptr_t)p >> 4) & (LIVE_SLOTS - 1);
    while (live_key[i] != 0 && live_key[i] != (uintptr_t)p) i = (i + 1) & (LIVE_SLOTS - 1);
    if (live_key[i] == (uintptr_t)p) {
        int c = size_class(live_size[i]);
        live_count[c] -= 1;
        live_bytes[c] -= live_size[i];
        /* Backward-shift deletion keeps every probe chain unbroken. */
        size_t j = i;
        for (;;) {
            j = (j + 1) & (LIVE_SLOTS - 1);
            if (live_key[j] == 0) break;
            size_t home = (live_key[j] >> 4) & (LIVE_SLOTS - 1);
            if ((j > i && (home <= i || home > j)) || (j < i && (home <= i && home > j))) {
                live_key[i] = live_key[j];
                live_size[i] = live_size[j];
                i = j;
            }
        }
        live_key[i] = 0;
    }
    atomic_flag_clear_explicit(&live_lock, memory_order_release);
}

struct walk {
    void **frames;
    int n, max;
};
static _Unwind_Reason_Code walk_step(struct _Unwind_Context *ctx, void *arg) {
    struct walk *w = arg;
    if (w->n >= w->max) return _URC_END_OF_STACK;
    w->frames[w->n++] = (void *)_Unwind_GetIP(ctx);
    return _URC_NO_REASON;
}

static void kgen_trace(size_t size) {
    if (!atomic_load_explicit(&tracing, memory_order_relaxed) || size < trace_min || size > trace_max || in_trace) return;
    if (atomic_fetch_add_explicit(&trace_seen, 1, memory_order_relaxed) % trace_every != 0) return;
    in_trace = 1;
    char line[64];
    int n = snprintf(line, sizeof line, "== alloc_census: %zu bytes\n", size);
    ssize_t w = write(2, line, (size_t)n);
    (void)w;
    /* The unwind tables, not frame pointers: backtrace() loses the callers
     * of code running in Mojo's coroutine frames. */
    void *frames[24];
    struct walk wk = {frames, 0, 24};
    _Unwind_Backtrace(walk_step, &wk);
    backtrace_symbols_fd(frames, wk.n, 2);
    in_trace = 0;
}

static void kgen_record(size_t size) {
    kgen_trace(size);
    atomic_fetch_add_explicit(&kgen_calls, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&kgen_bytes, size, memory_order_relaxed);
    atomic_fetch_add_explicit(size <= 256 ? &kgen_small : size <= 4096 ? &kgen_mid : &kgen_large, 1,
                              memory_order_relaxed);
}
static void libc_record(size_t size) {
    atomic_fetch_add_explicit(&libc_calls, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&libc_bytes, size, memory_order_relaxed);
}
static void libc_freed(void *p) {
    if (p) atomic_fetch_add_explicit(&libc_frees, 1, memory_order_relaxed);
}

static void snapshot(int sig) {
    (void)sig;
    const char *path = getenv("ALLOC_CENSUS_REPORT");
    if (!path) return;
    char line[512];
    int n = snprintf(line, sizeof line,
                     "{\"kgen_calls\":%llu,\"kgen_bytes\":%llu,\"kgen_frees\":%llu,"
                     "\"kgen_small\":%llu,\"kgen_mid\":%llu,\"kgen_large\":%llu,"
                     "\"libc_calls\":%llu,\"libc_bytes\":%llu,\"libc_frees\":%llu}\n",
                     (unsigned long long)kgen_calls, (unsigned long long)kgen_bytes,
                     (unsigned long long)kgen_frees, (unsigned long long)kgen_small,
                     (unsigned long long)kgen_mid, (unsigned long long)kgen_large,
                     (unsigned long long)libc_calls, (unsigned long long)libc_bytes,
                     (unsigned long long)libc_frees);
    atomic_store(&tracing, 1);
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    ssize_t w = write(fd, line, (size_t)n);
    (void)w;
    if (live_on) {
        /* What's live, by size class: {"live": [[up to, count, bytes], ...]}. */
        char big[4096];
        int m = snprintf(big, sizeof big, "{\"live\":[");
        int first = 1;
        for (int c = 0; c < LIVE_CLASSES && m < (int)sizeof big - 80; c++) {
            if (live_bytes[c] == 0) continue;
            m += snprintf(big + m, sizeof big - (size_t)m, "%s[%llu,%llu,%llu]", first ? "" : ",",
                          (unsigned long long)((size_t)1 << c), (unsigned long long)live_count[c],
                          (unsigned long long)live_bytes[c]);
            first = 0;
        }
        m += snprintf(big + m, sizeof big - (size_t)m, "]}\n");
        w = write(fd, big, (size_t)m);
    }
    close(fd);
}

__attribute__((constructor)) static void install(void) {
    const char *t = getenv("ALLOC_CENSUS_TRACE");
    if (t && *t) trace_min = (size_t)strtoull(t, NULL, 10);
    const char *tm = getenv("ALLOC_CENSUS_TRACE_MAX");
    if (tm && *tm) trace_max = (size_t)strtoull(tm, NULL, 10);
    const char *te = getenv("ALLOC_CENSUS_TRACE_EVERY");
    if (te && *te && strtoull(te, NULL, 10) > 0) trace_every = strtoull(te, NULL, 10);
    const char *lv = getenv("ALLOC_CENSUS_LIVE");
    if (lv && *lv == '1') {
        live_key = calloc(LIVE_SLOTS, sizeof *live_key);
        live_size = calloc(LIVE_SLOTS, sizeof *live_size);
        live_on = live_key != NULL && live_size != NULL;
    }
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = snapshot;
    sa.sa_flags = SA_RESTART;
    sigaction(SIGUSR2, &sa, NULL);
}

#ifdef __APPLE__
extern void *KGEN_CompilerRT_AlignedAlloc(size_t alignment, size_t size);
extern void KGEN_CompilerRT_AlignedFree(void *pointer);
static void *census_kgen_alloc(size_t alignment, size_t size) {
    kgen_record(size);
    return KGEN_CompilerRT_AlignedAlloc(alignment, size);
}
static void census_kgen_free(void *p) {
    atomic_fetch_add_explicit(&kgen_frees, 1, memory_order_relaxed);
    KGEN_CompilerRT_AlignedFree(p);
}
static void *census_malloc(size_t n) { libc_record(n); return malloc(n); }
static void *census_calloc(size_t k, size_t n) { libc_record(k * n); return calloc(k, n); }
static void *census_realloc(void *p, size_t n) { libc_record(n); return realloc(p, n); }
static int census_posix_memalign(void **out, size_t a, size_t n) { libc_record(n); return posix_memalign(out, a, n); }
static void *census_aligned_alloc(size_t a, size_t n) { libc_record(n); return aligned_alloc(a, n); }
static void census_free(void *p) { libc_freed(p); free(p); }

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void *replacement, *original;
} hooks[] = {
    {(const void *)census_kgen_alloc, (const void *)KGEN_CompilerRT_AlignedAlloc},
    {(const void *)census_kgen_free, (const void *)KGEN_CompilerRT_AlignedFree},
    {(const void *)census_malloc, (const void *)malloc},
    {(const void *)census_calloc, (const void *)calloc},
    {(const void *)census_realloc, (const void *)realloc},
    {(const void *)census_posix_memalign, (const void *)posix_memalign},
    {(const void *)census_aligned_alloc, (const void *)aligned_alloc},
    {(const void *)census_free, (const void *)free},
};
#else
/* Linux: the Mojo runtime's two symbols only (glibc's malloc is left alone:
 * dlsym itself allocates, and the kgen family is what Mojo code calls). */
static void *(*real_alloc)(size_t, size_t);
static void (*real_free)(void *);
static void resolve(void) {
    if (!real_alloc) {
        real_alloc = dlsym(RTLD_NEXT, "KGEN_CompilerRT_AlignedAlloc");
        real_free = dlsym(RTLD_NEXT, "KGEN_CompilerRT_AlignedFree");
        if (!real_alloc || !real_free) abort();
    }
}
void *KGEN_CompilerRT_AlignedAlloc(size_t alignment, size_t size) {
    resolve();
    kgen_record(size);
    void *p = real_alloc(alignment, size);
    live_add(p, size);
    return p;
}
void KGEN_CompilerRT_AlignedFree(void *p) {
    resolve();
    atomic_fetch_add_explicit(&kgen_frees, 1, memory_order_relaxed);
    live_remove(p);
    real_free(p);
}
#endif
