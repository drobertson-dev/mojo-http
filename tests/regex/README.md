# Regex corpus (`pattern=`)

`pattern=` follows Pydantic's string regex semantics: Rust's `regex` crate,
as pydantic 2.14.2 / pydantic-core 2.50.2 bundles it (regex 1.13.1,
regex-automata 0.4.18, regex-syntax 0.8.11). Agreed with mojo-native-http
in handoffs 59-60; both cores check their own engines against these files.

- [generate.py](generate.py) writes everything here, deterministically for a
  seed. It reads regex-syntax 0.8.11's `src/unicode_tables` (Unicode 16.0.0,
  checked by the crate's SHA-256) and asks Pydantic for every answer.
- `corpus.jsonl`: one row per (pattern, input), or per refused pattern:
  `id` (stable: a hash of the pattern and input), `source` (`case`, written
  by hand per syntax feature, or `generated`), `pattern`, `input`,
  `compile` (`ok`, `syntax` or `size`) and `match`.
- `limits.jsonl`: where Pydantic's limits fall: nesting (250 levels, a
  repeated group counting twice) and compiled size (10 MiB of its own
  automaton). Each core records its own size limit; they differ.
- `manifest.json`: the versions, the crate's checksum, the seed, the
  generator's digest, every output's digest, and what was checked against
  Pydantic. It checks:
  - every table at each range's ends and their neighbours, and at random
    points;
  - every alias in several spellings;
  - every simple case-fold pair.
- `mojo_http/api/regex_unicode.mojo`: the tables for this core's engine,
  compressed (gap and length per range, in base 32).

Regenerate (the crate from crates.io, about 0.35 MB):

```sh
curl -sSfLO https://static.crates.io/crates/regex-syntax/regex-syntax-0.8.11.crate
tar -xzf regex-syntax-0.8.11.crate
uv run --no-project --with pydantic==2.14.2 --with pydantic-core==2.50.2 \
    python -I tests/regex/generate.py --crate-file regex-syntax-0.8.11.crate --crate regex-syntax-0.8.11
```

A finite corpus shows compatibility; it doesn't prove all the syntax or all
of Unicode covered.
