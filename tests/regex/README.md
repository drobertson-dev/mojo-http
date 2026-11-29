# Regex corpus (`pattern=`)

`pattern=` follows Pydantic's string regex semantics: Rust's `regex` crate,
as pydantic 2.14.2 / pydantic-core 2.50.2 bundles it (regex 1.13.1,
regex-automata 0.4.18, regex-syntax 0.8.11). The engine
(`mojo_http/regex/engine.mojo`) is checked against these files.

- [generate.py](generate.py) writes everything here, deterministically for a
  seed. It reads regex-syntax 0.8.11's `src/unicode_tables` (Unicode 16.0.0,
  checked by the crate's SHA-256) and asks Pydantic for every answer.
- `corpus.jsonl`: one row per (pattern, input), or per refused pattern:
  `id` (stable: a hash of the pattern and input), `source` (`case`, written
  by hand per syntax feature, or `generated`), `pattern`, `input`,
  `compile` (`ok`, `syntax` or `size`) and `match`.
- `limits.jsonl`: where Pydantic's limits fall: nesting (250 levels, a
  repeated group counting twice) and compiled size (10 MiB of its own
  automaton). The engine's own size limit is another.
- `manifest.json`: the versions, the crate's checksum, the seed, the
  generator's digest, every output's digest, and what was checked against
  Pydantic. It checks:
  - every table at each range's ends and their neighbours, and at random
    points;
  - every simple case-fold pair;
  - the aliases (`aliases`), in these groups:
    - the 121 Boolean property names: as listed, in upper case, with an
      `Is` prefix, as the long form, and as the long form spaced;
    - the 13 names of the properties queried by value (General_Category,
      Script, Script_Extensions, Age and the three breaks): in four
      spellings, each with every value that has a table;
    - the 874 value aliases: as listed, and in upper case with spaces;
    - the 137 names of properties regex-syntax doesn't support, refused
      with a value.
- `mojo_http/regex/unicode.mojo`: the tables for the engine, compressed
  (gap and length per range, in base 32).
- [test_regex.mojo](test_regex.mojo) (run by `tests/run.sh`): what the
  engine spends, in counts of its own work: the NFA states live over a
  search, what a search's DFA cache holds, and what a compile lists.

Regenerate (the crate from crates.io, about 0.35 MB):

```sh
curl -sSfLO https://static.crates.io/crates/regex-syntax/regex-syntax-0.8.11.crate
tar -xzf regex-syntax-0.8.11.crate
uv run --no-project --with pydantic==2.14.2 --with pydantic-core==2.50.2 \
    python -I tests/regex/generate.py --crate-file regex-syntax-0.8.11.crate --crate regex-syntax-0.8.11
```

A finite corpus shows compatibility; it doesn't prove all the syntax or all
of Unicode covered.

`check.py` compares each row's compilation exactly: `ok`, `syntax` and
`size` must each be Pydantic's. A size refusal where Pydantic compiles, or
the reverse, is reported as a size-limit difference. It fails the check:
none is recorded today. The oracle must also exit with status 0.
