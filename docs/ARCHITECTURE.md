# Architecture

A worker owns each connection and runs the tasks that use it. When one
task waits for a timer or a socket, the worker can pick up another ready
task. That is how the [first server](GETTING-STARTED.md) answers a
second request while the first response is still streaming.

## Follow a request

1. **Accept the connection.** A worker takes ownership of the socket and
   keeps it for the life of the connection. Its executor schedules the
   work, so ordinary reads and writes stay on that worker.
2. **Select a protocol.** A TCP connection uses HTTP/1.1 or HTTP/2. An
   HTTP/3 connection runs over QUIC on UDP. Each protocol has its own
   driver and presents the same request and response handles to the app.
3. **Choose a handler.** The router matches the method and path. For a
   typed endpoint, the [API layer](API.md) checks inputs before calling
   `handle`. The [ASGI bridge](ASGI.md) can instead hand a request to a
   Python application.
4. **Write the response.** The handler can finish in one call or send
   pieces. If the connection cannot take another piece, awaiting a send
   gives the worker time to run other tasks. This limits how far a fast
   producer can get ahead of a slow reader.

## Dependency rule

The native server uses the Mojo standard library and operating system
interfaces for networking, clocks, files and threads. The TLS and QUIC
implementations use AWS-LC for cryptographic primitives. A plain listener
can still need AWS-LC if the application makes outbound HTTPS requests.
See [the outbound example](../examples/outbound_app.mojo).

The optional ASGI bridge loads CPython. Its launcher normally starts a
process per worker. In threaded mode, a free-threaded Python interpreter
can run event loops on several threads.

## Layering

| Responsibility | Packages |
| --- | --- |
| Portable application and client interfaces | `http_app` and `http_client` |
| Routing, application state, streaming, static files | `mojo_http.http` |
| Typed endpoints, templates, middleware and Python integration | `api`, `template`, `middleware`, `asgi` |
| HTTP/2, HTTP/3 and gRPC | `h2`, `h3`, `grpc` |
| Outbound calls, data access and shared cache | `client`, `pg`, `redis`, `cache` |
| TCP, TLS and QUIC | `net`, `tls`, `quic` |
| Task scheduling, timers and I/O | `runtime`, `platform` |

Short package names in the table are under `mojo_http`. Applications
can target the [portable contract](APP-CONTRACT.md). Internally, the
HTTP connection drivers use scheduler and I/O primitives directly.
The scheduler can also run [a TCP server](../examples/echo_server.mojo)
without HTTP.

## The runtime

- **Tasks and coroutines.** A coroutine is the compiler's resumable frame.
  A task is the runtime's record: its owner executor, state, cancel flag,
  wait sequence number, continuation, result cell and joiner. Records are
  pooled per executor and never returned to the allocator while the
  executor lives. A record pointer plus a generation (`TaskId`) can
  therefore always be checked for staleness.
- **Finding the task at a suspension.** The executor sets `current` before
  every resume, so a suspending awaitable only needs its executor.
  - Objects that can wait (streams, channels, join handles, timers) carry a
    pointer to their owning executor.
  - Free functions (`sleep`, `yield_now`, `spawn`) use a thread-local
    lookup (about 7 ns).
- **Waits.** Each suspension bumps the task's `wait_seq`. Wakers hold
  `(record, generation, wait_seq)` and are ignored when stale. Registering
  one `wait_seq` with several sources gives "message or deadline" selects
  without any cancellation bookkeeping.
- **Operations are steps.** Every operation that can wait is an inline
  awaitable around a `@no_inline` synchronous step function. The step makes
  one attempt, and if it would block, it registers the wait and returns
  `IO_PENDING`. The awaitable only loops "step, suspend, step". One `Int` is
  the only value live across a suspension; progress lives in runtime-owned
  records.
- **The executor tick:**
  1. check the cross-thread stop flag;
  2. fire expired timers;
  3. resume a bounded batch of ready tasks, each with a cooperative budget;
  4. poll for I/O, blocking only when nothing is ready.

  Already-ready I/O never goes through the scheduler.
- **The budget is what keeps a task that never waits from holding its
  worker.** An operation that finishes without waiting counts one against
  the budget its task was resumed with (128): a socket read or write, a
  request answered behind another on one connection, a channel, a
  WebSocket operation, a gRPC `recv`, a mailbox's `next`. With the budget
  used up the task goes to the back of the ready queue and goes on, with
  what it has, when its turn comes. So a handler whose client keeps it fed
  shares its worker with the other connections, a turn at a time.
- **Driven executors.** An executor can also be driven from someone else's
  event loop on its own thread (`drive_executor`, `WorkerGroup.start_driven`,
  `HttpServer.start_driven`). The host watches the poller's fd and the
  next timer, and runs it without blocking. The ASGI bridge's inline mode
  runs mojo-http this way, on Python's thread.
