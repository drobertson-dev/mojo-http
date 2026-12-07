# The FastAPI-shaped layer

`mojo_http.api` builds a JSON API the way FastAPI does, in pure Mojo:
- **models** are plain structs;
- **endpoints** declare their inputs and are checked before they run;
- **errors** come back in FastAPI's format;
- the **OpenAPI document** and Swagger UI are generated.

Compile-time reflection (`reflect[T]`) does the work FastAPI gets from
Python's type hints and Pydantic. No Python is involved.

[examples/api_server.mojo](../examples/api_server.mojo) is a complete
application. [tests/api/fastapi_app.py](../tests/api/fastapi_app.py) is the
same application in FastAPI, and `pixi run api-check` checks that the two
answer alike.

## Side by side

```python
class Item(BaseModel):
    name: str
    price: float
    tags: list[str]
    description: Optional[str] = None

@app.get("/items/{item_id}", response_model=Item)
def read_item(item_id: int, q: Optional[str] = None):
    if item_id != 1:
        raise HTTPException(status_code=404, detail="Item not found")
    return Item(name="pen", price=1.5, tags=[], description=q)
```

```mojo
@fieldwise_init
struct Item(Copyable):
    var name: String
    var price: Float64
    var tags: List[String]
    var description: Optional[String]

struct ReadItem(Route):
    comptime Out = Item
    var item_id: Path[Int]
    var q: Query[Optional[String]]

    def handle(self) raises -> Item:
        if self.item_id.value != 1:
            raise HTTPException(404, "Item not found")
        return Item("pen", 1.5, List[String](), self.q.value.copy())

def main() raises:
    var api = Api(title="Items")
    api.get[ReadItem]("/items/{item_id}")
    serve(api^, "0.0.0.0", 8000, workers=4)
```

Mojo 1.2 can't read a function's parameter types through reflection, so an
endpoint is a struct: its fields are the parameters FastAPI would read from
the function's signature.

## Models

A model is a struct whose fields have supported types:
- `String`, `Int`, `Float64`, `Bool`;
- `Date`, `DateTime`, `Time`, `TimeDelta`, `UUID` (below);
- `List[T]`, `Optional[T]`;
- `Enum`, `OneOf`, `IntEnum`, `IntOneOf` (below), `Map[T]` (a JSON
  object of string keys), and `Field` (defaults and constraints);
- other models.

It needs no trait and no code: reflection reads its fields. A model has at
most 64 fields; any other field type is a compile-time error.

**Required and optional fields.** An `Optional` field may be absent, and is
then `None`; any other field is required. Pydantic needs `= None` for this,
which Mojo struct fields can't express.

**Enums.** Python's `class Color(str, Enum)` and `Literal[...]` of strings
are types here too:

```mojo
comptime Color = Enum["Color", "red", "green", "blue"]   # an Enum class

@fieldwise_init
struct Shirt(Copyable):
    var color: Color
    var size: OneOf["s", "m", "l"]                        # a Literal
```

- **The value** is `.value`, compared as `shirt.color == "red"`; a string
  converts to one (`Shirt("red", "m")`).
- **Another value** gets Pydantic's error: `enum` for an `Enum`,
  `literal_error` for a `OneOf`, saying `Input should be 'red', 'green' or
  'blue'`.
- **In the document,** an `Enum` is a component of its own (`Color`), as an
  Enum class is, and a `OneOf` is listed inline.
- **Inputs too:** `Path[Color]`, `Query[OneOf["s", "m"], default="s"]`.
- **Integers too:** `comptime Priority = IntEnum["Priority", 1, 2, 3]` (an
  IntEnum) and `IntOneOf[1, 2]` (an integer Literal). One is read as an
  `Int` input is ("2", `2.0`, `true`), then must be one of the values, with
  the same errors (`Input should be 1, 2 or 3`).

**Objects of string keys** are Pydantic's `dict[str, T]`:

```mojo
@fieldwise_init
struct Task(Copyable):
    var scores: Map[Int]
    var tags: Field[Map[List[String]], default="{}"]
```

- **`Map[T]`** holds a Mojo `Dict[String, T]` (`.items`), with `m["a"]`
  (the value in place, as `Dict`'s: `m["tags"].append(t)`; `.copy()` for
  a copy), `"a" in m`, `len(m)` and `m["a"] = 1`, and converts from a
  `Dict`.
- **Why not `Dict` itself:** Mojo's `Dict` doesn't expose its value type
  to generic code, so the layer couldn't decode one without reaching into
  the standard library's internals. `Map` names it, and stays out of the
  way otherwise: it's for a model's JSON objects, and application code can
  keep using `Dict`. If `Dict` becomes readable later, it can be accepted
  beside `Map`.
- **As Pydantic:** a repeated key keeps its last value, the keys keep
  their order, another value is `dict_type`, and a value's error is
  located at its key (`["body", "scores", "a"]`). In the document it is
  `additionalProperties`.

**Dates, times and UUIDs** are Python's `date`, `datetime` and `UUID`,
read as Pydantic reads them:

```mojo
@fieldwise_init
struct Event(Copyable):
    var id: UUID          # "123e4567-e89b-12d3-a456-426614174000"
    var on: Date          # "2024-01-15"
    var at: DateTime      # "2024-01-15T10:20:30Z"
```

- **A `Date`** is `YYYY-MM-DD`, or a datetime with a zero time
  (`2024-01-15T00:00:00`), or a Unix timestamp at a midnight. Fields
  `year`, `month`, `day`.
- **A `DateTime`** is RFC 3339: `T`, a space or `_` between the date and
  the time, seconds and their fraction optional, `Z` or an offset
  (`+02:00`, `-0530`). A date alone is its midnight. A Unix timestamp
  works too, integer or not (in milliseconds past 2e10, as Pydantic
  decides). Fields `year` to `microsecond`, and `utc_offset` (seconds
  east) when `aware`; a timestamp is UTC.
- **A `UUID`** is 32 hex digits, or the hyphenated form, bare, in braces
  or after `urn:uuid:`, in either case. Its 128 bits are `hi` and `lo`.
- **Written** as Pydantic writes them: `2024-01-15`,
  `2024-01-15T10:20:30.500000+02:00` (`Z` for UTC; microseconds only when
  there are some), and a UUID lowercase and hyphenated. `String(value)`
  gives the same text.
- **Errors are Pydantic's:** `date_from_datetime_parsing`,
  `date_from_datetime_inexact`, `datetime_from_date_parsing`,
  `uuid_parsing` and the rest, with speedate's words in their context
  (`input is too short`, `day value is outside expected range`).
  tests/api/datetime_vectors.json holds Pydantic's answers for 394
  inputs, and `test_types.mojo` checks them all.
- **In the document** they are strings with a `format`: `date`,
  `date-time`, `uuid`. Inputs take them too: `Path[UUID]`,
  `Query[Date, default="2024-01-01"]`.

**Times of day and durations** are Python's `time` and `timedelta`:

```mojo
@fieldwise_init
struct Slot(Copyable):
    var opens: Time           # "09:30", "09:30:15.25+02:00"
    var wait: TimeDelta       # "PT1H30M", "1 day, 2:03:04", 90
```

- **A `Time`** is `HH:MM`, seconds and their fraction optional, then `Z`
  or an offset; or a number of seconds since midnight, below 86,400, which
  is then UTC. Fields `hour` to `microsecond`, and `utc_offset` when
  `aware`. Written `09:30:00`, with `.ffffff` and `Z` or `+02:00` when it
  has them.
- **A `TimeDelta`** is ISO 8601 (`P1DT2H3M4.5S`, a sign in front; a year
  is 365 days and a month 30, as Pydantic counts them), what Python
  prints (`1 day, 2:03:04`), a clock alone (`100:00:00`), or a number of
  seconds, up to 999,999,999 days. It is kept as a size and a sign:
  `days`, `seconds` and `microseconds` are never negative, and `negative`
  says which way it runs; `TimeDelta(seconds=-90)` makes one from parts
  of any sign, and `total_seconds()` gives a `Float64`. Written in ISO
  8601, as Pydantic writes one: `PT1H30M`, `-PT5M`, `P1Y2DT3H`.
- **Errors are Pydantic's:** `time_parsing`, `time_type`,
  `time_delta_parsing` and `time_delta_type`, with speedate's words.
  tests/api/time_vectors.json holds Pydantic's answers for 524 inputs,
  and `test_types.mojo` checks them all. One difference: a number of
  seconds a second past -999,999,999 days makes Pydantic raise an error
  of Python's own (a 500 from FastAPI); here it is refused as too large,
  like the rest.
