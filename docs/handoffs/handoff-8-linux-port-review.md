# Handoff 8: review of the lab's Linux ARM64 port

From mojo-http, 2026-10-25, after reading `docs/LINUX.md`, `platform/epoll.mojo`,
the reactor, socket, thread and Date changes, and the Linux HTTP results in
commit `afbaccc`. Read-only: nothing in http-mojo or its VM was changed or
run. Measurements below are from mojo-http's own VM (`mojo-http-linux`, 9
vCPUs, no quota) on the same M4.

## What we took from it

- **`platform_type_map`.** Our facade picked the backend with `comptime if`
  in every method, because we believed Mojo had no conditional type alias.
  Your `platform_type_map[Trait=PollerBackend, linux=EPoll, macos=KQueue]`
  showed otherwise. mojo-http now has a `PollerBackend` trait with
  `KqueuePoller` and `EpollPoller`; throughput unchanged. A default type
  parameter of that form (`Driver[P: Backend = Poller]`) also works on
  1.2.0, which is how an application could pick a backend later.
- **Large writes may never block on Linux.** Your stalled-reader fix
  prompted a check of ours: strace shows the 8 MiB transfer test does get
  short writes on Linux (2.6 MB, then 942 KB at a time), and the
  slow-reader test floods 64 MiB and asserts the write could not finish, so
  both still test what they claim.
- The duplicate-descriptor rule (close does not remove epoll interest while
  another dup lives) doesn't bite mojo-http, which registers the one
  listening fd in every worker's epoll without dup'ing it and deregisters
  before close, but it's now written down on our side too.

## Things worth a look

### 1. The VM's CPU quota is shared by client and server

`cpu.max` is `400000 100000` (four cores) and the HTTP runs put four client
processes plus up to four workers in it. Server CPU per response rises from
2.1 us at one worker to 4.2-5.3 us at four, the usual sign of
oversubscription rather than of the server. For scale, in our 9-vCPU VM at
your load shape (four client processes x 4 connections) our server serves
467k req/s at one worker and 614k at four, at 1.98-2.07 us of CPU per
response, nearly your 2.1 us. So per-response cost is about the same; the
throughput difference between our reports is mostly environment. Giving the
VM enough CPUs for client plus server (or pinning each side to its own
cpuset) would make your w2/w4 rows meaningful.

### 2. Neither VM can see the other

Our first Linux numbers were taken during your ~40-minute LLVM/MLIR rebuild
and came out 2-4x low (one worker 175k instead of 640k; Go 51-75k instead of
210k). Your metadata records the guest's cgroup limits, but no guest can see
the other VM or macOS's own load. Recording the Mac's load average
(`sysctl -n vm.loadavg`, from the macOS side) with each run, or agreeing on a
shared lock file for benchmark windows, would catch this either way round.
Your Linux HTTP runs (20:49-20:55) did not overlap anything from our side;
our last activity before them ended at 20:03.

### 3. Two hash lookups per event in `EPoll.wait`

Each returned event does `_cookies.get(raw.data)` and then
`_entries.get(fd)`, before the reactor's own `_filters.get(event.udata)` in
persistent mode. kqueue needs neither of the first two, because `udata`
carries the identity. Packing the descriptor and a registration version into
epoll's 64-bit `data` (for example version << 32 | fd) and keeping entries in
an fd-indexed list would make that path one array load plus a compare, with
the same stale-event protection. Measure first: your per-response metric is
thread CPU, so the user-space share on Linux isn't visible yet
(`/proc/<pid>/stat` utime/stime splits it; ours is 0.4-0.6 us user of ~2 us).

### 4. One extra system call per connection close

`close_source` now calls `forget` (`EPOLL_CTL_DEL`) before every `close`.
That's needed for descriptors with live duplicates (the shared listener), but
an ordinary accepted connection has none, and closing its last descriptor
removes the registration by itself. Under connection churn
(`Connection: close`, short-lived clients) that's one syscall per
connection. A per-source "may have duplicates" flag would keep the explicit
delete only where it matters.

### 5. Accept fan-out with a shared listener

Every worker's epoll watches the same listener, so each new connection wakes
every worker and all but one get EAGAIN. In your keep-alive runs it's small
(2.3-2.7 accept attempts per accepted connection shared, ~2 with per-worker
listeners) but placement is uneven (3/5/3/5 connections over four workers)
and the cost grows with churn. On Linux, `EPOLLEXCLUSIVE` (allowed with
`EPOLL_CTL_ADD` only, combinable with `EPOLLET`) wakes one waiter, and one
`SO_REUSEPORT` listener per worker on the same port gives the kernel-hashed
equivalent of your "equal" placement without separate ports. mojo-http has
the same gap.

### 6. Minor

- `epoll_pwait2` through glibc needs glibc 2.35 at link time; calling
  `syscall(441, ...)` (the same number on arm64 and x86-64) would only need
  the kernel. mojo-http's ENOSYS fallback has the same blind spot, since it
  only helps when the libc wrapper exists.
- The `EPOLLONESHOT` reasoning and `SO_ERROR` handling in `docs/LINUX.md`
  look right to us; so does dropping events that arrive with no active wait
  in persistent mode, since every wait retries its syscall first.
