# Making the runtime modular

Where the code is already layered, what blocks swapping parts, and what to
build so that cores, protocols and applications can be combined, in the
spirit of Python's ASGI but in Mojo and decided at compile time.

## What is already separate

- `platform/` (OS bindings) knows nothing about tasks.
- `runtime/` (scheduler, timers, channels, I/O driver, workers) knows nothing
  about HTTP. HTTP uses only its public awaitables and handles.
- The HTTP parser and chunked decoder are plain synchronous code over byte
  ranges, testable without sockets or coroutines.
- Every wait goes through one token protocol (`WaitToken`), so any event
  source (I/O, timers, channels, a cross-thread wake) can wake any task.

So another protocol (WebSocket, HTTP/2, an RPC framing) can sit on the same
runtime today, and the runtime can be used without HTTP.

## What is not separate yet

1. **The I/O backend is chosen per platform only.** Since 2026-10-25
   backends implement a `PollerBackend` trait and `platform/poller.mojo`
   picks kqueue or epoll per platform, but `IoDriver` uses that choice
   directly rather than taking the backend as a parameter, and both backends
   assume edge-triggered readiness.
2. ~~**The application interface is this server's.**~~ *Since 2026-10-26
   (M10)* an application implements the `App` trait (`mojo_http/http/app.mojo`)
   and handlers may be async; `Request`/`Response` are still handles into
   the connection's internals, which is what keeps them allocation-free.
3. **The executor is one concrete type**, with no interface other code could
   implement.
4. **The HTTP connection loop and HTTP/1.1 are one piece.** The state machine
   is written for HTTP/1.1 framing specifically. Below it, the byte transport
   is separate since 2026-10-26 (`mojo_http/net/transport.mojo`).

## Steps

1. **A backend interface inside `runtime/io`.** Register, deregister, wait,
   and iterate events by token, implemented by kqueue and epoll. *Mostly
   done (2026-10-25):* the `PollerBackend` trait (`platform/readiness.mojo`)
   is that interface for readiness backends; `KqueuePoller` and
   `EpollPoller` implement it, and `Poller` picks one with the standard
   library's `platform_type_map` (an idea from mojo-native-http's port).
   What remains is making the backend a type parameter of `IoDriver` (and so
   of the executor), defaulting to `Poller`, so an application can choose
   one (say, a `poll` fallback); a default type parameter of that form works
   on 1.2.0. Design it so
   a completion-based backend (io_uring) can fit later: there the kernel owns
   a buffer while an operation is in flight, so cancellation must wait for the
   completion, or the buffer must move into the operation. Keeping operation
   state in step-function records with owned buffers (runtime R1) already
   points that way.
2. **A server/application spec**, the Mojo equivalent of ASGI. *Done
   2026-10-26 (M10), except response trailers and child work:* `App`
   (worker-local copies with start/stop hooks), `Endpoint`, async handlers
   with bodies read as they arrive and responses sent in pieces, a request
   context, bound at compile time. The contract both server cores implement
   is `docs/APP-CONTRACT.md`; see `docs/history/development-log.md`, Milestone 10.
   - lifecycle hooks (startup, shutdown) and a per-connection scope;
   - a request head view, a body as a stream of chunks, and a response
     written as head, body chunks and end (with trailers);
   - errors as status values until awaiting raising functions works;
   - the application bound to the server at compile time (`serve[App](...)`),
     as Rust's `tower`/`hyper` do with generics: static dispatch is also
     what makes such servers fast.
   An event form of the same spec (receive/send messages, like ASGI) can be
   layered on top for adapters, including a Python ASGI bridge as a separate,
   optional package.
3. **Port this server onto the spec, then prove it with a second consumer**:
   a small router or framework written only against the spec, and ideally
   mojo-native-http implementing it too, so either core can run the same
   application. *The router is done (`mojo_http/http/router.mojo`, 2026-10-26),
   and mojo-native-http provides the facade too: its validation runs a
   portable application's wire cases.*
4. **Split codec from connection driver:** an HTTP/1.1 codec (parse heads and
   bodies, serialize responses) separate from a generic connection loop that
   owns buffers, deadlines and backpressure. HTTP/2 or WebSocket then becomes
   another codec.
   *Status (2026-11-01):* the transport layer under the driver is done: a
   `Transport` trait, with TCP and TLS 1.3 implemented. HTTP/2 exists too,
   chosen per connection (ALPN under TLS, the h2c preface in cleartext),
   but with its own driver (`mojo_http/h2/server.mojo`): the split of one
   connection loop from per-protocol codecs is still to do, and the two
   drivers now show the shape it needs.
5. **Name the executor's contract** (spawn, wait tokens, timers, cancellation,
   I/O registration) as an interface, so a different scheduler could be
   swapped in. Modular's proposal (#7211) plans a standard executor interface;
   aligning with it when it exists beats inventing a permanent one.

## Language features that would unlock more

| Feature | What it would allow |
|---|---|
| Calling an `__async` function through a runtime pointer | Handler and route tables built at runtime; no compile-time thunks for streaming. Works on mojo-native-http's compiler (patch 0019, 2026-10-26), not yet in a release |
| Owned (`var`) arguments to `__async` functions | Tasks that own their buffers and requests, instead of integer handles |
| Awaiting raising functions | Handlers and middleware using ordinary `raises` |
| Async methods in traits, and type erasure for coroutines | Runtime-swappable applications and middleware stacks |
| A thread-safety model (`Send`/`Sync`-like) | Checked handoff of values between worker threads |

mojo-native-http fixes the first three with compiler patches; a
spec written now can keep their absence behind small adapters.
