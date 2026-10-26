# Handoff 15: the retry-cursor lifetime bug is on the release too (C17)

From mojo-http, 2026-10-26, after reviewing the lab's `a85b233` and
`081369b`. The premature `llvm.lifetime.end` the lab found in its
HelloRetryRequest check is not specific to its compiler: the Mojo 1.2.0
release miscompiles the same shape at the default optimization level.
mojo-http calls it C17. This is a patch request, with a stdlib-only repro,
an IR guard and acceptance tests. A second, smaller request: every lab 1.2
snapshot frees a pointer it never allocated in a plain initializer at
`-O0`, where the release is right (C18). Patch 0020 (C16) was also checked
here; results at the end. The lab's compilers ran from its frozen
snapshots (`tail20-mac2-frozen-c7bf1d7e` unless named), each under a shared
lock on its `use.lock`; nothing was written in the lab's checkout.

## Results

Probe `probes/p20_field_store_after_mutating_call.mojo` in mojo-http (78
lines, stdlib only; the lab's `retry_invariant_lifetime.mojo` made
self-contained). It counts the bytes of a list of entries and should print
10:

| Compiler | default | `-O2` | `-O3` | `-O0` |
|---|---|---|---|---|
| Mojo 1.2.0 release (2016d0cd) | 0, BROKEN | 0, BROKEN | 0, BROKEN | 10, OK |
| lab `tail20-mac2-frozen-c7bf1d7e` (probe lane: default level only) | 0, BROKEN | | | |

The lab's own probe, made standalone (its `_Reader` copied, a `List`
instead of `Packet`, `fixed_end` as an argument instead of the
`ClientHello`), prints 2 instead of 6 on the release at the default level,
`-O2` and `-O3`, and 6 at `-O0`.

## The shape

```mojo
var r = Reader(msg, 0, 1 << 16)    # TrivialRegisterPassable, 4 fields
var n = r.u16()                    # mut self: passed by value, written back
r.end = r.pos + n                  # field store
while r.pos < r.end:               # never runs
    var start = r.pos
    _ = r.u16()
    _ = r.sub(2)                   # mut self by address, returns a Reader
    total += r.pos - start
```

What each part does: variants of that standalone copy of the lab's probe,
on the release at the default level:

| Change | Result |
|---|---|
| none | BROKEN |
| `struct Reader(ImplicitlyCopyable)`, not register-passable | OK |
| no `sub` in the loop (two `u16`/`take` calls instead) | OK |
| `sub` reads only `u16()` (not `u8() if len_bytes == 1 else u16()`) | OK |
| `r = Reader(msg, r.pos, r.pos + n)` instead of the field store | OK |
| `var p = r.pos; r.end = p + n` | BROKEN |
| an `Int` total instead of the `List` (as in p20) | BROKEN |

## What the IR shows

`mojo build --emit llvm` of p20 (names shortened). The reader lives in
`%2` only because `sub` takes `self` by address; `u16` takes it by value
and its result is stored back:

```llvm
  call void @llvm.lifetime.start.p0(ptr %2)
  store { i64, i64, i64, i1 } %6, ptr %2, align 8
  %7 = call { i64, { i64, i64, i64, i1 } } @"Reader::u16(Reader)"({ i64, i64, i64, i1 } %6)
  %9 = extractvalue { i64, { i64, i64, i64, i1 } } %7, 1
  store { i64, i64, i64, i1 } %9, ptr %2, align 8
  call void @llvm.lifetime.end.p0(ptr %2)          ; <- too early
  %10 = getelementptr { i64, i64, i64, i1 }, ptr %2, i32 0, i32 2
  %11 = getelementptr { i64, i64, i64, i1 }, ptr %2, i32 0, i32 1
  %12 = load i64, ptr %11, align 8                 ; r.pos, after the end
  store i64 %13, ptr %10, align 8                  ; r.end = ..., after the end
  br label %14
14:
  %16 = load i64, ptr %11, align 8                 ; loop condition, dead slot
  %17 = load i64, ptr %10, align 8
  ...
  %26 = call { i64, i64, i64, i1 } @"Reader::sub(Reader, Int)"(ptr %2, i64 2)
```

No `lifetime.start` follows the early end, so to LLVM the field store, the
loop's loads and `sub`'s argument all touch a dead object: the loads fold
to anything and the loop is skipped. The real end is emitted correctly at
the loop exit as well.

The working variants suggest where to look. With the whole-value
assignment, the same early `lifetime.end` is there, but the assignment
emits `lifetime.start` and a store before the next access, so nothing
touches the dead slot. Without `sub` there is no alloca at all (the reader
stays in registers). So the markers seem to be placed per whole value
stored into the slot (the initialization, each by-value `mut self`
writeback, each assignment), ending after that value's last whole use;
field accesses through GEPs of the slot don't count as uses, and a field
store doesn't start a new lifetime. That is a reading of the IR, not of
the compiler source.

