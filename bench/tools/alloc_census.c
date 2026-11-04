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
 * stack to stderr: where the remaining ones come from. Requested sizes are
 * counted, not what the allocator rounds them to, and nothing about peak or
 * live memory.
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
static size_t trace_min = (size_t)-1;
static _Thread_local int in_trace;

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
    if (!atomic_load_explicit(&tracing, memory_order_relaxed) || size < trace_min || in_trace) return;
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
    close(fd);
}

__attribute__((constructor)) static void install(void) {
    const char *t = getenv("ALLOC_CENSUS_TRACE");
    if (t && *t) trace_min = (size_t)strtoull(t, NULL, 10);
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
    return real_alloc(alignment, size);
}
void KGEN_CompilerRT_AlignedFree(void *p) {
    resolve();
    atomic_fetch_add_explicit(&kgen_frees, 1, memory_order_relaxed);
    real_free(p);
}
#endif
