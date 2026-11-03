# Runtime and operating-system findings

macOS 27.0 on an Apple M4 unless noted; Linux results are from Ubuntu 24.04
arm64 in an OrbStack VM on the same machine.

## R1. Keep one integer across each suspension

Every runtime wait is an inline awaitable around a `@no_inline` synchronous
"step" function: the step makes one attempt and either finishes or registers
the wait and returns `IO_PENDING`; the coroutine keeps only that integer
across its suspension, and all operation state lives in ordinary memory.
This keeps almost everything the buggy coroutine lowering has to handle out
of the coroutine. The pattern came from the http-mojo project; adopting it
for all TCP operations cost no measurable throughput.
([`../ASYNC-ENVELOPE.md`](../ASYNC-ENVELOPE.md), "Runtime rules that follow".)

## R2. `mut self` across a resume drops stores

A run loop written as a `mut self` method lost the store of "current task":
`mut` arguments lower to `noalias`, and the resumed tasks wrote the same
executor through their own pointers, so LLVM was entitled to cache it. The
run loop became a free function over a raw executor pointer.

## R3. Mojo destroys values at their last use, and raw pointers don't count

ASAP destruction ends a value's lifetime at its last typed use; a pointer
converted to an integer, or an untracked pointer, keeps nothing alive. Seen
three ways: a `kevent` change list freed before the call read it (EINVAL), a
`Runtime` destroyed while a test still read its executor through a pointer
(a use-after-free that the bundled allocator hid until the
AddressSanitizer lane caught it), and stack counters reused while a test
still printed them. Keep owners alive explicitly (`_ = owner^`).

Two more in the TLS tests (2026-10-26), both caught by the assertions or
the ASAN lane: a key `List` passed as `addr(key)` and never used again was
freed before the call read it, and in `for i in range(buf.readable()): ...
p[i]` the `range(...)` call was the buffer's last use, so the loop read
freed memory (the allocator's free-list link showed up as the first eight
"bytes"). Copying through a helper that borrows the owner for the whole
read avoids the pattern.

And once in library code, despite a written rule against it: the TLS
ServerHello was copied from a buffer whose last use was the copy call's own
`sh.readable()` argument, so OpenSSL received zeros and stopped with
"unexpected message". The first real handshake found it; the ASAN build of
the interop run reports it as a heap-use-after-free when the fix is removed.

And in the public API (2026-11-03, found by the ASAN lane on compression's
tests): `__await res.send(String(...))`. The temporary's last use was the
`send` call building the awaitable from its address, so it was freed
before the await's first step copied the bytes, while the docs promised
they needn't outlive the call. Short strings (23 bytes or less) live inside
the `String` and never showed it; longer ones read freed memory, plain or
compressed. `WebSocket.send_text` had the same shape.

The awaitables now take their first step, the copy, when they're made
(`StreamSend`, `WsOp`), while any temporary argument is surely alive, and
hold only integers across the waits. Keeping the temporary alive past the
await was the other way, but it would hold a heap value across a
suspension, which the [async envelope](../ASYNC-ENVELOPE.md) avoids. Tests:
`test_compress`'s streamed pieces and `test_websocket`'s greeting, both
past 23 bytes, under `pixi run sanitize`. Further instances (2026-11-03) in
new test code alone: buffers passed as `x.read_ptr(), x.readable()`, the
second argument their last use. Helpers that borrow the buffer avoid it.

## R4. Edge-triggered kqueue: never mark a hung-up socket drained

The "short read means the socket is drained" shortcut lost wake-ups when the
peer's FIN had arrived in an earlier event: EOF was already consumed and no
further edge came. Found by a stress test (an 8 MB transfer right after a
200-connection test), about 1 run in 8. Fix: skip the shortcut once hang-up
or error has been seen.

## R5. A cancelled task's sleep returns immediately

After a stop request every task is cancelled, and a cancelled task's `sleep`
returns `CANCELLED` without suspending. A "wait for connections to drain"
loop built on sleep therefore spun forever without letting them run. Drain
loops yield instead.

## R6. A lazy timer heap grows with request rate x timeout

Waits arm timers; a wait that ends early leaves its entry in the heap until
its deadline. At 220k requests/s with a 5 s idle timeout one worker grew from
11 MiB to 135 MiB. Shortening timeouts to 0.5 s kept it at 21 MiB, which
confirmed the cause before any fix was written. Fix: count entries whose wait
ended another way and rebuild the heap once they are over half of it; memory
stays at 13 MiB. The other project avoided the problem from the start by
removing timers eagerly. ([`bench/README.md`](../../bench/README.md).)

## R7. On macOS 27, a zero-timeout `kevent` sleeps

With nothing pending, `kevent` with a zero `timespec` takes about 12 us of
wall time (0.8 us of CPU); plain C does the same. With an event pending it
returns in 0.17 us. `kevent64(..., KEVENT_FLAG_IMMEDIATE)` returns in 0.1 us
and still delivers pending events, but a kqueue cannot mix the two calls.
Switching both servers over changed nothing measurable in five load shapes:
true, interesting, and not a bottleneck here.