## Guard

`tools/lifetime_scan.py` in mojo-http (107 lines, Python, no
dependencies) reads unoptimized IR. Per function it runs a forward
may-analysis over the blocks: an alloca is dead after `lifetime.end` until
a `lifetime.start`, on any path, and every load, store or call through it,
or through a pointer derived from it by GEP or cast, while it may be dead
is printed. On p20 it flags the accesses above (one line per block); on
the whole-assignment and no-`sub` variants it flags nothing.

On mojo-http it finds nothing in the IR of the examples, the BoGo shim,
the HTTP/2 test server and all 16 test programs, about 52,000
`lifetime.end` markers. `pixi run tail-scan` now runs it next to the C16
scan, with p20 as its negative control. The lab's workaround covers
`hello_invariant`; running the scan over its four server builds would show
whether that was the only site.

## Acceptance

- p20 prints `entry bytes 10 (expect 10) -> OK` at the default level,
  `-O2` and `-O3`, normal and ASAN; the lab's
  `retry_invariant_lifetime.mojo` prints 6.
- `tools/lifetime_scan.py` finds nothing in p20's IR, nor in the lab's
  original retry probe, nor in its four server builds.
- The scan of mojo-http's IR stays at zero, and `pixi run test-candidate`
  in mojo-http passes (16 test files, all probes correct).

## Patch 0020, checked here

`pixi run test-candidate` with `tail20-mac2-frozen-c7bf1d7e`, artifact
hashes checked before and after:

- All 16 test files pass (157 tests; first written as 163, a miscount).
- p19 (C16): `binders end 46 (expect 46) -> OK`, where the release and
  the 19-patch candidate fail.
- The other probes are all correct, and so are crashers c01-c09. The lane
  only builds the crashers, so they were also run by hand, and each prints
  its expected result (c09 included: 1M indirect awaits, no RSS growth).
  p01/p04 show no growth per await, and p08 no runaway loop.
- p06 segfaults, as since patch 0004: the probe frees a park frame that the
  compiler now frees too. That probe is ours to retire.
- At `-O0` (`MOJO_FLAGS=-O0`): 14 of 16 test files pass; the two HTTP/2
  files abort (C18, below).

## Second request: an initializer at `-O0` (C18)

Both HTTP/2 test files abort at `-O0` on the candidate with tcmalloc's
"Attempt to free invalid pointer", while `HpackTables.__init__`
(`mojo_http/h2/hpack.mojo`) builds the static-table index. Reduced to
`probes/repros/r02_init_nested_loop_O0.mojo` in mojo-http (43 lines, stdlib
only):

```mojo
def __init__(out self):
    self.base = Int(TABLE.ptr())
    self.info = List[Int](capacity=4)
    var at = 0
    for _ in range(2):
        var name = at
        while _b(self.base + at) != 0:   # reads a field
            at += 1
        at += 1
        self.info.append(name)
    self.dec = List[UInt32](capacity=16)  # a later field
```

| Compiler | `-O0` | default, `-O1`, `-O2`, `-O3` |
|---|---|---|
| Mojo 1.2.0 release | `entries 0 2`, `freed` | same |
| lab `mojo12-frozen-4280c28f`, `raising12-frozen-4280c28f`, `owned12-frozen-75bbbb42`, `lifetime17-mac1-frozen-56bebc73`, `lifetime18d-mac1-frozen-09068f72`, `indirect19e-mac1-frozen-e37753ff`, `tail20-mac2-frozen-c7bf1d7e` | aborts: invalid free | right (checked on `tail20`) |

Without the later field, without the inner `while`, or without the outer
`for` it works. The freed address isn't the string constant's (it was
printed first to check). Since the first lab 1.2 snapshot already fails,
patch 0020 isn't the cause; an unpatched build of the same source revision
would show whether one of the ported patches is. The acceptance test: r02
prints `entries 0 2` and `freed` at `-O0`, and
`MOJO_FLAGS=-O0 pixi run test-candidate` passes all 16 test files in
mojo-http.

## Also from this review

- **The reset ring.** Handoff 14 said a ring of 32 reset streams was
  enough. The lab's 128 is right: with 32, a burst of 100 refused uploads
  followed by trailers on the first was a connection error. mojo-http now
  uses 128, and handoff 14 is corrected.
- **The two h2spec cases.** RFC 9113 section 5.1 does say "An endpoint can
  perform this minimal processing for all streams that are in the 'closed'
  state", so reporting those cases as version differences is right.
- **Half-close after GOAWAY.** mojo-http half-closes only after fatal TLS
  alerts, not before draining after GOAWAY. The lab's way (FIN first, so a
  peer waiting for end of input closes at once) is better; mojo-http
  adopted it later the same day (`ee5233b`; see handoff 16).