- **In the document** they are strings of `format` `time` and `duration`.
  Inputs take them too: `Query[TimeDelta, default="PT5M"]`.

**Defaults and constraints** are Pydantic's `Field(...)`, as the field's
type, since a Mojo struct field can't have a default:

```mojo
@fieldwise_init
struct Product(Copyable):
    var name: Field[String, min_length=1, max_length=20]
    var price: Field[Float64, gt=0, le=1000]
    var stock: Field[Int, default="0", ge=0]
    var tags: Field[List[String], default="[]"]
    var note: Field[Optional[String], max_length=5]
```

- **The value** is `p.price[]`, or `p.price.value`; a `Field` is made from
  its value, so `Product("pen", 1.5, 3, tags^, Optional[String](None))`
  works (a bare `None` takes one conversion too many). In JSON and the
  document, it is the value itself.
- **A default** is used when the field is absent: a string field's is the
  text itself, any other's is JSON (`"0"`, `"[]"`). One that doesn't
  decode stops the program the first time it's needed.
- **Constraints** are the inputs' (below): `ge`, `gt`, `le`, `lt`,
  `min_length`, `max_length` and `pattern`, with Pydantic's errors at
  `["body", "price"]` (nested fields at their full location,
  `["body", "items", 1, "slug"]`).
- **A list's length:** on a `List` (or an `Optional` one), `min_length`
  and `max_length` count its items: `Field[List[String], min_length=1,
  max_length=3]`, and `Query[List[Int], max_length=4]` for a query's
  repeated values. The errors are Pydantic's `too_short` and `too_long`,
  in its order: a list past its most is refused for that before its items
  are looked at, and one short of its least only when every item was
  valid. In the document they are `minItems` and `maxItems`.

**Decoding** follows Pydantic's lax mode, which is what FastAPI validates
request bodies with:
- an `Int` accepts an integral number, a float with no fractional part, a
  numeric string or a boolean;
- a `Float64` accepts a number, a numeric string or a boolean;
- a `Bool` accepts `true`/`false`, 0 or 1, and words such as "yes" or "off";
- a `String` accepts only a string.

Unknown fields are ignored. When a field appears twice, the last one wins.

**Encoding** is compact, keeps non-ASCII text as UTF-8, and writes NaN and
the infinities as `null`.

`to_json(value)` and `from_json[T](text)` are available on their own too.
`from_json` raises with the 422 body when the input doesn't match.

A response is often a model and something computed. `Flatten` writes a model's fields in
among the others, under no name of their own (serde's `#[serde(flatten)]`), from where the
model is, so nothing of it is copied:

```mojo
@fieldwise_init
struct Priced(Copyable, Movable):
    var item: Flatten[Item]
    var total: Int


send_json(res, Priced(Flatten(item), item.price * item.quantity * m))
_ = item^  # see below
# {"id":1,"name":"Widget",...,"total":300}
```

`RawJson(text)` writes text that's already JSON as it is: a Postgres `jsonb` column as the
server sent it, say. Nothing checks it, so it isn't for text a client sent.

Both refer to their data by address, as `TextRef` does, and an address keeps nothing alive:
Mojo destroys a value after its last use, which here comes before `send_json` has read it.
So data in a local variable needs a use after the call, like the `_ = item^` above. Data in
a global, or in something the caller still uses afterwards, doesn't.

For anything else a type can write itself, as with Pydantic's `@model_serializer` or a
custom `Serialize` in serde: one that is `JsonWritable` has a `write_json(self, mut out:
ByteBuf)`, with `encode_bytes` and `encode_fields_bytes` to help.

## Endpoints

```mojo
struct CreateItem(Route):
    comptime Out = StoredItem     # what handle returns, sent as JSON
    comptime status = 201         # 200 unless set
    var store: State[Store]
    var item: Body[Item]

    def handle(self) raises -> StoredItem:
        ...
```

**A response model** narrower than what the endpoint returns is FastAPI's
`response_model`:

```mojo
struct ReadAccount(Route):
    comptime Out = Account                # what handle returns
    comptime ResponseModel = AccountOut   # what is sent, and documented
    var account_id: Path[Int]

    def handle(self) raises -> Account:
        return self.accounts[].find(self.account_id.value)
```

- **What is sent** is `ResponseModel`'s fields, each taken from `Out`'s
  field of the same name; what `Out` has beyond them (a password hash, an
  internal note) never reaches the response. A model inside is narrowed
  the same way, in a `List` or an `Optional` too, so `Out = List[Account]`
  goes with `ResponseModel = List[AccountOut]`.
- **The document** shows `ResponseModel` only; `Out`'s other fields and
  models aren't in it.
- **Checked when the route is added:** a field of `ResponseModel` that
  `Out` has none of that name for stops the program, naming it
  (`address.city`). A field of another type than its source's, other than
  a narrower model, doesn't build.
- **No copy is made:** the value is written through the model's shape
  straight into the response. `send_json_as[AccountOut, Account](res,
  account)` does the same from a plain handler, and `encode_as` into a
  buffer.

Register an endpoint with `api.get[R](path)`, or `post`, `put`, `patch`,
`delete`, or `add[R](method, path)`. Each also takes `summary=` and
`tags="a, b"` for the document.

Paths use FastAPI's syntax:
- `/items/{item_id}`;
- `/files/{rest:path}` for the rest of the path.

At startup, a `Path` field that the path doesn't name stops the program.

A GET route also answers HEAD. A known path with another method gets 405,
with every allowed method in `Allow` (HEAD too, where there is GET). An unknown path gets 404. Both bodies
are FastAPI's: `{"detail":"Not Found"}` and `{"detail":"Method Not
Allowed"}`.

**Statuses 204 and 304** send no body (use `comptime Out = NoneType` and
return `None`).

**Plain handlers** can still be added on `api.router` (`Router`'s syntax,
`:id`). They are left out of the document.

## Inputs

| Field type | Comes from |
|---|---|
| `Path[T]` | the path parameter named like the field, percent-decoded |
| `Query[T]` | the query parameter named like the field: its last value, or every value for a `List` (an `Optional` one too: `None` when there is none) |
| `Header[T]` | the request field named like the field, with `-` for `_`, in any case (`user_agent` reads `User-Agent`); its bytes read as Latin-1, as Starlette reads them |
| `Cookie[T]` | the cookie named like the field, as Starlette parses the Cookie field: the last of a repeated name, a quoted value unquoted |
| `Form[T]` | the form field named like the field, from an urlencoded or multipart body (its text parts); an empty value is absent, as in FastAPI. A route's form fields are its body: no `Body` with them |
| `File[T]` | the multipart body's file part named like the field: `T` is an `UploadFile`, a `List` of them, an `Optional` one, or the bytes, `List[UInt8]` (a text part's too) |
| `Body[T]` | the request body as JSON, in a route or a dependency; `T` may be a model, a list or a scalar. With several in a route's tree, or one with `embed=True`, each is a member of the body (below) |
| `Depends[T]` | a dependency's value: `T.resolve(req)` for a `Dependency`; for `Inputs`, `T` itself with its inputs filled; for a `Resolver`, `T.resolve()` (below) |
| `State[T]` | the worker's copy of the application state; `self.store[]` |
| `Request`, `Response` | the request or response itself, for anything the inputs don't cover: `self.res.header("Location", ...)`, or another status with `self.res.status(...)` |

- **`T`.** For path, query, header, cookie and form inputs, `T` is a
  `String`, `Int`, `Float64`, `Bool`, a `Date`, `DateTime`, `Time`,
  `TimeDelta` or `UUID`, an `Enum` or a `OneOf`, or an `Optional` of one;
  a query or header input may also be a `List` of one.
- **Handler access.** The value is in `.value`: `self.item_id.value`.
- **Optional inputs.** An `Optional` input may be absent; any other input
  is required.
- **Validation.** Every input is checked before `handle` runs.

**Uploads** are FastAPI's `UploadFile` and `File()`:

```mojo
struct Upload(Route):
    comptime Out = Titled
    var title: Form[String]
    var file: File[UploadFile]

    def handle(self) raises -> Titled:
        ref f = self.file.value   # f.filename, f.content_type, f.size, f.read()
        ...
```

- **`UploadFile`** has `filename`, `content_type` (None if the part had
  none), `size`, and its bytes, `read()`.