## R8. Socket and kqueue calls contend across threads of one process

Per-call cost per worker in a tight loop, each worker with its own kqueue and
sockets ([`bench/tools/syscall_contention.c`](../../bench/tools/syscall_contention.c)):

| Call | 1 thread | 4 threads, one process | 4 processes |
|---|---|---|---|
| kevent register + unregister | 517 ns | 5.43 us | 500 ns |
| `recv` returning EAGAIN (Unix socket) | 303 ns | 1.26 us | 309 ns |
| 64-byte send + receive (Unix socket) | 599 ns | 2.90 us | 585 ns |
| 64-byte send + receive (TCP loopback) | 7.44 us | 12.9 us | 14.7 us |

Threads of one process contend on shared per-process kernel state;
processes don't. TCP loopback slows down across processes as well (a shared
network stack, not a thread effect). Registering each socket once instead of
on every wait avoids the worst row: the other project measured 15-17% less
CPU per response at four workers after making that change.

## R9. A connect burst overflows macOS's listen backlog

`kern.ipc.somaxconn` is 128 on macOS. Two hundred `connect()` calls issued in
one scheduler batch got `ECONNRESET`s. Retries are built into `connect` so
callers never write a retry loop around `__await` (which would also hit C2).

## R10. A poll error must stop the run loop

Treating a `kevent` failure as "no events" made the executor spin at 100% CPU
forever. Hard poll errors now end the run with the errno, as the other
project's design already did; a test closes the kqueue under a sleeping task.

## R11. epoll fits the same model, with three differences

Linux support (2026-10-25) needed no change above the poller: epoll with
`EPOLLET` gives the same edge-triggered, register-once readiness as kqueue's
`EV_CLEAR`, so the per-socket readiness flags and R4's rule carry over. The
differences live in `platform/epoll.mojo`: (1) cross-thread wakeups use an
eventfd registered under token 0 and drained after each wait, where kqueue
has a user event; (2) `struct epoll_event` is packed (12 bytes) on x86-64
and 16 bytes elsewhere, so its fields are copied at per-architecture offsets
rather than declared as a Mojo struct; (3) `epoll_wait` takes milliseconds,
so `epoll_pwait2` (nanoseconds, Linux 5.11+) is used, falling back to
milliseconds rounded up so a short timer can't turn into a busy poll. Peer
half-close (`EPOLLRDHUP`) and hang-up map to the same `HANGUP` bit as
`EV_EOF`. All 71 tests passed on Linux arm64 unchanged.

Two more things to know about the epoll backend:
- **`epoll_pwait2` came through glibc,** which has had it only since 2.35, so
  binaries needed glibc 2.35 or later to start: Ubuntu 22.04 or Debian 12
  and later, but not RHEL 9 (2.34). The ENOSYS fallback couldn't help with
  that. *Fixed 2026-10-31:* it is called as `syscall(441, ...)` (the same
  number on x86-64 and ARM64), which needs only the kernel (5.11 or later),
  and this code now uses no glibc symbol newer than 2.34. glibc 2.35 is
  still required, though, by Mojo's runtime library
  `libAsyncRTRuntimeGlobals.so`.
- **Closing a descriptor doesn't remove its epoll interest** while another
  descriptor for the same open file is alive (a `dup`), because the
  registration belongs to the open file description. kqueue drops a
  descriptor's events when it closes. Sources here are never duplicated; a
  backend that duplicates them must `EPOLL_CTL_DEL` first.

## R12. `SO_REUSEPORT` balances on Linux, not on macOS

Several listening sockets bound to one port with `SO_REUSEPORT`: on Linux
the kernel hashes each new connection to one of them (400 connections over
four sockets: 92/99/102/107). On macOS 27 every connection went to the
socket bound last (40 of 40). So per-worker listeners can only spread load
on Linux; on macOS workers share one listener. (2026-10-26.)

## R13. Closing with unread input resets the connection, alert and all

A server that sends a fatal TLS alert and closes while the peer is still
sending leaves unread data in its receive buffer, so the kernel answers the
close with a reset instead of a FIN. A reset can make the peer's kernel
drop data it has not read yet, the alert included, and the peer's next
write fails. tlsfuzzer's padded-Finished probe (192 KB of padding, refused
at the first record's header) showed it on Linux with the server under
ASAN: the client's send failed, and its runner never matched our alert.
The fix is a lingering close, as HTTP servers do it: after the alert,
`shutdown(SHUT_WR)`, then read and drop until the peer closes, up to just
over 16 MB (the largest handshake message: with a 1 MB cap the 16 MB
padded-Finished probe still raced) and the connection's deadline (`_drain`
in `mojo_http/tls/session.mojo`).
macOS didn't show it in the same run, which fits a larger receive buffer
absorbing the rest. The HTTP layer has the same exposure when it answers
an oversized upload with 413 and closes; not handled yet. (2026-10-26.)

