# Third-party code and dependencies

The project's own code is licensed under Apache 2.0 with the LLVM exception
([LICENSE](LICENSE)). It vendors no third-party code. The server sources
under `toolchain/fixtures/server-corpus/` are this project's own code, kept
as test input for the compiler.

| Component | Use and provenance | Notices |
|---|---|---|
| Modular Mojo 1.2.0, with this project's patches | Compiler, runtime and standard library: built by this project from Modular's Apache-2.0 WITH LLVM-exception sources (tag `mojo/v1.2.0`) with the patches in `toolchain/patches`, and installed from the archive `toolchain/dist.lock.json` pins. Not a release of Modular. The `mojo-http-asgi` wheel and the `mojo-http-toolchain` package carry it or its runtime libraries (`libKGENCompilerRTShared` and the two it loads) | Modular's license, notice and third-party notices, in the archive's `share/licenses/mojo/`; in the wheel, `mojo_http_asgi/_server/licenses/` |
| AWS-LC 5.12.0 | Cryptographic primitives for the TLS implementation (`libcrypto` only, never `libssl`). Installed by Pixi from conda-forge, pinned the same way. The `mojo-http-asgi` wheel carries its `libcrypto` | AWS-LC's licenses, shipped with the package; in the wheel, `mojo_http_asgi/_server/licenses/aws-lc/` |
| RFC 7541 | The HPACK static and Huffman tables (`mojo_http/h2/tables.mojo`, generated) and the HPACK test vectors are derived from the RFC. Its text is test data (`tests/h2/data/rfc7541.txt`) | [IETF Trust notice](licenses/rfc7541.txt) |
| RFC 9204 | The QPACK static table (`mojo_http/h3/tables.mojo`, generated) is derived from the RFC. Its text is test data (`tests/h3/data/rfc9204.txt`) | [IETF Trust notice](licenses/rfc9204.txt) |

## Test and benchmark tools

These are used by test lanes and benchmarks only; the server never imports
them. The lane scripts fetch them at pinned versions into the ignored
`build/` directory; nothing is vendored:
- h2spec (MIT): `scripts/h2-check.sh`;
- the Python `hyperframe` and `hpack` packages (MIT): `scripts/h2-check.sh`;
- tlsfuzzer (GPL-2.0) and tlslite-ng: `scripts/tlsfuzzer.sh`;
- BoringSSL's TLS test runner: `scripts/bogo.sh`.

The script headers give the exact revisions.

The Go programs under `bench/tools/` are this project's own and use the Go
standard library. The WebSocket and soak checkers use the Python standard
library.

The private keys under `tests/tls/data/` are public test fixtures for
`example.test`; [their README](tests/tls/data/README.md) says how they were
made. Never use them for anything real.
