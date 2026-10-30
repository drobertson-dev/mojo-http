# Companion projects

`mojo-http` and `mojo-native-http` are independent native Mojo HTTP server
implementations. Both own their scheduler and I/O paths and share the portable
`http_app` v1 contract. Their runtime details and additional APIs differ.

| Repository | Compiler approach |
|---|---|
| `mojo-http` | Stock Mojo 1.2.0 release; source shapes avoid known compiler defects |
| `mojo-native-http` | Pinned source compiler and standard library with local repairs; includes the patches and build/validation tooling |

The compiler project was previously called `http-mojo` ("the lab"); the
historical records here (findings, benchmarks, the development log) keep
that name. The optional `test-candidate` task
can use a validated sibling `mojo-native-http` checkout. Set `COMPILER_LAB`
to select another location, or `MOJO_CANDIDATE` to provide a launcher explicitly.
Neither is needed to build this repository with the release compiler.

See [the shared contract](APP-CONTRACT.md), [portable example](../examples/portable_app.mojo)
and [maintenance policy](../MAINTENANCE.md). Proposed v1.1 additions are not a
claim of portability across both implementations.
