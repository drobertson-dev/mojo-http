# Companion projects

`mojo-http` and `mojo-native-http` are independent native Mojo HTTP server
implementations. Both own their scheduler and I/O paths and share the portable
`http_app` v1 contract. Their runtime details and additional APIs differ.

| Repository | Compiler approach |
|---|---|
| `mojo-http` | Its own toolchain since 22 November 2026: Mojo 1.2 with the compiler and standard-library patches whose recipe it carries ([toolchain/](../toolchain/README.md)). Until then, Modular's 1.2.0 release, with source shapes that avoided its defects |
| `mojo-native-http` | That patched compiler and standard library from the start; it is where the first 34 patches and the build and validation tooling were written |

The compiler project was previously called `http-mojo` ("the lab"); the
historical records here (findings, benchmarks, the development log) keep
that name. Since 22 November 2026 the patches, their lock and their checks
live in this repository, which builds with nothing else
([docs/BUILDING.md](BUILDING.md#the-toolchain)).

See [the shared contract](APP-CONTRACT.md), [portable example](../examples/portable_app.mojo)
and [maintenance policy](../MAINTENANCE.md). Both implementations carry v1.1.
