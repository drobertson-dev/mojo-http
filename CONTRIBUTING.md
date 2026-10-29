# Contributing

Forks, issues and pull requests are welcome. Please read the
[maintenance policy](MAINTENANCE.md): review and responses are not guaranteed.

For a bug report, include a small reproducer, the platform, commit, Mojo
version and the command that failed. Remove private information from logs
before sharing them.

For a change, explain the problem and resulting behavior. Run `pixi run check`
and the relevant protocol tests. Run `pixi run sanitize` for lifetime,
ownership or wait-registration changes. For performance claims, include raw
before/after measurements and the workload, not only a throughput number.

The stock compiler is this project's default. Preserve the validated source
shapes described in [the async envelope](docs/PLAN.md#the-async-envelope-mojo-110-rechecked-on-120).
An optional candidate-compiler pass does not replace release-compiler checks.

Keep generated environments, binaries and local results out of commits.
Contributions use the repository's license unless explicitly stated otherwise.
