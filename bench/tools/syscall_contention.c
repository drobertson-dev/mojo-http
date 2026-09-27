// Per-call cost of socket/kqueue system calls when run by 1 thread, N
// threads in one process, or N processes. Each worker has its own kqueue and
// socket pair, so any slowdown comes from shared kernel state.
//
// Build: clang -O2 bench/tools/syscall_contention.c -o build/syscall_contention
// Usage: build/syscall_contention WORKERS threads|procs add|recv|io [tcp]
//   add   kevent EV_ADD + EV_DELETE pair on the worker's own kqueue
//   recv  nonblocking recv() on an empty socket (must return EAGAIN)
//   io    blocking 64-byte send + recv of the same bytes (must move all 64)
//   tcp   use a TCP loopback connection instead of an AF_UNIX socketpair
//
// Every call is checked; a failure aborts. Workers start together at a gate.
// (An earlier version ignored send/recv results; over TCP loopback its
// nonblocking recv often returned EAGAIN, so its TCP numbers were invalid.
// Thanks to the http-mojo lab for catching that.)
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define ITERS 200000
enum { ADD, RECV, IO };
static int mode, use_tcp;
static int start_pipe[2];  // start gate: one byte per worker (no pthread barriers on macOS)

static void die(const char *what) { perror(what); exit(1); }

static void tcp_pair(int sv[2]) {
    int l = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t n = sizeof a;
    if (l < 0 || bind(l, (struct sockaddr *)&a, sizeof a) || listen(l, 4) ||
        getsockname(l, (struct sockaddr *)&a, &n))
        die("listen");
    sv[1] = socket(AF_INET, SOCK_STREAM, 0);
    if (sv[1] < 0 || connect(sv[1], (struct sockaddr *)&a, sizeof a)) die("connect");
    sv[0] = accept(l, NULL, NULL);
    if (sv[0] < 0) die("accept");
    close(l);
    int one = 1;
    setsockopt(sv[0], IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    setsockopt(sv[1], IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
}

static double run_one(void) {
    int kq = kqueue(), sv[2];
    if (kq < 0) die("kqueue");
    if (use_tcp) tcp_pair(sv);
    else if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) die("socketpair");
    if (mode == RECV) fcntl(sv[0], F_SETFL, O_NONBLOCK);
    struct kevent add, del;
    EV_SET(&add, sv[0], EVFILT_READ, EV_ADD, 0, 0, NULL);
    EV_SET(&del, sv[0], EVFILT_READ, EV_DELETE, 0, 0, NULL);
    char out[64], in[64];
    memset(out, 'x', sizeof out);
    char go;
    if (read(start_pipe[0], &go, 1) != 1) die("gate");
    unsigned long long t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    for (int i = 0; i < ITERS; i++) {
        if (mode == ADD) {
            if (kevent(kq, &add, 1, NULL, 0, NULL) || kevent(kq, &del, 1, NULL, 0, NULL))
                die("kevent");
        } else if (mode == RECV) {
            if (recv(sv[0], in, sizeof in, 0) != -1 || errno != EAGAIN) die("recv EAGAIN");
        } else {
            for (size_t s = 0; s < sizeof out;) {
                ssize_t n = send(sv[1], out + s, sizeof out - s, 0);
                if (n <= 0) die("send");
                s += (size_t)n;
            }
            for (size_t r = 0; r < sizeof in;) {
                ssize_t n = recv(sv[0], in + r, sizeof in - r, 0);
                if (n <= 0) die("recv");
                r += (size_t)n;
            }
        }
    }
    double ns = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / ITERS;
    close(kq);
    close(sv[0]);
    close(sv[1]);
    return ns;
}

static void *thread_main(void *p) { *(double *)p = run_one(); return NULL; }

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: %s WORKERS threads|procs add|recv|io [tcp]\n", argv[0]);
        return 2;
    }
    int n = atoi(argv[1]), procs = !strcmp(argv[2], "procs");
    mode = !strcmp(argv[3], "add") ? ADD : !strcmp(argv[3], "recv") ? RECV : IO;
    use_tcp = argc > 4 && !strcmp(argv[4], "tcp");
    if (n < 1 || n > 16) return 2;
    double r[16] = {0}, sum = 0;
    if (pipe(start_pipe)) die("pipe");
    if (procs) {
        int res[2];
        if (pipe(res)) die("pipe");
        for (int i = 0; i < n; i++)
            if (fork() == 0) {
                double v = run_one();
                if (write(res[1], &v, sizeof v) != sizeof v) die("write");
                _exit(0);
            }
        usleep(200000);  // let every worker finish its setup
        for (int i = 0; i < n; i++)
            if (write(start_pipe[1], "g", 1) != 1) die("gate");
        for (int i = 0; i < n; i++) {
            if (read(res[0], &r[i], sizeof r[i]) != sizeof r[i]) die("read");
            wait(NULL);
        }
    } else {
        pthread_t t[16];
        for (int i = 0; i < n; i++) pthread_create(&t[i], NULL, thread_main, &r[i]);
        usleep(200000);
        for (int i = 0; i < n; i++)
            if (write(start_pipe[1], "g", 1) != 1) die("gate");
        for (int i = 0; i < n; i++) pthread_join(t[i], NULL);
    }
    for (int i = 0; i < n; i++) sum += r[i];
    printf("%-4s %-4s %2d %-7s %8.1f ns per call (mean per worker)\n", argv[3],
           use_tcp ? "tcp" : "unix", n, procs ? "procs" : "threads", sum / n);
    return 0;
}
