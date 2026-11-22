# CPython object-layout repair

Patch 24 addresses the companion's Handoff 27 crash in
`PythonModuleBuilder` construction. CPython's free-threaded build has a larger
object header even when its GIL is enabled. A build-time assumption about
`PyObject_HEAD` therefore cannot describe the library Mojo loads at runtime.

The patched standard library queries `PyBaseObject_Type.__basicsize__` through
the C API and caches the header size. It places the module-definition suffix
and aligned Mojo payload after that header. CPython initializes its own header;
Mojo does not write reference counts, mutexes or thread IDs. Type lookup uses
`PyObject_Type` and releases its temporary reference instead of reading a
hard-coded field offset.

Wrapped-object destruction releases the reference that `PyType_GenericAlloc`
took on the heap type. Reinitialization destroys the previous Mojo value.
Default initialization accepts an empty keyword dictionary. Module definitions
remain address-stable for the interpreter's lifetime, matching the existing
single-phase module contract.

## GIL policy

The repair preserves CPython's default `Py_MOD_GIL_USED` declaration. Normal
extension import on a free-threaded interpreter can therefore enable the GIL.
The embedding path preserves the interpreter's current GIL setting.

This is an ABI repair, not a claim that arbitrary Mojo callbacks or shared
wrapped values are thread-safe. The global Mojo type registry and mutable
payload access still require external synchronization if the caller forces
the GIL off. No `Py_MOD_GIL_NOT_USED` opt-in is added. See CPython's
[free-threaded extension requirements](https://docs.python.org/3.14/howto/free-threading-extensions.html).

## Regression matrix

Install regular and free-threaded CPython separately, then pass their
executables to the selected compiler's test harness:

```sh
pixi run python3 toolchain/checks/python-abi-regressions.py local-python-abi \
  --python /path/to/python3.14 \
  --python /path/to/python3.14t
```

Use a new result label for each run. The harness does not install interpreters.
It requires both builds, compiles O0/O3 normal and AddressSanitizer executables,
and runs the same binary with regular Python and with the free-threaded GIL
both disabled and enabled. It uses CPython's debug allocator as well.

The cases cover module functions, exceptions, builtin conversions, wrapped
value access, retained aliases, uninitialized objects, reinitialization,
2,000 repeated object lifetimes and heap-type reference balance. An O3 shared
extension separately checks import and the default GIL declaration. These are
single-threaded correctness tests.

AddressSanitizer checks memory access with process-exit leak detection disabled
in this Python-only harness. The embedding runtime does not shut down CPython
or its process-lifetime type/method registry. An import-only Linux probe also
reports leaks with the previous compiler; the binding probe identifies retained
registry, method-table and module-definition allocations. This is not a clean
process-exit leak result. `--leak-check` enables the unsuppressed diagnostic and
returns failure when those leaks are reported. The payload destructor and
regular-Python heap-type reference assertions still check 2,000 object lifetimes.
Native runtime/server sanitizer settings are unchanged.

The payload defines its own representation. An independent pre-existing O0
failure in `String.write_repr_to` also affects automatic representations of
structs with String fields. It reproduces without Python and with the previous
accepted compiler; O3 passes. The small input is retained as
[`string_repr_o0.mojo`](probes/string_repr_o0.mojo). This failure remains
unresolved and is not classified as an expected pass in any existing gate.

Logs, exact interpreter/library identities, source hashes and binary hashes
are retained under `build/toolchain/results/<label>/`. The other
gates are part of `pixi run toolchain-setup`; the Python matrix is separate
because free-threaded CPython is not a server or build dependency.

## Recorded run, 31 October 2026

The lab's validation record (`docs/provenance/python-abi-validation.json` there) retains
37 successful execution cases across macOS ARM64 (regular Python 3.12/3.14
and free-threaded 3.14) and Linux ARM64 (regular and free-threaded 3.14).
Both builds use O0/O3 normal and ASAN executables plus O3 extension imports.
Free-threaded embedding runs cover both GIL settings; extension imports also
verify that the default declaration enables the GIL when it was disabled.

The lab's raw archive (`bench/reference/2026-10-31/python-abi-validation.tar.gz`)
contains the logs, input hashes, compiler manifests and original crash
reproduction. An unsuppressed Linux import-only diagnostic reported 788,523
bytes in 215 allocations with the previous compiler and 789,083 bytes in 216
allocations with this patch. Both failed exit-leak checking despite completing
their assertions. The Python memory-access passes above do not override that
separate result.