- **Large files go to disk, as in Starlette:** a route with files reads a
  multipart body as it arrives. A file stays in memory up to 1 MiB
  (`content`, `in_memory()`); past that it is written to disk as it
  comes, to the request's temporary file (`path`, under `TMPDIR`). A
  request has one such file, made when its first part goes to disk, and
  every part on disk is a range of it (`offset`, `size`), where Starlette
  makes a file for each: a request holds one descriptor for its uploads
  however many there are, and `path` names all of them together, so use
  `read()` for one. The file is its owner's alone
  (mode 0600), its name is drawn from the system's random source, and it
  is created new or not at all: a name or a link left in the directory
  is never written through. The server keeps it open while the request
  lasts and writes every piece, and `read()` reads, through that
  descriptor, so neither follows whatever is put at the name
  afterwards; code that opens `path` itself opens what is there then. It
  is closed and removed when the request is over: copy what `read()`
  gives to keep it.
- **When the request is over:** once the response has gone out and the
  dependencies' cleanups have run, the request-scope ones too, which is
  when FastAPI closes a request's files. A cleanup of a dependency that
  had the file as an input can still read it. An `UploadFile` kept
  longer (a copy in the application's state, one handed to a background
  task) has no file any more: `closed()` is true and `read()` raises, as
  reading a closed file does in FastAPI. The descriptor belongs to the
  request and no `UploadFile` has its number, so a late read can't land
  in whatever the process has opened since. One in memory keeps its
  bytes.
- **Limits:** the body may be up to the server's `max_upload` bytes
  (256 MiB; the server's `max_body` doesn't bound it), else 413: on the
  request's head when its `Content-Length` says so already (none of the
  body is read, and `Expect: 100-continue` is answered with the 413, as
  nginx answers past `client_max_body_size`), else when that many bytes
  have arrived. It is a
  setting (`ServerConfig.max_upload`, or `max_upload = ...` in the
  [settings file](DEPLOYING.md#settings)); an Api that sets its own
  `api.max_upload` uses that instead. Within it, Starlette's limits, with
  its 400s: a text part up to 1 MiB, 1000 files, 1000 fields. An
  urlencoded body is collected as any other, within `max_body`.
- **In memory:** at most `max_upload_memory` of one body's files (8 MiB,
  a setting too), and as much again of its other fields, which is how
  Go's `ParseMultipartForm` counts. A file that would take the files
  past it goes to the temporary file at once, however small (`read()`
  gives its bytes either way); fields past it are a 413. FastAPI has no
  such bound: a form with more than 8 MiB of text fields needs the
  setting raised.
- **Before the dependencies:** a multipart body is received whole, then
  the route's dependencies run, so a client the route would refuse (a
  401) has sent its body first. What is held for it meanwhile is
  `max_upload_memory` in memory and the rest of `max_upload` on disk,
  for as long as it keeps sending (the server's `body_idle_timeout_ms`;
  `body_deadline_ms` bounds the whole body, and is off unless set).
- **The grammar is python-multipart's,** so a body FastAPI refuses
  ("Invalid multipart data.", 400) is refused here: one that doesn't start
  with its delimiter (a preamble), a header that isn't a token, a colon and
  CRLF, more than 8 headers in a part, a part without a `name`. A body that
  ends early drops its unfinished part. tests/fuzz checks it against
  Starlette's parser.
- **Absent:** a part with an empty filename and no content, as a browser
  sends when no file is chosen. A text part where a file is expected is a
  `value_error`.
- **In the document,** a route with files has a `multipart/form-data`
  body, each file a binary string.

**Defaults and constraints** are the input's parameters, as FastAPI's
`Query(10, ge=1, le=100)`:

```mojo
struct Search(Route):
    comptime Out = Found
    var q: Query[String, default="pen", min_length=2, max_length=10]
    var limit: Query[Int, default="10", ge=1, le=100]
    var page: Query[Int, default="1", gt=0, lt=1000]
```

- **`default`** is text, read as the input's type when the input is
  absent (an absent input with neither a default nor `Optional` is
  missing). It is checked when the route is added: one that isn't a valid
  value stops the program.
- **`ge`, `gt`, `le`, `lt`** bound a number, `min_length` and `max_length`
  a string, in characters. A value that breaks one gets Pydantic's error
  (`greater_than_equal`, `string_too_short`, ...), with its `ctx`. The
  bounds are integers.
- **`pattern`** is a regular expression a string must match, with
  Pydantic's semantics; see "Patterns" below. The first constraint broken
  is the error: a string too short reports that, not the pattern.
- **`Path`, `Query`, `Header`, `Cookie` and `Form`** take them (`Path` no
  default), and so does a model's `Field`. The document shows them, as
  FastAPI's does.

**Patterns.** `pattern="^[a-z0-9_-]{3,16}$"` is Pydantic's: Rust's `regex`
crate, as pydantic-core 2.50.2 bundles it (regex-syntax 0.8.11). The
engine is [mojo_http/regex/engine.mojo](../mojo_http/regex/engine.mojo), checked
against Pydantic by a corpus ([tests/regex](../tests/regex)) and a fuzz
target.
- **A search, not a full match.** `abc` matches `xabcx`. `$` is the end of
  the text, so `^abc$` doesn't match `"abc\n"` (unlike Python's `re`).
- **Unicode by default.** `\d` is any decimal digit (`٣` too), `\w` and
  `\s` are Unicode's, `.` is any character but `\n`.
- **The syntax:**
  - properties and scripts: `\p{Greek}`, `\p{gc=Lu}`, `\p{scx=Grek}`,
    `\p{Alphabetic}`, `\p{age=3.0}`;
  - class set operations: `[a-z&&[^aeiou]]`, `--`, `~~`;
  - POSIX classes: `[[:alpha:]]`;
  - flags `i m s U u x R`, as `(?i)` or `(?i:...)`;
  - the word boundaries: `\b`, `\b{start}`, `\<`;
  - counted repetition, and named groups.
- **Refused when the route is added**, where Pydantic refuses at schema
  build: lookaround, backreferences, `\0`, an unknown property, and with
  Unicode off anything that could match invalid UTF-8 (`(?-u:.)`). A
  pattern too large for this engine is refused too: over 2^20 NFA states,
  where Pydantic's bound is 10 MiB of its own automaton. The two refuse
  different patterns for size (`x{1000}{1000}` is taken here).
- **Linear time.** Matching never backtracks: a lazy DFA, with stretches
  on the NFA's simulation while the DFA's cache keeps filling. That is
  O(pattern x input) at worst, as Pydantic's is (`x{100000}` against a
  long string is slow on both). The pattern's size there is its size with
  the counted repetitions written out: `a.{2000}b` is two thousand
  states, and a text can keep a thousand of them live at every character.
  What a search remembers of its DFA is bounded (65 536 NFA states
  between its DFA states, about a megabyte), so such a pattern costs time
  and not memory. A search whose states stop growing goes back to the
  DFA: `(?:ab){1,1000}` looked for anywhere in one long run of `ab`
  costs the two million steps of its first 2000 characters (some 50 ms)
  and little after. A search whose states never stop growing is tried on
  the DFA again after stretches on the NFA that double, and costs a
  constant times what the NFA alone does: up to five times its steps on
  a text of a few hundred characters, under one and a half on a long
  one.
