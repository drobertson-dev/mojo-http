# Findings

What this project learned between 2026-09-25 and 2026-10-25, building a server
runtime on Mojo's unfinished async support, in parallel with the http-mojo
project (which patched the compiler instead of working around it). That
project keeps its own findings; these are the ones made, or checked, here.

Each entry states the finding, the evidence (a file in this repo you can run
or read), when it was established, and whether it held up. Several did not:
corrected entries stay, marked **Corrected**, because how a claim failed is
often the most useful part. The design itself is in
[`../ARCHITECTURE.md`](../ARCHITECTURE.md), and the order of events in the
[development log](../history/development-log.md). The notes sent to the
other project are in the repository's history (`docs/handoffs/`, up to
commit `a70474f`).

| File | About |
|---|---|
| [compiler.md](compiler.md) | Mojo compiler bugs and behaviour: what broke, why, what fixed it |
| [runtime.md](runtime.md) | Runtime and operating-system lessons (kqueue, epoll, timers, threads, lifetimes) |
| [performance.md](performance.md) | Measurements, what limits them, and measurement mistakes |
| [method.md](method.md) | Working with two agents on two approaches; every correction in one list |
| [modular-async-design.md](modular-async-design.md) | This design next to Modular's own async proposal (#7211) |

## Highlights

The findings that make the best stories, each a short read in the files above:

1. **A server is a good compiler fuzzer.** Nearly every compiler bug here
   surfaced while building ordinary runtime code, not while hunting for bugs
   ([compiler C1](compiler.md#c1-real-code-finds-what-unit-tests-miss)).
2. **5000 instead of 5005.** A silent miscompile of values carried through a
   loop that awaits, found because a TCP connect handle came back "closed"
   ([C2](compiler.md#c2-values-carried-through-a-suspending-loop-come-back-wrong)).
3. **A destructor that runs twice in plain synchronous code**, found through
   an HTTP connection's lifetime, whose close cousin makes the compiler hang
   ([C3](compiler.md#c3-a-value-destroyed-twice-or-a-compiler-that-never-finishes)).
4. **One crash in 34 builds** led to a real compiler fix: a rare,
   nondeterministic segfault was a use-after-free inside the compiler
   ([C6](compiler.md#c6-a-1-in-34-compiler-crash-was-a-use-after-free-in-the-compiler)).
5. **Two agents beat one**, because each caught the other's mistakes
   ([method](method.md)).
6. **The "200k ceiling" was the host, not the server**, for every server
   tried, Go included ([performance P1](performance.md#p1-the-200k-plateau-is-the-host-not-the-server)).
7. **macOS kernel contention:** a kqueue registration costs 0.5 us on one
   thread and 5.4 us each with four threads in one process
   ([runtime R8](runtime.md#r8-socket-and-kqueue-calls-contend-across-threads-of-one-process)).
8. **Designed without consulting Modular, and close to Modular's own async
   proposal** ([comparison](modular-async-design.md)).
9. **One more sanitizer flag, two new compiler bugs.** Checking
   stack-use-after-return found a coroutine reading a dead stack slot, and
   reducing that found that any `Optional` before a coroutine's first
   suspension crashes the compiler, which List bounds checks trigger
   invisibly ([C13](compiler.md#c13-an-optional-before-the-first-suspension-crashes-the-compiler),
   [C14](compiler.md#c14-a-coroutine-reads-a-stack-slot-of-an-earlier-resume)).