- **Wakes from other threads** go through the executor's inbox
  (`remote_wake`) or a `Notice`, and from the executor's own thread between
  turns, `post_notice_here`.
- **Messages between workers** go through a `Hub` (`runtime/hub.mojo`):
  a task subscribes to topics and gets a `Mailbox` on its worker; `publish`,
  from any worker or thread, gives a message to every mailbox under the
  topic without waiting, and each reader takes its own with `next`. A
  message is stored once and referred to by each mailbox. A mailbox is
  bounded (its oldest message goes when it is full, and is counted), so a
  slow reader can't hold up a publisher or the memory. This is how a
  WebSocket's handler on one worker hears of something that happened on
  another: its own task reads the socket, a second one it spawns reads
  the mailbox and sends.
- **Cancellation is cooperative.** A request wakes the task with reason
  `CANCELLED`, the task sees it at its next suspension and unwinds normally,
  and only then are its frame and record reclaimed. A suspended frame with
  live owned values is never destroyed.
- **Worker-local ownership.** There is one executor per native thread. A
  connection's task is created on its worker and never leaves it. The I/O
  driver uses edge-triggered kqueue (macOS) or epoll (Linux) behind one
  `Poller`, with an eventfd or user event for cross-thread wakes.
- **Who waits on a socket.** A source (`runtime/io.mojo`) has three places
  for a waiting task, each one task's at a time: the reading side waiting
  for input, the sending side waiting for room, and the reading side
  waiting for room. The third is there because one task may read a
  connection while another sends on it (a WebSocket's handler and a second
  task that sends; the reverse proxy's two directions; every WebSocket of
  the ASGI bridge), and a read can need room: over TLS it writes a record
  left unsent before it reads on, and a WebSocket's receive writes what was
  queued behind it. Input wakes the first, room the other two, a hang-up or
  an error all three, and closing the source hands all three back. A wait
  writes its place when it begins and nothing reads a place to learn whose
  it is: a token left by a wait that ended otherwise (its deadline, a
  cancel) is no longer any task's wait, and waking it does nothing.
