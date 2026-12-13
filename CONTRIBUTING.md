# Contributing

Issues and pull requests are welcome.

## Building and testing

[Building and testing](docs/BUILDING.md) has the hosts, the prerequisites
and every task. In short:

```sh
pixi install --locked
pixi run toolchain-install   # the compiler
pixi run check               # lint, generated-table checks and tests
```

## Reporting a bug

Include a small reproducer, the platform, commit, Mojo version and the
command that failed. Remove private information from logs before sharing
them. Report a security problem privately, as [SECURITY.md](SECURITY.md)
says.

## Proposing a change

Use `async def` and `await` in [examples](examples/) and documentation
snippets. The [build guide](docs/BUILDING.md#building) explains the
compiler warning.

Explain the problem and resulting behavior. Run `pixi run check` and the
relevant protocol tests. Run `pixi run sanitize` for lifetime, ownership or
wait-registration changes. For performance claims, include raw before/after
measurements and the workload, not only a throughput number.

The compiler is the project's own toolchain (`pixi run toolchain-install`;
[toolchain/](toolchain/README.md)). A fault in it is fixed in the compiler,
with a reproduction, not worked around in this code.

Keep generated environments, binaries and local results out of commits.
Contributions use the repository's license unless explicitly stated otherwise.
