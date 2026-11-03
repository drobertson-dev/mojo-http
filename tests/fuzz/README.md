# Differential fuzzing

`pixi run fuzz` sends random inputs to mojo_http.api's parsers and to the
reference each one follows, and groups the answers that differ. It needs
[uv](https://docs.astral.sh/uv/) for the references (FastAPI 0.162.0,
python-multipart 0.0.33, Pydantic 2.14).

```sh
pixi run fuzz                                         # every target, 2000 cases each
pixi run fuzz --target json --iterations 20000 --seed 7
```

## Targets

| Target | Ours | Reference |
|---|---|---|
| `multipart` | the multipart parser, fed the body whole and in random pieces (the two must agree) | Starlette's `MultiPartParser` (python-multipart): the parts, or its 400 |
| `dates` | `Date`, `DateTime`, `UUID` from text and from JSON values | Pydantic's `date`, `datetime`, `UUID`, the JSON values as FastAPI hands them over (`json.loads`, then validation) |
| `scalars` | `Int`, `Float64`, `Bool` from text (a query parameter) | Pydantic's `int`, `float`, `bool` |
| `floats` | a `Float64` written as JSON | Python's `repr` (FastAPI's responses go through `json.dumps`) |
| `json` | a JSON request body, as the server reads it (`_body_bytes`) | FastAPI itself (`TestClient`), with tests/fuzz/fuzz_app.py's model |
| `base64` | HTTPBasic's credentials, decoded (`b64decode`) | Python's `base64.b64decode`, not strict, as FastAPI calls it |
| `response` | a response as the outbound client reads it, whole and in pieces (`read_response`) | h11, as a client whose connection closes after it |
| `regex` | `pattern=`'s engine (mojo_http/api/regex.mojo): random patterns (some with syntax noise) compiled, then random inputs matched, by both its matchers | Pydantic (pydantic-core's Rust regex) |

[oracle.mojo](oracle.mojo) answers for mojo_http (one command per line on
stdin); [fuzz.py](fuzz.py) generates the inputs, asks both sides, and
reports. Each difference prints its seed and iteration: the same `--seed`
with at least that many `--iterations` replays it.

## What it found (2026-11-02)

- **Multipart:** quoted parameters with a `;` inside (`name="a;b"`) cut
  short; bodies python-multipart refuses (a preamble, a bad header, a part
  without a name) accepted; an empty name dropped. The parser now follows
  python-multipart's grammar and Starlette's rules (`_Spool`).
- **Invalid UTF-8:** a truncated sequence became one U+FFFD per byte, not
  one for the lot as Python's `errors="replace"` makes it (`_text`).
- **Numbers:** `"1e3"` taken as an integer; `1e300` reported as a fraction;
  0.0 and 1.0 refused as booleans; integer text past 64 bits accepted as
  -2^63 through the float path; underscores and `"2.0"` in query integers.
- **Floats written:** Mojo 1.2's own formatting writes some doubles with
  a digit too few, so a response's number changed, and takes the odd
  digit of some ties
  ([upstream report 06](../../docs/upstream-reports/06-float-written-reads-back-as-another-double.md)).
  `write_float` writes those from exact integers now. Random doubles found
  the first only from 1e16 to 1e20; the target now also generates the
  doubles beside a short-decimal midpoint and exact ties, which found it
  from 1e15 to 1e39 and the ties from 3e-8 to 1e16.
- **JSON syntax errors:** Python 3.14's messages (trailing commas), its
  number grammar (`1.` is the number 1, then a delimiter is expected), and
  positions in characters, not bytes.
- **Dates, UUIDs:** a JSON integer past 64 bits is a timestamp out of
  range; a UUID longer than 45 bytes, or a failed 36-byte one, is explained
  as the uuid crate does.

## Known differences

They are counted apart, as `known`. Each is deliberate, and docs/API.md
lists it:

- Starlette decodes a part that isn't UTF-8 as Latin-1; here bad bytes
  become U+FFFD.
- Pydantic's integers are unbounded; here they are 64-bit
  (`int_parsing_size` past them).
- Pydantic drops leading zeros before a sign (`"0-1"` is -1).
- Python's json reads `NaN` and `Infinity`, which aren't JSON, and takes a
  body with a NUL in its first two bytes for UTF-16 or UTF-32.
- FastAPI fails with a 500 to write a response holding infinity, NaN or a
  lone surrogate; this layer answers.
