# Companion projects

`mojo-http` and `mojo-native-http` are independent native Mojo HTTP server
implementations. Both own their scheduler and I/O paths and share the portable
`http_app` v1 contract. Their runtime details and additional APIs differ.

| Repository | Compiler approach |
|---|---|
| `mojo-http` | Stock Mojo 1.2.0 release by default, with source shapes that avoid known compiler defects; the same source on the patched Mojo 1.2 whose recipe it carries ([toolchain/](../toolchain/README.md)) |
| `mojo-native-http` | That patched compiler and standard library only; it is where the first 34 patches and the build and validation tooling were written |

The compiler project was previously called `http-mojo` ("the lab"); the
historical records here (findings, benchmarks, the development log) keep
that name. Since 22 November 2026 the patches, their lock and their checks
live in this repository, and the `test-candidate` task uses the toolchain
this checkout built. Set `COMPILER_LAB` to use another checkout's (a sibling
`mojo-native-http` is still found if this one has none), or `MOJO_CANDIDATE`
to provide a launcher explicitly. None of it is needed to build this
repository with the release compiler.

See [the shared contract](APP-CONTRACT.md), [portable example](../examples/portable_app.mojo)
and [maintenance policy](../MAINTENANCE.md). Both implementations carry v1.1.