- **io_uring for connections (Linux).** A server's accepted connections
  read and write through their worker's ring (`platform/uring.mojo`,
  written by hand: no liburing), handed to the kernel in one
  `io_uring_enter` per turn of the loop, and the loop sleeps in the ring
  (DEFER_TASKRUN: completions run in batches there, never by interrupting
  the thread); the epoll fd is a multishot poll inside the ring, so the
  listener, other threads' wakes and every other socket still end the
  sleep. A host-driven executor (the ASGI bridge's inline mode) keeps the
  ring's fd in epoll instead. Receives are multishot into a provided-buffer
  ring, whose buffers are the worker's, a fixed number for all its
  connections: bytes a connection leaves unread for two turns of the loop
  (its handler is waiting on something else) are copied to storage of the
  connection's own and their buffers given back, and a connection with
  64 KiB waiting that way is not received from again until it reads. Sends
  are write-behind (taken at once, sent from the driver's own
  copy, one at a time per connection; TLS seals its records straight into
  that copy; a copy that fills, 256 KiB, is written to the socket there and
  then if the socket has room, so a large response leaves through one warm
  buffer). When a connection closes, the runtime gives its last pending
  send up to ten seconds to finish before requesting cancellation.
  `runtime/io.mojo` has the
  details; `ServerConfig.io_uring` (on by default) or
  `MOJO_HTTP_IO_URING=0` turns it off.

## What a connection holds

A connection holds buffers only while it has bytes in them. Its input and
output, its response's head and body, TLS's record buffers, HTTP/2's input and
output and the io_uring send queue all start with no storage (`ByteBuf(0)`).
They borrow from their worker's `BufPool` (`http/buffer.mojo`) when bytes
arrive and give it back when a wait begins with nothing held, so an idle
connection costs its structures and nothing more. A busy worker gets the same
from the other side: it serves requests one at a time, so a few buffers circulate
through thousands of connections and stay in cache.

The rules that keep this simple:

- **Last in, first out, one worker's.** No locks, and the next request reuses
  what the last one warmed.
- **By size.** Powers of two from 256 bytes to 256 KiB, each size its own list.
  A need takes its own size first, then up to three sizes larger, so a buffer that
  grew serves the next request rather than leaving it to allocate and grow again,
  and small needs don't use up what large batches want. Small sends and response
  heads stay in the small sizes: buffers on 4 KiB boundaries all begin in the same
  cache sets, so a thousand small sends in flight in those would evict each other.
- **Bounded.** A worker keeps at most 8 MiB of the sizes below 64 KiB and 8 MiB of
  the rest, and anything larger goes back to the allocator.
- **`ByteBuf(0)` is always safe.** It reads as empty, and writing to it grows it,
  so code that writes without having borrowed still works.

Three more things stay cheap by not being touched. The provided-buffer ring
starts with 128 buffers and doubles only when receives run out, because the
kernel takes buffers in ring order and so writes every one in the ring, however
few are in use. The HTTP/2 driver allows 100 concurrent streams. It has
128 internal slots and initialises each slot on first use. HPACK's tables
aren't zeroed, and the encoder's index starts small and grows with the
entries in it.

`bench/conn_memory.py` measures the result on a running server.

### Memory across connections

A worker can have thousands of partially filled buffers at once. A limit
on each request leaves the total free to grow. Workers check the
[shared memory budget](DEPLOYING.md#memory) between batches of work.
When usage crosses the threshold, each worker releases its share by
closing its largest connections first. The worker already owns those
connections, so it can make that choice locally. `HttpServer.stats().shed`
reports the combined count.

## Serving a connection

The following sequence covers TCP. For HTTP/3, see the
[QUIC driver](../mojo_http/quic/conn.mojo) and the
[HTTP/3 server](../mojo_http/h3/server.mojo).

1. **Accepting.** The worker that accepts a TCP connection owns its task.
   - **On Linux with several workers,** each worker has its own listening
     socket on the port, bound with SO_REUSEPORT. The kernel spreads new
     connections between them by their addresses.
   - **Elsewhere** one socket is attached to every worker's poller
     (`SharedListener`). With a shared socket, whichever worker wakes first
     may take a whole burst.
   - **A connection cap,** if set, is shared out between the workers; a
     worker at its share stops accepting. With its own socket, new clients
     then wait in that socket's backlog.
   - **Pinning:** with a worker for each CPU the process may use, each stays on
     its own (`ServerConfig.pin_workers`, on by default, Linux). While the
     server is nearly idle they all run on the first two of those CPUs, so that
     a request finds a warm core, and spread again as soon as there is more to
     do than that (`runtime/share.mojo`, `share_idle_core`).
   - **Moving:** the kernel spreads connections evenly between the workers,
     but not what the connections then ask for. A worker that is busy nearly
     all the time while others are not hands some of its connections on to
     them (`ServerConfig.balance_workers`, on by default; `http/balance.mojo`).
     Each worker's executor publishes the share of its last quarter of a
     second it was at work: all of it if the worker never ran out of tasks,
     else the processor time its thread used, since the kernel sends and
     receives for it during a wait. A worker above 85% and well above the
     mean looks at the others', and if some are a
     quarter of the scale below it, it counts the connections that begin a
     request in the next window and hands on the share of them that puts it
     above the mean. Only a plain HTTP/1.1 connection goes, as a request of
     its begins and with nothing of an earlier response left to send: its
     socket, the bytes received and not yet parsed, and its place under a
     connection cap are all that travel. The receiving worker registers the
     socket and serves it as one it had accepted. Connections over TLS and
     HTTP/2 stay with the worker that accepted them.
2. **Transports.** Each connection holds a table of transport functions
   (`TransportOps`): plain TCP, or TLS (`mojo_http/tls/session.mojo`) over
   TCP. A transport never waits. It answers `WANT_READ` or `WANT_WRITE`, and
   the connection waits on the socket in that direction.
3. **Choosing the protocol.** By default the same TCP port supports
   HTTP/1.1 and HTTP/2. Clients select HTTP/2 by negotiating `h2` over
   TLS or sending the HTTP/2 preface on a cleartext connection. Other
   clients use HTTP/1.1. An [HTTP/2-only listener](DEPLOYING.md#http2-only-listeners)
   closes connections that do not select HTTP/2.
4. **HTTP/1.1.** The connection parses the request head in place and
   selects an endpoint. The handler can read the body incrementally or
   use a buffered body. Once the response finishes, the connection
   continues with the next request or closes. The server can combine
   several pipelined responses into one write.
5. **HTTP/2** is one task per connection, with a single wait registered on
   everything it needs at once: the socket in either direction, its
   deadline, the streams' notifications, and each running producer. Stream
   contexts are pooled connection records, so handlers see the same
   `Request` and `Response` under both protocols.
6. **Applications.** An application implements `App`
   (`mojo_http/http/app.mojo`) and is bound at compile time. Each worker
   serves its own copy, so application state is worker-local and needs no
   locks. Once a request's head arrives, the application picks an endpoint:
   - **a synchronous handler** runs after the body (up to `max_body`) is
     buffered;
   - **an async handler** starts at once, on the same worker: an
     HTTP/1.1 connection's own task awaits it; an HTTP/2 or HTTP/3 stream
     and a WebSocket get a task each. It can await, read the body as it
     arrives, and stream the response.

   A typed `AsyncRoute` waits for input collection and validation
   before its `handle` method runs. For incremental reads as data
   arrives, use a lower-level [async handler](../examples/portable_app.mojo).

7. **Handles.** `Request`, `Response`, `Context` and `WebSocket` are a
   control record from a per-worker pool, plus its generation. When a
   request ends, its generation moves on. A handle kept too long then gets
   empty views and `ERR_CLOSED`, instead of reaching a connection that now
   serves someone else.
8. **WebSockets** (`mojo_http/http/websocket.mojo`). After the 101, the
   handler's task decodes frames from the input buffer, behind the request
   head (whose views stay valid), and sends whole frames through the
   connection's output buffer. When the handler returns, the connection
   finishes the closing handshake. Over HTTP/2 and HTTP/3 (RFC 8441, RFC
   9220) the WebSocket is a stream: the same code decodes the stream's
   DATA behind its head and queues frames on the stream, whose own flow
   control and backpressure apply; the connection's task finishes the
   closing handshake on the stream.
9. **Shutdown.**
   - `HttpServer.stop()` cancels everything at once.
   - `HttpServer.shutdown(grace_ms)` drains instead. It fixes a deadline,
     stops accepting, and closes idle connections. Requests in progress
     finish, with `Connection: close`. HTTP/2 connections get a GOAWAY, and
     open WebSockets a 1001. Whatever remains at the deadline is cancelled.

   The per-worker context is freed by whichever holder finishes last.

   **Signals.** `serve` drains on SIGTERM or SIGINT, so container and
   service-manager stops are graceful; a second signal stops at once. The
   runtime's own threads block both signals, and the main thread waits for
   them in `HttpServer.wait_for_signal` (`mojo_http/platform/signal.mojo`
   explains why that is enough even with the Mojo runtime's threads).
10. **Observability.** Each worker keeps its own counters (relaxed
    atomics), totalled by `HttpServer.stats()`. `App.on_response` sees every
    request's status, bytes, duration and completion. `AccessLog` is an
    application wrapper built on that hook. `Request.peer_ip`/`peer_port`
    come from accept, and `ProxyHeaders` resolves a trusted proxy's
    `X-Forwarded-For` and `X-Forwarded-Proto`.

## Where things are

| Topic | Code |
|---|---|
| Executor, tasks, timers | `mojo_http/runtime/executor.mojo`, `task.mojo`, `timer.mojo` |
| I/O waits and the poller | `mojo_http/runtime/io.mojo`, `io_wait.mojo`, `mojo_http/platform/poller.mojo` |
| Worker threads | `mojo_http/runtime/workers.mojo` |
| TCP and transports | `mojo_http/net/tcp.mojo`, `transport.mojo` |
| HTTP/1.1 parsing | `mojo_http/http/parser.mojo` |
| A connection: its state, sending, response assembly, the state machine | `mojo_http/http/server.mojo` |
| What a handler holds: `Request`, `Response`, `Context`, `Stream` | `mojo_http/http/handles.mojo` |
| A server from start to stop: `HttpServer`, workers, draining | `mojo_http/http/lifecycle.mojo` |
| Memory accounting and connection shedding | `mojo_http/platform/memory.mojo`, `mojo_http/http/budget.mojo`, `mojo_http/http/lifecycle.mojo` |
| The buffers connections borrow | `mojo_http/http/buffer.mojo` |
| Applications, router | `mojo_http/http/app.mojo`, `router.mojo` |
| Static files, access log, proxy headers | `mojo_http/http/static.mojo`, `access_log.mojo`, `proxy.mojo` |
| WebSockets | `mojo_http/http/websocket.mojo` |
| HTTP/2 | `mojo_http/h2/server.mojo`, `hpack.mojo`, `frame.mojo`, `stall.mojo` |
| HTTP/3 and QUIC | `mojo_http/h3/server.mojo`, `qpack.mojo`, `mojo_http/quic/conn.mojo` |
| The ASGI bridge | `mojo_http/asgi/bridge.mojo` (records, the worker endpoint, the host), `bridge_py.mojo` (the Python side), `mojo_http/runtime/notice.mojo` (wakes from other threads) |
| The API layer | `mojo_http/api/api.mojo` (routes, inputs, `Api`), `cleanup.mojo` (dependencies with cleanup), `multipart.mojo` (forms and uploads), `document.mojo` (JSON trees), `json.mojo`, `schema.mojo` and `openapi.mojo` (OpenAPI) |
| TLS 1.3 | `mojo_http/tls/session.mojo` (handshake and transport), `record.mojo`, `keys.mojo`, `kex.mojo`, `messages.mojo`, `ticket.mojo`, `crypto.mojo` (AWS-LC bindings) |
