# Repository guidelines

## Core principles

- **Follow the user's request.** Do not invent extra project rules, speculative abstractions, or unrequested process.
- **No compiler workarounds in library code.** This project builds with its own patched Mojo toolchain ([toolchain/README.md](toolchain/README.md)). If the compiler or standard library has a fault, fix it as a patch there (with a reproducer in `probes/` and a write-up in `docs/upstream-reports/`), and drop the patch once upstream fixes it. Do not contort `mojo_http/` around compiler bugs.
- **Built for speed and simplicity.** Keep hot paths allocation-free, keep abstractions thin, and avoid external dependencies (AWS-LC is the one native crypto dependency; Python stays inside the optional ASGI bridge).
- **One package, one source of truth.** When a standalone package is extracted, import it back as a dependency rather than maintaining two copies.
- **Keep docs and comments plain and direct.** Say what the code does, why a non-obvious constraint exists, and where its bounds are. Avoid robotic filler and overhedging.

## Mojo lifetime rule

Prefer typed pointers and `Span`/`StringSpan` over raw `Int` addresses. Converting a pointer to an `Int` drops its origin, so Mojo's ASAP destruction can free or drop stores to a local before the address is read (`last-use-address`). When an `Int` address is unavoidable, keep the owner alive past the read (`_ = x^`) and run `pixi run lint`.

## Verification

While iterating, run only the narrowest check that covers your edit (`pixi run test FILTER`, `pixi run test --reached`, or `pixi run lint PATH`) — do not re-run the full suite after every small change. Run the broader checks once the change is ready:

- `pixi run check` — pinned toolchain check, lint, generated tables, and unit tests
- `pixi run test FILTER` — targeted tests (`--reached` runs tests reachable from working-tree changes)
- `pixi run check-repo` — repo hygiene, tracked files, and Markdown links
- `pixi run lanes-affected` / `pixi run lanes` — protocol and interop lanes reached by a change
- `pixi run sanitize FILTER` — AddressSanitizer checks (run for lifetime, ownership, or wait-registration changes)

For performance claims, include before/after numbers and the workload. Keep generated environments, binaries, `.claude/`, and local home paths out of git.
