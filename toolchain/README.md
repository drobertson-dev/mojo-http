# The toolchain

mojo-http is built with one compiler, and this is it: Mojo 1.3.0's source
with 49 fixes, a build option, a change to the spelling of two keywords,
three code generation changes and, on Linux, one driver patch.
Modular's own 1.3.0 release miscompiles or rejects what this code is
written in
([the record](../docs/ASYNC-ENVELOPE.md)); Modular's release was the
project's default compiler up to 0.0.3 (1.2.0 then), with every fault
worked around in the code, and is now used only to show the faults
(`pixi run -e stock probes-stock`).

This directory is the recipe for the toolchain and everything that checks
it, and its launcher for the checkout (`bin/mojo`, which the pixi
environment puts on the path: [activate.sh](activate.sh)). Nothing built is
kept here: sources are fetched, and build products, results and the
selected toolchain stay under the ignored `build/toolchain/`.

```sh
pixi run toolchain-install          # the pinned archive, fetched, checked and unpacked
pixi run toolchain-setup            # fetch, patch, build, validate, select
pixi run test-candidate             # this project's tests and probes on a new build
pixi run toolchain-pack             # the selected toolchain as an archive
pixi run package-conda              # the toolchain and the library as conda packages
```

Only `toolchain-setup` builds a compiler. A checkout that wants to use the
toolchain, not change it, needs `pixi run toolchain-install` and nothing
else.

**Platforms.** Linux x86-64 so far. Linux ARM64 and macOS (Apple silicon)
are to come: the same recipe, built and validated on each, then packed and
pinned (`dist.py` still has to learn macOS's layout, where the libraries
are found another way). Until then nothing builds there.

