# The patched toolchain

mojo-http builds on two compilers. The stock release (Mojo 1.2.0, from
`pixi install`) is the default. The patched toolchain is the same Mojo 1.2.0
source with this project's compiler and standard-library fixes applied; the
server built on it awaits a handler in the connection's own task
(`toolchain/patched/`, the async seam) and may use what the stock compiler
miscompiles or rejects ([the async envelope](../docs/ASYNC-ENVELOPE.md)).

This directory is the recipe for that toolchain and everything that checks
it. Nothing built is kept here: sources are fetched, and build products,
results and the selected toolchain stay under the ignored `build/toolchain/`.

```sh
pixi run toolchain-setup            # fetch, patch, build, validate, select
pixi run test-candidate             # this project's tests and probes on it
```

## What defines it

| | |
|---|---|
| Upstream | `https://github.com/modular/modular.git`, tag `mojo/v1.2.0`, revision `527d069ee11a41ac5320af1f9402db0a66b2b868` (Apache-2.0 WITH LLVM-exception) |
| `patches/mojo-1.2/` | 46 patches to the compiler and the standard library, applied in `series` order |
| `patches/linux/` | one patch to the Linux driver (an external ASAN runtime is linked first) |
| `toolchain.lock.json` | the pin: the revision, each patch's hash, and the hash every patched source file must have afterwards, per platform |
| `sanitizer.toml`, `sanitizer.lock` | the compiler-rt the ASAN checks link (a pixi environment of its own) |

`setup.py` refuses a source tree that differs from the lock in any file, so
two builds from this recipe compile the same source. The binaries are not
assumed to be reproducible byte for byte; each build's hashes are recorded.

## Building, validating, selecting

`pixi run toolchain-setup` does all three; each stage can be run alone.

| Stage | What it does | Time here |
|---|---|---|
| `--prepare-only` | clones the tag, applies the patches, checks every hash | a minute |
| `--build-only` | builds the compiler, `kgen-opt`, `kgen`, `kgen-translate` and `FileCheck` with the source tree's own Bazel | about 35 minutes from nothing, 8 jobs |
| `--validate-only` | runs every check below against that build, freezes a copy of it, and selects it if all pass | 45 minutes, and the time of upstream's tests when the compiler changed |

`--source-checkout PATH` reuses a source tree that already matches the lock
(and its Bazel cache). `--jobs` and `--memory-mib` bound the build. Needs:
`git`, `pixi`, `curl`, `unzip`, `zip`, `patch`, `pkg-config`, `rg`, `go`, a C
and C++ compiler; Linux x86-64 or ARM64 with glibc, or Apple Silicon macOS
(validated so far on linux-64).

A build is selected only by passing validation; the selection is
`build/toolchain/selected.json`, which names a frozen copy of the compiler,
its runtime libraries and its standard library with their hashes.
`toolchain/checks/candidate-mojo.py` is the compiler to call by hand: it
refuses to run if any of those bytes, or the recipe, has changed since.

## What validation runs

In order (`setup.py`), each writing its record under
`build/toolchain/results/`:

| Check | What it shows |
|---|---|
| `asan-link-regressions` | Linux: a program links against the locked compiler-rt and ASAN catches a planted overflow |
| `validate-mojo12` | the IR tests of the async lowering (`probes/*.mlir`, twice: with and without liveness), owned arguments and origins, indirect async calls; a matrix of reproducers and of the lab's own tests (`fixtures/astra/`: its runtime, TCP, HTTP/1.1 and application layers) at `-O3` and under ASAN; memory growth of repeated awaits; the echo server and client under load. Then freezes the build |
| `tail-parser-regressions` | the parser tests of patch 0020 |
| `handoff78`, `12`, `15`, `16` probes | suspension, argument, aggregate and field-store lifetimes: each reproducer at several levels, with ASAN, and its IR scanned |
| `handoff15-server-ir` | this project's servers (`examples/`, the WebSocket server, the BoGo shim) at `-O0` and `-O3`: no tail call receives a stack address, no stack slot is used after its lifetime ends |
| `owned-debug`, `capture`, `float-format`, `associated-field`, `global-drop`, `global-key`, `global-indexed`, `target-os`, `contextual-conditional` regressions | one compiler or standard-library fix each, at `-O0`, `-O3` and under ASAN |
| `loop-exit-regressions` | the loop passes (patches 0035 to 0046): the passes' own IR tests, every counted loop's pass count against simulation, no endless loop erased, the probes, the IR fuzzer (`fuzz/loops/`) and generated Mojo programs at `-O0` against `-O1` and `-O3` (`fuzz/mojo/`) |
| `upstream-tests` | Linux: upstream's own lit suites from the source tree (903 tests). Bazel runs a test again when the compiler or the test changed and keeps its result otherwise; the record says how many ran |
| `validate-application` | this project on the frozen build: every test with the patched seam, every probe and crasher (`scripts/candidate.sh`); every test with the stock seam; every test under ASAN |

## Layout

| Path | |
|---|---|
| `setup.py` | the stages above |
| `checks/` | the checks, and what they share (`candidate-mojo.py`, `controlled-source.py`, `source-build.py`, `freeze-candidate.py`, the sanitizer runtime, the IR scanners) |
| `probes/` | reproducers: Mojo programs and MLIR tests, one per fault fixed |
| `fixtures/` | frozen inputs: reduced crash cases, and `fixtures/astra/` (below) |
| `fuzz/` | the differential fuzzers of the loop passes |
| `patched/` | the patched seam of the server (`mojo_http_toolchain`): source, not part of the recipe |
| [NOTES.md](NOTES.md) | what each patch repairs and how each check came about |
| [PYTHON-ABI.md](PYTHON-ABI.md) | the separate check of the Python module boundary (patch 24) against several interpreters |

## Where it came from

Patches 1 to 34, the build and validation harness and most probes were
written by this project's companion, mojo-native-http ("the lab"), whose
server was the first thing built on this compiler; patches 35 to 46 are
this project's. The recipe moved here on 2026-11-22, from the lab's commit
`f0b1e8e` (its branch `compiler-lane/loop-exit`), with the same patches and
lock contents: the compiler built from this directory is byte for byte the
one validated there as `bootstrap-linux-64-20261122T030535536177Z`, and it
was validated again from here, with the checks as they are now, as
`bootstrap-linux-64-20261122T064526729514Z` (42 minutes: the build and the
upstream tests' results were already there).

Two things changed in the move. The lab validated the compiler on its own
server; here the application gate is this project's suite, and the servers
whose IR is scanned are this project's. And the lab's reproducers import its
async runtime, and its server is written in the style only the patched
compiler builds (an await anywhere, raising async functions, async calls
through a value), which this project's code mostly is not yet. So the part
of the lab that its compiler matrix built and ran is kept in
`fixtures/astra/` exactly as it was: its async runtime, its TCP, HTTP/1.1
and application layers, the 54 tests of them that run as plain programs,
and a few examples, with what those import (161 files, 1.9 MB; Apache-2.0
WITH LLVM-exception, as the lab). Its TLS, HTTP/2, HTTP/3 and API suites, which need the lab's own
harness, stayed there; this project's tests of those protocols run on the
patched compiler instead. The files in `fixtures/astra/` are compiler test
inputs, not part of mojo-http, and are not to be edited: a change to them
changes what the compiler is tested against.

Some names (`handoff15`, `m2`, `m4`) are the lab's milestones and are kept
so that its notes still point at the right files.