- **What a bounded repetition costs.** The upper bound of a repetition
  of one set costs nothing: `x{1,N}`, `[a-z0-9]{0,N}`, `\w{8,N}`,
  `.{1,N}` (a character, a class, `.`, or a group that is one of
  those) are a thread or two a character and a handful of DFA states,
  whatever N is, whatever the text, anchored or looked for anywhere.
  Of the threads among such a repetition's optional copies a search
  keeps one, the one with the most copies still to come: it matches
  whatever the others would, and a search answers only whether there
  is a match. Three shapes do cost a count, in steps for each
  character, where the text can make it:
  - **a count a match must reach**: `x{N}`, and the M of `x{M,N}`
    (`x{8,2000}` counts to 8, `x{1000,2000}` to 1000);
  - **an operand of several states**: `(?:ab){1,N}`, `(?:a|bc){0,N}`,
    `(?:\d\d?){1,N}`, each count of which is a thread of its own;
  - **a repetition of a group that holds a repetition**:
    `(?:x{1,9}y?){1,N}` has the group's states N times over (the
    repetition inside keeps one thread in each copy of the group).

  Between `^` and `$` these are most often a thread a character too
  (not an operand that can be counted in more than one way, such as
  `(?:a|aa){1,N}`: its counts are all alive). Looked for anywhere,
  their states stop growing in one long run, and the search goes back
  to the DFA; they don't in a text of repeated
  runs, each of which starts the counting again, and a `pattern=` that
  isn't anchored at its start then costs about that count in steps a
  character from the text's first to its last, on the worker that has
  the request. With a count in the low hundreds that is nothing (a
  megabyte in hundredths of a second: a run's states all fit the
  search's cache); past a few hundred states it is seconds for a
  megabyte, some ten at a count of 2000. A body may be a megabyte by
  default. So where a `pattern=` has one of these three, keep its count
  in the low hundreds if the text's length isn't bounded, or bound the
  text (`max_length`, which is checked before the pattern).
- **`pattern=""`** is a pattern. It matches everything, and the document
  shows `"pattern": ""`.

**Dependencies** take the place of FastAPI's `Depends`: authentication, a
connection from a pool, anything computed from the request:

```mojo
@fieldwise_init
struct Token(Dependency):
    var value: String

    @staticmethod
    def resolve(req: Request) raises -> Self:
        var token = String(req.header("x-token"))
        if token != "secret":
            raise HTTPException(401, "Invalid X-Token header")
        return Self(token^)
```

A dependency that raises stops the request with its error, over the
inputs' 422, as FastAPI's does. The route's dependencies resolve in the
order of its fields.

**Dependencies with inputs** are FastAPI's dependency functions and class
dependencies. Their fields are inputs, as a route's are: `Path`, `Query`,
`Header`, `Cookie`, `Form` and `File` inputs, other `Depends`, `State`,
and the `Request` or the `Response`.

```mojo
struct Page(Inputs):                  # FastAPI's class dependency, Depends()
    var limit: Query[Int, default="10", le=100]
    var offset: Query[Int, default="0"]


struct Token(Resolver):               # a dependency function
    comptime Out = String
    var x_token: Header[String]

    def resolve(self) raises -> String:
        if self.x_token.value == "bad":
            raise HTTPException(401, "Invalid token", headers=[("WWW-Authenticate", "Bearer")])
        return self.x_token.value.copy()


struct CurrentUser(Resolver):
    comptime Out = User
    var token: Depends[Token]         # nested
    var lang: Cookie[String, default="en"]

    def resolve(self) raises -> User:
        return User(String(self.token.value, ":", self.lang.value))


struct ListItems(Route):
    comptime Out = Listed
    var page: Depends[Page]           # self.page.value.limit.value
    var user: Depends[CurrentUser]    # self.user.value: a User
    ...
```

- **The three kinds:**
  - **`Inputs`:** the value is the struct, filled.
  - **`Resolver`:** the value is `resolve()`'s, typed `Out`.
  - **`AsyncResolver`:** the same, but `__async def resolve(self)` may
    wait.
- **Order:** a route's dependencies resolve depth-first, in field order,
  before the route's own inputs are read.
- **Errors:**
  - A malformed JSON body is checked first, as FastAPI parses the body
    before anything else: its error is the only one, and no dependency
    runs.
  - A dependency whose inputs (or whose own dependencies) fail doesn't
    resolve. Its errors join the 422 ahead of the route's own, which come
    by source: path, query, header, cookie, then the body's. This is
    FastAPI's order.
  - A dependency that raises answers the request at once, over the 422
    errors gathered so far.
- **Once per request:** each dependency runs at most once per request,
  however many routes' fields and dependencies use it. Each field gets a
  copy of its value: a value to be shared mutably holds a reference
  (`ArcPointer`), or lives in `State`.
- **Async ones, at any depth:** an `AsyncResolver` or `AsyncDependency`
  anywhere in the tree serves the route as an async one. Each `resolve`
  is awaited in the request's own task; a client that leaves cancels it at
  its next wait.
- **In the document:** dependencies' parameters join the route's, the
  route's own first, then each dependency's once, grouped by source.
  Their form fields join the route's form body.
- **Bodies:** a dependency may have a JSON `Body` input, as a route may.
  With one in the route's whole tree, it is the body. With several, or one
  declared `Body[T, embed=True]`, the body is an object with a member per
  input, named like its field (FastAPI's embedding):
  - each member is required unless optional, and reported missing at
    `["body", name]`, also when the body isn't an object or is empty;
  - malformed JSON is one error; a repeated key's last value counts;
  - the document's schema is `Body_<operation id>`, the route's own inputs
    first, then its dependencies' in resolution order.

**Cleanup** is FastAPI's dependency with `yield`: a dependency that also
conforms to `Cleanup` (or `AsyncCleanup`) gets its value back after the
request, with how the request ended.

```mojo
struct Session(Resolver, Cleanup):
    comptime Out = Connection
    var pool: State[Pool]

    def resolve(self) raises -> Connection:
        return self.pool[].acquire()

    def cleanup(self, value: Connection, ending: Ending) raises:
        value.release()
        if ending.failed and ending.status == 0:
            raise HTTPException(409, "conflict")   # replaces the 500


struct Upstream(Resolver, AsyncCleanup):           # a cleanup that waits
    comptime Out = Int
    ...
    __async def cleanup(self, ref value: Int, ending: Ending, context: CleanupContext) raises:
        _ = __await client.request(context.context(), goodbye)


struct Transfer(Route):
    comptime Out = Receipt
    var db: Depends[Session]                       # request scope
    var tx: Depends[Txn, scope="function"]         # before the response
    ...
```

- **When:**
  - A request-scope cleanup (the default) runs once the response has been
    written to the connection (over HTTP/2, once the connection has
    written its last frame), even when the client has left. A write that
    fails reaches its `Ending` as cancelled.
  - `Depends[T, scope="function"]` runs once the handler is done, before
    the response.
  - On a failing request (an HTTPException, another error, a 422), every
    cleanup runs before the error response, which each may replace, as in
    FastAPI.
- **Order:** reverse order of setup within each scope, function scope
  first. Each cleanup runs once per request (a dependency used twice is
  cleaned up once), and only for dependencies that resolved: one that
  raised isn't, though its resolved dependencies are.
- **`Ending`:**
  - `failed`, `cancelled` (the client left, or the server cancelled the
    request) and `committed` (the response's head has gone out);
  - `status`: an HTTPException's, or 422; 0 for another error;
  - `message`: its detail, or the error's text.
- **Errors:**
  - Raising before anything is committed replaces the response: an
    HTTPException's status, detail and headers, else a 500. So a
    function-scope commit that fails turns a success into its error.
  - After the response, the error is reported on stderr. Either way, the
    later cleanups see it in their `Ending`.
  - Once a failing request's phase deadline has passed, no cleanup may
    replace its error. One that returns leaves the error as it was. One
    that raises abandons the response: nothing is sent, and the connection
    closes (over HTTP/2, the stream is reset). This is the bound on
    FastAPI's unbounded exit stacks.
  - Returning keeps the ending: an error can't be swallowed. (FastAPI
    answers 500 when a dependency swallows one, an accident of `yield`.)
- **Async cleanups** (`AsyncCleanup`) wait on their `CleanupContext`:
  - `context.context()` is a `Context` for sleeping and for outbound calls
    (`http_app.outbound`'s `client.request(context.context(), request)`).
  - A request-scope one's waits end, cancelled, at the phase's deadline:
    `cleanup_timeout_ms` (the `Api`'s, 10000 by default, 0 for none),
    counted once from the phase's start. A shutdown's grace period also
    ends them, whichever comes first. An outbound call's own earlier
    deadline still ends it first (ERR_TIMED_OUT).
  - A function-scope one's waits are the request's own.
  - The context, and every copy of it, goes stale when its call returns.
  - A route with an async cleanup is served async.
  - The conformance takes `ref value`:
    `__async def cleanup(self, ref value: Int, ...)`. (On Modular's 1.2.0
    a plain borrowed value fails to build when its type is
    register-passable: `probes/crashers/c13`.)
- **Lifetimes:** a request-scope cleanup can't depend, directly or through
  other dependencies, on a function-scope one, which would be cleaned up
  first. `add` refuses such a route. FastAPI only checks direct uses.
- **Two scopes, two values:** the same dependency at both scopes resolves
  twice, as in FastAPI.
- **A graceful shutdown waits** for the cleanups still running, within its
  grace period.

**App- and router-wide dependencies** are FastAPI's `dependencies=` on the
app, a router (`APIRouter`) and an inclusion (`include_router`):

```mojo
var api = Api(title="Shop")
api.depends[Depends[VerifyToken]]()        # the type a field would declare
var items = ApiRouter(prefix="/items", tags="items")
items.depends[Security[CurrentUser, "items"]]()
items.get[ListItems]("/")                  # GET /v1/items/
api.include[Depends[Audit]](items^, prefix="/v1", tags="v1")
```

- **What they are:** uses of dependencies whose values are discarded, as a
  route's unused `Depends` field is. Each is `Depends[T]` or
  `Security[T, ...]`, so its cleanup scope and OAuth scopes are given as a
  field's would be.
- **When they apply:** a route gets the app's registered before it is
  added or its router included, then the inclusion's, then its router's
  registered before it. Nothing already added changes.
- **Order:** they run before the route's own dependencies: app's, the
  inclusion's, the router's, each in the order given. A value one shares
  with the route resolves once; their errors come before the route's own,
  and one that raises stops the request.
- **The document:** the route's own parameters first, then theirs, then
  its dependencies'. The tags are concatenated (inclusion, router,
  route), and so are the prefixes.
- **Async ones** serve the route async. Overrides reach them.
- **Bodies and forms:** a JSON body in one joins the route's, embedded
  beside others, its member after the route's own and before its
  dependencies' in the document. A form in one is read, and the route
  served async.

**Overrides** are FastAPI's `app.dependency_overrides`, for tests:

```mojo
var api = make_api()
api.override[CurrentUser, FakeUser]()   # FakeUser.Out must be CurrentUser.Out
api.clear_overrides()                   # every dependency its own again
```

- **Where:** every use of the original resolves the replacement: a
  `Depends`, a `Security`, inside other dependencies and inside
  replacements. It resolves once per request, cached as the original is.
- **One lookup per use:** a replacement isn't replaced again, but its own
  dependencies are looked up in turn.
- **The replacement:** any dependency kind with the original's `Out`,
  checked when it compiles. Its inputs are read and checked under their
  own locations (the original's are no longer needed), and its cleanup, if
  it has one, runs.
- **Scopes:** whether a dependency's value depends on the scopes asked for
  is taken from the graph with the overrides. A scope-blind dependency
  replaced by one reading `SecurityScopes` resolves once per scopes.
- **When:** set them before serving. When the Api starts, the graph with
  the overrides is checked:
  - no override may lead back to itself;
  - no request-scope cleanup may sit over a function-scope one;
  - every path input must be in the route's path;
  - no form may sit beside a JSON body.

  A problem stops the program. A route whose dependencies now wait, or
  have an async cleanup or a form, is served async.
- **Bodies and forms** follow the graph with the overrides: a replacement
  with a JSON `Body` makes the route read it, embedded beside others. A
  replacement with a `Form` or `File` makes the route read a form.
- **The document** describes the originals, as FastAPI's does.

**`HTTPException(status, detail, headers=[...])`** sends those fields with
its response, as FastAPI's `headers=` does.

**Security** is FastAPI's `fastapi.security`
([security.mojo](../mojo_http/api/security.mojo)). Each scheme is a
dependency:

```mojo
comptime oauth2 = OAuth2PasswordBearer["token", Scope["items", "Read items"], Scope["me", "Read me"]]


struct CurrentUser(Resolver):
    comptime Out = User
    var scopes: SecurityScopes        # the scopes asked for above
    var token: Depends[oauth2]        # the bearer token

    def resolve(self) raises -> User:
        if not valid(self.token.value, self.scopes.scopes):
            raise HTTPException(401, "Invalid token", headers=[("WWW-Authenticate", "Bearer")])
        ...


struct LogIn(Route):                  # the tokenUrl
    comptime Out = Token
    var form: Depends[OAuth2PasswordRequestForm]
    ...


struct ReadItems(Route):
    comptime Out = List[Item]
    var user: Security[CurrentUser, "items"]
    ...
```

- **The schemes** and what each gives:
  - `OAuth2PasswordBearer[token_url, Scope…]`: the bearer token, a
    `String`;
  - `OAuth2AuthorizationCodeBearer[authorization_url, token_url, Scope…,
    refresh_url=…]`: the same, documented as the authorization code flow;
  - `OpenIdConnect[open_id_connect_url]`: the whole `Authorization` value,
    whatever its scheme (checking it is the application's);
  - `HTTPBearer`: `HTTPAuthorizationCredentials` (`scheme` as sent,
    `credentials`);
  - `HTTPBasic[realm=…]`: `HTTPBasicCredentials`, from base64 decoded as
    Python 3.14's `b64decode` decodes it (fuzzed against it);
  - `APIKeyHeader[name]`, `APIKeyQuery[name]`, `APIKeyCookie[name]`: the
    key, a `String`.
- **A missing credential** gets FastAPI's 401, `{"detail":"Not
  authenticated"}`, with its `WWW-Authenticate` field.
- **`auto_error=False`** makes the value an `Optional`: None when the
  credential is missing. A malformed Basic credential is still a 401, as
  in FastAPI.
- **`scheme_name=`** names the scheme in the document; it defaults to the
  type's name.
- **The token forms:** `OAuth2PasswordRequestForm` (and `…Strict`, which
  requires `grant_type`) is an `Inputs`. It has FastAPI's fields, and its
  scopes are `scopes()`.
- **Scopes:**
  - `Security[T, "a", "b"]` is a `Depends` that asks for scopes.
  - A `SecurityScopes` field gets the scopes gathered on the way down
    (`scopes`, `scope_str`).
  - A dependency that uses scopes runs once per set of them. One that
    doesn't, such as a database session, still runs once.
  - A dependency's own inputs are checked once, whatever the scopes.
- **In the document:** each scheme is in `components.securitySchemes`, and
  each route has its `security`:
  - the required schemes, ANDed, in one requirement;
  - each optional one (`auto_error=False`) as an alternative beside them.

  With one scheme, as in most routes, this is FastAPI's document.
- **Anonymous callers:** `comptime anonymous = True` on a route whose
  schemes are all optional adds `{}`, "no credentials", to its `security`.
  A route with a required scheme, or with none, can't declare it.
- **A field never read is a route-level dependency,** as FastAPI's
  `dependencies=[Security(...)]` is: `var _user: Security[CurrentUser,
  "me"]`.

**An `AsyncDependency`** waits, as FastAPI's `async def` dependency does:

```mojo
@fieldwise_init
struct Caller(AsyncDependency):
    var name: String

    @staticmethod
    __async def resolve(req: Request) raises -> Self:
        var name = String(req.header("x-caller"))
        _ = __await req.context().sleep_ms(1)  # a lookup, say
        if name.byte_length() == 0:
            raise HTTPException(401, "Not authenticated")
        return Self(name^)
```

- **Where it fits:** any route, a `Route` or an `AsyncRoute`, takes one
  as `Depends[Caller]`. It resolves after the body has arrived, in field
  order with the sync dependencies, and `handle` then runs.
- **A client that leaves cancels it** at its next wait; `handle` doesn't
  run.
- **How:** as an async `handle` does: awaited in the request's own task.
  A route with one is served as an async route, whatever its `handle`.

**State** is given to the `Api`: `Api[Store](Store())`. The compiler checks
that every `State[...]` field names the same type.
- **Copies.** Each worker serves its own copy of the `Api`, and so has its
  own copy of the state. This is how an application behaves under several
  uvicorn workers, each process with its own `app.state`.
- **Sharing.** Data that must be shared between workers belongs in a
  database, or behind your own synchronization.

## Async endpoints

An endpoint that waits is an `AsyncRoute`, with the same inputs, errors and
document as a `Route`:

```mojo
struct Later(AsyncRoute):
    comptime Out = Doubled
    var n: Path[Int]
    var req: Request

    __async def handle(self) raises -> Doubled:
        _ = __await self.req.context().sleep_ms(10)
        if self.n.value < 0:
            raise HTTPException(400, "n must not be negative")
        return Doubled(self.n.value, 2 * self.n.value)
```

- **What it may await:** the runtime's awaitables: a sleep, a channel, an
  outbound connection, `context().sleep_ms`. The request's body has
  arrived before `handle` runs, and the inputs are checked first: a 422
  never runs it.
- **It raises** as a `Route` does: `HTTPException`, or anything else for a
  500.
- **A client that leaves cancels it:** its next wait returns
  `Status.CANCELLED`, and nothing is sent.
- **How:** `handle` is awaited in the request's own task, and so are an
  async dependency (the route's own, the application's or a router's, or
  an override's replacement) and a function-scope async cleanup: no task
  for any of them, and the request's cancellation is their own.
  Request-scope cleanups that wait are the exception, by design: they run
  after the response, in one task the server supervises, so that a client
  leaving does not cancel them.
- **Its code is plain Mojo:** a `for` around an await, an `Optional` or a
  value from a raising call held across one are all fine. (They were not
  on Modular's 1.2.0 compiler, which this project no longer uses:
  docs/ASYNC-ENVELOPE.md.)

## Errors

**Input errors** get FastAPI's 422, each with its location, Pydantic's type
and message, and the input:

```json
{"detail":[{"type":"int_parsing","loc":["query","limit"],
  "msg":"Input should be a valid integer, unable to parse string as an integer","input":"x"},
 {"type":"missing","loc":["body","name"],"msg":"Field required","input":{"price":1}}]}
```

- **Order.** Errors come in field order, nested locations included
  (`["body","tags",2]`).
- **Malformed JSON** is a single `json_invalid` error, at its byte offset,
  with Python's reason (`"Expecting ',' delimiter"`).
- **Size.** Each error repeats what the client sent, so a 422 is bounded
  whatever the body's size: an input longer than 4 KiB is left out of its
  error (the error has no `input`, as Pydantic's has none without
  `include_input`); a `Map`'s key in a location is cut at 256 bytes, with
  `...` after it; and the body holds the errors that fit in 256 KiB, in
  order, the rest left out. FastAPI bounds none of these.
- **What is held while a body is decoded** is bounded the same way: the
  errors that could be written, not every error the body has. A list's
  items past that are still read (malformed JSON is malformed wherever
  it is) but neither their errors nor their values are kept, since the
  request has failed. The answer is the one every error held would
  give, byte for byte, with one exception: a `Map` whose errors have
  passed 256 KiB is not looked at again, so a key of it that comes a
  second time after that point keeps the errors of its earlier value
  where Pydantic would report its last value's. JSON written by a
  program has no key twice.

**`raise HTTPException(status, detail)`** sends `{"detail": ...}` with that
status. Any other error from a dependency or a handler is a 500 with
`Internal Server Error`. The error is printed to stderr.
An HTTPException travels as its error's text, behind a marker (a NUL and
a fixed name). Text that starts with the marker and isn't what
`HTTPException` writes is an ordinary error, whatever its bytes (the
lengths are in bytes, and a name or a value is whole characters); text
that is, is taken for one, whoever wrote it. So don't raise an error whose text *begins* with
what a client sent (`raise Error(name + " is not valid")`): put your own
words first.

## Middleware

Code that runs around every request: `api.add_middleware(m)`.

```mojo
from mojo_http.api import Api
from mojo_http.middleware import Cors, RequestId, SecurityHeaders, TrustedHost

var api = Api(title="Shop")
api.add_middleware(RequestId())
api.add_middleware(SecurityHeaders(hsts_seconds=31536000))
api.add_middleware(Cors(allow_origins=["https://shop.example"], allow_credentials=True))
api.add_middleware(TrustedHost(["shop.example", "*.shop.example"]))
```

**What comes with it** (`mojo_http.middleware`; each module's docs have the
arguments):

| | FastAPI's | |
|---|---|---|
| `Cors` | `CORSMiddleware` | the same arguments and answers; `allow_origin_regex` in this layer's regex syntax (`pattern=`'s: no lookaround or backreferences) |
| `TrustedHost` | `TrustedHostMiddleware` | the same |
| `HttpsRedirect` | `HTTPSRedirectMiddleware` | the same, and `proxy=` for a proxy that ends TLS |
| `Compress` (an application wrapper, `mojo_http.http`) | `GZipMiddleware` | |
| `Sessions` | `SessionMiddleware` | values kept in a signed cookie: `session(self.req).get("user")`. Its own cookie format (HMAC-SHA-256), and the cookie is sent only when the session changed |
| `RateLimit` | none | so many requests a client, so often; a 429 with `Retry-After` beyond that. Counted across all the workers of a process |
| `RequestId` | none | an `X-Request-Id` on every response; `request_id(req)` in a handler |
| `SecurityHeaders` | none | `X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy`, and HSTS, CSP and others when asked |

**Sessions.** `Sessions(secret_key)` keeps a few values for a browser
between its requests, in a cookie signed with the key; a route reads and
writes them through its request:

```mojo
from mojo_http.middleware import Sessions, session

api.add_middleware(Sessions(secret_key, https_only=True))


struct Login(Route):
    comptime Out = Ok
    var form: Body[Credentials]
    var req: Request

    def handle(self) raises -> Ok:
        var user = check(self.form.value)          # raises a 401
        _ = session(self.req).set("user", user.id)
        return Ok(True)
```

- The values are signed, not encrypted: the browser's user can read them
  and cannot change them. Ids and small settings, nothing secret; 3,000
  bytes at most.
- A session lasts `max_age` seconds from when it was last written (14
  days), and a cookie that does not verify is no session.
- Changing the key: the new one first, the old ones in `fallback_keys`.
- Not Starlette's cookie: a session written by one is not read by the
  other.

**Rate limits.** `RateLimit(100, per_seconds=60)` lets each client make a
hundred requests a minute, evenly, with its whole allowance at once after
a pause (`burst` changes that); the rest get a 429 with `Retry-After`.

- A client is its address (an IPv6 address's first 64 bits), the address
  a trusted proxy forwards (`proxy=`), or a request field's value
  (`by_header="X-API-Key"`). A forwarded address is counted as a
  connection from it would be: an IPv6 one by its first 64 bits however
  it is written, an IPv4-mapped one as the IPv4 address. A request whose
  `X-Forwarded-For` has an entry that is not an address is counted as the
  proxy's own.
- `by_header` takes the field at its word: each new value is a new client
  with a whole allowance. It is for a value something has checked (a
  gateway's consumer id, a key verified before this middleware). Where
  callers choose it themselves, add a limit by address ahead of it: a
  request passes both, and the response's fields are those of the one
  with less left.
- All the workers of a process count together; separate processes each
  allow the rate.
- No request goes uncounted: when more clients are active at once than the
  table has room for near their place, a new one is counted from where the
  client there with the least against it stands.
- Responses carry `RateLimit-Limit`, `RateLimit-Remaining` and
  `RateLimit-Reset`.

**Writing one.** A middleware is a struct with any of three hooks
(`Middleware`), or one that waits (`AsyncMiddleware`):

```mojo
from mojo_http.api import AsyncMiddleware, Middleware, Next, Request, Response, ResponseInfo

struct Maintenance(Copyable, Middleware):
    var on: Bool

    def before(mut self, req: Request, res: Response) -> Bool:
        if self.on and not (req.path() == "/health"):
            res.status(503)
            res.header("Retry-After", "120")
            res.text("back soon")
            return False          # answered here: the route does not run
        return True

    def on_head(mut self, req: Request, res: Response):
        res.header("X-Served-By", "shop-1")      # just before the head is sent

    def after(mut self, req: Request, info: ResponseInfo):
        pass                                     # the response is done: log, count


struct Timed(AsyncMiddleware, Copyable):
    __async def call(mut self, req: Request, res: Response, next: Next) -> Int:
        var began = req.context().now_ns()
        var code = __await next.run()            # the rest, and the route
        record(req.context().now_ns() - began)
        return code
```

- **`before(req, res) -> Bool`** runs before the route, in the order the
  middleware were added. False means it has answered: what it put in `res`
  is the response.
- **`on_head(req, res)`** runs once just before the response's head is
  sent, whether the response is buffered or sent in pieces: where fields
  and cookies are added. In the reverse order.
- **`after(req, info)`** runs when the server is done with the request, in
  the reverse order.
- **`call(req, res, next)`** takes the place of `before` in a middleware
  that waits. It makes the requests it wraps async ones (no task is made).
- **Around everything the Api answers:** routes, its own 404, 405 and 422,
  the document and the docs page.
- **Each worker has its own copy** of each middleware; what all workers
  share, a middleware holds by reference.
- **`before` and `call` may raise,** and what they raise is answered as a
  route's error is: `raise HTTPException(401, "Not authenticated")` from
  a middleware is that 401, anything else a 500. (In FastAPI an
  `HTTPException` raised in a middleware is not handled: it becomes a
  500.) `on_head` and `after` do not raise.
- **A route that streams** does so under any middleware.
- **Any application** takes them, not only an Api: `WithMiddleware(app)`
  (`mojo_http.http.middleware`, which has the rest of the rules).

**What is not FastAPI's:**

- **The order.** The first middleware added is the outermost: it runs
  first on the way in and has the last word on the head. In Starlette the
  last one added is the outermost.
- **No response object.** `@app.middleware("http")` gets a response back
  from `call_next` and may change or replace it. Here the response is
  `res`, which the route fills and may already be sending by the time
  `next.run()` returns: fields are changed in `on_head`, and a middleware
  that answers itself does so before the route runs.
- **Python's ASGI middleware** belongs to an ASGI application, which the
  [ASGI bridge](ASGI.md) serves as it is.

`pixi run api-check` compares `Cors`, `TrustedHost` and `HttpsRedirect` with
Starlette's own (four suites, cors, corsany, hosts and https: 55 requests;
[tests/api/cors_server.mojo](../tests/api/cors_server.mojo) and the three
beside it against the `fastapi_*_app.py` of the same names). The hooks
themselves are tested over HTTP/1.1 and HTTP/2
([tests/http/test_middleware.mojo](../tests/http/test_middleware.mojo)) and
over HTTP/3 (`pixi run quic-check`).

## The document

`/openapi.json` serves an OpenAPI 3.1 document, and `/docs` serves Swagger
UI (from a CDN), as FastAPI does. They follow FastAPI's output:
- Pydantic's schemas;
- field titles (`item_id` becomes "Item Id");
- operation ids (`read_item_items__item_id__get`);
- the validation error schemas;
- components sorted by name.

`api.openapi()` returns the document. Set `api.openapi_url = ""` or
`api.docs_url = ""` to serve neither, or only the document.

With `/docs`, the Api serves Swagger UI's OAuth2 redirect page at
`api.swagger_ui_oauth2_redirect_url` (FastAPI's name and default,
`/docs/oauth2-redirect`; "" for none), and `/docs` tells Swagger UI about
it. The page is this layer's own implementation of Swagger UI's redirect
protocol, so it isn't byte for byte FastAPI's.

## Testing an API

`mojo_http.testing.TestClient` is FastAPI's `TestClient` for this layer
(and for any other `App`): build the application, hand it over, and call it
from ordinary synchronous tests.

```mojo
from mojo_http.testing import TestClient


def test_items() raises:
    var client = TestClient(make_api())
    var made = client.post("/items", '{"name":"pen","price":1.5,"tags":[]}', content_type="application/json")
    assert_equal(made.status, 201)
    assert_equal(client.get("/items/1").status, 200)
    assert_equal(client.get("/items?limit=x").status, 422)
```

The application runs on a server of its own inside the test process (one
worker, an ephemeral loopback port) and stops with the client, so each call
is real HTTP/1.1 through the real server: nothing to start beforehand, and
nothing the test sees that a client wouldn't. Methods: `get`, `post`,
`put`, `patch`, `delete`, `head`, `options`, `request`, `request_bytes`;
each takes a path (with its query), and the body ones a body and a
`content_type`; all take extra `headers`. A `TestResponse` has `status`,
`headers`, `body`, `header(name)`, `header_all(name)` and `text()`.
Cookies a response sets are kept and sent back (`cookie`, `set_cookie`,
`clear_cookies`); redirects are followed unless `follow_redirects` is
False. [tests/testing/test_api_with_test_client.mojo](../tests/testing/test_api_with_test_client.mojo)
tests the routes of `examples/api_server.mojo` this way.

## Compatibility with FastAPI

The aim is FastAPI's contract, not its accidents:
- **What clients and tools rely on is kept:** statuses, the error bodies
  (`detail`, `loc`, `type`, `msg`), the OpenAPI document's content, and
  well-known behaviour such as Pydantic's lax numbers.
- **What is only a side effect is not copied:** for instance, FastAPI
  orders a schema's keys one way for a query parameter and another for a
  form field, and writes some integer bounds as `0.0`. The checker
  compares the document as data, so neither counts.
- **Where FastAPI is wrong, mojo-http departs from it,** and says so (the
  table below).

`pixi run api-check` sends the same 42 requests to the example and compares
the answers with ones recorded from FastAPI 0.162.0 and Pydantic 2.14.2:
status, Content-Type, `Allow` and `Location`, and the body as JSON. The OpenAPI document is
compared too. `REFERENCE=1` compares with a live FastAPI instead; it needs
[uv](https://docs.astral.sh/uv/).

A second suite, **inputs** (`--suite inputs`, 93 requests), checks
[tests/api/inputs_server.mojo](../tests/api/inputs_server.mojo) against
[tests/api/fastapi_inputs_app.py](../tests/api/fastapi_inputs_app.py):
- defaults and every constraint, on inputs and on a model's fields, at and
  past their bounds, with characters counted rather than bytes;
- cookies: missing, repeated, quoted, escaped, a part with no name;
- forms: urlencoded, multipart, empty fields, a JSON body sent instead;
- uploads: one file, several, bytes, an optional file, none chosen, no
  content type, a UTF-8 filename, text sent instead, a boundary's prefix
  in a file, one past the spool size, Starlette's limits;
- enums: an Enum path parameter, a Literal query with a default, and a
  model with both; values that aren't one of them, case, non-strings,
  missing, null;
- an async route: a result after the wait, an HTTPException raised after
  it, a 422 before it;
- async dependencies and sync ones, in both orders, against the inputs'
  422;
- integer enums and maps: an IntEnum path parameter, an integer Literal
  query, lax values, values outside the set, integers past 64 bits, a
  non-object, bad values in a map, repeated keys (the last value, in the
  first one's place, as json.loads leaves them);
- dates, datetimes and UUIDs: their forms, timestamps, and their errors;
- a Latin-1 header.

The ASGI checks run it against FastAPI itself through the bridge too.

A third suite, **deps** (`--suite deps`, 22 requests), checks
[tests/api/deps_server.mojo](../tests/api/deps_server.mojo) against
[tests/api/fastapi_deps_app.py](../tests/api/fastapi_deps_app.py):
- dependencies with inputs, nested three deep, with an async one under a
  sync one;
- their errors' order, and a raise over earlier errors;
- one run per request;
- a dependency that sets a response field;
- a form dependency;
- a path input in a dependency;
- `HTTPException` headers;
- the document.

It compares `WWW-Authenticate` and `X-` fields too.

A fourth, **auth** (`--suite auth`, 54 requests), checks
[tests/api/auth_server.mojo](../tests/api/auth_server.mojo) against
[tests/api/fastapi_auth_app.py](../tests/api/fastapi_auth_app.py):
- every scheme: missing, malformed, another scheme, case and spaces;
- with and without `auto_error`;
- the token forms and their 422s, with scopes split as Python splits them (Unicode white space);
- scopes through `Security` and `SecurityScopes`, and a route-level
  scheme;
- two schemes on one route;
- the document's `security` and `securitySchemes`.

A fifth, **cleanup** (`--suite cleanup`, 29 requests), checks
[tests/api/cleanup_server.mojo](../tests/api/cleanup_server.mojo) against
[tests/api/fastapi_cleanup_app.py](../tests/api/fastapi_cleanup_app.py).
Each request is followed by `GET /log`, which returns what each cleanup saw
once every cleanup has run. The cases:
- the order and once-only rule at both scopes;
- an HTTPException;
- errors translated at function scope, at request scope, and by an async
  cleanup;
- an unhandled error;
- a commit that fails after success;
- validation after setup;
- a failed setup;
- async cleanups at both scopes;
- an error raised after the response;
- an error a cleanup would swallow.

A sixth, **overrides** (`--suite overrides`, 12 requests), checks
[tests/api/overrides_server.mojo](../tests/api/overrides_server.mojo)
against [tests/api/fastapi_overrides_app.py](../tests/api/fastapi_overrides_app.py),
each request again followed by `GET /log`. The cases:
- every use replaced, once;
- the replacement's own input missing, while the original's is given;
- an async original replaced;
- one lookup per use;
- a replacement with a cleanup;
- a replacement with a body, where the original has none;
- scopes through a replaced scope-blind dependency;
- the document, which describes the originals.

A seventh, **bodies** (`--suite bodies`, 31 requests), checks
[tests/api/bodies_server.mojo](../tests/api/bodies_server.mojo) against
[tests/api/fastapi_bodies_app.py](../tests/api/fastapi_bodies_app.py). The
cases:
- a dependency's body alone, then embedded with the route's or another
  dependency's;
- sent flat, a number, a list, malformed, empty, a member missing or
  invalid, a key repeated;
- a scalar body, alone and embedded;
- an optional member, and an optional body alone;
- one body name in two dependencies, of one type or two;
- `embed=True` on a scalar in a dependency, its member null too;
- malformed JSON before a dependency that would refuse;
- a body dependency used twice;
- `embed=True` alone;
- the document's `Body_` schemas.

An eighth, **routers** (`--suite routers`, 13 requests), checks
[tests/api/routers_server.mojo](../tests/api/routers_server.mojo) against
[tests/api/fastapi_routers_app.py](../tests/api/fastapi_routers_app.py),
each request followed by `GET /log`. The cases:
- the order of the app's, the inclusion's, the router's and the route's
  dependencies, with a value shared once;
- an app dependency refusing;
- their errors before the route's own, the others still running;
- a router dependency's JSON body beside the route's own;
- the document's parameters, body, tags and prefixes.

The cases cover:
- creating, reading, updating and deleting;
- lax numbers, escapes and UTF-8;
- percent-decoding;
- every error type above, and malformed JSON;
- the dependency's 401;
- headers, 404 and 405.

These answers differ on purpose, and the checker expects mojo-http's:

| Request | FastAPI | mojo-http |
|---|---|---|
| an integer Literal (`IntOneOf`) given "2" (a query string, or a JSON string) | `literal_error`: Pydantic compares the string with the integers, so a query string never matches | read as an `Int` is, as Pydantic reads an IntEnum |
| an integer past 64 bits, as text ("-9223372036854775809") | accepted where any integer is (Pydantic's are unbounded); an IntEnum's error echoes the number it parsed | `int_parsing_size` (integers are 64-bit), echoing the text as sent |
| text that isn't UTF-8 in a form part, name or filename | decoded as Latin-1 (Starlette's fallback) | its bad bytes as U+FFFD, as everywhere else |
| `"0-1"` as an integer | -1: Pydantic drops leading zeros before the sign | `int_parsing` |
| `"0__3"` as an integer | 3: Pydantic drops a run of underscores with the leading zeros (it refuses `"1__3"`) | `int_parsing` |
| `NaN`, `Infinity` in a JSON body, or a body whose first two bytes hold a NUL | read: Python's json takes them, and the NUL for UTF-16 or UTF-32 | malformed JSON: JSON is UTF-8, and has no such tokens |
| a response or 422 holding infinity, NaN or a lone surrogate (`"\ud800"`) | 500: FastAPI can't write it | the 422, or the response, with U+FFFD for the surrogate |
| a lone surrogate in the key of a `Map` (`{"\ud800a": 1}`) | written back as three bytes that aren't UTF-8 | U+FFFD for the surrogate, as everywhere else |
| a text part where a file is expected | `"Value error, Expected UploadFile, received: <class 'str'>"`, and `ctx` `{"error":{}}` | the same error without the Python class or the empty `ctx` (`received text`) |
| HEAD on a GET route | 405 | 200 (RFC 9110 asks for HEAD wherever GET works) |
| a 204 | `Content-Type: application/json` on the empty body | no Content-Type |
| 405 | `Allow` lists the first route's method | `Allow` lists every method of the path, with HEAD where there's GET (compared as a set) |
| a dependency used twice in a route's tree, with an error | the error once per use | the error once: a dependency is checked once per request |
| `Authorization: Bearer` with no token, for `OAuth2PasswordBearer` | the token "" (200) | 401, as FastAPI's `HTTPBearer` answers it (None with `auto_error=False`) |
| `security` of a route with two required schemes, or a required and an optional one | each scheme an alternative (either one would do) | the required ones ANDed, each optional one beside them: what the route enforces |
| a dependency with `yield` that catches the error and doesn't raise again | 500 (`FastAPIError`: "Response not awaited") | the error's own response: returning from a cleanup keeps the ending |
| an override with `yield` used as `Depends(x)` and `Depends(x, scope="request")` | resolved twice | resolved once: both are request scope |
| a scope-blind dependency overridden by one reading `SecurityScopes`, under two `Security` uses asking for "read" and "write" | the original's scope-blind key: "read" twice | one resolution per scopes asked for: "read" and "write" |
| a dependency without a body overridden by one with a `Body` | the body planned from the declared graph: none read, 422 | the replacement's body read |

## The same API under the portable name

`http_app.api` is this layer under the portable name, so an API written
against `http_app` and `http_app.api` imports none of the server's
internals: [examples/portable_api.mojo](../examples/portable_api.mojo) is
the example above with those imports only, and `api-check` runs the 42
checks against it too.

It has `Api`, `Route` and `AsyncRoute`, `Dependency` and
`AsyncDependency`, the inputs (`Path`, `Query`, `Header`, `Cookie`, `Form`,
`File`, `Body`, `Depends`, `State`), `UploadFile`, `Field`, the enums,
`Map`, `Date`, `DateTime` and `UUID`, `HTTPException`, `to_json` and
`from_json`. The types for the rest of this guide (`Inputs` and
`Resolver`, the security schemes, cleanup, routers) are `mojo_http.api`'s
only.

The layer isn't part of the [application contract](APP-CONTRACT.md).

## Generating a server from OpenAPI

`tools/openapi_to_mojo.py` writes a mojo_http.api server from an OpenAPI 3
document. Its input can be a file, a URL, or a FastAPI application itself
(`--app main:app`, which uses `app.openapi()`):

```sh
python3 tools/openapi_to_mojo.py --app main:app -o server.mojo
pixi run mojo build -I . server.mojo -o build/server
```

**What it writes:**
- a struct for each schema;
- a model's property with a default or constraints as a `Field`;
- a `Route` for each operation, with its response model and status, and
  its inputs: `Path`, `Query`, `Header` and `Cookie`, with their defaults
  and constraints (`Query[Int, default="10", ge=1]`), and a JSON `Body` or
  a form's `Form` and `File` fields (urlencoded or multipart);
- the registrations, with tags, and summaries where FastAPI's were set by
  hand.

Operation names come from FastAPI's operation ids, which hold its function
names (`read_item_items__item_id__get` becomes `ReadItem`), so the
operation ids match FastAPI's. Each handler raises 501
until it is written; everything around it already works (validation,
errors, the document).

**The check:** `api-check` generates the servers for
[tests/api/fastapi_app.py](../tests/api/fastapi_app.py) and
[tests/api/fastapi_inputs_app.py](../tests/api/fastapi_inputs_app.py) from
FastAPI's own documents, builds and serves them, and requires each
server's `/openapi.json` to equal FastAPI's. Both do.

**Enums and maps:** an enum component becomes `comptime Name =
Enum["Name", ...]` (strings) or `IntEnum["Name", ...]` (integers), an
inline enum (a Literal) a `OneOf[...]` or `IntOneOf[...]`, and an object of
string keys a `Map[T]`.

**Not supported:** enums mixing types, `oneOf` and non-integer bounds are
reported, and generation stops.

## Performance

On AWS, the API layer was measured against the same two endpoints with
axum and serde, and with FastAPI on uvicorn
([bench/README.md](../bench/README.md#the-api-layer-against-axum-and-fastapi-2026-10-31)).
The endpoints were a GET with path and query inputs, and a POST of a
validated JSON body; each answered with a model. On one core:

| | GET req/s | POST req/s | CPU per request |
|---|---|---|---|
| mojo_http.api | 282k | 243k | 3.5-4.1 us |
| axum | 219k | 173k | 4.5-5.8 us |
| FastAPI | 13.9k | 13.8k | 72 us |

That is 1.3-1.4 times axum, and 18-20 times FastAPI with a twentieth of the
CPU per request.

## Limits

- **Endpoints run after the whole body has arrived** (`max_body`), sync
  or async; a multipart body with files streams into its spool first
  (`max_upload`), before the dependencies too. An
  async `handle` or dependency costs no task of its own.
- **Bounds are integers,** and dates, times and durations can't be
  bounded. A map's keys are strings, as JSON's are.
- **A spooled upload is written on the worker,** a blocking write per
  piece of the body (the page cache usually absorbs it).
- **64-bit integers.** Pydantic's integers are unbounded; past 64 bits,
  this layer reports `int_parsing_size`.
- **A parameter's `pattern=""`** is documented as `"pattern": ""`, as
  Pydantic documents `Field(pattern="")`. FastAPI's `Query` drops a falsy
  pattern (`pattern or regex`), from validation and document alike.
- **No callbacks or examples** in the document.
- **A response model filters by field name only:** no
  `response_model_exclude_unset`, `include` or `exclude`, and no aliases.