**Moving to a new Mojo.** The pin moves at Modular's releases, not with
its nightlies: at each release the patches it has made unnecessary are
dropped, the rest are carried over, and the standard-library changes are
followed in this code (`probes/README.md` has the last look at a nightly).
Which patches a release has made unnecessary is not a matter of opinion:
every patch has a reproduction, and the reproductions run on Modular's own
compiler (`pixi run -e stock probes-stock`), where one that gives the
right answer has no more need of its patch. A patch with several parts is
judged part by part, and the fuzzers (`fuzz/`) are run on the new compiler
before any patch is called unnecessary: a report's one program can pass
where the fault is still there. The move from 1.2.0 to 1.3.0 (18 December
2026) dropped 28 of 78 patches, carried 50, and added one for a fault in a
pass 1.3.0 rewrote ([the notes](NOTES.md#on-mojo-130) say which and why).
A new compiler also has to be shown the test runner's rule for what a
program is built from before any build is kept
(`pixi run python3 tests/buildkey.py prove`).

**The end of this toolchain.** It exists until Modular's compiler does
what it does, and no longer. The patches are not a fork to be kept up:
they shrink at each release, and when a release of Modular's builds this
code and gets every reproduction right, the project is built with
Modular's compiler again, this directory is retired, and the packages stop
bringing a compiler of their own.

**Function alignment.** `--align-functions=BYTES` (patch 0077)
starts every function of a program at a multiple of BYTES. A function's
place within a cache line otherwise follows the size of all the code
before it, and the same source runs a few percent faster or slower from
one build to the next; this project's shipped builds pass 64
([building](../docs/BUILDING.md)). A build without the option is the same
program, so the patch holds nothing to this toolchain: it is carried while
Modular's compiler has no equivalent, and dropped with the rest.

**Keyword spelling.** `async` and `await` compile without the warning Mojo
gives those spellings (patch 0078). They are the same keywords as
`__async` and `__await`, which never warned, and they are what this
project's documentation writes. The patch changes no generated code.

**Code generation.** Patches 0080 through 0082 reduce the storage of
suspended tasks, copies across calls and byte-at-a-time copies at the
end of a buffer. See [the measurements and removal criteria](NOTES.md#code-generation-on-mojo-130).
To inspect a new Modular release, run the same three programs with it.

```sh
pixi run -e stock python3 toolchain/checks/codegen-costs.py --observe .pixi/envs/stock/bin/mojo
```

The application gate runs these programs with the candidate compiler
and requires their checks on generated code to pass as well.

**A fault in the compiler** is fixed here, as a patch with a reproduction
(`probes/`, and an IR test where one fits), and written up for Modular
([docs/upstream-reports/](../docs/upstream-reports/README.md): one
directory a fault, with the report, its program and the patch, sorted by
what Modular's nightly does with it; `pixi run -e nightly
upstream-reports-nightly` runs them again); it is not worked around in the
server's code.

## What defines it

| | |
|---|---|
| Upstream | `https://github.com/modular/modular.git`, tag `mojo/v1.3.0`, revision `10bc34d0f7556a865a901890a862fc7d1e4fe06b` (Apache-2.0 WITH LLVM-exception) |
| `patches/mojo-1.3/` | 54 patches to the compiler and the standard library, applied in `series` order (a patch keeps the number it had on 1.2.0) |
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

## An archive that installs by unpacking

Building the toolchain takes a C++ toolchain, Bazel and most of an hour.
Using it should take neither: `pixi run toolchain-pack` turns the selected
toolchain into `build/toolchain/dist/mojo-http-toolchain-<mojo
version>-<recipe>-<platform>.tar.xz` (69 MiB for linux-64), which is used
by unpacking it anywhere and running its `bin/mojo`.

```sh
tar -xJf mojo-http-toolchain-1.3.0-c5d863d20878-linux-64.tar.xz
mojo-http-toolchain-1.3.0-c5d863d20878-linux-64/bin/mojo build -I . app.mojo -o app
```

| In it | |
|---|---|
| `bin/mojo` | a shell script that sets the compiler's paths from where it is itself, so the directory can be moved, mounted read-only or reached through a symbolic link; it also clears the settings of any other Mojo installation (an activated pixi environment's `MODULAR_HOME`), turns telemetry and crash reporting off (this is not Modular's build), and keeps the compiler's cache in `~/.cache/mojo-http-toolchain`, so that nothing ever writes in the directory. It refuses a path with a comma or a colon in it (the compiler's path lists and a built program's run path are split there), and an environment with no home directory and no cache directory named |
| `libexec/mojo-full`, `lib/` | the compiler, the shared libraries it is linked against (LLVM, MLIR and four smaller ones, as in Modular's release), the four libraries a built program loads, and `lib/mojo/std.mojoc`, all of the validated build |
| `share/mojo-http-toolchain/` | `manifest.json` (the upstream revision, the recipe's hash, each patch's hash, the validated build's label and file hashes, what the binaries need of the system), `SHA256SUMS` (`sha256sum -c` checks an installation), the patches and the lock they were applied from, and a README for whoever has only the archive |
| `share/licenses/mojo/` | Modular's `LICENSE` and `Third-Party-Notices` as they are at the pinned revision, and a notice of what was changed |

Nothing is rebuilt to make it. The standard library is the validated file.
The ten binaries are the validated ones without their debug sections,
which are 272 of their 633 MiB and, being compressed already, most of what
there would be to download. `strip --strip-debug`
removes them (and the static symbols that describe them), and `dist.py`
then compares each packed binary with the validated one in the two ways it
is used. As the system loads it: the same program headers, the same entry
point, and the same bytes in every segment (the ELF header's three
section-table fields aside, which nothing reads at run time). As a linker
reads it (`cc` reads a library's sections when it links a program against
it): every allocated section under the same name, with the same type,
flags, address, offset, size, links and contents (`strip` writes an init
array's entry size as 8 where the linker left 0, and may move the nominal
offset of a section that has no bytes in the file; both are let through).
The comparison is first shown to fail: four copies of each runtime library, with
one loaded bit, the entry point, a program header's flags or the dynamic
symbols' size changed, must each be refused. The manifest records the
check and both sets of hashes. `--keep-debug` packs the validated bytes
untouched (an archive of 217 MiB, named `...-debug`, which is never the
pinned one). Packing the same selection twice on one machine gives the
same archive, byte for byte (the xz library's version decides the
compressed bytes). The archive timestamp comes from the build label.
When a custom `toolchain-setup --label` omits that timestamp, the packer
uses the start time recorded by application validation.

It needs glibc 2.35 and GCC 12's libstdc++ (read from the binaries at
packing, and stated in the manifest), and a `cc` to link with.
`mojo run`, `build`, `precompile`, `doc` and `demangle` work; the debugger,
the REPL, the formatter and the language server are not built here.

**What checks it.** Packing and installing each build and run three
programs with it from an empty directory and an empty environment (a plain
one, an async one, and the `known-exits` probe, which the released compiler
gets wrong: it tells which compiler ran).
`python3 toolchain/checks/archive-containers.py` uses the archive in stock
containers of Ubuntu 22.04 and 24.04, Debian 12 and Fedora, as another
user, on a path with a space in it, with only that distribution's `gcc`
and `xz` added: `tar` unpacks it, `sha256sum` checks it, and it builds and
runs a plain program, three probes and this project's parser tests, and
compiles three of its servers. On Rocky Linux 9, whose glibc is 2.34, the
compiler must refuse to start, and its loader names the library that is
too old. And `MOJO_HTTP_TOOLCHAIN=<unpacked> pixi run test-candidate` runs
this project's whole suite, probes and crashers on it (as `pixi run check`
and `pixi run probes` do every day on the pinned one).

**The pin, and where the archive is.** `pixi run toolchain-pack --pin`
writes the archive's SHA-256, and that of its list of files, to
`dist.lock.json`, with the name of the release of this repository that
holds the archive (`toolchain-<mojo version>-<recipe>`, one release for a
recipe, an asset for each platform) and the toolchain's revision, which
goes up by one with each recipe pinned. `pixi run toolchain-install`
downloads the pinned archive from that release if it is not in
`build/toolchain/dist` already (over HTTPS from the address in the pin,
or from `MOJO_HTTP_TOOLCHAIN_URL`, a mirror's directory; with `gh` where
an anonymous download is refused), and installs only the archive with the
pinned hash (`toolchain-install ARCHIVE --sha256 HEX` for another): it
unpacks it aside, checks it and tries it out there, and only then puts it
in place. The check of an unpacked toolchain
(`python3 toolchain/dist.py check DIR`) is strict: every listed file with
its listed bytes, executable or not as listed, nothing set-id or writable
by everyone, and nothing else in the directory at all but the lock the
compiler holds on its settings file while it reads it. `pixi run
test-candidate` then finds the installed toolchain on a machine that has
built none of its own, checks it before and after the run, and fails,
saying why, if what is installed is not the pinned one, has a changed
file, or was built from another recipe than the checkout now has. So
wherever the archive is kept, what it must be is in this repository.
After a new pin, the archive is attached to its release by hand (`gh
release create toolchain-... --latest=false ARCHIVE ARCHIVE.sha256`).
macOS and Linux ARM64 archives are not made yet (macOS finds its libraries
another way: `dist.py` says so and stops).

## As conda packages

`pixi run package-conda` (`scripts/package-conda.sh`) builds two conda
packages into `build/conda`, a channel on disk, and tests each in an
environment of its own. Nothing is uploaded.

| Package | |
|---|---|
| `mojo-http-toolchain` (`recipe/toolchain/`) | the pinned archive's tree under `opt/mojo-http-toolchain`, and `bin/mojo-patched`, a link to its launcher. Version: Mojo's with the pin's revision (`1.3.0.5`); the build string carries the recipe's hash. rattler-build is told to relocate nothing, and the package's test holds the installed files to the archive's own `SHA256SUMS` |
| `mojo-http` (`recipe/recipe.yaml`) | `mojo_http`, `http_client` and `http_app` precompiled by that compiler, in the toolchain's own `lib/mojo`, beside its standard library; and `mojo-http-lint`. It depends on exactly that toolchain (a `.mojoc` works only with the compiler that built it). Its test builds two examples with `mojo-patched` and no `-I`, serves a request, and runs the lint |

So a project gets the library and its compiler with one dependency:

```sh
pixi add mojo-http                  # brings mojo-http-toolchain
mojo-patched build -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lcrypto-awslc \
    -Xlinker -rpath -Xlinker $CONDA_PREFIX/lib app.mojo -o app
```

The toolchain is under `opt/` with a command of its own, not in the place
of `mojo`, so that it shares an environment with Modular's release:
Modular's `mojo`, its formatter and its language server stay what they
are. The package states no `__glibc`
requirement, as Modular's does not: pixi takes glibc 2.28 as the system's
unless a project says otherwise, and the requirement would make `pixi add`
fail for everyone; on a system that is too old the compiler says which
library it misses.

## What validation runs

In order (`setup.py`), each writing its record under
`build/toolchain/results/`:

| Check | What it shows |
|---|---|
| `asan-link-regressions` | Linux: a program links against the locked compiler-rt and ASAN catches a planted overflow |
| `validate-compiler` | the IR tests of the async lowering (`probes/*.mlir`), owned arguments and origins, indirect async calls; a matrix of reproducers and of the server corpus's tests (`fixtures/server-corpus/`: its runtime, TCP, HTTP/1.1 and application layers) at `-O3` and under ASAN; memory growth of repeated awaits; the echo server and client under load. Then freezes the build |
| `tail-parser-regressions` | the parser tests that patch 0020 changes, each by its own RUN lines (the few that need more than the tools, lit itself, are left to `upstream-tests`) |
| `suspension-lifetime`, `argument-lifetime`, `aggregate-lifetime`, `field-store` probes | suspension, argument, aggregate and field-store lifetimes: each reproducer at several levels, with ASAN, and its IR scanned |
| `server-ir` | this project's servers (`examples/`, the WebSocket server, the BoGo shim) at `-O0` and `-O3`: no tail call receives a stack address, no stack slot is used after its lifetime ends |
| `owned-debug`, `capture`, `float-format`, `associated-field`, `global-drop`, `global-key`, `global-indexed`, `target-os`, `contextual-conditional` regressions | one compiler or standard-library fix each, at `-O0`, `-O3` and under ASAN |
| `loop-exit-regressions` | the loop passes (patches 0035 to 0045 and 0079): the passes' own IR tests, every counted loop's pass count against simulation, no endless loop erased, the probes, the IR fuzzer (`fuzz/loops/`) and generated Mojo programs at `-O0` against `-O1` and `-O3` (`fuzz/mojo/`) |
| `coroutine-shape-regressions` | the coroutine lowering, `simplify-cf`, the lifetime check's loops, the jumps of `comptime for` and a `finally` clause that always jumps (patches 0049 to 0053, 0060, 0062, 0063, 0067 to 0069 and 0074): probes p32 to p42 and crashers c17 to c25, each at the levels it names and under ASAN |
| `library-regressions` | the standard library, the lifetime check and the expansion of `comptime for` (patches 0054 to 0059, 0061, 0063, 0064 and 0067 to 0075): the source tree's test files that those patches add or that test what they change, at `-O1` and under ASAN (`os.listdir`'s read past its buffer shows there only) |
| `upstream-tests` | Linux: upstream's own lit suites from the source tree (1,230 tests, among them the ones this recipe's patches add: patch 0077's two are checked nowhere else). Bazel runs a test again when the compiler or the test changed and keeps its result otherwise; the record says how many ran |
| `validate-application` | code generation and runtime checks (`checks/codegen-costs.py`), tests, probes and crashers (`scripts/candidate.sh`), and tests under ASAN |

## Layout

| Path | |
|---|---|
| `setup.py` | the stages above |
| `dist.py`, `dist.lock.json` | the archive: `pack`, `fetch`, `install`, `check`, `installed`; and the archive pinned per platform, its release and the toolchain's revision |
| `checks/archive-containers.py` | the archive used in stock distribution containers (needs docker; not part of `setup.py`) |
| `checks/` | the checks, and what they share (`candidate-mojo.py`, `controlled-source.py`, `source-build.py`, `freeze-candidate.py`, the sanitizer runtime, the IR scanners) |
| `probes/` | reproducers: Mojo programs and MLIR tests, one per fault fixed |
| `fixtures/` | frozen inputs: reduced crash cases, and `fixtures/server-corpus/` (below) |
| `fuzz/` | the differential fuzzers of the loop passes |
| `bin/mojo`, `activate.sh` | `mojo` in the checkout's pixi environment: runs the pinned toolchain that `toolchain-install` unpacked (or `MOJO_HTTP_TOOLCHAIN`), and links the locked ASAN runtime for `--sanitize address` |
| [NOTES.md](NOTES.md) | what each patch repairs and how each check came about |
| [PYTHON-ABI.md](PYTHON-ABI.md) | the separate check of the Python module boundary (patch 24) against several interpreters |

## The validated build and the server corpus

The pinned compiler was validated with the checks above as
`bootstrap-linux-64-20261219T050509379185Z`. The application gate is this
project's suite, and the servers whose IR is scanned are this project's.

The compiler matrix also builds and runs a second body of code, kept in
`fixtures/server-corpus/`: an async runtime, TCP, HTTP/1.1 and application
layers, the 54 tests of them that run as plain programs, and a few
examples, with what those import (161 files, 1.9 MB). It is this project's
own code, written in the style only the patched compiler builds (an await
anywhere, raising async functions, async calls through a value). The files
in `fixtures/server-corpus/` are compiler test inputs, not part of the
mojo-http library, and are edited only to follow the standard library when
the pin moves to a new Mojo (as on the move to 1.3.0): any other change to
them changes what the compiler is tested against.

`m2` and `m4` in some file names are stage labels of the compiler work.