*Follow-up, the same day:* what the reset destroys is mostly what is still
in *our* send buffer. With a test client that sends 64 kB more after its
request before reading, data that had already reached it was still
readable after the reset, on macOS and Linux alike (a 413 and closing
straight after it got through); but a 2 MB response with `Connection:
close`, still mostly in the server's send buffer when it closed, arrived as
126,876 bytes on Linux (`test_close_waits_for_unread_input`; macOS
delivered it whole). HTTP/1.1 now lingers too (`_begin_linger`), through a
new `Transport.shutdown` (TCP: the FIN; TLS: close_notify, then the FIN),
for up to 1 s or 1 MiB, but only when input may be left unread: after an
error response, with pipelined bytes buffered past the request, or with the
socket still readable. Lingering after every closing response cost 12-20%
more server CPU per connection on one worker with one request per
connection; the conditional version is within noise of closing at once.
Go's `net/http` lingers only after an unread request body, nginx by
similar rules. HTTP/2's lingering read after a GOAWAY now starts with
`Transport.shutdown` as well (the http-mojo lab's approach), so a peer
waiting for end of input sees it at once.

## R14. On macOS, a client that resets before it is accepted can SIGPIPE the server

XNU refuses socket options (EINVAL) on a socket already shut down in both
directions. A client that connects, sends, and resets (SO_LINGER 0) before the
server accepts it leaves exactly such a socket: `accept` succeeds, then
`setsockopt(SO_NOSIGPIPE)` fails, and so does `TCP_NODELAY`. This server
used to ignore that failure and rely on `SO_NOSIGPIPE` alone, so its next
`send` to that socket raised SIGPIPE and ended the process. The soak's ASAN
run found it (2026-10-26): the slower build let resets pile up in the accept
backlog. Every `send` now passes `MSG_NOSIGNAL` (0x80000, in the macOS
SDK's `sys/socket.h` and honoured by the kernel), and `SO_NOSIGPIPE` stays as
a best effort. `test_send_to_closed_peer_fails_without_a_signal` dies of
SIGPIPE (exit 141) without the flag. On Linux, after the same sequence,
socket options can still be set, and sends always passed `MSG_NOSIGNAL`.

## R15. `std.os.listdir` reads past readdir's buffer

Found 2026-11-03: the macOS AddressSanitizer lane failed
`test_a_large_upload_over_http`. The test counts the spool files in the
temporary directory, and a heap-buffer-overflow came from the standard
library's `_list_macos`. It copies a whole `struct dirent` (a 1024-byte
name array, 1048 bytes in all) out of each record readdir returns. Records
are only `d_reclen` bytes, packed into readdir's 8 KiB buffer, so the copy
reads past the buffer once a directory has enough entries to fill it.
`_list_linux` has the same shape with a 256-byte name. Without ASAN nothing
shows. [Upstream report 07](../upstream-reports/07-listdir-reads-past-readdir-buffer.md)
has a standalone repro.

`mojo_http.platform.fs.list_dir` lists a directory with `opendir`/`readdir`/
`closedir` itself. It reads each name within its record (`d_namlen` bytes on
macOS; up to the NUL within `d_reclen` on glibc), with the layouts checked
by a C program. It declares those calls with the standard library's
signatures (pointers in and out): with mismatched declarations, a program
that also used `std.os` failed to build ("existing function with
conflicting signature"). The upload test and `tools/lint.mojo` use it; it
lists the same names as `listdir` for the directories compared, and is
clean under ASAN.

## R16. `_Global`'s teardown doesn't destroy its value

mojo-native-http found this, 2026-11-03: LeakSanitizer flagged a list held
in a `_Global`. It reproduces on the stock 1.2.0 release. `_deinit_wrapper`
deallocates the storage without destroying the value in it, so a value's
destructor never runs and what it owns leaks
([upstream report 08](../upstream-reports/08-global-teardown-skips-the-destructor.md)).
Here the globals live for the whole process (each pattern's compiled
program, each route's body plan, test logs), so it costs nothing until
exit. The ASAN lanes run with `detect_leaks=0`.


## R17. A `_Global` named by joining a parameter allocates on every lookup

mojo-native-http found this, 2026-11-03, under LeakSanitizer; it reproduces
on the stock 1.2.0 release. A `_Global` whose name joins a literal and a
parameter (`_Global["prefix:" + name, ...]`) allocates the joined name at
each `get_or_create_ptr` and never frees it: 64 bytes a lookup for a
48-byte name ([upstream report 09](../upstream-reports/09-global-joined-name-allocates-per-lookup.md)).
A literal name, a parameter passed through, a reflected type name and two
joined literals don't; nor does the same joined name passed to a function
or a C call, or the runtime's lookup called with a freshly allocated name.

The regex cache (one global per `pattern=`) and each route's body plan were
named this way and looked up per request, so a server's memory grew with
its traffic. They're named with `get_static_string["prefix:", name]()` now,
which keeps the joined name in static memory, and
`tests/api/test_global_keys.mojo` checks that 400,000 lookups leave peak RSS
alone (the old names grew it by 19 and 25 MB). The ASAN lanes run with
`detect_leaks=0`, which is why they didn't catch it.
