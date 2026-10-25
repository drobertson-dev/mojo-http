# This design next to Modular's async proposal

Modular published "Designing async in Mojo" (draft, 2026-10-01;
`Mojo/proposals/async-design.md`, tracking issue modular/modular#7211) after
this runtime was already built. The runtime was designed from the compiler's
behaviour and a server's needs, without that document. The overlap:

| Modular's proposal | This runtime |
|---|---|
| Stackless coroutines: the compiler generates state machines with frames | Uses exactly those; no stacks of its own |
| "The compiler generates coroutines; the library schedules them" | The whole runtime is library code over the compiler's coroutines |
| A library task connects to the coroutine through `co.resume`, a two-pointer completion callback (`co.get_callback_ptr`), result/error slots and `co.destroy` | The single bridge module, `runtime/_coro.mojo`, uses those same operations: it installs the completion callback, sets the result slot and resumes and destroys frames |
| Two workloads; the event-driven one is "client requests in a server, waiting on socket readiness or timers; an event loop wakes the task waiting on each event" | That is this executor: kqueue readiness and a timer heap wake the task holding the matching wait token |
| Pluggable executors: users write their own schedulers against a stable interface | A user-written executor, which is what such an interface would need to support (no stable interface exists yet) |
| Cancellation explicit, coroutines clean up after themselves | Cancellation is a request; tasks observe it at their next wait and return normally |
| Cold start by default; an optimization turns cold starts into hot starts | Most compiler bugs found here and in http-mojo are in the hot-start path ([compiler C5](compiler.md#c5-non-inlined-awaited-children-leak-runaway-loop-crashes)) |
| A thread-safety model like `Send`/`Sync` | Not available; `spawn` accepts only coroutines that borrow nothing, a small compile-time check in that direction, and one executor per thread with no task migration |
| Type erasure (storing different futures together) is an open question | Hit directly: async functions can't be called through a runtime pointer ([compiler C8](compiler.md#c8-async-functions-cant-be-called-through-a-runtime-pointer)) |
| Fallible coroutines "work today" but the interface is unstable | Awaiting a raising helper fails to compile ([compiler C9](compiler.md#c9-still-open-on-every-compiler-tried)) |
| Async without `malloc` | Not attempted: frames come from the compiler runtime's allocator; task records and buffers are pooled |

Differences in approach: the proposal's examples run tasks on AsyncRT's
thread pool (`create_task`, `TaskGroup`), and want tasks to be both pollable
(for pull-based schedulers) and wakeable; this runtime is thread-per-core and
shared-nothing, and push-only (wait tokens, no polling).

The convergence is not a coincidence: the compiler exposes one coroutine
mechanism, and an event-driven server on top of it is pushed toward the same
shape. It does suggest the lessons here (which compiler paths break, which
patterns stay inside what works, what a server needs from the language) are
directly relevant to Modular's design, which asks for exactly such use cases.
