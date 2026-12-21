# Changelog

## 0.0.11 (2026-12-22)

### Built on Mojo 1.3.0; HTTP/2, HTTP/3 and gRPC a quarter to a half faster; busy workers share their connections

- **The toolchain is Mojo 1.3.0 with this project's patches** (it was
  1.2.0). Of the 78 patches on 1.2.0, 28 are gone, because 1.3.0 does what
  they did; 50 are carried; and one is new, for a fault in a pass 1.3.0
  rewrote ([the toolchain's page](toolchain/README.md) says how each was
  judged, and its notes list them). The library, its tests and the examples
  follow 1.3.0's standard library; what the library offers is unchanged.
  `mojo --version` prints the release it is built from.
- **Three more patches make compiled code cheaper** ([the toolchain's
  page](toolchain/README.md) lists them, its notes have the figures). A
  suspended task no longer keeps constants, or values used only on the way
  out, in its frame. A call hands a large structure over by its address
  instead of copying it in and out. A copy of memory uses the C library's
  routine, or a few moves when the size is small and known.
- **Three faults found in 1.3.0 on the way**, each with a patch and a
  report for Modular (reports 30 to 32 in `docs/upstream-reports/`): a
  variable set in a loop's `else` clause from the loop around it read back
  wrong after the loops; a child coroutine that suspends in a loop and once
  more after it went back into the loop; a counted loop unrolled by a
  factor repeated passes. The first two are in 1.2.0 as well, where earlier
  patches covered them.
- **What the security review found in Mojo is written up in the open.**
  The ten items it found in the compiler and the standard library, which
  the toolchain's patches repair, are reports 33 to 42 of
  `docs/upstream-reports/`, each with its program and its patch. Modular
  was told of them first. The reports are now one directory a fault,
  sorted by what Modular's latest nightly does with each.
- **An application built with the toolchain** needs the same changes as
  any move to Mojo 1.3.0 (`String.find` returns an `Optional`, `guard` and
  `union` are keywords, and the names 1.3.0 deprecates). One is of
  behaviour: `Pointer(unsafe_from_address=0)` ends the program in 1.3.0.
- **A program the toolchain builds loads four libraries, not three**:
  `libLLVMSupport.so` is beside the other three in the toolchain's `lib/`,
  and the wheel carries it.
- **HTTP/2, gRPC and HTTP/3 serve more requests with less CPU.** Against
  0.0.9, on four CPUs: 23% to 46% more on HTTP/2, 35% to 43% on gRPC, and
  49% to 59% on HTTP/3 (two CPUs); HTTP/1.1 and WebSockets are about where
  they were ([every load](bench/README.md#every-scored-load-against-009-2026-12-21)).
  The next items say what changed.
- **The router matches the current request.** It indexes registered
  patterns and records parameters as it matches. HTTP/2 and HTTP/3
  decode each literal and encode response headers from the current
  fields and the protocol tables. The immutable Huffman code is shared
  across workers and client pools.
- **HTTP/2 can decode several complete requests together.** It runs
  handlers in order and limits queued output. A stream can send a
  cached static file directly and keeps its bytes alive through the
  last frame, even when it has to wait for flow control credit.
- **HTTP/2 writes response headers into the output queue.** This
  removes the separate buffer for assembling and copying header blocks.
  See the [four-CPU measurements](bench/README.md#http2-on-four-logical-cpus)
  for static files and JSON across the changes in this release.
- **A busy worker hands connections to workers that have time.** The kernel
  spreads connections evenly between the workers, but not the work they
  bring: a few clients may send most of the requests, and they can all be
  one worker's. A worker at work for 85% of its time while others are well
  below it now hands plain HTTP/1.1 connections on to them, each as its next
  request begins, with the bytes already received. Under `max_connections`
  its place goes with it, and back to the worker that accepted it when it
  closes. Clients notice nothing: the connection stays open and every
  request is answered in order. With 1,024 busy connections on two of
  eight workers and the other six idle, the server answered 1.4 million
  requests a second where it answered 0.17 million
  ([measurements](bench/README.md#uneven-load-on-eight-workers)).
  `ServerConfig.balance_workers = false` turns it off, and
  `HttpServer.stats().moved` counts the connections handed on. Connections
  over TLS and HTTP/2 stay with the worker that accepted them. See
  [Deploying](docs/DEPLOYING.md#workers-and-cpus).
- **The JSON writer reserves space for nested fields together.** It
  assembles member names at compile time and writes strings, integers
  and separators into the response buffer. See the
  [before and after measurements](bench/README.md#json-on-mojo-13).
- **Parsing and rewriting a JSON document takes less CPU.** The new
  `JsonDocument` served 36.9% more requests per second and used 28.5%
  less server CPU per response in a [four-CPU POST comparison](bench/README.md#post-json-on-four-logical-cpus)
  with the same compiler.
- **A connection's streams are found eight IDs at a time, and once per
  turn.** The HTTP/3 layer asked for each stream by ID up to three times a
  turn, through a one-at-a-time scan.
- **HTTP/3 responses carry Date in one byte.** When a client allows a
  QPACK dynamic table, each second's Date goes into it once, on our
  encoder stream, and every response refers to it, once the client has
  acknowledged it (so no response waits): about 12 bytes on the wire for a
  small response, where it was 41. A stream's place in its connection is
  kept between lookups, and content-length is written by its static index.
- **HTTP/2 and HTTP/3 check request fields in blocks.** They check
  control bytes and compare field names with the same acceptance rules.
- **An HTTP/3 response goes into its stream in one write.** Its HEADERS
  and DATA frames are composed straight into the QUIC stream's send
  buffer, where they took four writes. QUIC does less for each packet too:
  data that arrives in order is appended whole (it was zeroed and copied a
  byte at a time), acknowledgements that arrive in order let their bytes
  go at once, and the range sets behind both add at their end and trim at
  their start in place. QPACK keeps the sections the client has yet to
  acknowledge as a queue, where each acknowledgement moved every later
  entry. QUIC copies the ranges due for transmission straight into
  the datagram, including ranges backed by shared file data.
- **`JsonDocument` owns the decoded strings and keys.** Parsing copies
  text into one buffer as it decodes it. One list holds the children of
  all arrays and objects. A short scan estimates initial space for the
  list and the array index. The parser releases its stack as soon as it
  finishes. Moving an array keeps its number and those of nested arrays.
  The writer escapes strings and writes numbers from the parsed values.
- **Floats are written straight into the response.** The digits are the standard
  library's, which the toolchain's float-rounding patch already makes
  right; they are laid out as Python's `repr` does, straight into the
  response, not a character at a time. Floats with a fraction read by
  `JsonDocument` take an exact fast path when their digits fit in 53 bits.
  Two million random floats, ties and near-ties included, are written as
  Python writes them.
- **UTF-8 is checked eight bytes at a time throughout a text**, not only
  up to its first character that isn't ASCII.
- **`read_form(req)` reads a whole form in a plain handler**, as
  Starlette's `await request.form()` does: an urlencoded or multipart body,
  by the parser and limits of `Form` and `File` inputs, as a `FormData`
  of text fields and `UploadFile`s. See [Inputs](docs/API.md#inputs).
- **An urlencoded form past Starlette's limits is refused, as FastAPI
  refuses it:** more than 1000 fields, or a field whose name and value
  come to more than 1 MiB as sent, is a 400 with Starlette's words, where
  any number of fields was taken before.
- **Compressing takes less CPU, for the same output.** The match search
  compares its first candidate directly, passes over bytes that begin no
  match, keeps its tables at hand, and writes a match's length and distance
  together: 3% less time on the benchmark's JSON bodies.
- **Decompression copies repeated data in runs, not a byte at a time.**
  A match whose source overlaps what it writes (a run of one byte, a
  short repeating pattern) is copied in runs that double, and any other in
  one copy. This is the decoder behind WebSocket compression, gRPC
  messages and the HttpArena entry's `/parse`; under the resilience
  suite's gzip bomb the entry decoded six times as many requests in the
  same time, at under half the memory.
- **The HttpArena entry answers `POST /parse`**, the resilience suite's
  parser target: a gzip or deflate body decoded by `mojo_http.compress`
  (1 MiB at most), JSON by `JsonDocument`, a form by `read_form`.
- **Unused code is gone, and HPACK and QPACK share their coders.**
  Some twenty-five functions that nothing called were removed, none of
  them documented: among them `Request.body_ptr()`,
  `mojo_http.http.static.resolve_file`, and `pin_thread` and `cpu_count`
  of `mojo_http.platform.thread`. So were 600 imports nothing used. QPACK reads and writes prefix
  integers and string literals with HPACK's functions, and five
  byte-by-byte comparisons became one, `bytes_equal`.
- **`pixi run lanes` runs only the check lanes a change reaches**
  (`scripts/lanes.py`), and `pixi run lanes-affected` says which and why.
  See [Tasks](docs/BUILDING.md#tasks).

## 0.0.10 (2026-12-14)

### A fixed memory budget recovers from what the application already holds

- **A fixed `memory_budget` no longer closes every large connection when
  the application holds most of it.** Past the budget, workers closed
  connections until usage was back at seven eighths of the whole budget.
  With 727 MiB in use before the first connection and a budget of
  832 MiB, that target was 728 MiB, so one crossing closed nearly every
  connection above 16 KiB. The target is now one eighth of the growth
  allowance below the budget, as it already was for the automatic budget.
  The growth allowance is the budget less the memory in use just before
  the first connection. The budget itself is unchanged. See
  [Memory](docs/DEPLOYING.md#memory).
- **The package pages link to the documentation.** The PyPI project and
  the conda package now point to [mojohttp.dev](https://mojohttp.dev) for
  their home page, guide and changelog.

## 0.0.9 (2026-12-14)

### The ASGI launcher starts on Python builds with separate extension modules

- **`mojo-http` starts on Python builds that keep extension modules in
  separate files.** The server loads the interpreter as a library. CPython
  3.12 and 3.13 then looked for their standard library beside whichever
  `python3` came first on `PATH`. A build with modules such as `_socket`
  compiled into the library started anyway. The CPython 3.12 and 3.13
  builds that `uv` installs since 11 December 2026 keep them in
  `lib-dynload`, and the server stopped with `No module named '_socket'`
  unless the environment was activated. The launcher now tells the server
  where the interpreter’s standard library is. Earlier releases have the
  fault too.
- **0.0.8 has no wheel on PyPI.** Its release build stopped on this fault
  after the tag and the conda packages were out. This release is 0.0.8
  with the fix.

## 0.0.8 (2026-12-14)

### Memory budgets, native dictionaries and HTTP/2-only listeners

- **Workers can recover memory by closing the heaviest connections.**
  The new [`memory_budget` setting](docs/DEPLOYING.md#memory) defaults
  to 3 GiB in a 4 GiB container. The threshold adjusts to smaller
  containers. Without a finite cgroup limit, the default is half the
  machine’s memory for this process. Either default moves up for an
  application that already holds much memory when the first connection
  arrives. Set a positive byte count to override the threshold or `-1`
  to disable it. Large uploads can be interrupted. Monitor
  `HttpServer.stats().shed` to count closed connections.
- **JSON models now accept `Dict[String, T]` directly.** Use a
  [standard dictionary](docs/API.md#dictionaries) for JSON objects.
  `to_json`, `from_json` and OpenAPI treat it the same way as `Map[T]`,
  including validation errors and the schema for each value.
- **A TCP listener can now serve HTTP/2 exclusively.** Set
  [`h1 = false`](docs/DEPLOYING.md#http2-only-listeners) and keep
  `h2 = true` for a gRPC service or an HTTP/2 backend. Cleartext clients
  must use prior knowledge. Over TLS the listener advertises only `h2`.
  Both HTTP/1.1 and HTTP/2 remain enabled by default.
- **Handlers can read the effective host with `Request.host()`.**
  An absolute URI supplies the host and optional port. Otherwise the
  value comes from `Host` or `:authority`. See the
  [request example](docs/APP-CONTRACT.md#4-requests).
- **The direct entry now runs all four HttpArena conformance suites
  and opts into resilience testing.** Development builds passed 645 of
  645 scored protocol cases and stayed responsive through all 37
  resilience workloads run. Six other workloads require `/parse` and
  remain untested. See the [local results](docs/PROTOCOLS.md#httparena-checks)
  for the test configuration and scoring notes.
- **HTTP/3 now allows 256 concurrent request streams per connection.**
  The previous limit of 100 included responses waiting for acknowledgement.
  Clients targeting 64 requests in flight could spend time waiting for
  stream credit. The server also encodes the date once per second, skips
  Huffman coding for that field and reuses identical response fields.
  Local HttpArena baseline throughput rose by 6% with 64 connections on
  eight client threads and 13% with one connection per thread. Server
  cycles per request fell by 7%. Static file throughput was unchanged.
- **Short WebSocket messages use less memory.** The server checks and
  unmasks complete frames of up to 125 bytes in one pass. It also reuses
  the handshake buffer and moves queued messages only before the next
  read. In local pipelined echo tests, throughput rose by 2%, 3% and 5%
  at 512, 4,096 and 16,384 connections respectively. At the same plain
  echo rate, memory fell from 167 to 125 MiB at 4,096 connections.
  For sessions of ten messages, memory fell from 108 to 64 MiB at
  512 connections and from 202 to 140 MiB at 4,096.
- **WebSocket protocol errors now close TCP promptly.** The server sends
  a close frame and ends its side of the connection without waiting up to
  two seconds for a reply. All 117 affected Autobahn cases now pass.
- **HTTP/3 and QUIC use the error codes required by their protocols.**
  The local h3spec result rose from 54 to 85 of 85 cases.
  - Malformed requests now reset the stream with `H3_MESSAGE_ERROR`
    instead of returning HTTP 400. The connection stays open. These
    resets count towards the limit on abandoned requests.
  - The server validates trailers as a single field section after the body.
  - Control and QPACK streams enforce their ordering, lifetime and table
    capacity rules. The server skips unknown control frames incrementally.
  - QUIC checks reserved bits after authentication and reports
    `STREAM_STATE_ERROR` for a frame sent in the wrong direction.
- **HTTP/3 sends GOAWAY during graceful shutdown.** The server keeps
  its control stream open after the peer acknowledges SETTINGS. Clients
  can use GOAWAY to identify requests they can retry elsewhere.
- **QUIC restores flow-control credit when a client resets a stream.**
  Unread bytes on abandoned uploads no longer reduce the connection’s
  16 MiB receive window permanently.
- **HTTP/3 accepts a final empty DATA frame.** The server previously
  returned `H3_FRAME_ERROR` if the handler still had 256 KiB to read.
- **HTTP/1.1 parsing and routing follow eight more Http11Probe recommendations.**
  - The server rejects malformed chunk extensions with 400.
  - It skips one empty line before the request line. A trailing empty
    line no longer starts a new request or causes a 408 on an idle connection.
  - `Router` now returns 204 and a server-wide `Allow` header for
    `OPTIONS *`, which previously returned 404.
  - On a known path, `Router` now returns 501 for a nonstandard method
    that no route registers. It still returns 405 with `Allow` when it
    recognises the method but the path does not support it.
  - For an absolute URI, `header("host")` now returns the URI’s authority.
    `TrustedHost`, `HttpsRedirect` and the proxy use the same host.
    Redirects preserve the path and query.
  - An empty element in a `Transfer-Encoding` list now returns 400
    instead of 501.
- **HTTP/1.1 distinguishes malformed chunk sizes from large bodies.**
  A chunk size with 16 or more hex digits now returns 400. A valid size
  that exceeds the body limit still returns 413.
- **HTTP/2 reuses encoded headers for alternating responses.** Each
  connection keeps eight more header blocks and checks the dynamic table,
  date, length and field bytes before reuse. Local JSON throughput over
  cleartext HTTP/2 improved by 7% at 1,024 connections and 5% at 4,096.
- **TLS avoids copying the final record in a read.** A single record
  can now use the buffer where the server decrypted it. At the same
  request rate, local JSON tests used 5% less memory and echo tests used
  about 2% less CPU per request.
- **`JsonDocument` reads JSON without a fixed schema.** It preserves
  object member order, repeated names and 64-bit integers. The default
  nesting limit is 64. Use `reverse_array` or `rotate_array` to reorder
  an array, then `send_json` or `to_json` to write the result.
- **Linux can defer the first TCP acknowledgement.** Set
  [`MOJO_HTTP_DELAY_ACK=1`](docs/DEPLOYING.md#requirements) to let the
  first plaintext response acknowledge the request. The server requests
  an immediate acknowledgement when it needs more input. The option is
  off by default. Builds linked with AWS-LC can also opt into its SHA-1
  implementation for the WebSocket handshake with `-D MOJO_HTTP_AWSLC_SHA1=1`.
- **HttpArena adds JSON round trips and uneven connections.** The
  `POST /json` handler reads a [`JsonDocument`](docs/API.md#json-without-a-fixed-schema),
  reorders its arrays and returns it. The existing handler covers the
  uneven-connections profile. The nginx stack allocates more CPUs to the
  proxy, reuses busy connections and pipelines Redis commands on one
  connection per worker. Local production-stack throughput rose by 73%
  at 256 connections and 81% at 1,024 with the same total CPU allocation.
  The direct and nginx entries remain. The Caddy entry has been removed.
- **The bundled compiler accepts `async` and `await` without a warning.**
  [Patch 0078](toolchain/README.md) removes the experimental warning for
  these spellings. Generated code is unchanged.

## 0.0.7 (2026-12-08)

A TLS fix, and a round of measured work on what a request and a held
connection cost, after HttpArena's first run of this server. The fix: a
TLS connection whose first record under a key was a file's answer could
be closed a few records later. The rest: a connection that waits holds
less memory, a page from a template costs half of what it did, large
responses leave in fewer steps, and the toolchain has a build option,
`--align-functions`, that the shipped builds use so that a release's speed
doesn't follow where its functions happened to land.

- **A full send queue is written to the socket at once.** What a
  connection's tasks write waits in its queue, 256 KiB at most, until
  its worker next goes to the kernel. A writer with more than that (a
  large response, or a burst of them on one HTTP/2 connection) stopped at
  the full queue and waited a turn, so a busy worker ended a turn with
  several full queues, each in a buffer of its own and out of the core's
  cache by the time the kernel copied it. A full queue with no send ahead
  of it is now written with a `send` that doesn't wait: if the socket
  takes all of it the writer carries on into the same buffer, and if not,
  the rest goes as before, by the queued send that waits for room. One
  connection does so four times at most (a megabyte) before its worker
  has been to the kernel again, so a writer whose reader keeps up still
  gives up its turn. Responses that fit a queue are sent as they were.
  On the development machine, 15 KiB static files over HTTP/2 and TLS
  cost 12% less CPU a request at 1,024 connections and 3% less at 256
  with two workers on a core, in a sixth to a quarter less memory; with
  a core a worker the rate is 1% and 4% higher. JSON over HTTP/2 and
  every HTTP/1.1 load are unchanged. `bench/README.md` has the
  measurements, what led here and what was tried and left out.

- **A page from a template costs about half of what it did.** On
  HttpArena's fortunes page (201 rows, two values each) a request went
  from 564,000 instructions and 203,000 cycles of the server's own to
  300,000 and 110,000; 0.0.5 took 527,000 and 198,000 (the row checks of
  0.0.6's review and its toolchain had added 5%). The page is byte for
  byte what it was.
  - *`escape_html`* looks at sixteen bytes at a time (one vector compare
    for the five characters) and writes into room made once, a text's
    clean stretches as whole windows; it took eight bytes at a time and
    an append for every stretch and every entity.
  - *`{{ item.field }}`* where the field is a String, a `TextRef` or an
    integer is an instruction of its own, written straight from the
    field; a loop over a list of structs steps from one element's address
    to the next, with nothing loaded each time round; a few bytes of
    static text between two values are moved as sixteen; integers are
    written two digits at a time, as a response's are.
  - *The PostgreSQL client* stores a row through a function over the
    rows' address (as a method on a struct reached through a pointer,
    every field of the struct was moved into place and back around each
    call), makes room for a row's cells and bytes once, and keeps for each
    prepared statement what its last result took, so the next has that
    room before its first row (`Rows.expect`; at most 256 KiB ahead). The
    check of a row's column count against the statement's description is
    made for the first row; the rest are held to the first.
    **`Rows.add_row` of a malformed row now leaves the rows as they
    were** (it left the cells it had read before it found the fault).
    `Rows.bytes`, `text` and `int` read a cell without a slice or a second
    bounds check.
  - *The HttpArena entry* compares two fortunes' messages eight bytes at
    a time.
  `bench/README.md` has the steps, and why the profile's rate on a small
  machine doesn't show any of it (PostgreSQL is the limit there).

- **The toolchain: `--align-functions=BYTES`, and this project's builds
  pass 64.** Functions start on 16-byte boundaries, so where one lies
  within a 64-byte cache line follows the size of everything placed
  before it, and the same machine code runs at a different speed from one
  build to the next. That, not added work, was 0.0.6's loss on
  HttpArena's compressed-JSON load: the compressor's main loop is the
  same 1,180 instructions byte for byte in 0.0.5 and 0.0.6 and starts at
  offset 0 of a line in one and 48 in the other (301k requests a second
  against 284k on the development machine; 295k and 288k at 16 and 32).
  Neither Mojo's source nor the linker can ask for a function's
  alignment, so the toolchain has an option for it (patch 0077, the one
  patch that adds something instead of repairing something; like Clang's
  `-falign-functions`): every function the program defines starts at a
  multiple of the bytes given. With 64, 0.0.6's source gives 298k
  requests a second on that load and this version 299k (296k without: its
  build has the function 16 bytes into a line); plain requests, JSON over
  HTTP/2 and static files over HTTP/2 are as they were, and the program
  is 1.4% larger. The wheel's server and the Docker image are built with
  it; `docs/BUILDING.md` says when to pass it to a build of your own.

- **A connection that waits holds less memory.** Counted block by block
  with an interposer on the allocator, a plain connection between
  requests kept 2,104 bytes of the server's own and a TLS one 3,192 more.
  A waiting connection's list of header fields (512 bytes) now goes to
  its worker's pool, as its buffers do, and the next head parsed takes
  one from there. The connection's record no longer carries a copy of
  its transport's ten functions. A TLS session's record is 952 bytes,
  from 1,752: the protocol chosen and the server name are lists, where
  each had 256 bytes set aside; a client's certificate is parsed when
  first asked for; what only a session over QUIC keeps is in a record of
  its own. The handshake's transcript hash is freed when the handshake
  is done, where it was held for the connection's life. And the buffer a
  handshake's flight is written to is taken from the worker's pool: it
  grew from nothing and was left there, one a handshake, until the pool
  was at its limit of 8 MiB a worker. Last, a TLS session that waits for
  its peer a second or more after it last did so frees the AEAD context
  it opens records with (600 bytes), and its next record makes it again
  from the key, in under a tenth of a microsecond; a session whose
  requests follow each other never does. The context it seals with is
  freed too for ChaCha20-Poly1305 and kept for AES-GCM: AWS-LC's holds
  the nonces it seals to their order and can't be made again
  mid-stream. On the development machine, with HttpArena's
  held-connection load: a million plain connections in 5.70 KiB each
  where they took 6.32, and 400,000 over TLS in 7.51 where they took
  9.86; 3.8 KiB of either is the kernel's. Plain: CPU a request and
  latency as they were. TLS: 43.5 us of CPU a request where it was 42.9,
  the contexts made again. Plain requests, HTTP/2, JSON over TLS and
  static files over TLS at 4,096 busy connections are as they were.
  `bench/README.md` has the count and what is left.

- **Fixed: a TLS connection whose first record under a key came from
  pieces could end a few records later.** A response sent from pieces (a
  file's bytes behind its head) is sealed by a context of its own, every
  other record by the AEAD context, and AWS-LC's AES-GCM context for TLS
  1.3 takes the first record it seals for the stream's first. When that
  was a later one, it refused the third record it was given, the send
  failed and the connection was closed. It took a file's answer as the
  first record under a key: on a session that was sent no ticket (the
  ticket is otherwise that first record), or straight after a
  KeyUpdate. The first record under a key now goes through the AEAD
  context however it is sealed. Found while the change above was read
  over; `tests/tls/test_record.mojo` has the case. Beside it,
  `tls_key_update` no longer overwrites the server's traffic secret when
  the update fails (the connection ended there, so nothing used it).

- **The HttpArena entry runs the held-connection profiles.**
  `bench/httparena/meta.json` lists `connections-1m` and
  `connections-1m-tls` (25 tests); the entry's README says what was run
  here.

## 0.0.6 (2026-12-07)

The release after the project's security review (the README's "Security
review"): the fixes for what it found, entry by entry below, and a
toolchain with thirty more repairs to Mojo 1.2's compiler and standard
library (patches 0047 to 0076). Two of those change what a program sees:
`hash()` of a value differs from one process to the next, and
`NamedTemporaryFile(name=...)` makes its file new or not at all.

- **The slow-reader test over TLS waits for the sender's first count.**
  `tests/client/test_stream.mojo` let its reader take a first piece and
  then asked whether the sender's count of pieces still moved. The sender
  counts a piece when its send returns; over TLS the reader has the
  piece's first record before that, and on a busy machine it asked while
  the count was still nothing: "not moving", so nothing sent, and
  `test_streams_over_tls` failed (10 runs in 20 with every core taken).
  The reader now waits for the first count, eight seconds at most, before
  it asks.

- **The toolchain: seven more repairs to the standard library and the
  compiler (patches 0070 to 0076).** `toolchain/NOTES.md` has each.
  - *`Dict`, `Set`, `Counter` and `hash()`.* The default hasher has a key
    of the process's own, drawn once from the system (0075). With the one
    fixed key it had, keys chosen beforehand to fall together made n
    inserts cost n squared; a JSON object decoded into a `Map` was where a
    client could reach that (80,000 chosen names: about 400 ms of a
    worker; now what any names cost). **`hash()` of a value is now the
    same for the life of a process and different in the next:** do not
    store its values or send them to another process. A hasher that names
    its key (`AHasher[...]`), `hash_seeded()` and `hash_seeded_bytes()`
    give the values they gave. A table made in a `comptime` expression
    works as before, whatever its keys are. A lookup costs about
    forty instructions more.
  - *`std.tempfile`.* Leaving a `TemporaryDirectory` removes its tree
    through descriptors: a link in the tree is removed as a link, and a
    name exchanged for a link while the removal goes on leads nowhere
    else. **`NamedTemporaryFile(name=...)` makes the file new or not at
    all**, its owner's alone, as it does for a name of its own making: a
    name in use is refused, and a missing directory is no longer made for
    it. `close()` removes the name once. A tree more than 256
    directories deep is refused with an error (0070).
  - *Counts.* `List.extend` by a vector checks its `count` in every build
    (0071); `String * n` refuses a product of more bytes than can be, and
    `String(unsafe_uninit_length=)` a length below zero (0072);
    `unsafe_alloc` a count below zero (0073).
  - *`String`.* A string that shares its buffer keeps its capacity when
    its first change gives it a buffer of its own: it got twice the
    capacity each time, so a path copied and added to down twenty levels
    of a recursion held 64 MiB for 71 bytes (0076).
  - *The compiler.* A `try` whose `finally` clause always ends in
    `continue`, `break` or `return`, inside another `try`, builds: it was
    refused as using a value nothing had set (0074, `probes/p42`;
    Modular's 1.2.0 and its nightly refuse it too).

- **The toolchain: twenty-three more repairs to the compiler and the
  standard library (patches 0047 to 0069).** Found by generating programs and
  comparing each with a model at every optimisation level; none of the
  faults was in the servers as built, and `toolchain/NOTES.md` describes
  them one by one.
  - *Coroutines.* A child that is awaited by name, is not inlined and
    always suspends before it returns starts in a copy of its first state,
    and that copy had four faults: the variables of a loop before the
    first await were stored over the frame's first slot, so a local read
    after the await came back wrong, without a word (0047, `probes/p32`);
    a `try` that awaits before anything in it can raise, and a loop whose
    `if` awaits in both arms, did not build (0050); nor did a coroutine
    with two awaits that is awaited in one place and called in another
    (0049), and one whose awaitable branches while it suspends stopped on
    an illegal instruction (0062, `probes/p36`). A suspension point in code nothing reaches was numbered and
    then erased, after which a resume began the coroutine again or went on
    one await too far (0048, `probes/p33`: the number is now decided in
    one place); such code is taken out before the frame is laid out
    (0051). A jump before such a child's first await that is the only way
    to a later one (the raise into an `except` clause that awaits) stays in
    the function the child is resumed in: without it the child, parked in
    the handler, never finished (0060, `probes/p35`). An `__await` through
    a value of an async function type is a
    tail transfer like one by name: two million of them, each done at
    once, no longer run out of stack (0052, `probes/p34`). A coroutine
    with some ninety awaits, each under its own `if`, builds: the walk
    that numbers its states gave up after 20,000 turns whatever the
    function (0065, `probes/p38`). So does one that awaits, where two
    paths meet that have suspended a different number of times, an
    awaitable whose suspension ends in a branch or is empty: the compiler
    crashed (0066, `probes/p39`). Of 600 generated coroutine programs, 49
    failed on the previous toolchain (44 did not build, 5 gave a wrong
    answer); all 600 are right now, at `-O0`, `-O1` and `-O3`.
  - *The optimizer.* `simplify-cf` no longer elides a `try` it erased with
    the rest of a loop's block (0053: a compiler crash at `-O1` and above,
    on Modular's 1.2.0 too).
  - *The lifetime check.* A `break` or `continue` in a loop's `else`
    clause is checked against the loop it leaves, not the inner one it
    stands in: a value alive across such a jump was destroyed twice, or
    never (0056). The same jump out of a `comptime for` leaves its own
    pass (0061). A loop whose body stores a field of a value after a
    nested `for`, with the field stored again after the loop, builds: the
    check's search for what the body needs on entry could only add, went
    past the answer and never ended (0063, `probes/p37`; Modular's 1.2.0
    and its nightly of 2026-11-30 never finish compiling it). And a loop
    that stores one field of a value, moves it out and stores another
    builds again: this toolchain, as released with 0.0.5, refused it with
    "cannot be consumed, because it is used later", which a scan made only
    to measure the loop reported; Modular's 1.2.0 builds it. Behind both
    was one cause, repaired in 0067: a loop scanned before the loop around
    it has a continue point was taken for a loop with no way out, and said
    that nothing was needed at its entry. A loop that moves a field out
    before a loop nested in a loop builds now too (Modular's 1.2.0 refuses
    it, or never finishes), and a value that those sets kept through a
    loop for no use ends after its last use, as the language says: the one
    change here to programs that already built. And a loop with no way out
    (no `break`, no `return`) that stores a field of a value on every pass
    destroys the value each store replaces: the search stopped early for
    such loops, and this toolchain, as released with 0.0.5, lost a value a
    pass where the store is followed by a read or comes after a nested
    loop (0069).
  - *`comptime for`.* A `break` or `continue` written in the `else` clause
    of a `comptime for` inside another belongs to the outer loop, and now
    goes there: it did nothing, so `comptime for ...: ... else: continue`
    went on with the rest of the outer pass, without a word (0068,
    `probes/p40`; the same on Modular's 1.2.0 and its nightly of
    2026-11-30). A `break` or `continue` written in a `finally` clause
    goes to the loop around the `try` wherever the clause runs: at a
    `return` inside a `comptime for` that the `try` holds it went to that
    loop. Code after a `comptime for` that nothing falls through is cut
    off with a warning; it was refused ("use of uninitialized value").
    And a `comptime if` arm that ends in `continue`, inside a run-time
    `if` of a `comptime for`'s body with another such arm after it, no
    longer crashes the compiler at `-O1` and above, nor does a
    `comptime for` in the code such an arm cuts off (`probes/crashers/c24`
    and `c25`; Modular's 1.2.0 crashes on both). In a method of a
    parametric struct the same fault failed about one build in three at
    `-O0` and let the others through; every build succeeds now. Nothing in
    this repository is written in any of these ways.
  - *The standard library.* `atof` reads no byte past a text of one
    character (0054). `os.listdir` reads each name within its record, not
    a whole `dirent` past the end of readdir's buffer (0055). `std.tempfile`
    takes its names from the system and makes each file new, for its
    owner only, opened once (0057). `Span.reverse` is right for every
    length, and `swap_elements` and `copy_from` hold their checks in an
    ordinary build (0058). A `List` takes no negative length, a capacity
    no count whose bytes overflow, and `chr` no number that is no code
    point (0059). `os.path.splitroot` takes a path that begins with a
    character longer than one byte (`éa/b`): it ended the process (0064).
  - `probes/run.sh` builds a probe at each level its `# LEVELS:` line
    names: several of these faults showed at some levels only. Eighteen new
    files: `p32` to `p40`, crashers `c17` to `c25`.

- **Three tests no longer depend on the machine keeping up.** The rate
  limiter's refill test slept and expected exact answers; it now keeps,
  from its own clock, the bounds of what the allowance can be, and
  asserts each answer the bounds leave no choice about (all eight, on a
  machine that is not held up). The slow-reader tests of the HTTP/1.1 and
  HTTP/2 clients asked that the sender had not moved for 200 ms, and that
  it had moved 50 ms after the reader went on; they now ask for counts:
  the sender is under a quarter of its total however long it was given,
  and has counted another piece once the reader holds part of the piece
  after it.

- **`mojo_http.platform.fs.list_dir` is gone.** It was there because
  `std.os.listdir` read past readdir's buffer; the toolchain repairs
  `listdir` (patch 0055), and the tests and the lint that listed
  directories with it use the standard library's again.

- **Buffers kept off the stack for Mojo 1.2.0's sake are locals again.**
  Modular's 1.2.0 emits a call that is given the address of a value on
  the stack as one that cannot reach its caller's stack, and the callee
  then reads something else (`probes/p31`, part B); the library kept such
  values on the heap or in a connection's record. This project's
  toolchain repairs the call (patch 0020), so they are locals: in the TLS
  server the temporaries of a ClientHello's handling (1.6 KiB, allocated
  and freed for each), the next traffic secret of a KeyUpdate, a fatal
  alert's two bytes, and the hashes of the Finished, the client's
  CertificateVerify and the exporter; QUIC's Initial secret and a packet
  key while it is derived; `io_uring_setup`'s parameters; the two pieces
  of a TLS record sealed from a head and a caller's bytes; `sendmsg`'s
  message header for a QUIC datagram. A TLS session is 48 bytes smaller
  and a connection's record 32 (944 from 976). `UdpSocket.send_segments`
  and `send_marked` no longer take scratch memory from their caller
  (`GSO_SCRATCH_WORDS` is gone), and the ClientHello's extension parser
  takes its reader as a `var` argument (`probes/p19`, which the toolchain
  repairs too). A ticket's plaintext stays on the heap: it is as long as
  the client certificate it carries. The TLS client keeps its handshake's
  temporaries in its session, where they are wiped with it however the
  handshake ends.

- **Two counts that only tests read are gone.** `ExtensionTypes.looked`
  (and the TLS client's `ext_lookups`) counted calls of a lookup that is
  one step by construction. The WebSocket's `out_peak` was updated for
  every frame queued; the test of the bound on unread pongs reads the
  room the connection's output buffer has grown to instead (it never
  needs twice `_PONG_MAX`).

- **The lint reports an owner that a function returned, and reads a
  statement of several lines as one.** Inside a statement the lint
  (`last-use-address`) knew an owner only by the `var` line that built
  it, so `var x = make(n)` followed by `read(Int(x.unsafe_ptr()), len(x))`
  passed: `x` is freed before `read` is called there as much as when a
  constructor made it. It now reads every `def` of the files it is given
  first, and takes for an owner what a function or a method of an owning
  type returned (when all the `def`s of that name agree), a local of a
  declared owning type, one another owner was moved into, and a parameter
  taken `var` or `owned`. With those it reports the address of a member
  of an owner, of a view of one (`Span(x)`, `x.as_bytes()`, a slice, a
  `ref` into it), of a typed pointer to one turned into an `Int`, of an
  owner given to a function that only returns its address, and of a
  temporary. A call spread over several lines is one statement: a mention
  on a continuation line no longer counts as a later one, nor does one
  after a `return` or in another branch of the `if`; a local declared
  before a loop and used in it is not reported. A typed pointer keeps its
  owner alive and is not reported. `tests/lint/cases.mojo.txt` has the
  shapes (34 to report, from 10); `docs/ASYNC-ENVELOPE.md` and the lint's
  header say what it still cannot see: an owner from a function whose
  `def` it was not given, from an operator, or behind a method that
  returns an `Int` address.

- **Tests: two TLS tests keep the buffers they pass by address.**
  `test_x25519_exchange_agrees` gave the key exchange the addresses of
  two lists where it last mentioned them, through a helper that returns
  an address, and `test_rsa_pss_hash_follows_the_client`'s hello was
  last mentioned where its address was taken. They are kept alive after
  the calls now.

- **The WebSocket client keeps the handshake's `Upgrade` value until it
  has been compared.** `ws_answer` copied the response's `Upgrade` field
  into a `String` and compared it by address in the statement that
  mentioned it last, so by the language's rule the `String` had ended
  before the comparison read it. No handshake was seen answered wrongly
  for it; the value now lives until the comparison is done.

- **A timeout written very large is a long timeout, not one already
  past.** Settings in milliseconds were turned into nanoseconds by a
  multiplication, and a deadline made by adding that to the clock. A
  figure past what nanoseconds in an `Int` hold (about 292 years of
  milliseconds; someone's "never") wrapped round, and for many such
  figures the deadline lay in the past: with `idle_timeout_ms` so set a
  connection was closed as it was accepted, with `request_timeout_ms` a
  request that came in two pieces was answered 408, with
  `write_timeout_ms` a response its reader was a moment slow to take was
  cut short. `shutdown_grace_ms` was put right before; now one
  conversion serves every such place (`mojo_http/platform/clock.mojo`:
  `ms_to_ns` and `scaled`, which stop at `NEVER_NS`, 146 years, and
  `deadline_after`, a sum that stops there too), and `grace_deadline_ns`
  is written with it. The places: the server's `idle_timeout_ms`,
  `request_timeout_ms`, `write_timeout_ms`, `body_idle_timeout_ms`,
  `body_deadline_ms` and `ws_message_timeout_ms` over HTTP/1.1, HTTP/2
  (its stalled responses' periods too) and HTTP/3; `Context.sleep_ms`,
  `sleep_ms` and `sleep_ns`; `connect`'s `retry_delay_ms`; the
  `connect_timeout_ms` of the upstream pool, the HTTP/2 and gRPC
  clients, PostgreSQL (and its URL's `connect_timeout`, seconds) and
  Redis; the reverse proxy's `stream_after_ms` and `stream_idle_ms`;
  `MemoryCache.set`'s `ttl_ms` (so large, the entry was gone at once);
  an `Api`'s `cleanup_timeout_ms`; a `grpc-timeout` in hours or minutes
  (eight digits of hours are more than the clock holds); `RateLimit`'s
  `per_seconds` (so large, the period wrapped to a nanosecond and
  nothing was limited) and its burst; and `Sessions`' `max_age`, where
  the age is now compared and nothing added (so large, every session had
  expired). A value less than nothing does what it did: a time already
  past (or, where 0 means none, none). The server's six timeouts are
  worked out once for each worker (`ServerCtx.idle_ns` and the rest), so
  a request's deadlines are an addition each where they were a
  multiplication and an addition. Where the kernel has no
  `epoll_pwait2`, a wait longer than `epoll_wait`'s milliseconds hold
  (24 days) is held to that, and waited again.

- **PostgreSQL: connections that fail one after another are tried again
  more and more slowly.** A connection lost with queries still to send
  had them moved to a new connection at once, and so did that one: a
  server (or whoever answered at its address, before any
  authentication) that took each connection and ended it was connected
  to as fast as it answered, for as long as a query's deadline lasted,
  dozens of times in two seconds on one machine. With the database
  refusing connections, every query made its own attempt. The first
  replacement is still made at once, so a server that restarts or
  closes an idle connection costs no wait. When that one fails too,
  with no query answered in between, the next is begun 100 ms later,
  then 200 ms, doubling up to 5 s, and one at a time; a query answered
  by a connection made since the last failure ends the waiting, and
  connections lost together count as one failure. The queries that
  need the connection wait with it, each until its own deadline, which
  ends it as before; so a query sent while the database is down may now
  take up to 5 s to fail (or finds the server back) where it failed at
  once. Transactions' connections wait the same way; a listener's
  already kept to one a second. `test_peer.mojo` counts, on a clock
  the test moves: six connections in a query's two seconds against a
  peer that ends each after its login; five connections and 700 ms for
  five queries against one that refuses each; five connections and no
  wait for five queries against one that answers a query and then
  drops the connection.

- **PostgreSQL: a server's "too many connections" lowers a worker's cap
  for 15 seconds, not for good.** A connection refused during startup
  with SQLSTATE `53300` set the worker's cap to the connections it had
  open, one at least, and nothing raised it again. The refusal is read
  before anything about the server is authenticated: over a path that
  isn't verified (`sslmode=disable`, `prefer`, `require` without
  `sslrootcert`), whoever answered at the database's address once left
  that worker with one connection until the process ended, and so did an
  honest server that was full for a moment. The lower cap now holds for
  15 s (`LIMIT_HOLD_NS`); then `max_conns` is the cap again, the queries
  and transactions that waited under the lower one go on, and a server
  still full refuses the next connection and lowers it for another 15 s.
  `Postgres.limit()` gives the calling worker's cap. `test_peer.mojo`
  has a peer that takes every connection and counts them, on a clock the
  test moves: a cap of 1 and one connection for three queries at once
  after the refusal and a millisecond before its time is over, a cap of
  4 and three connections after.

- **`Static` no longer believes the times of a file it read while they
  were new.** A worker's cached copy is known from the file by inode,
  size, and modification and change times, and the kernel stamps a write
  with its clock as of the last tick (1 to 10 ms apart; a file system
  may keep less). A file served and then rewritten in place, to the same
  length, within that tick kept every one of them, and the copy read
  between the two writes was served until something else about the file
  changed: the watch heard the second write, and the `stat` it prompted
  found nothing different. A kernel that stamps a file finer once its
  time has been read doesn't show it. A copy is now marked when
  it is made if its file's modification or change time is less than 20 ms
  old (two ticks of the slowest clock; 2 s if either is a whole second or
  the file system is another machine's) or ahead of the clock, and a
  check that finds a marked copy's times unchanged reads the file again,
  until it has been read with them old: git's rule for an index entry as
  new as its index. The clock is the one files are stamped by
  (`stamp_clock_ns`: `CLOCK_REALTIME_COARSE`, no system call), so a
  clock set back keeps a copy marked until it has passed the file's
  times. A twin (`.br`, `.gz`) is held to the same. A request for a file
  that hasn't changed costs what it did (counted: 4 system calls a
  request with nothing happening under the root and 6 with something,
  before and after, for an old file and for one just written once its
  20 ms are over; within them, a check costs the read, 23). The tests:
  `test_a_copy_as_new_as_its_file_is_read_again` counts the opens of
  files whose times are set ahead of the clock and back
  (`utimensat`), `test_two_writes_in_one_tick` rewrites a file as soon
  as it is served until the kernel has left the same times five times,
  `test_times_too_new_to_know_a_file_by` holds the rule to its edges,
  and `test_follows_the_disk` no longer waits 50 ms before rewriting a
  file under its old modification time.
  `test_follows_the_disk_along_the_path` failed on about half its runs
  where the clock is coarse, for this reason.

- **A bounded repetition of one set in a `pattern=` costs a
  thread or two a character whatever its bound.** Since each optional
  copy of a bounded repetition leaves it directly, a search that isn't
  anchored at its start has a thread for every count begun at an
  earlier character: up to N of them a character for `x{1,N}`, each
  position a new DFA state while they grow. One long run settles, and
  the search goes back to the DFA; a text of repeated runs never does,
  and such a `pattern=` with a bound past a few hundred cost its bound
  in steps for every character of it: a megabyte body against a
  repetition bounded at 2000 held a worker some twenty seconds, and
  over a minute at 8000. Among the optional copies of one repetition
  whose operand is a single set (`x{1,N}`, `[a-z0-9]{0,N}`, `\w{8,N}`,
  `.{1,N}`), a search now keeps one thread, the one with the most
  copies still to come (`Regex._keep_longest`, in both step loops).
  That thread takes every count of characters the others could and
  leaves the repetition for the same state at the same places, and a
  search answers only match or no match (the API layer's `pattern=`
  and CORS's `allow_origin_regex` are its callers, and neither is
  given a position, a length or a capture), so no answer changes. Such
  a repetition is now a thread or two a character and a handful of DFA
  states on any text: the megabyte above takes hundredths of a second,
  and the two million steps `x{1,2000}` cost at the start of a long run
  are gone too. What still costs a count where the text can make it,
  and is what it was: the copies a match must reach (`x{N}`, the M of
  `x{M,N}`), an operand of several states (`(?:ab){1,N}`), and a
  repetition of a group that holds one. [docs/API.md](docs/API.md)
  ("What a bounded repetition costs") says which shapes are which.
  `tests/regex/test_regex.mojo` counts the steps of the NFA's threads
  over a text of runs (four a character, where it was a thousand) and
  the DFA's transitions (five), holds every text of up to seven
  characters over three letters against a simulation that keeps every
  thread, for repetitions entered early and late, and has the counts
  that are exact at both ends for the shapes left as they were. The
  tests of a search that changes engine use an operand of two states
  where they need the states to grow.

- **Tests: a test program is built again only when what it is built
  from has changed.** Each test file is a program of its own, and
  building all 106 was most of what a run took, whatever had changed.
  `tests/run.sh` now keeps a build whose key is the one it was made
  with: the program's sources (itself and every Mojo file it imports, by
  content), the compiler file by file, the flags and the locks of what
  is linked. Every test is still run every time, and `TEST_CACHE=0`
  builds them all, which is what the run before a push uses. The sources
  are found by reading imports (`tests/buildkey.py`), and that is held
  to the compiler: `prove` builds each program from a tree in which only
  its sources are Mojo, after a control in which one source is withheld
  and the build must fail, and nothing is kept until it has passed for
  the compiler and tool at hand. `pixi run test --reached` runs the
  tests a change in the working tree can reach.

- **Tests: the room unread pongs take is asserted, not how many came
  back.** `test_pings_unread_are_not_all_answered` asks that fewer than
  half the pings be answered, which depends on what two sockets hold. A
  WebSocket now keeps the most it has had queued to send with a frame
  just added (`_Ws.out_peak`, one comparison in `_frame` and
  `_queue_close`), and `test_pongs_nobody_reads_wait_in_bounded_room`
  floods a handler that only receives and asserts that mark is at least
  `_PONG_MAX` (the client did get behind) and at most `_PONG_MAX` + 126
  (a pong is queued only while less than `_PONG_MAX` waits, and is 127
  bytes at most).

- **Security: two tasks on one WebSocket over TLS no longer take each
  other's wake-up.** A WebSocket may be received from by one task while
  another sends on it: the reverse proxy's two directions, every
  WebSocket of the ASGI bridge, a handler with a second task that sends.
  A connection's socket had two places for a waiting task, one woken by
  input and one by room, and over TLS without io_uring a read waits for
  room when a record is still unsent: the receiving task then waited in
  the sender's place. Whichever of the two came second replaced the
  other. A send left that way failed at `write_timeout_ms` and the
  WebSocket was closed with messages lost; a receive left that way had
  no deadline and was never woken, not by the client's leaving nor by a
  drain, so the connection, its descriptor and its handler (the ASGI
  application's task) stayed until the process ended, for any client
  that read slowly for a moment and went. The reading side waiting for
  room now has a place of its own on the
  source (`IoSource.rr_rec`, `io_begin_wait_room`): room wakes it and
  the sender, a hang-up or an error wakes every waiter, a drain finds
  the receive wherever it waits, and a receive asks for room only with
  a wait that is still its own. Cleartext connections and io_uring were
  not affected. `tests/http/test_websocket_tasks.mojo` counts messages
  delivered and connections left by slow readers of a WebSocket with a
  second sending task over TLS, and what a single task's receive left
  queued; `ws_check.py`'s reader that stops for a while now sends
  nothing after its last message until the answer has come.

- **`Static` serves a root under a directory whose name is not UTF-8.**
  The cache watches every directory on a file's path, and took the path
  apart as text; a directory's name is bytes, as a file's is. With the
  root at or under a directory whose name no text could have, the first
  request for any file ended the process. Nothing a client sends
  chooses that: it is where the operator put the files. The path is now
  read as bytes there too.

- **Tests: the bound on an ACK Delay is tested where only the bound
  acts.** A connection bounds the ACK Delay field before it is shifted
  and scaled, and the RTT estimate takes no negative delay. The tests
  sent fields whose unbounded product wrapped negative, which the
  estimate's own guard catches, so they passed with the bound taken
  out. tests/quic/test_handshake.mojo now sends a field whose product
  wraps to a small positive delay and asks for the smoothed RTT: 12.5
  ms, nothing taken off the sample (12 ms without the bound).

- **Tests: framing read while a body is waited for is held to leaving
  the input buffer, by count.** A streamed body's framing is dropped
  from the input buffer as it is decoded, so that the buffer never has
  to grow under a handler's views of the head; every test passed with
  that taken out, because a chunk extension's bound keeps the framing
  within the room the buffer starts with. tests/http/
  test_streamed_body.mojo now sends an extension in forty pieces with
  no byte of body, waits after each until the decoder has read it, and
  asks what the buffer holds past the head: 0 each time (it was 8,002
  by the last without the drop).

- **Tests: the io_uring driver's keeping of unread bytes is tested on
  every kernel, and a test that cannot run says so.** The test that a
  connection not being read holds none of the ring's buffers needs a
  kernel with a provided-buffer ring, and on one without it returned at
  once and counted as passed, as three other tests of the ring did.
  tests/net/test_tcp.mojo now asks, before it runs, whether a worker
  here could have its connections on the ring, and reports those four
  as skipped if not; tests/run.sh ends with the number of tests skipped
  when there are any. And tests/runtime/test_uring_rx.mojo drives the
  same code with made-up completions, which needs no ring: six unread
  arrivals leave the ring's six buffers after two sweeps (they were all
  still held without the sweep), their bytes are read in order with
  what comes after, and a receive is stopped at 64 KiB held, not after.

- **Tests: a refused head's report is held to carrying nothing of the
  request before it.** The test for that looked at one thing the stale
  notes did (a handler found for another request's route), and the
  other tests passed without the line that clears them. tests/http/
  test_app.mojo now reads the report itself: an application leaves a
  note on every request it is asked about, and for each kind of refusal
  after a request on the same connection (400 twice over, 505, 417,
  431) `on_response` must be given no path, no path parameter and no
  note; a second request's report must have its own.

- **A very long `shutdown_grace_ms` is a long grace, not none.** The
  deadline of a graceful stop was the clock plus the grace in
  nanoseconds, and a grace past 292 years of milliseconds made that sum
  wrap into the past: a figure written to mean "never cut a request
  short" cancelled every request in progress the moment the stop began.
  The sum now stops at "no deadline" (`grace_deadline_ns`), and
  `asgi_server`'s `--timeout-graceful-shutdown` does not wrap on its way
  from seconds. 0 stays what it was, no grace, and is now documented as
  that; a negative setting, which only a program can write, is 0, and
  the message at a signal no longer reports a negative number of
  seconds.

- **Security: a Host that is not a host is refused before it is read.**
  A `Host` is a host and perhaps a port (RFC 9110 7.2), and the head
  parser held it to that, except that what an IP literal's brackets
  hold was handed to the address parser as text before anything had
  looked at its bytes, and a field's value may hold any byte. One
  request with such a `Host` ended the process: over HTTP/1.1, and over
  HTTP/2 and HTTP/3 as the field `host` (an `:authority` was checked
  first and refused). The brackets' bytes are now held to an address's
  (hex digits, colons, a dotted tail's dots) where the rest of the
  value is checked, for every protocol: 400 over HTTP/1.1 and HTTP/3, a
  stream error over HTTP/2, as any other value that is no host. And
  `parse_ipv6` and `parse_ipv4`, which clients and middleware also call
  with text of their own, read bytes throughout and return for any.
  Nothing that was a host before is refused now.

- **HTTP/3 has its own check of a method that is not a token and of a
  Host that is not `:authority`.** The two rules are in the code that
  HTTP/2 and HTTP/3 share, and only HTTP/2's checks asked for them.
  `h3_check.py` now sends both over HTTP/3 with a real client: each is
  answered 400 and the connection goes on; a method that is a token and
  a Host that differs from `:authority` only in case are served.

- **Each way a client's frame gets a stream reset has its own check
  against the reset allowance (HTTP/2).** `h2_check.py` provoked resets
  with one kind of frame, so the charge could have gone missing at any
  of the other twelve places that make one and no check would have
  said so. There is now a case for each place, and for each condition
  where a place has several (sixteen), each on a connection of its own:
  the RST_STREAMs that come before the GOAWAY are counted, no fewer
  than the 256 let by and no more than the allowance had time to
  refill. `docs/PROTOCOLS.md` says what is counted and what is not: a
  call ended by a deadline its client set is answered, not reset, costs
  what a call that returns at once costs, and is bounded by the stream
  limit and `max_requests_per_conn`.

- **A response that flow control stopped once is no longer reset when
  its client took all of it, and a slow connection keeps the responses
  it is taking (HTTP/2).** The rule that holds a stopped response to a
  rate (16 KiB in each `write_timeout_ms`, below) lifted a stream's
  deadline only at a frame's worth or at the response's end, and timed
  every stream by itself. So a streamed response whose message was
  larger than the client's window (a gRPC stream's first message, an
  event stream's snapshot, a WebSocket's) was reset with CANCEL one
  write timeout later unless more followed quickly, although the client
  had opened the window and taken everything; and on a connection whose
  window came back slowly, each response got its turn at a share of
  that, none reached a frame's worth of its own, and all of them were
  reset together, again when asked for again. Now a stream whose queue
  is empty owes nothing. A stream stopped by its own window answers for
  itself as before. A stream stopped only by the connection's window is
  waiting its turn and is not timed: the connection is, and must send
  16 KiB in each write timeout for each response that waited through
  it; when it sends less, the newest responses beyond what it sent for
  are reset and the others stay. What a client can hold is what it was:
  a response in memory costs it 16 KiB a timeout, by either window
  (`mojo_http/h2/stall.mojo`; `docs/PROTOCOLS.md`, HTTP/2's limits).

- **Security: a QUIC connection that closes before its handshake is
  complete is counted half open for as long as it is held.** An endpoint
  asks new clients for a Retry while 100 of its connections are half
  open, and a connection left that count the moment it closed, though
  the endpoint keeps a closed connection for its closing or draining
  period (about three seconds, 90 at most). A client's first packet can
  be made by anyone, and one that closed the connection it opened was
  therefore held without ever being counted: datagrams with made-up
  source addresses opened connections at the rate they came (thousands
  held at once, 20 kB each), and the Retry that is there to stop it
  never started. A connection now leaves the count when its handshake
  completes, or when the endpoint lets go of it, and not before; the
  count is kept in one place. The documentation said the threshold
  bounds what made-up addresses can open, which is true now.

- **Security: a QUIC address token from NEW_TOKEN is good for one
  connection, not for a day's worth.** The token a connection gives its
  client for the next one proved the client's address for 24 hours, from
  any port, as often as it was presented, and an Initial that brought it
  was never asked for a Retry: a client that had completed one handshake
  could go on opening connections with it past the half-open threshold,
  and past `h3_retry`, at whatever rate it sent, each held for the idle
  timeout. Each token now has a number, and the server remembers which of
  the last 2^20 it gave have been presented (one bit each, 128 KiB,
  shared by the workers): the first Initial that brings a token is
  treated as before, and any later one, on any worker, as an Initial
  without a token, as RFC 9000 8.1.4 has it: asked for a Retry where one
  without a token would be, its address not taken as proven otherwise,
  and never refused. So is a token that 2^20 newer ones have followed.
  The token is made when the handshake is complete rather than with the
  connection, and every connection still gets one, so a returning client
  has an unused one each time. A token is 45 bytes (was 39).

- **Tests: a redirect that changes the method, and each field that
  describes the body.** That `fetch` leaves those fields off whatever
  the case of their names was asserted for `Content-Type` after a 302.
  tests/client/test_stream.mojo now sends `Content-Type`,
  `CONTENT-ENCODING`, `Content-Language` and `content-LOCATION` as given
  with a POST and with a PUT: a POST's 301, 302 and 303 and a PUT's 303
  arrive as a GET with none of the four, and a 307, a 308 and a PUT's
  301 and 302 as the request was, with all of them.

- **Security: the TLS client doesn't check a host that ends in a number
  as a name.** `127.1` and `192.2.1` are addresses to the resolver and
  were names to the certificate check, since only `a.b.c.d` is read as
  an address there: a certificate with such text among its DNS names,
  or a wildcard over it, was taken for the host. A URL and an
  `H2Origin` already refuse such a host; a PostgreSQL, Redis or upstream
  host comes from the configuration as written. The check now refuses
  to treat as a name a host whose last label is a number, by the rule a
  URL's host is held to (`ends_in_number`, now beside `parse_ipv4`):
  "can't check the certificate for that name". An address written
  `a.b.c.d` is matched against the certificate's addresses, as before.

- **Tests: a common name beside a subjectAltName that holds no name.**
  The TLS client's rule, that a certificate's names are its
  subjectAltName's, was tested with a certificate that has no
  subjectAltName at all. One that has the extension with an address
  only, and the host's name as its common name, is the other way the
  library underneath falls back to the common name, and a rule that
  looked only for the extension would have let it through.
  `tests/tls/data/cn_and_address_cert.pem` is such a certificate:
  refused for the name, taken for the address.

- **Tests: the TLS client is held to one lookup for each extension of a
  message.** The check for a repeated extension was tested on its table
  alone: nothing handed the client a message with many extensions, or
  with one repeated, and with the scan it replaced put back every test
  passed. `ExtensionTypes.looked` now counts the lookups (the session
  adds them up in `ext_lookups`, for the tests), and
  tests/tls/test_client_extensions.mojo, a server scripted from the
  client's own transcript through a whole handshake, sends a
  CertificateRequest and a NewSessionTicket with as many extensions as
  64 KiB hold. Each is taken with a lookup for each extension, 16,380
  and 16,370 (the scan made 134 million comparisons for either), and so
  are the 32 tickets a connection may send; each is refused with a type
  repeated, at the start, at the end and at the table's edges, as an
  EncryptedExtensions is.

- **Security: the records a `wss` WebSocket is writing stay where they
  are when the server asks for new keys.** Over TLS the outbound
  client's write kept the address of the session's output while it
  waited for the socket. With one task sending and another receiving,
  which a `ClientWebSocket` allows, the reader could meet the server's
  KeyUpdate meanwhile and seal the answer into that same output, which
  moved it when there was no room: the write went on from memory that
  had been freed, and sent it. When the write was done the whole output
  was dropped, the answer with it, though the sending key had already
  moved on, so the server could not open what the client sent next. The
  records a write is given are now set aside for it; what is sealed
  meanwhile waits behind them and is written next, and the key changes
  where the answer goes out. One answer waits at a time, in the client
  and in the server: a peer that asks again before it has read the
  answer is answered by that one, so a peer that doesn't read can't
  make answers pile up. The client refuses the 33rd KeyUpdate or empty
  record in a row with no application data between, as the server has
  done. A message's records are no longer kept allocated with the
  connection once they are sent. The HTTP/2, PostgreSQL, Redis and
  upstream clients write in one step and were not affected.

- **A TLS server's read no longer takes the place of a send that is
  waiting for room.** A connection has one wait for room in its socket.
  While a WebSocket handler's second task waited to send to a client
  that was slow to read, anything the client sent (a ping, a KeyUpdate)
  made the session's read ask for room itself to finish the record the
  send had left: the send was never woken, ended at `write_timeout_ms`,
  and the client was left with a message cut short. The read leaves
  what a waiting send has queued to that send, and the answer to a
  KeyUpdate goes out under it, behind the record that waited.

- **Tests and documentation: what a regex search carries when it
  changes engine, and what a bounded repetition costs.** The test that
  both engines agree where a search leaves the DFA and takes it up
  again had no answer in it that depended on what is carried across:
  it passed with the character before forgotten, with a character
  taken twice, and with the NFA's threads dropped; and nothing held the
  stretches to doubling. `tests/regex/test_regex.mojo` now has searches
  whose answer is one thing with the position, the threads and the
  character before carried over and another without (a word boundary or
  a line's start asked for where a search changes over, a count that is
  exact, matches made by threads alive across the change), and counts
  the tries at the DFA over a text that never settles: 5 for 15,000
  characters and 7 for 60,000, where stretches of one length make 12
  and 51 (`Regex._dfa` reports its tries, for the tests). The engine's
  answers and its work are unchanged. The entry below and the engine's
  comment said a search that never settles costs at most twice what the
  NFA alone does; the measured constant is in their place.
  [docs/API.md](docs/API.md) now also says what a bound costs on a text
  the states never settle on: an unanchored `pattern=` with a
  repetition bounded at N still costs about N steps a character over a
  text of repeated runs, so a bound past the low hundreds wants a
  `max_length` beside it.

- **Tests: the ASGI bridge is held to forgetting a WebSocket that is
  over, by count.** The check reset sixteen WebSockets and looked for a
  500 among the requests that followed, which shows only when one of
  them is given the place in memory a WebSocket had: under
  AddressSanitizer it passed without the fix, and it covered a handler
  that returned, not one that raised. The fixture now counts the ids
  the bridge still holds (`/bridge-gone`), and the checker asks after
  eight WebSockets on one HTTP/2 connection have gone each way a
  connection ends (its streams reset, closed, reset at TCP, GOAWAY and
  closed), for handlers that return and for handlers that raise at the
  disconnect: the count must be 0, and the request that asks answered
  200. Without the fix it was 8 more each time, in every build.

- **`Rows.column(name)` reads a result's description once.** Each
  column's name was found from the description's start, so a lookup
  cost the square of the column count: unnoticed for a table's columns,
  but the count is the server's to say (up to 32,767), and a
  description of that many columns kept a worker for seconds at each
  lookup. One pass now, each name read where the one before it ended:
  a lookup reads no more than the description holds. The answers are
  the same, except that a name that is empty matches no column.

- **Security: a PostgreSQL transaction answered with fewer results than
  it has statements fails; it no longer ends the process.** A `Batch`'s
  results were counted against its statements as they came, so more
  were refused, but the transaction ended whenever the server said it
  had, and with no error it was a success with the results there were.
  The application reads one for each statement it added:
  `BatchRows.tag(1)` or `take(1)` of a result that wasn't there was an
  index past the list's end, which ends the process, every worker, and
  the server needed no password to say it (the same party as for a
  row's columns: the database, or whoever answers on its address where
  the connection isn't verified). A transaction that ends without an
  error and without a result for each statement now ends the connection
  with `ERR_PG_PROTOCOL`, as one with more does; a statement that fails
  is the error it was (`23505 statement 2 of 3: ...`). And
  `BatchRows.tag(i)` and `take(i)` check the index: a statement the
  batch didn't have gives no tag and no rows.

- **Security: the errors of a body are held up to what a 422 has room
  for, not all of them.** A 422 has been at most 256 KiB since its
  errors were bounded, but every error was still collected first, and
  every item's value kept: an item that costs three bytes of body can
  be an error for each required field of its model, so a body within
  `max_body` made a worker hold a thousand times its size while it was
  decoded (about a gigabyte for 512 KiB, measured), on any route with a
  list of models in its body, before the route's handler and whatever
  its dependencies allow. Decoding now keeps, of each value's errors,
  those the answer could show and the one after them, where the answer
  stops; a list's or a `Map`'s items past that are read, so that
  malformed JSON is still found, without their errors or their values
  being kept, and a key repeated for the length of the body leaves
  nothing behind. The same bodies now peak at 3 MiB over an idle
  server. The answers are the same bytes: every body that was compared
  agrees, within the bound and past it, except a `Map` in which a key
  comes again after the `Map`'s errors have passed the bound, whose
  earlier value's errors are then the ones reported.

- **An upload that declares more than `max_upload` is refused on its
  head.** A multipart body was counted as it arrived, so one whose
  `Content-Length` was already past the limit was told to continue
  (`Expect: 100-continue`), received and written to disk up to the
  limit, 256 MiB by default, and answered 413 only then. The declared
  length is now compared with the limit (the Api's own or the server's)
  before anything is read: 413 at once, nothing received, no temporary
  file (over HTTP/2 the stream is then reset), which is what nginx does
  with `client_max_body_size`. A chunked body, or one with no declared
  length, is counted as it arrives, as before.

- **Security: an upload's temporary file is written and read through
  the descriptor it was made with, one file for a request, closed with
  the request.** The file was made new and private, then closed, and
  opened again by its name for every piece of the part: in a directory
  where another account may remove names (one without the sticky bit),
  the name could be given to a symbolic link between two pieces, and the
  rest of the upload was written where the link pointed. The server now
  keeps the file open while the request lasts: every piece is written,
  and `UploadFile.read()` reads, through that descriptor, whatever
  becomes of the name. A request has one such file, made when its first
  part goes to disk, and each part on disk is a range of it
  (`UploadFile.offset` and `size`), so what a request holds open for its
  uploads doesn't grow with its parts, however many of them are past
  what may be in memory (`max_upload_memory`). `path` is then the file
  all of a request's parts on disk are in: code that read one upload by
  opening `path` reads `size` bytes at `offset`, or calls `read()`. The
  descriptor has one owner, which the request and every `UploadFile` for
  it share (`UploadFile.file`); no `UploadFile` has its number. The
  request closes the file after the response and after its last cleanup,
  where FastAPI closes a request's files, so a request-scope cleanup of
  a dependency that had the file as an input still reads it; an
  `UploadFile` kept longer (a copy in the application's state, say) has
  `closed()` true and its `read()` raises, as reading a closed upload
  does in FastAPI.

- **A regex search goes back to its DFA after a stretch on the NFA.** A
  search whose DFA cache kept filling was finished on the NFA, to the end
  of the text. Since each copy of a bounded repetition leaves it
  directly, an unanchored search for `x{1,N}` has one more copy alive at
  each character for N characters, which fills the cache while the
  states grow, and then the same N at every character, which is one DFA
  state; but the search had left the DFA by then, and ran the rest at N
  threads a character: `x{1,2000}$` over 40,000 characters took 1.3 s
  and `[a-z]{1,2000}@` over 100,000 took 3.3 s, where both had been a
  millisecond or two before repetitions were compiled that way. The DFA
  is now tried again from the state the search is in, after a stretch of
  the NFA's work that doubles each time the cache fills again (so a
  search that never settles costs a constant times what the NFA alone
  does: up to five times its steps on a text of a few hundred
  characters, under one and a half on a long one), and a DFA state is
  named in the cache without making a text for each of its NFA states,
  which was most of what building one cost. Both
  searches now take 49 ms (what is left is the two million steps while
  the states grow), `a.{2000}b` over 40,000 takes 16 ms (541), and
  `[a-z]{1,1000}@` over 100,000 takes 10 ms (31). Matches are unchanged:
  8831 of 8831 rows agree with Pydantic, and both engines are compared
  where a search changes over.

- **A WebSocket's queued output goes out when the socket has room,
  whatever came in meanwhile.** What the server queues while a handler
  waits to read (pongs, small sends put out together) goes when the
  socket takes it, and the waiting task asks to be woken for room as
  well as for input. When input came first, that request stayed behind,
  and the next sign of room was spent on it: what was queued then stayed
  queued until the client sent something more. A client that stopped
  reading for a moment while it was still sending could be left with a
  frame cut short and nothing after it, on a connection that looked
  alive (over TLS without io_uring the transport's own wait hid it). The
  task now asks for room each time it waits, in the reading side's own
  place (above). `ws_check.py` has the
  client that showed it: pings sent without reading for a while, then a
  message that must be answered, in cleartext and over TLS.

- **Security: the PostgreSQL client takes nothing but authentication
  before AuthenticationOk.** A ReadyForQuery ended startup whenever it
  came, so a server could end a SCRAM exchange part way, never showing
  that it knows the password, and be sent the session's queries; the
  check that refuses an AuthenticationOk that skips SCRAM's end did not
  see it. Until AuthenticationOk the client now takes an authentication
  request, an error or a protocol negotiation, as libpq does, and
  anything else ends the connection (`ERR_PG_PROTOCOL`); so does an
  authentication request after it.

- **Security: text from a peer that isn't UTF-8 no longer ends the
  process where the clients cut it.** A byte slice of text that begins
  or ends inside a character is an assertion in the standard library,
  in release builds too, and four places sliced bytes a peer had sent
  without having checked them: a redirect's `Location` (`fetch` follows
  redirects, so any origin a handler fetched, or anyone on the path of
  an `http://` fetch, could end the whole server with one response); a
  PostgreSQL server's SCRAM messages, before the client has
  authenticated it; `sqlstate()`, which took five bytes of an error
  whose code the server had made shorter; and a `Batch`'s error text.
  A URL and a `Location` are now checked to be UTF-8 before they are
  taken apart (a redirect with such a `Location` is the answer, as any
  other the client doesn't follow); SCRAM attributes are read by bytes,
  and one that isn't ASCII is no value; an ErrorResponse's fields are
  decoded with U+FFFD for what isn't UTF-8; and `sqlstate()` gives a
  code only when it is one, five digits or upper-case letters (it gave
  the first five bytes of anything).

- **Security: `Static` serves a file whose name isn't UTF-8.** The
  Content-Type was found by slicing the located file's name as text
  after its last dot, and a slice that begins inside a character ends
  the process: with a file under the root whose extension began with
  such a byte (an operator's, one out of an unpacked archive, an
  upload), any client that asked for it by its percent-encoded name
  ended the server. The extension is now read as bytes: such a file is
  served, by its bytes, as `application/octet-stream`, as nginx serves
  a name it has no type for. Extensions are matched in either case as
  before.

- **Security: a WebSocket handler fed faster than it reads no longer keeps
  its worker from every other connection.** A task gives way after 128
  operations that didn't have to wait, so that one whose sockets are
  always ready shares its worker; a socket read or a channel counted
  against that budget, and a WebSocket operation, a gRPC `recv` and a
  mailbox's `next` did not. A handler looping on `receive()` therefore
  ran for as long as messages were there to take, and a client that kept
  its connection's buffer full of small frames kept them there: nothing
  else on that worker was read, answered or timed out until it stopped.
  A burst of messages in one streaming gRPC call, or a mailbox filled as
  fast as its reader emptied it, did the same for as long as it lasted.
  Each of these now counts, done at once or not, and with the budget used
  up the task takes its turn behind the worker's other tasks before it
  goes on with the result it has.

- **The lint reports an owner's address used inside its own statement, and
  reads functions whose signature takes several lines.** The rule that
  remains (`last-use-address`: an address held as an `Int` does not keep
  its value alive) was stated, and checked, with a condition that isn't
  the language's: that the address outlive the statement. It need not. In
  `read(Int(owned.unsafe_ptr()), owned.byte_length())` the last mention
  of `owned` is the evaluation of the arguments, and it is freed before
  `read` is called; the lint's own cases listed that line as right. And
  the body of a function whose `def` ran over more than one line was not
  looked at at all: 93 of the library's functions. Nothing in the library
  was wrong by either; three tests were (one handed a freed private key to
  the TLS library, where AddressSanitizer does not look), and keep their
  values alive now. The lint reports the address of a local that its
  `var` line or a later assignment shows to be an owner when nothing
  mentions the local after the call; `docs/ASYNC-ENVELOPE.md` states the
  rule without the condition, and what the lint, reading lines and names,
  still cannot see (an owner that a function returned, or that came as an
  `owned` parameter).

- **Security: an error whose text starts like an `HTTPException`'s is
  read as bytes.** The lengths after the marker are in bytes and the
  text was sliced as text: where an application raised an error
  beginning with what a client had sent (`raise Error(q)`), a length
  that ended inside a multi-byte character, or bytes that are no
  character, reached a slice whose failed check ends the process, every
  worker with it, for one GET, as a negative length had before. The
  status, the count and each length are now read from the bytes, a name
  or a value that isn't whole UTF-8 is not an HTTPException's, and the
  detail is the bytes that were raised: such text is an ordinary error
  (a 500) whatever it holds. A number is digits only now (`+1` was read
  as a length).

- **Security: HTTP/3 counts the requests a client makes the server
  reset.** A connection may give up 256 requests at once and 128 a
  second, but only its own RESET_STREAM and STOP_SENDING were counted: a
  request whose body disagreed with its `content-length` had its handler
  started, was reset by the server, and cost the client nothing, so one
  connection could again start and cancel handlers without end (5000 in
  2.7 s on loopback). HTTP/2 has counted the resets a client provokes
  since its own limit was closed that way; HTTP/3 now does the same, and
  past the allowance the connection is closed with H3_EXCESSIVE_LOAD.

- **Security: reading a column a PostgreSQL result doesn't have no
  longer ends the process.** A row was held to its description, but the
  server writes the description too: one that described fewer columns
  than the statement selected, or none, or sent a row with no
  description or after a second one, had the application's
  `rows.text(r, 1)` index past the cells kept, which ends the process
  (or, with more rows, read another row's cell). `Rows`' accessors now
  check the row and the column: a cell the result doesn't have reads as
  NULL (`is_null` True, empty text, 0), as libpq's `PQgetvalue` gives
  for one out of range. And a statement's result has one description,
  before its rows: a row with none in force, a second description, or
  one that counts more columns than it holds ends the connection with
  `ERR_PG_PROTOCOL`.

- **A long notice as a PostgreSQL login ends is read.** Every message
  before ReadyForQuery was held to 30,000 bytes (2,000 for an
  authentication request). libpq holds a notice or an error to that
  only until AuthenticationOk, and a server does send longer ones
  after it: a role with a setting the server can't apply gets a warning
  that quotes the whole value at every login, and such a role could not
  connect at all (`a message from the database larger than the client's
  limit`); a long fatal error there lost its text. After
  AuthenticationOk a NoticeResponse or an ErrorResponse now goes by the
  limit a ready session has (`max_result` and 1 MiB). Everything before
  it, and every other message until the session is ready, is bounded as
  before.

- **Security: a key repeated many times in a JSON body costs what it
  forgets.** A key that comes again drops the errors of its earlier
  value, and that was one pass over every error the model held, for
  each repeat: a body with many bad items under one field and then
  another field's key some tens of thousands of times cost the errors
  times the repeats (3.4 s of a worker for one request of 960 kB, under
  the default `max_body`; a worker serves nothing else meanwhile). A
  model now remembers where each field's errors begin and end:
  forgetting them is one step when others lie after them, they are left
  out when the model's errors are put in field order, once, and the
  same request costs 0.04 s, as it does without the repeats. The
  answers are the same, byte for byte.

- **Security: an `H2Origin`'s host is held to what a URL's is.** A URL
  whose host ends in a number without being an IPv4 address written
  `a.b.c.d` is refused, since `getaddrinfo` reads such a host as an
  address and whoever reads the host reads a name; but `H2Origin(host,
  port)` took its host as given, and one built from somebody else's
  host still connected to the address the number spelled, this
  machine's among them. The check is now one function,
  `host_is_an_address_or_a_name`, that the URL and the HTTP/2 pool both
  go through (hexadecimal in either case): such an origin gets no
  address and no lookup, and its requests fail with `ERR_H2_CONNECT`.
  docs/OUTBOUND.md also says what an application that filters addresses
  has to do about the several well-formed spellings of one address
  (IPv4-mapped IPv6 among them): compare parsed addresses, not text.

- **The HTTP/2 client ignores a content-length in a 2xx answer to
  CONNECT.** Since a response's body is held to the length it gives, a
  successful answer to a request whose `:method` was CONNECT failed
  (`the response's body isn't the length it gave`) when it carried a
  content-length and the tunnel's bytes then came to another count. RFC
  9110 9.3.6 has a client ignore the field there, and it is ignored.
  (Nothing in this repository sends CONNECT through `h2_request`; a
  caller of it could.)

- **Security: an ACK frame that acknowledges one packet doesn't walk the
  packets in flight either.** Finding a frame's packets by bisection made
  a frame that acknowledged nothing cheap, but one that acknowledged a
  single packet still moved every packet after it down a place, and loss
  detection then looked at each of them: twice over the list for every
  such frame, and a packet holds over a hundred (about 5 ms of a worker
  for a 1.2 kB datagram, with ten thousand packets in flight). Packets
  leave the list from its low end, so its start now moves and the rest
  stay where they are, and loss detection stops at the largest packet
  acknowledged, above which nothing can be lost. A frame's cost is two
  bisections and the packets that leave.

- **A regex search's DFA state that is already cached isn't charged to
  the cache's budget again.** The budget of 65 536 NFA states was tested
  before the state a transition leads to was looked up, so reaching a
  state the cache already had counted as adding it: a pattern whose
  steady state held more than half the budget (tens of thousands of
  optional copies) cleared the cache at every character, used its eight
  clears in nine characters and ran the rest of the text on the NFA,
  some 400 times slower than before the budget (2.4 s for 4 kB where it
  had been 6 ms). The state is now looked up first and only one that has
  to be added is charged: the same search takes 6 ms again, and holds no
  more than it did.

- **A `ProtoReader` that has met a malformed field has no current
  field.** When `next` refused a length-delimited field for its length,
  the reader kept that field's wire type beside the value of the varint
  or fixed field before it, and `bytes`, `text`, `text_ok` and `packed`,
  called then, took that value for an offset: a handler that read a
  field without looking at what `next` returned could end the process
  or read outside the message. After a malformed field `field` and
  `wire` are 0 and every accessor gives zero or nothing. A handler
  written as the module shows (`while r.next():`) was not affected.

- **Tests: a WebSocket `send()` kept past its handler's return is held
  to asking nothing of the server, by count.** The check looked for the
  kept `send()`'s message on the WebSockets that followed, which shows
  only when one of them has the place in memory the first one had: with
  worker threads in a release build it passed without the bridge's
  guard. The fixture now counts the bridge's calls into the server's
  native half while it uses the kept `send()`s, and three WebSockets
  leave instead of one: the count must be 0 (it was 3), in either mode.

- **Tests: decoding a gzip-coded gRPC message is held to making no
  encoder, by count.** The test compared two times (a decode against
  making a whole coder), which a busy machine can move and which a
  decode still several times too dear would have passed. A `Deflater`
  made is now counted (`deflaters_made` in `mojo_http.compress.deflate`,
  for the tests), and a hundred messages decoded must make none: it was
  one for each.

- **Tests: the Redis client is held to measuring a reply once.** A
  reply that trickles in used to be measured from its first byte at
  every read, and `ReplyScan` ended that; but only the scan was tested,
  and a client that stopped using it would have passed every test.
  `ReplyScan.looked` now counts the bytes a scan goes over, and
  tests/redis/test_peer.mojo (a scripted server on loopback, as the
  PostgreSQL client has) sends a large array whose last elements come
  one at a time, and holds what the connection's scan went over to
  between once and twice what was sent: a count, not a time.

- **Settings for long-lived connections and large messages.** The
  settings file already takes every field of `ServerConfig`, the
  timeouts and `ws_max_message` among them; `docs/DEPLOYING.md` now says
  which of them end a connection and when, and which a service that
  holds WebSockets open or streams long responses should raise. The
  ASGI server takes the same file, `mojo-http main:app --config
  mojo-http.toml`, with its own options on top, and `--ws-max-size
  BYTES` for the largest WebSocket message. **Under the ASGI server
  that is now 16 MiB by default, as in uvicorn, where it was 1 MiB.**
  `load_settings` and `parse_settings` take the configuration to start
  from, for a program with defaults of its own, and
  `Request.server_config()` gives a handler its server's settings. One
  new setting, `shutdown_grace_ms` (10 s as before): how long a graceful
  stop lets requests in progress finish. `serve`, `serve_tls` and the
  ASGI server (`--timeout-graceful-shutdown SECONDS`) use it, and
  `HttpServer.shutdown()` does when it is given no figure.

- **Security: a repeated key in a JSON body costs no more than the body.**
  When a key came again, the errors its first value had left were removed
  one at a time from the middle of the list, each removal moving every
  later error: a body of two lists of bad items and the first key again
  cost the square of the errors, 5 s of a worker for one request of 1 MB.
  They are now dropped in one pass (the same request: 0.09 s).

- **Security: an upload's temporary file is private, new, and has a name
  nobody can know.** A file part past 1 MiB went to a file whose name
  could be known in advance, opened without `O_EXCL` and readable by
  everyone: another account on the machine could read uploads as they
  arrived, or leave a symbolic link at the next name and have an
  upload's bytes written where it pointed, by a request that needed no
  credentials. The name is now 32 hex digits from the system's random
  source, and the file is created exclusively, mode 0600.

- **Security: a 422 is bounded whatever the body's size.** Each
  validation error repeats what the client sent, and nothing bounded how
  much: a missing field's `input` is the whole object, once per missing
  field, and a list item of three bytes made an error of 135, so a 1 MB
  body was answered with 42 MB, held until the write timeout if the
  client did not read (20 connections: 1.75 GB for 10 s). A `Map`'s key
  was repeated in the location of every error under it. Now an input
  longer than 4 KiB is left out of its error (the error has no `input`,
  as Pydantic's has none without `include_input`), a `Map` key in a
  location is cut at 256 bytes, and the body holds the errors that fit
  in 256 KiB, in order. **A client that reads `input` from every error,
  or counts on every error of a very large body being listed, must
  allow for both.** Answers within those bounds are unchanged.

- **Security: a multipart body is mostly on disk, and its size is a
  setting.** A multipart body is received, and kept, before the route's
  dependencies run, and the server's `max_body` does not bound it:
  `Api.max_upload` did, at 1 GiB, and as much as all of it could be in
  memory when sent as a thousand parts of 1 MiB. A client the route's
  authentication would have refused could make the server hold a
  gibibyte per request, for as long as it kept sending a byte every ten
  seconds. Now at most `max_upload_memory` of one body's files is in
  memory (8 MiB), and as much again of its other fields: a file that
  would take the files past it goes to its temporary file at once, and
  fields past it are a 413. The body itself may be `max_upload` bytes,
  256 MiB. Both are fields of `ServerConfig`, so a settings file sets
  them (`max_upload = 1_073_741_824`); `Api.max_upload` now starts at 0,
  "the server's", and an Api that sets it keeps its own limit. **An
  application that takes uploads over 256 MiB, or forms with more than
  8 MiB of text fields, must raise the setting.**

- **Security: an error whose text starts like an `HTTPException`'s and
  is not one is an ordinary error.** An HTTPException travels as its
  error's text behind a marker, and the lengths after the marker were
  trusted: where an application raised an error beginning with what a
  client had sent (`raise Error(q)`), a negative length, or one near the
  largest integer, reached a slice whose failed check ends the process,
  every worker with it, for one GET. Every count and length is now
  checked against the text, without arithmetic that can wrap.

- **Security: a `TimeDelta`'s fraction of hundreds of digits is read as
  its first digits.** A fraction was accumulated as two doubles; past
  308 digits both were infinite, their quotient not a number, and on a
  year, month, week or day the result was accepted as a duration of
  about -9.2e18 days, where the type promises 0 to 999,999,999: a
  313-byte query value passed a check such as `d.days > 30`. Digits
  past the 18th are now read and change nothing.

- **Security: the Redis client reads a reply's numbers without
  overflow.** A number past 64 bits wrapped into another: the reply
  `$-9223372036854775809` came to a length of 2^63-1, the reply's whole
  length wrapped below zero, and its last two bytes were looked for 2^63
  bytes from the buffer, so one 23-byte reply from the server (or from
  anyone on the path of a `redis://` connection) ended the process. A
  number outside Int64 is now a malformed reply, as is a bulk string
  announced past 512 MiB (Redis's own limit), and the connection is
  dropped with `ERR_REDIS_PROTOCOL`. **A reply with a bulk string over
  512 MiB was never readable (`max_reply` is 64 MiB by default); with a
  larger `max_reply` it is now refused at its length.**

- **Security: the PostgreSQL client answers each authentication
  request once, in order.** Requests were answered however many came,
  before anything about the server was authenticated: each
  AuthenticationSASLContinue ran PBKDF2 again on the worker's thread
  (up to a million rounds, about 90 ms; forty of them, 3 KB, held a
  worker for 3.6 s), and a server that had begun SCRAM or md5 could
  still ask for the password in the clear and was given it. A second
  request, a second continuation, or SCRAM's result out of its turn
  now ends the connection with `ERR_PG_PROTOCOL`.

- **Security: a listener's or subscription's inbox gives back what it
  drops.** Past `max_pending` the oldest message was stepped over and
  its bytes kept until the application next took one: a consumer that
  had fallen behind held everything ever sent to it (500,000
  notifications of 1 KB with none taken: 656 MB, for 10 MB pending),
  and any database role may NOTIFY, any Redis client PUBLISH. The
  inbox is now tidied as messages are dropped: the same run peaks at
  64 MB. `max_pending` still counts messages, not bytes.

- **Security: a PostgreSQL message's size goes by the connection's
  state, and a transaction's results are counted.** Any message could
  announce up to 1 GiB, before authentication too, and room was made
  for it at once: six bytes from whoever answered held 1 GiB for the
  connect timeout, on each of the four connections a worker opens at
  a time. Before the session is ready a message is now held to libpq's
  bounds (2,000 bytes for an authentication request or a protocol
  negotiation, 30,000 for anything else); after, to `max_result` and
  1 MiB. A `Batch` took a result for every CommandComplete sent,
  however many (100 MB of them: 4.2 GB); one past its statements now
  ends the connection. Each is `ERR_PG_PROTOCOL`. **A server (or
  pooler) whose startup error or notice is longer than 30,000 bytes
  is now refused.**

- **Security: a PostgreSQL row has the columns its description
  gave.** A DataRow was compared only with the rows before it. A
  server that described two columns and sent rows of one had the
  application's `rows.text(r, 1)` read the next row's first cell, and
  past the end of the last row's, which ends the process. A row with
  more or fewer columns than its statement's description (the one
  kept for a prepared statement included) now ends the connection
  with `ERR_PG_PROTOCOL`.

- **Security: the PostgreSQL client refuses a NUL in a startup
  parameter.** `%00` in a URL's user, database or application name was
  decoded and written into the startup message, where a NUL ends a
  value: a URL whose user carried one reached the server with a
  further parameter of the writer's choosing (`options`, say), and
  through it any setting a role may make when it connects, on every
  connection of the handle. An application that builds the URL from a
  tenant's or a user's value was exposed. `Postgres(...)` now raises
  for a NUL in the user, the database, the application name or the
  host.

- **Security: the Redis client measures a reply once, however it
  arrives.** A reply that hadn't all arrived was measured again from
  its first byte each time more was read. A server (or whoever
  answers for one) that sent most of a large array at once and the
  rest a few bytes at a time had the worker walk everything buffered
  for every segment: 2,000,000 elements and 400 more, one a segment,
  took 0.91 s of a worker's time against 0.02 s in one piece, and
  near `max_reply` each segment would cost about 17 ms. A connection
  now keeps where its measuring got to (`ReplyScan`) and goes on from
  there.

- **Security: the HTTP/2 client takes no fields after a response has
  ended.** While a request's body was unfinished its stream stayed open,
  and each further HEADERS frame with END_STREAM was taken as one more
  set of trailers: 124 KB from a server left 300 MB held on one stream
  (a gRPC streaming call, or an upload through the reverse proxy to an
  HTTP/2 upstream). Fields for a response that has ended now fail the
  stream (`ERR_H2`, RST_STREAM STREAM_CLOSED), as DATA there did.

- **Security: `fetch` keeps credentials from another origin whatever
  the case of their names.** A field put in `headers` as a
  `Header(String, List)` keeps its name as given, and the fields left
  off on a redirect to another origin were found by exact comparison:
  `Authorization`, `Cookie` and `Proxy-Authorization` went along. Names
  are now compared without regard to case, there and for the content
  fields a POST loses when a redirect makes it a GET.

- **Security: the HTTP/2 client refuses a malformed response.** A
  response's fields were handed to the caller as the server sent them:
  names with upper case, spaces or line ends, values with CR, LF or
  NUL, `transfer-encoding`; a second `content-length` replaced the
  first, and the body could be longer or shorter than `h2_length` said.
  A field HTTP/2 doesn't allow in the head or the trailers, a
  `content-length` that isn't one number, and a body that isn't that
  long (but for a response to HEAD, a 204 and a 304) now fail the
  stream with `ERR_H2`, and the peer is sent RST_STREAM PROTOCOL_ERROR
  (RFC 9113 8.1.1, 8.2.1, 8.2.2). **A caller that relied on reading
  such a response (an upstream that sends a wrong `content-length`,
  say) now gets the failure instead.**

- **Security: a URL's host that ends in a number must be an IPv4
  address written `a.b.c.d`.** `2130706433`, `0x7f.1`, `127.1` and
  `017700000001` passed as DNS names, and `getaddrinfo` reads each as
  127.0.0.1: `URL.host` said one thing and the connection went to
  another, past an application's filter on the host. Such a host is now
  refused, in a request's URL and in a redirect's `Location`, and so is
  an address with leading zeros (`010.0.0.1`). **A URL that used one
  of those forms must be written as a dotted quad.** `fetch` takes
  `follow`, a function asked before each redirect with the URL it came
  from and the one it names, which may refuse it; without one every
  redirect is followed as before. `docs/OUTBOUND.md` says what the
  client does and doesn't do for an application that fetches URLs its
  users chose.

- **Security: a head the server refuses is not reported with the
  request before it.** Over HTTP/1.1, a head refused on a connection
  that had served a request (a 400, a 431, a 408) reached
  `on_response` with that request's path parameters and notes. A
  middleware stack took the earlier request's record back a second
  time, and the next two requests shared it: one ran the handler
  found for the other, past a middleware that would have refused it;
  with `Sessions`, a request read another client's session; `Static`
  and an `Api` cleanup released memory twice. A request's parameters
  and notes are now cleared when it ends.

- **Security: the ASGI bridge asks nothing of a request Python has
  let go of.** `receive()` called after the response to an upload the
  application had not read (FastAPI's `request.is_disconnected()` in
  a background task), and a WebSocket's `send()` called after its
  handler had returned, used the request's record after it was freed:
  the server could follow a pointer made of a client's bytes, and a
  message sent through a kept `send()` reached whichever WebSocket
  had the record's place by then. `receive()` now says
  `http.disconnect` once the response is complete, and a WebSocket's
  `send()` raises `ClientDisconnected` once the application has
  returned.

- **Security: the ASGI bridge forgets a WebSocket that is over.** A
  WebSocket whose HTTP/2 stream the client reset after the accept
  stayed in the bridge's list of clients that have left, under an id
  later requests are given again: each such request was answered 500
  (after 16 resets, 16 of the next 66 requests). One connection could
  do it a hundred streams at a time. The id is now dropped when the
  WebSocket ends.

- **Security: `RateLimit` counts a forwarded client as it counts a
  connection's.** Behind a trusted proxy a client was the text of the
  address forwarded: every address of an IPv6 /64, and every spelling
  of one address, had a whole allowance, so an IPv6 client was never
  limited, and an IPv4 client had a second allowance as
  `::ffff:a.b.c.d`. A forwarded address is now counted as a
  connection from it is: an IPv6 address by its first 64 bits, an
  IPv4-mapped one as the IPv4 address.

- **Security: a WebSocket's pongs don't queue behind output the client
  isn't reading.** Over HTTP/1.1 a pong was queued for every ping,
  whatever was already waiting to be written, and nothing timed the
  queue out: a client that sent pings and never read had the server
  hold as many bytes as it sent (262 MB sent, 331 MB resident, still
  there a minute later). A ping that arrives while 16 KiB of output
  waits for the client is now not answered (RFC 6455, 5.5.3: a pong
  need only answer the latest ping); the next ping after the client
  reads is. HTTP/2 and HTTP/3 are as before: the stream's window holds
  the pings back. **A client that relies on a pong for every ping must
  read what it is sent.**

- **Security: the WebSocket client checks a message's length without
  overflow.** The limit was checked as what was joined plus the frame's
  length, and a frame may declare 2^63 - 1 bytes: after a first
  fragment of one byte the sum wrapped, the frame was taken, and the
  client joined whatever the server went on to send (512 MB into a
  client whose `max_message` was 16 MiB). The same reached the reverse
  proxy's WebSocket relay from an upstream. The length is now compared
  with the room left, and such a frame closes with 1009
  (`ERR_TOO_LARGE`).

- **Security: a WebSocket gives back the buffers of a large message.**
  The buffer a message was joined or decompressed into, and the one
  for a compressed payload, were cleared and kept for as long as the
  connection stayed, and a WebSocket may idle indefinitely: with
  `ws_deflate`, 1,041 bytes sent once pinned 1 MiB on a connection
  (500 connections, 520 kB sent in all, 526 MB resident). A message
  buffer over 16 KiB is now freed when the handler asks for the next
  message, and a compressed payload's once it is decoded. Smaller
  ones are kept as before.

- **Security: the WebSocket client drops input it has parsed.** What
  it had parsed was dropped from its input only when a read ended on a
  frame's boundary. A server whose writes each ended inside the next
  frame's header (one byte is enough) made the client keep every byte
  it had received, though each message was within `max_message`: 23 MB
  of 1,000-byte messages added 44 MB to the client. Parsed input is
  now dropped whenever more arrives, and the few bytes of a cut header
  are moved down.

- **Security: gRPC decodes a gzip message without building an
  encoder.** Each gzip-coded message was decoded by a whole gzip coder
  made for it, encoder included, whose tables are 400 KiB to allocate
  and fill: 50 us of CPU for a message of 27 bytes, so about 540 kB a
  second of small messages on one stream took a worker. A message is
  now decoded by a decoder alone (`Gunzip`, new in
  `mojo_http.compress`): 3 us.

- **Security: a bounded repetition in a `pattern=` doesn't cost its bound
  for every character.** `x{1,N}` was compiled as N optional copies
  chained through each other's skips, so a thread that had finished one
  copy had every remaining copy in its closure: a *valid* value of N
  characters for `^[a-zA-Z0-9 ]{1,N}$` cost N squared in time and in the
  DFA's cache (8000 characters: 2.5 s and 455 MB for one request;
  16 000: 10 s and 925 MB). Each optional copy now leaves the repetition
  directly, as Rust's `regex` builds it: the same texts take 1.4 ms and
  2.5 ms.

- **Security: a regex search's DFA cache is bounded by what it holds.** A
  search kept up to 4096 DFA states whatever their size, and a state is
  as large as the pattern's live NFA states: `a.{2000}b` against 40 KB of
  mixed `a` and `c` held 99 MB for one request, `a.{20000}b` 865 MB. The
  cache now holds 65 536 NFA states between its DFA states (about a
  megabyte), starts over when that is spent, and after eight times
  finishes on the NFA as before: 18 MB and 21 MB for the same searches,
  and four times faster. Such a pattern still costs time in proportion
  to its counted repetitions written out; `max_length` bounds it.

- **Security: compiling a regex takes time and memory in proportion to
  its states.** A repeated operand that is nothing was compiled once per
  count, and the size limit counts states, of which it adds none:
  `(?:){4294967295}` took 68 s to compile, and nested, 2^32 times that.
  A class's edges were listed once for every state that used it:
  `\w{40000}` took 9 s and 2.8 GB, and a 170-character pattern reached
  10 GB and was killed. An empty operand is now compiled once and a
  class's edges are listed once: under a millisecond, and 1 ms at 15 MB.

- **Security: `MemoryCache` makes room for a new key without walking the
  shard.** A new key set into a full shard walked every entry of it for
  expired ones and then the dictionary's order to its first live key,
  with the shard's lock held: a set cost a 64th of `max_entries` once
  the cache was full (3.9 microseconds at 200 000 entries, 128 at
  1 600 000, against 0.5 while filling), and since the shard followed
  from a fixed hash of the key, keys could be picked to put all of that
  on one lock. A full shard now looks at eight of its entries, as
  Redis's sampling does, and the new key replaces one whose time is up
  or else the one set longest ago; a key's shard depends on a number
  drawn when the cache is made. **What goes is now among the oldest
  entries, not always the very oldest, and setting a key again makes it
  new** (before, a key kept fresh was still the first to go).

- **Security: a connection that isn't being read no longer keeps its
  worker's io_uring receive buffers.** A worker has 2,048 receive buffers
  for all its connections, and every arrival on a connection stayed in a
  buffer of its own until the connection's task read it: a byte sent by
  itself took a whole one. A client whose request reached a handler that
  waits (a sleep, a database, an upstream, a stream being sent) could
  park seventeen buffers behind it with seventeen bytes, and 256 such
  connections, about 5 kB sent in all, took every buffer the worker had:
  it then span at a full core on receives that could not start, read no
  connection, old or new, and went on so until those handlers ended,
  whether or not the clients had left. Bytes a connection has left unread
  for two turns of the loop are now copied to storage of its own and their
  buffers given back to the ring, and a connection with 64 KiB waiting
  that way is not received from again until it reads: about what a
  socket's own buffer holds for a connection on epoll. A request that is
  read as it arrives is not copied. (epoll, and so macOS, was not
  affected.)

- **Security: QUIC limits a client could set aside (HTTP/3, when
  enabled).** Six in the transport, all reachable before or without a
  completed handshake except where said:
  - One Initial datagram with handshake data at a large offset stopped
    the whole process, or took hundreds of megabytes: the limit on
    out-of-order CRYPTO data was counted from the frame's own offset, so
    it was no limit, and room was set aside up to that offset. It is 64
    KiB past what TLS has read.
  - An ACK Delay large enough to wrap made the round-trip estimate years,
    and a connection closed after that was kept for three of those
    "probe timeouts": never removed. The delay is bounded and never
    negative, and a closed connection is kept 90 s at most.
  - A RESET_STREAM's final size was not held to flow control; three such
    frames wrapped the connection's count of received bytes, and its 16
    MiB limit said nothing after.
  - Each ACK frame walked every packet in flight, and a datagram holds a
    couple of hundred ACK frames: a client that stopped acknowledging
    could spend 14 ms of the server for each datagram. The packets a
    frame acknowledges are found by bisection.
  - A duplicate packet's frames were acted on before the duplicate was
    noticed, and a number older than the 32 ranges remembered was taken
    for new. Both are dropped first.
  - A datagram that only looked like a first Initial opened a connection,
    with no limit on how many. An endpoint with 100 connections whose
    handshake is neither complete nor failed now asks every new client
    without a token to prove its address first (a Retry), as `h3_retry`
    does always, until there are fewer: HAProxy's rule and its default.
    Connections whose handshake is complete don't count, so an endpoint
    serving thousands of clients asks nothing more of the next one.

- **Security: a request given up over HTTP/3 keeps its buffers until its
  handler has returned, and giving requests up has a rate.** A client's
  RESET_STREAM or STOP_SENDING (or its connection closing) stopped the
  request's async handler and, in the same step, gave the request's
  buffers back: to the pool, where the next request's head was decoded
  into them, or to the allocator. A handler that used a view of the head
  or of a body chunk after an await then read another request's bytes,
  or freed memory. The buffers now stay as they were until the task has
  returned, as over HTTP/2. And nothing limited how many requests a
  client opened and gave up: 256 at once and 128 a second now, then the
  connection closes with H3_EXCESSIVE_LOAD.

- **Security: an HTTP/2 or HTTP/3 method is a token, and a Host agrees
  with `:authority`.** `:method` was held only to being text, so it
  could carry spaces and line breaks; this library's reverse proxy wrote
  it into the upstream's HTTP/1.1 request line, where one request's
  "method" became a second request of the sender's writing, with its own
  Host and forwarded-for fields, and left the shared upstream connection
  a response out of step for the clients after it. It is now a token,
  as HTTP/1.1's is. And a `host` field that named another host than
  `:authority` was passed to the application in its place, and two
  `host` fields were both taken: either is now malformed (RFC 9113
  8.3.1). **A client that sends `example.com` in one and
  `example.com:443` in the other is refused.**

- **Security: resets a client provokes count as its own (HTTP/2).** The
  limit that answers Rapid Reset counted the RST_STREAM frames a client
  sent. A stream the client made the server reset (a WINDOW_UPDATE of 0,
  DATA past the end of the request or its window, a body that isn't its
  declared length, a malformed request) cost nothing, so one connection
  could start and cancel handlers without end: 600 in a test, where 256
  are let by. Those resets spend from the same allowance now, and the
  connection ends the same way (GOAWAY, ENHANCE_YOUR_CALM).

- **Security: a window opened a byte at a time no longer keeps a response
  in memory (HTTP/2).** A response blocked by the client's flow-control
  window is given `write_timeout_ms`, and any DATA at all going out used
  to lift that deadline: a WINDOW_UPDATE of 1 per stream each period
  held a hundred buffered responses for as long as the client liked. The
  deadline now stands until a frame's worth (16 KiB) has gone since the
  stream was blocked, or all that was left.

- **Security: `ProtoReader`'s `bytes`, `text`, `text_ok` and `packed`
  give nothing for a field that is not length-delimited.** They took the
  field's value for an offset into the message, which for a varint or
  fixed field is a number the sender chose: a gRPC handler that read a
  string field the way the module's own example does was stopped, and
  the server with it, by a four-byte message, and `packed` and `text_ok`
  read outside the message. The handlers and generated bindings in this
  repository check the wire type first and were not affected.

- **Security: `head` is not HEAD.** The server compared the method with
  "HEAD" without regard to case, so `head`, `Head` and the rest were
  answered with a Content-Length and no body, by HTTP/1.1, HTTP/2 and
  HTTP/3 alike, while the router, static files and this library's own
  reverse proxy compare exactly, as RFC 9110 has methods. Behind that
  proxy, which forwards the method as it came and shares each upstream
  connection among clients' requests, the proxy waited for a body the
  upstream never sent and took the next response's bytes for it: the
  requests behind a `head` failed or, with an upstream route whose
  response length the client chooses, were answered with one another's
  responses. A server reached directly was not affected. `HEAD` is now
  matched exactly everywhere.

- **Security: a streamed piece is sent from the server's own copy once it
  has to wait (HTTP/1.1).** On a response without chunked coding (an
  HTTP/1.0 client, or a declared `content_length`), a piece of 2 KiB or
  more passed to `send` went out from the handler's own memory, also
  after a wait for a client that wasn't reading, by which time a
  temporary the handler passed is freed: the client received whatever
  had been put there since, another request's response among it (in a
  test, 707 bytes of one). What a waiting send has left is now copied at
  once, as `send` always said; files served from the cache, whose bytes
  the request holds, still go out uncopied.

- **Security: the reverse proxy sends the upstream an origin-form
  target, and answers a CONNECT itself.** A request for
  `http://other.internal/` was forwarded with that target as it came,
  and a server takes its host from such a target over the Host field: a
  client could reach any of the upstream's virtual hosts, whatever this
  server had decided from Host. The path and query are what is sent
  now. A CONNECT, which the proxy could only have passed on as an
  ordinary request, gets a 501.

- **Security: a chunk extension without end no longer takes the
  server's memory, nor moves a request's head from under its handler
  (HTTP/1.1).** A chunk's size line may carry an extension, which the
  decoder reads and drops, and it had no limit on its length. Where an
  async handler (or the reverse proxy, the API layer's forms, the ASGI
  bridge) reads the body as it arrives, those bytes stayed in the
  connection's input buffer until the handler's next read began, and a
  read that saw only framing never ended: the buffer grew for as long as
  the client sent. One connection sending a 256 MiB extension took a
  server from 14 MiB to 344 MiB, with no `max_body` in its way since no
  body byte had come. And the first growth moved the buffer, so a
  handler that kept a view of the head (`req.header(...)`) across a read
  was left reading freed memory. An extension is now at most 8192 bytes
  to a chunk, else the body is malformed (400, `ERR_MALFORMED` to a
  reading handler), which also bounds the outbound client's and the
  proxy's response decoders; and framing is dropped as soon as it is
  decoded, so body reads never outgrow the room kept behind the head.
  The path a synchronous handler's buffered body takes was already
  bounded.

- **Security: joining a request's `cookie` fields no longer reads freed
  memory (HTTP/2 and HTTP/3).** A request may carry `cookie` as several
  fields, and the server joins them into one, in the buffer the fields
  were decoded into. When that buffer had to grow to hold the joined
  value, each value was still copied from where it had been, in storage
  just freed. A few large cookies in one request were enough (four of 900
  bytes), from any client, before any handler ran. Under AddressSanitizer
  the server stops there; in an ordinary build the handler was given
  whatever that storage held by then. `ByteBuf.append` and `append_field`
  now find a source that is the buffer's own bytes again after making
  room for it, so no caller can do this.

- **Security: the TLS client takes a certificate for the names in its
  subjectAltName only, and for no name at all when asked about an empty
  one.** A certificate with no subjectAltName was matched by its
  subject's common name, which the documentation said it wasn't and
  current rules (RFC 9110 4.3.4, RFC 9525) don't allow. **A server whose
  certificate names it only in the common name is now refused**
  ("Hostname mismatch"). And an empty host name made the name check
  pass for any certificate from a trusted root, since the library
  underneath takes an empty name as "check none"; no way was found to
  hand the clients an empty host through a URL, but `H2Origin` and
  `tls_client_new` take one as given. It is refused where the check is
  made. So is a host that begins with a dot, which a wildcard
  certificate matched with the label that isn't there; and a host that
  is an IP literal is checked against the certificate's addresses even
  if the caller didn't work out its bytes, never as text against its
  names.

- **Security: the TLS client checks a message's extensions for repeats
  in one pass.** A CertificateRequest, which arrives before the server
  has proved who it is, or a NewSessionTicket could carry thousands of
  extensions, each compared with all those before it: tens of
  milliseconds of a worker for one 64 KiB message. They are noted a bit
  each, as the server already did for a ClientHello.

## 0.0.5 (2026-11-28)

Three security fixes (static files, the PostgreSQL driver's default, the
rate limiter), a Host field that is checked, and the HttpArena entries as
they are submitted.

- **Security: `Static` sends only a file it has shown to be inside its
  root.** The root was checked against a file's name, and the file opened
  afterwards by that name: someone able to write under the root could
  swap an entry for a symlink in between and be sent a file from outside
  it (in a test that does so as fast as it can, more than half of 1,500
  requests were). After each open, the first and a large file's again for
  every response, the descriptor itself is now shown to lead inside the
  root, and nothing is sent from one that doesn't. Separately, an empty
  root (an unset variable) served every path on the machine; it serves
  nothing.
- **Security: the PostgreSQL driver checks a remote database's
  certificate unless told not to.** With no `sslmode` it was libpq's
  `prefer`: plain text if the server declined TLS, TLS with whoever
  answered if it didn't, and then the password in the clear to a server
  that asked for it that way, so to anyone between the two. With no
  `sslmode` it now goes by where the database is: `prefer` on this machine
  (a loopback address), `verify-full` anywhere else, where a server that
  declines TLS or shows a certificate this machine doesn't trust for its
  name is refused before anything is sent. **A database on another host
  without such a certificate now needs its `sslmode` said**
  (`sslmode=disable`, `prefer` or `require`).
- **Security: `RateLimit` lets no request through uncounted.** When the
  eight places near a client's in the table were all taken it was let
  through, and a client's place followed from a fixed hash: with
  `by_header`, a caller could pick values that filled the places near
  its own and then send without limit. A client with no free place is now
  counted from where the client there with the least against it stands,
  and the hash is mixed with a number drawn when the limiter is made.
  Several limiters on one application now give a response one set of
  `RateLimit-*` fields, those of the one with less left: a limit by
  address ahead of one by a field the caller chooses is how to bound
  that.
- **A Host that is no host is refused.** HTTP/1.1 counted Host fields and
  never read them: `Host: one two`, `user@example.com`, `example.com/path`,
  `example.com:bad`, `[::1` and an empty one were all served. A Host is now
  held to RFC 9110's `uri-host [ ":" port ]` (a name, an IPv4 address or a
  bracketed IP literal, then perhaps a colon and digits) and anything else
  is a 400, as RFC 9112 3.2 requires. HTTP/2 and HTTP/3 hold `:authority`
  and `host` to the same rule: such a request is malformed (a stream
  reset over HTTP/2, a 400 over HTTP/3). It costs a request about 95
  instructions (`bench/parse_cost.mojo`).
- **`Static` hears a file changed through another hard link.** A worker
  skips its `stat` of a cached file while its directories' watches are
  quiet, and a directory's watch hears nothing of a write made through a
  hard link in another directory: the old bytes were served until
  something else happened under the root. Each cached file is now watched
  itself as well, so a change by any of its names is heard, whether the
  link was there before the file was first served or made afterwards. A
  file whose own watch is refused is checked with `stat` for every
  request.
- **The HttpArena entry:** `latency-500k-8cpu`, which HttpArena has
  retired, is out of the profiles it subscribes to (the validator refuses
  an entry that names a profile it doesn't know). Its launcher now stops
  the container with a failure when one of its four servers exits without
  being asked to, where it used to wait for the others and return success
  (`bench/httparena/tools/entrypoint-check.sh` checks it).
- **A build prints no warnings from the library.** A program built
  against the packages printed one from inside them, for an unused
  variable in the HTTP/2 server; a build from source printed that and
  twenty more (first assignments that were never read, and spellings the
  standard library has deprecated). The client's redirect step no longer
  copies the request's URL only to overwrite the copy.

## 0.0.4 (2026-11-27)

The first release built by the project's own toolchain (Mojo 1.2 with its
46 patches), with middleware, signed sessions and rate limits, and handlers
awaited without a task of their own.

- **Names in the toolchain's checks:** `toolchain/fixtures/server-corpus/`
  (the server sources the compiler is tested on), and the probe checks
  named for what they check (`suspension-lifetime-probes.py`,
  `argument-lifetime-probes.py`, `aggregate-lifetime-probes.py`,
  `field-store-probes.py`, `server-ir.py`). The pinned toolchain is
  unchanged.
- **Packaging for release.**
  - **Packaged builds compile from a neutral path**
    (`scripts/stage-sources.sh`: a copy of the tracked sources at
    `/tmp/mojo-http-src`). What the compiler builds holds the paths of
    the files it was compiled from, so the wheel's server carried 37
    paths of the checkout it was built in, a user's home directory with
    them. `pixi run package-wheel` now fails if any file in the wheel
    names the machine, and `pixi run package` if a `.mojoc` does.
  - **`pixi run toolchain-install` needs no `gh`:** the pin has the
    archive's address, and it is downloaded over HTTPS and held to the
    pinned hash as before. Where an anonymous download is refused `gh`
    fetches it. `MOJO_HTTP_TOOLCHAIN_URL` names a mirror.
  - **The wheel:** project links, classifiers and keywords in its
    metadata; a README that stands on its own on PyPI and says what the
    wheel needs (Linux x86-64, glibc 2.35, a CPU with AVX2, a CPython
    with a shared libpython); a launcher that says so on a CPU without
    x86-64-v3 instead of letting the server stop on an instruction; the
    wheel's check now installs and runs it on CPython 3.12 and 3.13 as
    well as 3.14 and 3.14t, each of them uv's own (left to choose, uv
    took the Python on the path, which on a runner was Pixi's, and the
    check then rightly failed: the server had loaded Pixi's libraries).
  - **`.github/workflows/release.yml`**, by hand only: builds and checks
    the wheel on a runner, keeps it as an artifact, and with
    `publish=true` from a tag uploads it to PyPI by trusted publishing
    (no token stored; the PyPI project must name the workflow first). It
    builds and tests the two conda packages as well, and with
    `conda=true` uploads them to the prefix.dev channel
    `drobertson-dev/mojo-http`, which names the workflow as a source
    that may write to it; a project depends on them with
    `https://prefix.dev/drobertson-dev/mojo-http` among its channels
    (docs/BUILDING.md).
  - **Starlette's own middleware through the ASGI bridge** is now
    checked by `pixi run asgi-check`: a FastAPI application with
    SessionMiddleware, CORSMiddleware, GZipMiddleware,
    TrustedHostMiddleware and a function middleware
    (`tests/asgi/middleware_app.py`, 21 checks whose answers are
    uvicorn's), and the CORS reference application of the API layer's
    comparison, whose 27 answers must be Starlette's exactly.
  - Stale statements corrected (SECURITY.md: the parsers are fuzzed, by
    hand; docs/ARCHITECTURE.md and the upstream reports' table: the
    patches are this project's toolchain's).
- **Middleware: three limits closed.**
  - **A handler that streams works under any middleware.** A synchronous
    handler's `res.stream[producer]()` did nothing under an
    `AsyncMiddleware`. Now the middleware's task sends the head and
    awaits the producer, and `next.run()` returns when the body has been
    sent; no task is made. The limit was this server's, not the
    compiler's: the connection kept a thunk that spawned the producer,
    from when the compiler could not call an async function through a
    pointer. It keeps the producer itself now (`Conn.streamer`), which
    the server spawns and a middleware awaits. Tested over HTTP/1.1 and
    HTTP/2, with a 204 (no body, the producer does not run).
  - **`before` and `call` may raise.** Under a plain application what
    they raise is a 500; under an `Api` it is answered as a route's error
    is, so `raise HTTPException(401, ...)` in a middleware is a 401 with
    its detail and fields (`MiddlewareStack.on_error` is how an
    application says which). Raised by `call` after `next.run()`, it
    replaces the response while the head is not out. In FastAPI an
    `HTTPException` raised in a middleware becomes a 500.
  - **`Cors(allow_origin_regex=...)`**: the origins a pattern matches
    whole, beside those listed, as Starlette's. The syntax is this
    project's regex engine's (Rust's `regex` crate, as Pydantic uses for
    `pattern=`): lookaround and backreferences are refused, and a pattern
    that is refused matches no origin and says so when the middleware is
    made (`regex_error()`). Ten more requests in the cors suite of `pixi
    run api-check`, all matching Starlette 1.10. A program that uses
    `Cors` is about 0.3 MB larger for the engine and its tables.
  - **The regex engine has a package of its own,** `mojo_http.regex`
    (it was `mojo_http/api/regex.mojo`): the API layer and the middleware
    both use it. Its tables' file moved unchanged
    (`tests/regex/manifest.json` has the same digest under the new path).
- **Signed sessions** (`mojo_http.middleware.Sessions`, `session(req)`). A
  few values kept for a browser between its requests, in a cookie signed
  with HMAC-SHA-256: `get`, `set`, `pop`, `clear`. The cookie is this
  project's own format (the values, when they were written, the
  signature), `HttpOnly`, `SameSite=lax`, and sent only when the session
  changed. A cookie that was altered, signed with another key or older
  than `max_age` is no session; `fallback_keys` reads sessions signed with
  earlier keys while the first key signs. At most 3,000 bytes of values
  (`set` refuses more). SHA-256, HMAC and base64url are in Mojo
  (`mojo_http/middleware/digest.mojo`, checked against FIPS 180-4's and
  RFC 4231's vectors), so sessions link nothing: the TLS library is not
  needed for them. The decoder takes one spelling of each value only, so
  a signature cannot be written a second way (a test found the first
  version taking a last character with its spare bits set).
- **Rate limits** (`mojo_http.middleware.RateLimit`). So many requests a
  client every so many seconds, evenly, with a burst after a pause (the
  generic cell rate algorithm: no window edge to slip twice the rate
  through); over that, a 429 with `Retry-After`. A client is its address
  (an IPv6 address's /64), what a trusted proxy forwards, or a request
  field's value. All the workers of a process share one table of atomics
  (1 MiB by default, no locks): a test of four workers lets exactly the
  allowance through, with more than one worker serving. Responses carry
  `RateLimit-Limit`, `RateLimit-Remaining` and `RateLimit-Reset`.
- **Middleware** (`mojo_http/http/middleware.mojo`; `Api.add_middleware`,
  `WithMiddleware` for any application; docs/API.md). A middleware is a
  struct with any of three hooks, each with a default: `before(req, res)`
  before the handler (False: it has answered, and the handler does not
  run), `on_head(req, res)` once just before the response's head is sent,
  and `after(req, info)` when the server is done with the request. One
  that has to wait implements `AsyncMiddleware.call(req, res, next)` and
  awaits `next.run()`; no task is made for it. They run in the order
  added, the first one outermost (in Starlette the last one added is).
  - **The server tells the application before a head is made**
    (`App.on_head`, asked for with `App.head_hook`): once per response, on
    HTTP/1.1, HTTP/2 and HTTP/3, for a buffered response and for one sent
    in pieces, which is what lets a middleware add fields to a stream.
    Not for a WebSocket's handshake. Applications that do not ask pay one
    flag's test a response (the flag is the connection record's last
    field, beside the one already written each request).
  - **Hooks only cost what they do:** with no `AsyncMiddleware` among
    them a synchronous handler stays synchronous. With one, its body is
    read first, as the server would have.
  - **What comes with it** (`mojo_http.middleware`): `Cors`, `TrustedHost`
    and `HttpsRedirect`, with the arguments and answers of Starlette's
    CORSMiddleware, TrustedHostMiddleware and HTTPSRedirectMiddleware
    (compared with Starlette 1.10 in four new suites of `pixi run
    api-check`, 45 requests, all matching); `RequestId` (an X-Request-Id on every response, the
    request's own if it brought one; `request_id(req)` for handlers);
    and `SecurityHeaders`.
  - `Request.is_secure()` and `Response.has_header(name)` are new.
  - Tested natively over HTTP/1.1 and HTTP/2
    (`tests/http/test_middleware.mojo`, `test_middlewares.mojo`,
    `tests/api/test_api_middleware.mojo`), with a WebSocket's whole
    conversation under them (`tests/client/test_websocket.mojo`), over
    HTTP/3 in `pixi run quic-check`, and under AddressSanitizer.
- **One build, on the project's own toolchain** (2026-11-22). mojo-http is
  now built by one compiler: Mojo 1.2 with this project's 46 patches
  (`toolchain/`), pinned by `toolchain/dist.lock.json`. Modular's own
  1.2.0, the default until now, no longer builds it: 0.0.3 is the last
  release built with Modular's. Until now every fault of that compiler was worked around in
  this code, held in mind by a lint and proved on two compilers; repaired
  in the compiler, a fault needs none of that. What changed:
  - **The compiler.** `mojo` in the pixi environment is
    `toolchain/bin/mojo`, which runs the pinned toolchain that `pixi run
    toolchain-install` unpacks (a 43 MiB archive from this repository's
    release) and nothing else; without it, it says what to run. Modular's
    compiler has left the environment. `pixi run -e stock probes-stock`
    installs it apart, to show its faults (the reproductions behind the
    patches and the reports upstream).
  - **No seam.** `mojo_http_toolchain`, the package the two builds
    differed in, is gone, with its stock half: an HTTP/1.1 connection's
    task awaits its request's async handler, and `mojo_http.api` awaits
    async routes, dependencies and cleanups where they are called (the two
    entries below).
  - **The lint has one rule.** Nine of its ten were faults of Modular's
    compiler, each repaired in the toolchain (every probe gives the right
    answer there, and all 16 crashers build). What is left is the
    language's own rule, now named `last-use-address` (it was E5): the
    address of a local taken where the local is last mentioned.
    `tools/lint.mojo` went from 1,088 lines to 331; `--toolchain` is gone.
  - **The `tail-scan` task is gone**, with its two IR scanners in `tools/`:
    the toolchain's compiler emits neither shape they looked for (the
    servers scan clean, and so do the three probes that were the scans'
    own controls). The toolchain's validation keeps both scans.
  - **One library package.** `mojo-http` (conda) is the library precompiled
    by the toolchain, depending on `mojo-http-toolchain`, which brings the
    compiler as `mojo-patched`; `mojo-http-patched` is that package's
    earlier name. The ASGI wheel's server is built by the toolchain and
    carries its runtime libraries; installing it is unchanged.
  - **AddressSanitizer** builds need no setup of their own: `mojo` links
    the locked compiler-rt for `--sanitize address` and tells the program
    where it is, so `ASAN=1` on any check script, and `pixi run sanitize`,
    are the same on every machine. (`toolchain/sanitizer.lock` is rewritten
    in the lock format CI's pixi reads; the packages are the same ones.)
  - **Platforms.** Linux x86-64 only, until the toolchain is built for
    Linux ARM64 and macOS (`toolchain/README.md`). The Dockerfiles install
    the toolchain from its archive in the build context.
  - **CI** is one lane on the pinned toolchain (below).
  - The environment's Python moved from 3.14.7 to 3.14.10 with the relock
    (AWS-LC is unchanged at 5.12.0).
- **The API layer awaits its async routes and dependencies: no task for
  any of them.** Modular's 1.2.0 cannot await a function that raises, so
  `mojo_http.api` ran an `AsyncRoute`'s `handle`, each `AsyncDependency`'s
  or `AsyncResolver`'s `resolve` and each async cleanup as a task of its
  own, joined. They are now awaited where they are called, in the
  request's own task: an async route with an async dependency spawns
  nothing (`tests/api/test_api_tasks.mojo` counts). Measured before and
  after on the toolchain (bench/README.md): with 16,000 requests in flight
  on such a route, 170k to 207k requests a second (+22%), 15% less CPU a
  request and 19% less memory; level at 64 connections, where a request is
  mostly its two system calls. The application's and a router's own
  dependencies, an override's replacement and a function-scope async
  cleanup are awaited the same way: they were tasks too, started through
  tables of spawning functions, since Modular's compiler cannot call an
  async function through a value (not measured apart). What is still a
  task is so by design: request-scope cleanups that wait run after the
  response, in one task the server supervises, so that a client leaving
  does not cancel them.
- **A connection awaits its async handler.** An HTTP/1.1 connection's own
  task awaits its request's async handler instead of spawning a task for
  it (`tests/http/test_handler_tasks.mojo` counts: five pipelined requests,
  no task), and a client that leaves still cancels the handler (a guard on
  the socket, `guard_on_hangup`). HttpArena's `async` shape (10 ms delays,
  16,000 connections) on this machine: +3.6% requests a second and -3.8%
  CPU a request over six alternating rounds. HTTP/2 and HTTP/3 streams
  and WebSockets keep a task each.
- **A client that leaves a TLS connection by a close_notify cancels its
  handler again.** Over TLS a client that leaves sends a record, and may
  keep its side of the connection open: the socket shows bytes, not an
  end. While a handler ran as a task of its own the connection read them
  and saw the close_notify; with the handler in the connection's own task
  nothing was reading, and the socket's guard took any bytes for a further
  request, so the handler ran on to its end (contract case A22; the
  toolchain's build had this gap from its first day, behind a comment, and
  the ASGI checks had never been run on it). The guard of a TLS connection
  now asks the connection's transport what came (`guard_with_check`,
  runtime/io.mojo: nothing to tell yet, a further request's bytes, or the
  client leaving), on epoll and on io_uring. Found by `pixi run asgi-check`
  the first time it ran on this build. `tests/tls/test_departure.mojo`
  holds it in the ordinary suite, with the TLS client session driven by
  hand (it gained `tls_close_notify`): 192 ms to notice; without the fix
  the handler is still waiting three seconds later.
- **The socket's guard is for the connection's task, whichever task read
  the last of the body.** It was set for the task running at that moment,
  which with the reverse proxy to an HTTP/2 upstream is the proxy's own
  task, carrying the body up: a client that then left cancelled nothing,
  and the upstream's handler ran on. (The same gap as the one above: in
  the toolchain's build since its first day, on no path a test took.)
  Found by an independent review of this change, by reading;
  `tests/http/test_upstream_h2.mojo` has the case, which fails without the
  fix.
- **An encrypted private key is refused without asking for its
  passphrase.** `PrivateKey` gave the TLS library neither a passphrase nor
  a callback, and the library then asks for one itself: `Enter PEM pass
  phrase:` on the terminal, or a read of standard input, which waits for
  as long as that stays open. A server given an encrypted key from a
  shell, or with a pipe for its input, sat there instead of failing. The
  loader now gives the empty passphrase outright, which opens no encrypted
  key, and says in the error that the key is encrypted and how to decrypt
  it. Found when a full test run happened to have a pipe for its input and
  one test waited 159 seconds at the prompt; with an empty input, as every
  run before had, the read ends at once and the test passed. The new test
  gives the loader a pipe nobody writes to and requires the refusal at
  once: without the fix it fails every time.
- **A rearmed notice could lose a post: fixed.** A notice that its waiter
  rearms for each next post (`rearm_notice`: the ASGI bridge's streams, the
  hub's subscriptions) rests on two sides that each write one thing and
  read the other's: the waiter makes the notice idle, then reads what the
  posts signal; a poster writes what it signals, then reads the notice's
  state. One of them must see the other's write, and a processor does not
  give that for an ordinary write followed by a read, on x86-64 either: the
  write waits in the store buffer while the read goes ahead. Both could
  read the old values, the poster taking the notice for still posted and
  the waiter the news for not there yet, and the waiter then waited for a
  post that had been made: until the next one, or for ever after the last.
  Measured with a counter as the news, as the test has it: about one burst
  of two posts in a thousand, on sixteen CPUs as on two. `rearm_notice`
  and `post_notice` now each put a full barrier (`fence`) between their
  write and their read, and no post is lost in 400,000. The library's own
  users were not exposed: the hub and the ASGI bridge keep their news
  under a lock taken on both sides, which orders the two by itself, and
  the bridge's requests for the next piece of a body are made only after
  Python has taken the piece before, which the waiter delivered after
  rearming. What could lose a post was a waiter reading an atomic or a
  plain field, as the notice's documentation allowed. Found by the first
  CI run: the existing test hangs only when the lost post is its last,
  which happened in one run in 400 on the two-CPU runner and, at most,
  once in 3,700 here. The new test
  (`test_rearmed_notice_is_told_of_every_burst`) fails every time without
  the barrier.
- **A miscompiling compiler pass: fixed in the toolchain.** Mojo 1.2.0 turns a loop that counts into
  a counted loop that tests first (`raise-for-loops`), without checking
  that the loop means the same afterwards. Three results are silently
  wrong. A `while True:` that does something and then leaves by
  `if tries > 3: break` does that something one time fewer than written
  (four sends for five). An iterator of one's own that stops on `==`, as
  the standard range does, is cut short when its end is below zero or its
  step passes the end. And the `else` clause of a `for` over `range(n)`
  never runs what it does: the search loop that misses appends nothing.
  Three shapes don't build: that exit test inside another `if`; under
  `--sanitize address`, a `while len(xs) > 0:` around `xs.pop(i)` (upstream
  report 10, open since 0.0.1); and a counting loop whose step is a
  constant zero, which crashes the compiler. Upstream report 11 has the
  one cause. Patch 0035 of the patched toolchain makes the pass convert a
  loop only when the conversion is exact, and
  corrects two faults in what later passes did with a counted loop (the
  pass count when the test and the step disagree, and unrolling by a
  factor against an inclusive bound). On the stock release the lint
  reports the three silent shapes (E7, E8 and E9; envelope rules 14 to
  16), and probes p23 to p26 and crasher c16 show each shape on either
  toolchain. Nothing here had any of them: all 131 programs of this
  repository (tests, examples, benchmarks, tools) were compiled with the
  pass as released and as fixed, and both convert the same 30,518 loops;
  and no `for` in the repository has an `else`. Three more patches
  followed the same day. Patch 0036 lets the pass count a loop whatever
  stands on its way out (work that reads the loop's values, a `try`, the
  `else` clause of a `for`): the loops 0035 could only leave alone. Patch
  0037 lets it count a loop whose test is `<=` or `>=` (`while i <= n:`,
  `while i >= 0:`), which neither Mojo 1.2.0 nor upstream's main counts:
  with both, these programs have 32,213 counted loops where the released
  pass makes 30,518, none fewer in any function. Patch 0038 repairs what
  0035 by itself got wrong: a `return` that a counted loop takes on its
  first pass (`if done: return 5` with `done` known) was dropped at `-O1`
  and above, because three later passes mishandle a counted loop that ends
  that way and 0035 made such loops reachable. An independent review found
  it with a differential fuzzer of the compiler's IR, now kept with the
  toolchain. A second review, of 0036 to 0038, found a fourth pass with the
  same fault (a variable set in such a loop could come out with another
  variable's value, or the compiler stopped on an assertion): patch 0039,
  probe p30. It also found that 0037 had the compiler remove an empty
  `while i <= n:` that never ends when `n` is the largest `Int`, as the
  stock compiler already removes `while i < n: i += 2`: patch 0040 removes
  an empty loop only when it is sure to end. No build with patches 1 to 35
  or 1 to 38 only was used for a release. Upstream reworked the raise pass
  after 1.2.0: the nightly of 2026-11-21 has the three silent shapes right
  and still crashes on the zero step.
- **Three faults of the stock optimizer, found by that second review**
  (upstream report 12; the SCCP pass, which follows a function with the
  values it knows). An `if` that leaves under a condition it knows (`if k
  == 0: break`, `k` having started at 0) inside an arm of an `if`/`elif`
  chain, an `except` block, the `else` of a `try` or a `comptime if` makes
  it drop the code after that arm or block as dead: the function gives one
  pass's answer for every input (envelope rule 17, probe p27); so does an
  `if`/`else` there that breaks on one side and continues on the other,
  whatever it tests, in a loop short enough for the optimizer to follow to
  its end. An inlined counted loop whose passes set a variable to one
  value and one of which returns gives that value also when the loop makes
  no pass (rule 18, probe p28). And a variable set just before such a
  `return` fails the build more often than not, each time with a different
  crash or error (rule 19, probe p29). All three are silent or misleading
  on Mojo 1.2.0 at the default optimization level and right at `-O0`; the
  nightly of 2026-11-21 has the first and the third right and still gets
  the loop that makes no pass wrong, in functions that are not inlined
  too. Patches 0041, 0044 and 0042 fix them, and 0043 and 0045 two holes
  beside them. The lint reports the first (E10: both shapes, taking
  for known a local that starts as a literal and is given only literals
  and arithmetic on such locals before the test). Its one report in this
  repository, a brace counter in the schema code that the optimizer does
  not in fact know, now leaves after its chain. All 131 programs of this
  repository were compiled on the patched toolchain before and after the
  fixes and every one comes out the same, so nothing here had them.
- **Upstream's own tests run against the patched toolchain.** The compiler
  source carries its lit suites; 903 of them (the IR tests of every pass,
  the integration programs, the parser's, the documentation generator's)
  now run in the toolchain's validation, with the two reviews' fuzzers (of
  the IR, and of generated Mojo programs at `-O0` against `-O1` and
  `-O3`). Three integration tests expected a marker the toolchain's patch
  0020 had removed and were corrected (patch 0046). The toolchain has 46
  patches and is validated as
  `bootstrap-linux-64-20261122T030535536177Z`; every test of this
  repository passes on it.
- **The patched toolchain's recipe lives in this repository**
  (`toolchain/`, `pixi run toolchain-setup`; `toolchain/README.md`): the 46
  patches, the lock that pins them, the build and freeze steps and every
  check that validates the result. The application gate is this project's
  suite on the frozen build (every test with both seams, every probe and
  crasher, and, new, every test under AddressSanitizer on the patched
  compiler), and the IR scans read this project's servers. A frozen set of
  server sources (an async runtime, TCP, HTTP/1.1 and application layers,
  and the 54 tests of them that run as plain programs) is kept as compiler
  test input (`toolchain/fixtures/server-corpus/`, 161 files): it is
  written in the style only the patched compiler builds. `pixi run
  test-candidate` now uses the toolchain this checkout selected. Validated
  as `bootstrap-linux-64-20261122T064526729514Z`. (Upstream's 903 tests:
  Bazel runs a test again when the compiler or the test changes and keeps
  its result otherwise, and the check now says how many ran; for this
  unchanged compiler all 903 results were the ones from the run that
  followed the last patch.)
- **The patched toolchain installs by unpacking an archive**
  (`pixi run toolchain-pack`, `pixi run toolchain-install`;
  `toolchain/dist.py`, `toolchain/README.md`). Building it takes Bazel, a
  C++ toolchain and most of an hour; using it now takes a 43 MiB
  `tar.xz` and no build. The archive holds the validated compiler, its
  three runtime libraries and its standard library, laid out so that
  `bin/mojo` finds the rest from where it is: unpack it anywhere, move it,
  mount it read-only, link to it. The launcher keeps another Mojo
  installation's settings out (an activated pixi environment sets
  `MODULAR_HOME`), turns telemetry and crash reporting off, since this is
  not Modular's build, and keeps the compiler's cache with the user's other
  caches, so nothing ever writes in the directory. Nothing is rebuilt to
  make the archive. The binaries lose their debug sections, which are four
  fifths of the download, and the packer shows that this changes nothing
  that is used: every segment the system loads has the validated file's
  bytes, with the same program headers and entry point, and every section
  a linker reads is the same in name, place, size and contents (the
  comparison is first shown to refuse four copies with one change each).
  The manifest inside records the check, the recipe, each patch's hash and
  the validated build it came from, and Modular's license and notices go
  with it. The same selection packs to the same bytes.
  `toolchain/dist.lock.json` pins the archive for a platform by SHA-256;
  `toolchain-install` installs only that one, after checking and trying it
  aside; an unpacked toolchain is checked strictly (the listed files, their
  bytes and permissions, and nothing else there); and `pixi run
  test-candidate` uses it on a machine that has built no toolchain of its
  own (`MOJO_HTTP_TOOLCHAIN=` names one elsewhere), failing with the reason
  for any that is not the pinned one. Checked three ways:
  packing and installing build and run programs from an empty environment,
  among them a probe the released compiler gets wrong; the archive was used
  in stock containers of Ubuntu 22.04 and 24.04, Debian 12 and Fedora 45
  with only `gcc` and `xz` added (`toolchain/checks/archive-containers.py`),
  and refused to start, as it must, on Rocky Linux 9, whose libraries are
  older than it needs (glibc 2.35, GCC 12's libstdc++); and this
  repository's whole suite, probes and crashers pass on the unpacked
  archive. linux-64 only so far.
- **CI runs again, sparingly** (`.github/workflows/ci.yml`; it had been
  manual-only since 2026-11-09).
  Every job fetches the pinned toolchain from its release. A push to main
  or a pull request starts one short job: repository hygiene, the lint,
  the generated tables. Once a week, and only when main is not where the
  last weekly run found it: the toolchain's files, the tests, the probes
  and crashers and the FastAPI comparison, and the tests under
  AddressSanitizer. A pull request runs the tests; a run by hand does,
  with AddressSanitizer if asked. The test jobs keep the logs of a failure
  for a week.
- **Conda packages, and the toolchain one command away.** `pixi run
  toolchain-install` downloads the pinned archive of the toolchain when it
  is not on disk: the pin (`toolchain/dist.lock.json`) names the release of
  this repository that holds it, and what comes down is held to the pinned
  SHA-256 like any archive. So a fresh checkout has its compiler in a
  minute, and so has CI. `pixi run package-conda` builds two conda packages
  into `build/conda` and tests each, uploading nothing:
  `mojo-http-toolchain`, the archive's tree unchanged under
  `opt/mojo-http-toolchain` with the command `mojo-patched` (its test holds
  the installed files to the archive's own list), and `mojo-http`, the
  library precompiled by that compiler, in the toolchain's own `lib/mojo`,
  depending on exactly that toolchain, with `mojo-http-lint`. A new project
  needs one line, `pixi add mojo-http`, and then builds with `mojo-patched`
  and no include path; the toolchain can share an environment with
  Modular's release. `pixi run package` is the same library build without
  conda. The toolchain's version is `1.2.0.1`: Mojo's, and a revision that
  goes up with each recipe pinned.
- **The struct-fields build failure has its reduction** (envelope rule 12
  without `raises`): crasher c15, from the generated gRPC handler written
  with its request in the coroutine's frame. The patched toolchain already
  builds it, and the handler written that way serves the Kitchen checks
  there; on the stock release the generator keeps its heap records.
- **`mojo_http.testing.TestClient`:** FastAPI's `TestClient` for any
  application (a `Router`, an `Api`, your own `App`): called from ordinary
  synchronous tests, it runs the application on a server of its own in the
  test process and sends real HTTP/1.1 through it, keeping cookies and
  following redirects.
- **One copy of the client connections' transport.** Redis, PostgreSQL,
  the reverse proxy's upstreams and the HTTP/2 client each had their own
  copy of the code below their protocol (the name lookup, each address
  tried, TLS, reading and writing), most of it word for word: now
  `mojo_http/client/link.mojo`, which each calls and none repeats. No
  change in behaviour; about 300 fewer lines.

## 0.0.3 (2026-11-21)

Fixes from two reviews of 0.0.2: four findings in 0.0.2's own fixes, and
a race between servers on one Unix socket path.

- **A runtime's end** gives every unfinished task a turn to return, however
  many there are (0.0.2 shared 4,096 resumes between them), and a worker
  stops its leftover tasks on its own thread before the thread ends (they
  were stopped later, on the thread that freed the group).
- **Generated protobuf bindings:** a field named like the `oneof` reset
  helper 0.0.2 added (`_reset_<oneof>`) made bindings that don't build. The
  helper takes a free name.
- **`probes/run.sh` and the candidate lane** fail on a probe that doesn't
  build or run, and on a crasher that builds and then fails; the two probes
  the stock compiler doesn't run say so in their files.
- **Unix-domain listeners: a race between servers on one path.** Each
  checked that nobody listened, then removed the socket file and bound: two
  starting at once on a stale file could both "win" (eight at once did in
  344 of 400 rounds), one of them listening where nobody could reach it,
  and a server bound but not yet listening could lose its file to a second.
  The path is now held by an `flock` on `PATH.lock` from before the bind to
  the stop (as PostgreSQL does beside its socket). And a stop removes the
  socket file only if it is still the one it made.

## 0.0.2 (2026-11-20)

Fixes from an independent review of 0.0.1 (nine findings, each with a test
that fails on 0.0.1).

- **A Unix listener no longer removes an ordinary file at its path.** Only a
  socket that refuses a connection (a server that stopped without removing
  it) is replaced; anything else there is an error and is left as it was.
- **A runtime that ends with tasks unfinished stops them first** (a stalled
  run, a failed poll, a host that stopped driving): they are cancelled and
  resumed so that what they hold is destroyed, where their frames were
  freed as they stood. A task has to return when it is cancelled, as at a
  stop.
- **HTTP/2 client:** `h2_pool_close` no longer frees the pool, so a request
  on it afterwards fails with `ERR_CLOSED` as documented, where it could
  read freed memory. `h2_pool_release` lets go of the pool, once for each
  `h2_pool_new` (a change for callers of the low-level client: release what
  you close).
- **The worker's clock (x86-64 Linux, TSC):** two readings more than nine
  minutes apart overflowed the rate's arithmetic; a worker with no rate yet
  took the result, and its timers ran slow until the next look. Readings
  that far apart now give no rate.
- **A group of upstreams** sent every request of a two-member group to the
  same member when requests came one after another. They take turns.
- **Channels:** a receive given up at its deadline, or cancelled, left an
  entry behind until the next send; a task polling a quiet channel grew
  the list by one each time.
- **Generated protobuf bindings:** a message-valued `oneof` member met
  again after another member was set is read on its own, as protobuf's
  readers do, not merged with what it held before.
- **`start_tls` and `start_driven_tls`** free their TLS configurations when
  the start fails (an address in use, a setting refused).
- **The candidate-compiler lane** (`pixi run test-candidate`) ends with
  PASSED, FAILED or SKIPPED; a candidate that can't build was reported as
  skipped with success. A crasher probe that builds is run, and its output
  checked.

## 0.0.1 (2026-11-19)

The first release. It runs on the stock Mojo 1.2.0 release, and is
tested on Apple silicon macOS, and on Linux ARM64 and x86-64.

**Runtime**
- Worker-local executors on native threads.
- Tasks with join, yield and cooperative cancellation.
- Timers and bounded channels.
- Messages between workers (`Hub`): a task subscribes to topics and reads
  its bounded `Mailbox`; `publish`, from any worker or thread, reaches
  every subscriber without waiting. A full mailbox drops its oldest
  message and counts it.
- Nonblocking TCP over kqueue (macOS) and epoll (Linux).
- io_uring for a server's connections on Linux (5.19 or later; epoll
  where it's refused): one system call per turn of a worker's loop instead
  of two per request, with multishot receives, write-behind sends and a
  lingering close for bytes still going. On by default
  (`ServerConfig.io_uring`, `MOJO_HTTP_IO_URING=0` to turn it off). On a
  32-core x86-64 box under HttpArena's driver: baseline +9%, WebSocket
  echo +6 to 9%, pipelined +4%, connection churn (limited-conn) -2%.
  A connection's output (8 KiB or more) is handed to the send queue whole,
  swapped for the queue's empty storage, rather than copied into it:
  json-h2c +6 to 13%. What a turn of a worker's tasks queues for a
  connection goes to the kernel as one send, from one buffer taken at the
  batch's size: a TLS batch, sealed record by record, had gone as its first
  record and then the rest, the rest in a queue that doubled and copied as
  it grew. static-h2 +19% at 1,024 connections and +28% at 256. A turn
  stops for the kernel once a megabyte is queued for sending, so its buffers
  are back in the pool, and still in the cache, for the tasks that follow:
  json-h2c +15% at 4,096 connections in half the memory (759 to 384 MiB)
  and +6 to 8% at 1,024.
- A connection holds buffers only while it has bytes in them, borrowing from a
  per-worker pool by size; its response's when the response starts, so an async
  handler's wait holds none (async at 32,000 connections: 701 to 566 MiB), and its
  input's at the size of what io_uring has received, so a request held in its handler
  keeps about 1 KiB rather than 4 (566 to 455 MiB). Memory per idle connection: HTTP/1.1 15.7 to 4.2 KiB,
  TLS 42 to 9, HTTP/2 72 to 23, over TLS 104 to 29. Under HttpArena's load, baseline
  278 to 132 MiB, json-tls 758 to 303. The io_uring receive ring starts small and
  grows when it runs out. A response's body buffer starts at the size of the worker's
  last one, and its output buffer at the response's own: starting at 256 bytes, each
  was doubled and copied up to size for every response. json-comp +5 to 7% and
  265 to 155 MiB, fortunes 252 to 161 MiB. A connection's record and its I/O source
  are laid out by use, flags together: 1,296 bytes for the two, down to 1,192.
- Copies of more than 16 bytes go to the C library's `memcpy` (`copy_bytes`): the
  standard `unsafe_memcpy` moves 32 bytes a step and then finishes a byte at a time,
  26 trips round a loop for 26 bytes. static-h2 +8 to 10%, json-h2c +2 to 3%,
  pipelined +1%, and 7 to 13% fewer instructions of our own on HTTP/1.1.
- A task's memory is asked for before its turn: the executor looks a few places back
  in its ready queue and prefetches each task's record, its frame and the connection it
  works on, so a worker with thousands of connections doesn't wait out a cache miss at
  every step into a cold one. async (32,000 connections) +6%, WebSocket echo at 16,384
  +3.6%; nothing changes with few connections.
- With a worker for each CPU the process may use, each stays on its own, on Linux
  (`ServerConfig.pin_workers`, on by default). At 1M req/s under HttpArena's driver,
  p99 latency 398 to 140 us.
- A settings file: `ServerConfig.load("mojo-http.toml")`, a line for each field to change
  and the defaults for the rest. A name it doesn't know stops the server starting.
  `docs/DEPLOYING.md` has what's worth changing and what it costs.
- `ServerConfig.date_header`, on by default, for a server behind a proxy that adds its own.
- A lingering send's deadline wakes a quiet worker, and a backlog of QUIC datagrams
  no longer keeps a worker from its other tasks.
- IPv4 and IPv6 (`::` takes both families). The peer's address of
  either family reaches `Request.peer_host`, the access log, the proxy
  trust lists (`fd00::/8`) and the ASGI `client`.
- Unix-domain sockets: a host of `unix:/absolute/path` (`--uds` in the
  launcher), shared by the workers and, through the supervisor, by the
  processes.

**HTTP/1.1**
- Strict request parsing (heads, bodies and chunked framing), with bounded
  heads, bodies and connection counts.
- Request targets in RFC 9112's forms, with ASCII paths and queries:
  anything else percent-encoded, as uvicorn and Node require (HTTP/2's
  `:path` too). An absolute-form target's path is the part after the
  authority, or `/`.
- Field values as bytes: obs-text kept (`Request.header_bytes`; the text
  views are empty unless UTF-8), other control bytes and DEL refused both
  ways; `Response.header_bytes` sends bytes (the ASGI bridge's
  `asgi.header_bytes`).
- Keep-alive, and pipelined responses coalesced into one write.
- Token, path and host bytes classified by one table: with the timer heap compacted in
  place, baseline 6 to 8% fewer instructions a request, +0.9%.
- The request parser takes a third to two fifths fewer instructions (a GET with one
  field: 1,224 to 747 on an M1): its scans are small functions of their own, where
  inlined into the connection's step their counters lived in memory; the head's end is
  found without stopping at each line; a target with no escape is judged as it's
  passed; the framing fields' names, and `Connection`'s one option, are compared a
  word at a time. pipelined +1 to 4%, baseline 11% fewer instructions of our own.
- A large piece of a response (`Response.send` of 2 KiB or more,
  unchunked; a cached file's bytes) goes out from where it is, after the
  head, rather than through a copy: over TLS and io_uring its records are
  sealed straight from the caller's memory.
- `100-continue`, streamed responses, and lingering close.
- Idle, request, write, body-idle and body-deadline timeouts.

**HTTP/2**
- ALPN `h2` and cleartext prior knowledge.
- The extended CONNECT (RFC 8441), offered in every connection's SETTINGS,
  for WebSockets.
- HPACK with response fields indexed in the dynamic table.
- Flow control and streamed responses.
- A connection's stream slots start at 16 and double as streams open, and a read asks
  for what io_uring has received: json-h2c's memory -13 to -25%.
- Abuse limits and a GOAWAY drain.
- h2spec: 146 of 146 cases over TLS.
- Response trailers (`Response.trailer`), on HTTP/2 and HTTP/3 and in
  HTTP/1.1's last chunk.

**HTTP/3 and QUIC**
- QUIC (RFC 9000, 9001, 9002) in Mojo on AWS-LC's primitives: packet
  protection, the TLS 1.3 handshake without records, loss recovery and
  NewReno, flow control, a UDP socket and endpoint per worker.
- A client that moves keeps its connection (RFC 9000 9), whether a NAT rebound it or it
  chose to: path validation, an amplification limit on the new address, and going back
  to the last one proven. Several workers share a port and the kernel still finds the
  right one, routing each packet by its connection ID (a small classic BPF program, no
  privileges). Also Version Negotiation, several connection IDs a connection (the client's
  and ours), and stateless reset.
- ECN (RFC 9000 13.4), on Linux: marks counted and reported, ours sent ECT(0) once they're
  shown to get through, and reports of CE treated as congestion.
- QUIC v2 (RFC 9369), chosen for a client that would rather have it than v1 (RFC 9368:
  the order of its versions).
- HTTP/3 (RFC 9114) with QPACK (RFC 9204, no dynamic table) for the same
  `App`s: synchronous and async handlers, streamed bodies both ways,
  `Static` and `Compress`. `ServerConfig.h3` with `start_tls` (off by
  default).
- The extended CONNECT (RFC 9220) for WebSockets, as over HTTP/2.
- A graceful drain (GOAWAY, H3_REQUEST_REJECTED for streams after it),
  key updates both ways, and Alt-Svc on each TCP connection's first
  response.
- Address validation (`ServerConfig.h3_retry`, off by default): a
  stateless Retry before a new client's handshake, and NEW_TOKEN tokens
  that let a returning client skip it.
- Path MTU discovery: datagrams start at 1350 bytes and grow to 1472
  (1452 over IPv6) once a probe gets through, by a binary search where
  the path carries less.
- Files sent without copies: a cached file's bytes are referenced from
  the send buffers until acknowledged; an uncached file is read straight
  into the stream. No allocation a request in steady state.
- Checked against aioquic (`pixi run quic-check`, plain and under ASAN);
  the packet protection against RFC 9001's sample packets byte for byte;
  datagrams and HTTP/3 streams fuzzed against an ASAN server
  (`pixi run net-fuzz`), which found a worker crash on a QPACK failure,
  fixed.
- QPACK's static table indexed by name length and name: baseline-h3 23% fewer
  instructions a request.
- A connection's streams found through a list of their IDs, retired in one pass, and
  looked through for MAX_STREAM_DATA and RESET_STREAM only when one is owed:
  baseline-h3 +4 to 5%, static-h3 +6 to 10%, 16 to 18% fewer instructions a request.
- Run through the QUIC Interop Runner against quic-go, ngtcp2, quiche, neqo,
  picoquic and aioquic, which found three faults, fixed: a timeout probe during the
  handshake was a PING where the lost flight should go again (handshakes under 30%
  loss outlasted quic-go's five seconds); 1-RTT packets were read and acknowledged
  before the client's Finished, so a client whose Finished was lost could take the
  handshake as confirmed and never send it again (RFC 9001 5.7, 4.1.2); and v2 was
  chosen for clients that list v1 first. Under heavy loss a handshake also recovers
  sooner: a probe carries the flight in two datagrams, and a client's packet that shows
  it is still waiting brings the flight again at once, twice at most (RFC 9002 6.2.3,
  6.2.4); and a probe after the handshake carries the stream data still unacknowledged
  (the oldest two packets'), not a PING alone, so a lost response goes again at each
  timeout. 1-RTT packets that come before the client's Finished are kept, unread and
  unacknowledged, and read once it comes.
- A request its client cancels with STOP_SENDING (one already sent whole)
  stops its async handler, as a reset of the client's side does.
- gRPC over HTTP/3 (deadlines, streams both ways, cancellation) and
  WebSockets through the reverse proxy from an HTTP/3 client are checked
  with aioquic (`pixi run h3-grpc-ws-check`).

**gRPC**
- Unary calls over HTTP/2 (`mojo_http.grpc`): `GrpcCall` on a route per
  method, `grpc-status` in the trailers, Trailers-Only errors, and
  Protocol Buffers' wire format (`ProtoReader`, `ProtoWriter`) without
  generated code. Checked with grpcio over h2c and TLS.
- Streaming calls (`GrpcStream`: server, client and bidirectional),
  `grpc-timeout` deadlines, compressed requests (gzip, deflate) and
  replies (as the request came, or as the handler asks).
- A call's deadline is kept by the server: when it passes, an async
  handler's call is answered DEADLINE_EXCEEDED there and then and its
  task cancelled; until then the request's context carries the deadline.
- Bindings from a `.proto` file (`tools/proto_to_mojo.py`, proto3): a
  struct per message with every kind of field (presence, `oneof`, maps,
  packed fields, unknown fields kept), and a trait per service whose
  methods the generated handlers call. Checked against the Python that
  protoc generates from the same file.
- A client (`GrpcChannel`): unary calls and streams either way or both,
  metadata, deadlines sent and kept, statuses as failures, a dropped
  call cancelled, messages gzip- or deflate-coded either way. The generator makes a service's client too (unary
  methods typed by its messages). Checked against this server and
  grpcio's.
- A reply's HEADERS carry the status, the date and the content type; no
  content-length (a response with trailers ends where its stream does, on
  HTTP/2 and HTTP/3), and `grpc-accept-encoding` only for a client whose
  request mentions a coding, as gRPC's own clients' do. A load generator's
  cores are the limit on unary calls, and each field is something it parses:
  unary-grpc +1 to 2.5%, over TLS +2.5 to 3.6% under HttpArena's h2load.

**PostgreSQL**
- A client in Mojo (`mojo_http.pg`): protocol 3.0, trust, cleartext, md5
  and SCRAM-SHA-256 authentication, statements prepared once per
  connection, queries pipelined over worker-local pools, deadlines and
  cancellation. Checked against postgres:18 (`pixi run pg-check`).
- Transactions of several statements (`Batch`, `Postgres.transaction`),
  pipelined under one Sync: all commit, or none.
- LISTEN/NOTIFY: `listen` (a `Listener` with its own connection, awaited
  notification by notification, listening again after a lost connection)
  and `notify`.
- TLS as libpq's `sslmode`, client certificates included.
- Interactive transactions (`Postgres.begin`, `Transaction`): a connection
  set aside from BEGIN to COMMIT or ROLLBACK, so a statement can depend on
  what an earlier one returned; rolled back when dropped, cancelled or
  left by its client, with the connection given back to the pool.

**Redis**
- A client in Mojo (`mojo_http.redis`): RESP2, AUTH and SELECT, commands
  pipelined over worker-local pools, fire-and-forget `send`, deadlines,
  TLS (`rediss://`). Checked against redis:7 (`pixi run redis-check`).
- Pub/sub: `subscribe`, `psubscribe` (a `Subscription` with its own
  connection, awaited message by message, subscribing again after a lost
  connection) and `publish`.
- Transactions: `redis.multi()`, `add`, and `exec`, which sends `MULTI`,
  the commands and `EXEC` as one piece; `watch` for optimistic locking, on
  a connection set aside for the transaction, with `ERR_REDIS_CHANGED`
  when a watched key changed and nothing ran.
- `mojo_http.cache.MemoryCache`: a process-wide cache with a time to
  live, shared by every worker.

**Templates**
- `mojo_http.template`: HTML rendered on the server from templates in
  Vue's syntax (`{{ }}`, `v-if`, `v-for`, `:attr`, `v-html`, `v-text`,
  `v-pre`), over a Mojo struct read by reflection. Every name is checked
  when the template loads, with its line and column; rendering runs over
  the data in place, escaping by default ([guide](docs/TEMPLATES.md)).
  `TextRef` fields write text the data doesn't own (a database row's, in
  its result), with no `String` made and freed per value: HttpArena's
  fortunes +41% on the 32-core box.

**Reverse proxy**
- `Upstream`: requests forwarded from a handler to an HTTP/1.1 server over
  worker-local pools of pipelined connections, hop-by-hop fields dropped,
  `X-Forwarded-*` added, idempotent requests retried once on a lost
  connection, 502 and 504; `https://` upstreams over TLS.
- `Upstreams`: a group of upstreams, each request to the least busy one
  that's up, the next if it can't be reached (down for 5 s).
- A client that goes away while its request is with the upstream closes
  that connection, when the request has it to itself, so the upstream's
  handler is told (a transaction it holds open is rolled back).
- Bodies passed on as they come: a response longer than `stream_over_bytes`
  (1 MiB), an event stream, or a body with no length that pauses part
  way goes to the client a piece at a time; so does a request body that
  is long or has no length, to the upstream. Only the piece in hand is
  held, the slower side sets the pace, and either side leaving ends the
  other. Short bodies still go whole, over the pipelined pool.
- WebSockets through it, by their messages, so a client's over HTTP/1.1,
  HTTP/2 or HTTP/3 reaches an HTTP/1.1 upstream alike: the subprotocol
  the upstream chose, closes crossing with their code and reason, either
  side's vanishing closing the other. The Autobahn testsuite passes
  through it.
- HTTP/2 upstreams (`Upstream(url, http2=True)`), and so gRPC through the
  proxy: each request is a stream to the upstream, its body going up
  while its response comes back, neither waiting for the other, and the
  response's trailers passed on as trailers. Unary and streaming calls,
  metadata, deadlines and cancellations pass as they are; a client that
  leaves resets its stream. The response's head is due by the deadline
  given, or 30 s after the request's body has gone, and a response with
  nothing to say is waited for while its request is still going up.
  Checked with grpcio's client against this
  project's gRPC server and grpcio's own (`pixi run grpc-proxy-check`).

**HTTP/2, client side**
- `mojo_http.client.h2`: connections to an origin that each carry many
  requests (prior knowledge in cleartext, ALPN `h2` over TLS), a stream's
  request body and response used from two tasks at once, flow control
  both ways, trailers, resets and GOAWAY. The transport for the proxy's
  HTTP/2 upstreams.

**TLS 1.3**
- The protocol is written in Mojo; cryptographic primitives come from
  AWS-LC's `libcrypto`.
- Key exchange: X25519MLKEM768, X25519 and P-256.
- ECDSA and RSA certificates, ALPN, session tickets and resumption.
- Client certificates (mutual TLS): `start_tls`'s `client_auth`
  (`ClientAuth.required(ca_pem)` or `.optional(ca_pem)`), over HTTP/1.1,
  HTTP/2 and HTTP/3, with the RFC's alerts; handlers read the identity
  with `Request.client_certificate()` (subject, issuer, SAN DNS names,
  emails and URIs, SHA-256 fingerprint, DER). Tickets carry it, and a
  ticket without one doesn't resume where certificates are required.
- Certificate reload without a restart: `HttpServer.reload_tls(cert_pem,
  key_pem)`, for new handshakes (HTTP/3's too); open connections keep
  theirs, a mismatched pair is refused.
- The outbound client presents a client certificate when a server asks
  (`ClientTlsConfig`'s `cert_file` and `key_file`; PostgreSQL's
  `sslcert`/`sslkey`, Redis's `cert_file`/`key_file`, an upstream's).
- Over io_uring, records are sealed straight into the connection's send
  queue (AWS-LC's `seal_scatter`, the content type sealed from its own
  byte) instead of in a buffer of their own and then copied: static files
  over HTTP/1.1 and TLS +7.5% on the 32-core box. A cached file's bytes
  are sealed from the cache itself, with the frame headers (HTTP/2) or the
  head (HTTP/1.1) before them in the same record, in one pass (a streaming
  AEAD context, `seal_gather`): static-h2 +13 to 16%.
- Checked with tlsfuzzer, BoringSSL's BoGo runner and independent clients;
  client certificates and reload with `pixi run mtls-check` (OpenSSL,
  Python's ssl, curl, aioquic).

**WebSockets**
- RFC 6455 over HTTP/1.1, in cleartext and over TLS.
- Over HTTP/2 (RFC 8441) and HTTP/3 (RFC 9220), with the same handlers:
  the extended CONNECT reaches the application as the GET it stands for
  (`is_websocket()` true), `accept` answers 200, and the frames travel in
  DATA under the streams' flow control. Closing ends the stream
  (END_STREAM or FIN after the close frames); an HTTP/2 stream whose
  client doesn't close within 2 s is reset with CANCEL. A 2xx answered
  without `accept`, and a `:protocol` other than websocket, get a 501.
  Checked with hyper-h2 (25 checks per lane), Node's nghttp2 client and
  aioquic, and through the ASGI bridge (HTTP/2).
- Accept or refuse from any async handler.
- The core handles fragments, UTF-8, pings and close codes, and closes open
  WebSockets with 1001 during a graceful shutdown.
- Limits: message size, 4096 fragments, and a time limit per message
  (`ws_message_timeout_ms`). Subprotocol offers are validated, and handlers
  can send pings.
- Unmasking eight bytes at a time: 9 us less per 16 KiB message
  received (bench/README.md).
- `WebSocket.check()` (the handshake's verdict before accepting),
  `offered()` (the subprotocols offered) and `end_code()` (how it ended,
  the core's own close codes included).
- permessage-deflate (RFC 7692), off by default (`ServerConfig.ws_deflate`;
  the ASGI launcher's `--ws-per-message-deflate`). Offers are negotiated as
  7.1 says, the client's window is kept between messages, and the
  server's messages are each coded on its own, within the window the
  client asked for. A compressed message is held to `ws_max_message` once
  decoded, the decoder stopping there. Checked with zlib, the `websockets`
  library and the Autobahn testsuite.

**Applications**
- `examples/forms`: a whole application, and its checks (`pixi run
  app-check`). A form builder's backend on PostgreSQL behind the reverse
  proxy: submissions as interactive transactions, validation and response
  models, a WebSocket feed across workers, a summary streamed from another
  service, gRPC from generated bindings. It is checked as one, with
  PostgreSQL restarted under it, clients leaving mid-request, deadlines,
  fifty submissions at once to a form that takes ten, and a graceful stop.
- An `App` interface bound at compile time, with synchronous handlers and
  async handlers. Async handlers await, stream, and read bodies as they
  arrive.
- `Router` (path parameters, a rest segment, 405 with `Allow`). It remembers what the
  last eight methods and paths it saw matched, so GET and POST on one path don't send
  each other back to the scan; with the target's `?` found once a request, baseline's
  instructions in our code went down 11% a request. A remembered path's parameters
  (up to two) are taken from the places they were in last time, without walking the
  route's pattern again.
- `Response.text(Int)`: a number's digits as the body, written straight in.
- `Compress` codes at level 2 unless told otherwise: on JSON about a fifth smaller than
  level 1 and at most a quarter slower. WebSocket messages stay at level 1.
- `Compress`: responses gzip-coded for clients that accept it, on
  HTTP/1.1 and HTTP/2, with `Vary` and weakened ETags: buffered ones
  whole, streamed ones a send at a time, each flushed as it goes. The coder,
  `mojo_http.compress` (deflate, gzip, CRC-32, inflate), is in Mojo and
  faster than zlib at every level, with output as small or smaller.
  Each body's Huffman codes are made from its own bytes. Keeping a worker's last
  codes for the next body, as levels 1 to 3 had done since 6913977, showed one
  response's reader which bytes an earlier response held. Building codes is
  faster instead: 2.85 to 1.77 us on a JSON body of a few KB (M1), with the
  same output; so is writing a block's symbols (no branch on when the bit
  writer flushes, a match's code and extra bits in one write) and the lazy
  step's second search: 8.3 to 7.5 us a body, the same bytes.
- Generation-checked request handles, and a per-request `Context`.
- `Static` file serving: conditional requests, single ranges, safe paths.
  Any `If-Range` gets the whole file, since none of its validators is
  strong. Each worker caches the files it serves (32 MiB, 1 MiB a file, by
  default) and checks the file on every request, so a changed or
  replaced file is served on the next response: by `stat`, or on Linux,
  while no inotify event has come from a directory on its path, by one
  read of the watch (network and FUSE filesystems are `stat`ed). On the
  32-core box, static-h2 +19 to 29%, static-tls +10 to 11%. `precompressed=True`
  sends a file's `.br` or `.gz` twin to a client that takes it. Cached
  files go out through `Response.send_shared` (HTTP/2 copies each DATA
  frame from the cached copy, which the stream holds a reference to);
  larger ones through `Response.send_file` (on HTTP/2 the connection reads
  each DATA frame straight from the file into its output, no buffer per
  stream; on HTTP/1.1 the file is read into the output 64 KB at a time).
- `AccessLog`, server statistics, a per-request response hook. The log
  leads with the client. The hook runs once the response is written (over
  HTTP/2, once the connection has written its last frame), so a write that
  fails shows as incomplete. A pipelined HTTP/1.1 response coalesced with
  the next one's is the exception: its hook runs when it's handed over,
  unless the request calls `request_ends_after_write` (dependency cleanup
  does).
- The client's address (`Request.peer_ip`, `peer_port`), from accept, and
  `ProxyHeaders`: the client and scheme a trusted proxy forwarded
  (`X-Forwarded-For`, `X-Forwarded-Proto`).
- On Linux, one SO_REUSEPORT listening socket per worker, so the kernel
  spreads new connections between the workers.
- A connection cap, and graceful shutdown with a fixed deadline. `serve`
  drains on SIGTERM or SIGINT (`HttpServer.wait_for_signal` for your own
  main); a second signal stops at once.
- The portable `http_app` interface ([contract](docs/APP-CONTRACT.md)).

**The API layer** (`mojo_http.api`, [guide](docs/API.md))
- FastAPI's shape in pure Mojo: endpoints are structs whose fields are
  their inputs (`Path`, `Query`, `Header`, `Cookie`, `Form`, `File`,
  `Body`, `Depends`, `State`).
- Defaults and constraints on inputs, as their parameters
  (`Query[Int, default="10", ge=1, le=100]`), and on a model's fields
  (`Field[Float64, gt=0]`, `Field[List[String], default="[]"]`), with
  Pydantic's errors; urlencoded and multipart forms; file uploads
  (`File[UploadFile]`, lists, bytes), streamed and spooled to disk past
  1 MiB as Starlette's are, with its limits and an `Api.max_upload`;
  enums, as an Enum class (`Enum["Color", "red", ...]`,
  `IntEnum["Priority", 1, 2]`) or a Literal
  (`OneOf["s", "m"]`, `IntOneOf[1, 2]`); objects of string keys (`Map[T]`);
  dates, datetimes and UUIDs (`Date`, `DateTime`, `UUID`), read as
  Pydantic reads them, Unix timestamps included, and checked against 394
  of its answers; cookies as Starlette parses them. A second suite of 87
  requests checks them against FastAPI.
- Dependencies with inputs, as FastAPI's dependency functions and class
  dependencies:
  - **The kinds:** `Inputs` (the struct itself, filled), `Resolver` (its
    `resolve()`) and `AsyncResolver`. Their fields are inputs, and they
    nest.
  - **Resolution:** depth-first, before the route's own inputs, each at
    most once per request.
  - **Errors:** in FastAPI's order (a dependency's first, then the
    route's by source); a raise wins over the 422.
  - **The document:** their parameters and form fields are in it.
  - **Checked:** a third `api-check` suite of 22 requests, against
    FastAPI. `HTTPException` takes `headers=`.
- Security, as `fastapi.security`:
  - **Schemes:** `OAuth2PasswordBearer` and
    `OAuth2AuthorizationCodeBearer` (with `Scope` declarations),
    `OpenIdConnect`, `HTTPBearer`, `HTTPBasic`, `APIKeyHeader`,
    `APIKeyQuery` and `APIKeyCookie`, each with FastAPI's 401s and
    `auto_error=False`. `/docs/oauth2-redirect` serves Swagger UI's
    OAuth2 redirect page (`swagger_ui_oauth2_redirect_url`).
  - **The token forms:** `OAuth2PasswordRequestForm` and its `Strict`
    variant.
  - **Scopes:** `Security[T, scopes…]` and `SecurityScopes`.
  - **The document:** `securitySchemes`, and each route's `security`
    (required schemes ANDed). `comptime anonymous = True` lets a route
    take callers without credentials.
  - **Inputs** take `pattern=` (a literal for now), and form fields
    `format=`.
  - **Checked:** a fourth `api-check` suite of 54 requests, against
    FastAPI. A fuzz target compares the Basic credentials' base64 with
    Python's.
- `AsyncRoute` and `AsyncDependency`: `__async def handle(self) raises ->
  Out` and `__async def resolve(req) raises -> Self`. On the stock compiler
  each runs as a task of its own, joined with `join_linked`, which passes a
  departed client's cancellation on. Dependencies of both kinds resolve in
  field order.
- JSON encoding and Pydantic-style lax decoding by compile-time
  reflection, with FastAPI's 422 errors (types, messages, locations, field
  order) and `HTTPException`. Floats are written as Python's `repr`
  writes them, also where Mojo 1.2's own formatting writes another
  double's digits or a tie's odd digit
  ([upstream report 06](docs/upstream-reports/06-float-written-reads-back-as-another-double/README.md)).
  A string is checked for escapes eight bytes at a time and copied whole; one of
  fewer than eight, as two loads that overlap, with no loop. An integer of up to
  four digits is written where it's asked for, with one division at most.
  A model's plain fields (short strings, integers, Bools) are written inside the
  model's own function, with no call a field: a quarter fewer instructions for a
  response of fifty items; json-h2c +5 to 9%, json-comp +3 to 4%.
- An OpenAPI 3.1 document in FastAPI's form, and Swagger UI at `/docs`.
- `api-check`: 42 requests whose answers match FastAPI 0.162.0's, the
  document included, but for three deliberate differences.
- `Router.method_not_allowed`, for a custom 405.
- `tools/openapi_to_mojo.py`: a server generated from an OpenAPI document
  or a FastAPI application. For the test application, the generated
  server publishes FastAPI's document exactly.
- Times of day and durations (`Time`, `TimeDelta`), read and written as
  Pydantic's `time` and `timedelta` and checked against 524 of its
  answers; a list's `min_length` and `max_length`, in a model and in a
  query, with its `too_short` and `too_long`; and a response model
  narrower than what an endpoint returns (`comptime ResponseModel`,
  FastAPI's `response_model`): the reply and the document have its fields
  only, nested models and lists of them included. A query input that is an
  `Optional` list takes every value of its name. A suite of 42 cases
  against FastAPI's own answers (`tests/api/fastapi_models_app.py`).

**Patterns** (`pattern=` on inputs and on a model's `Field`, [guide](docs/API.md))
- **Pydantic's regular expressions:** Rust's `regex` crate as
  pydantic-core bundles it. That means search semantics, Unicode classes,
  properties and scripts, class set operations, flags, and the special
  word boundaries; the patterns Pydantic refuses are refused when the
  route is added.
- **The engine** is Mojo (mojo_http/api/regex.mojo): regex-syntax's
  grammar, a lazy DFA, and an NFA simulation it falls back on. Linear
  time; each pattern compiled once per process.
- **Checked** against Pydantic by a shared corpus generated from it, with
  Unicode tables taken from the crate it bundles (tests/regex, 8,831
  rows), by a fuzz target (45,000 random patterns), and by the inputs
  suite against FastAPI.

**Dependency cleanup** (FastAPI's dependencies with `yield`, [guide](docs/API.md))
- **`Cleanup` and `AsyncCleanup`:** a dependency of any kind gets its
  value back after the request, with an `Ending` (failed, cancelled,
  status, message, committed).
- **Scopes:** a request-scope cleanup (the default) runs after the
  response, even when the client has left. `Depends[T, scope="function"]`
  runs before it.
- **Failing requests:** every cleanup runs before the error response, and
  each may replace it, as in FastAPI. A function-scope cleanup that raises
  turns a success into its error. Past the phase's deadline nothing
  replaces it: a cleanup raising then abandons the response
  (`Response.abort`: the connection closes, or the HTTP/2 stream is
  reset).
- **Order:** reverse order of setup, once per resolved dependency. The
  scope is part of the cache key. A request-scope cleanup over a
  function-scope one is refused when the route is added.
- **Async cleanups** wait on a `CleanupContext`: sleeping, and outbound
  calls, capped by the phase's deadline (`Api.cleanup_timeout_ms`, 10 s)
  and a shutdown's grace period. A graceful shutdown waits for cleanups
  still running.
- **Checked** against FastAPI by a fifth `api-check` suite (29 requests,
  each followed by the log of what the cleanups saw), and by
  tests/api/test_cleanup.mojo (HTTP/2 resets, departures, deadlines,
  shutdown).
- **Mojo 1.2:** an async cleanup takes `ref value`: a compiler bug
  (crasher c13) breaks a plain borrowed value of a
  register-passable type.

**App- and router-wide dependencies** ([guide](docs/API.md))
- **The calls:** `Api.depends[Depends[T]]()`, `ApiRouter(prefix=, tags=)`
  with its own `depends`, and `Api.include[*Uses](router, prefix=, tags=)`.
  These are FastAPI's `dependencies=` on the app, a router and an
  inclusion, and `include_router`.
- **The rule:** a route gets what was registered before it. The run order
  is app's, inclusion's, router's, then the route's own. A shared value
  resolves once, and their errors come first.
- **The document:** the route's own parameters first, then theirs.
  Prefixes and tags are concatenated. An async one serves the route async,
  and overrides reach them.
- **Their bodies and forms:** a body in one joins the route's plan
  (embedding included), and a form in one is read. Each route keeps its
  plan, worked out when it's added and again at start with the overrides.
- **Checked** against FastAPI by an eighth `api-check` suite (13
  requests), and by tests/api/test_app_deps.mojo.

**Bodies in dependencies** ([guide](docs/API.md))
- **A dependency may have a JSON `Body` input.** With several in a route's
  tree, or `Body[T, embed=True]`, the body is an object with a member per
  input, as FastAPI embeds them. The members are checked at
  `["body", name]`, and documented as `Body_<operation id>`. The "one body
  per route" limit is gone.
- **The document, as FastAPI writes it:**
  - an optional model's field is untitled;
  - a body alone is titled after its input;
  - a request body says `required` only when it is (forms too).
- **Malformed JSON is checked first,** before any dependency, as FastAPI
  parses the body first: its error is the 422's only one.
- **Checked** against FastAPI by a seventh `api-check` suite (31
  requests, one recorded difference).

**Dependency overrides** (FastAPI's `app.dependency_overrides`, [guide](docs/API.md))
- **`Api.override[T, U]()` and `clear_overrides()`:** every use of T
  resolves U, which may be any dependency kind with T's `Out`. That covers
  `Depends`, `Security`, nested uses and uses inside other replacements.
  U resolves once per request, cached under T's key; its inputs are read
  under their own locations, and its cleanup runs. One lookup per use: a
  replacement isn't replaced again.
- **The effective graph** decides scope sensitivity, the body's plan and
  forms. It is checked when the Api starts (cycles, lifetimes, path
  inputs, a form beside a body), and a route that now waits, or reads a
  form, is served async. The document describes the originals.
- **Checked** against FastAPI by a sixth `api-check` suite (12 requests,
  with three recorded differences), and by tests/api/test_overrides.mojo.

**Outbound HTTP** (`http_client`, `http_app.outbound`, [guide](docs/OUTBOUND.md))
- **The surface:** `Client`, `ClientTlsConfig`, `Request`, `Response` and
  `TaskOutcome`, with a borrowed request and an `Int` deadline.
- **HTTP/1.1** to absolute URLs, with name lookups on a thread of their
  own.
- **A worker-local pool:** 16 connections, 2 idle per origin, 30 s idle;
  dead ones are dropped before reuse.
- **Responses:** length, chunked and until-close framing, interim
  responses skipped, obsolete folds unfolded (RFC 9112 5.2) in fields and
  trailers, CRLF line endings only.
- **HTTPS:** a TLS 1.3 client written in Mojo. The certificate is always
  verified (chain, dates, purpose, DNS or IP name). It has X25519,
  AES-128-GCM or ChaCha20-Poly1305, ECDSA or RSA-PSS signatures, KeyUpdate,
  and close_notify required for the end of the data. Pooled connections
  keep their sessions.
- **Bodies in pieces:** `open` returns once a response's head is in, and
  `next` gives its body a read's worth at a time, reading the socket only
  when asked: a reader that stops stops the sender (a 256 MiB response
  holds 32 KiB here), and `max_body` doesn't apply. A stream dropped
  early closes its connection; one read to its end is pooled. `send`
  writes a request's body piece by piece (chunked). `ServerEvents` reads
  server-sent events from a stream as a browser's `EventSource` does.
- **Redirects when asked:** `fetch` follows 301, 302, 303, 307 and 308
  as browsers do (the method and body kept or dropped by status), with a
  count and one deadline for all of it. Another origin isn't given
  `Authorization` or `Cookie`, and `https` is never left for `http`.
- **A WebSocket client** (`connect_websocket`, RFC 6455) on the same
  transport: `ws://` and `wss://`, subprotocols, whole messages with a
  size bound, pings answered, both closing handshakes, one task sending
  while another receives. The Autobahn testsuite's fuzzing server: 301
  cases, none failed.
- **Deadlines and cancellation;** nothing that failed on a reused
  connection is sent again. A context cancelled already fails a call at
  once. A dependency cleanup's context caps the call's deadline by its
  phase's.
- **Checked** against h11 by a fuzz target, and by a wire harness against
  Python ssl and OpenSSL servers (118 cases, and two public sites).
- **The runtime gains `wait_notice_until`,** a cross-thread wait with a
  deadline.

**The ASGI bridge** (`mojo_http.asgi`, [guide](docs/ASGI.md))
- Serves a Python ASGI application (HTTP and lifespan protocols) from
  mojo-http's workers: the application runs in CPython on the main thread,
  and the workers never touch Python.
- `asgi-check`: FastAPI itself, served this way, answers all 42 API checks
  exactly as on uvicorn; a raw ASGI application covers the scope, bodies,
  server-owned fields, failures and keep-alive.
- Inline mode (the default): mojo-http's worker runs on Python's thread,
  driven from the event loop, with no thread handoff per request: 16.3k
  FastAPI requests a second on one core, against 12.1k for uvicorn.
- Free-threaded CPython: one event loop per worker. `processes=N`: one
  server process per core, sharing the port (`ServerConfig.reuse_port`).
- The `mojo-http` launcher (`python/`): `mojo-http main:app --workers 4`
  from the application's own environment, as uvicorn is run. The server
  becomes that interpreter: its `sys.executable`, `sys.path` and `.pth`
  files.
- The GIL check: on a free-threaded CPython, the server names the modules
  that turned the GIL back on, once the application is imported and once
  it has started; `--require-free-threaded` refuses to serve.
- A failed lifespan startup stops the server; so does a server process
  that exits before it serves, under the supervisor, which stops the
  others. One that exits once it serves (a crash) is replaced, as in
  uvicorn.
- Request semantics, from a review:
  `receive()` after the body waits per request, so a cancelled one (a
  timeout, Starlette's disconnect listener) affects no other, and returns
  `http.disconnect` once the response is complete or the request is
  cancelled (an HTTP/2 reset, a timeout, the stop). One lifespan per event
  loop, its state for that loop's requests. The application's
  Content-Length is checked (HEAD carries it); a response the application
  didn't finish is abandoned, not sent; UTF-8 paths decode as UTF-8; over
  HTTP/2 the Host from `:authority` comes first.
- ASGI streaming: request bodies over 64 KiB, or of unknown length, come
  in pieces as the application asks (a reader task per request, so the
  client is read no faster); responses with `more_body` go out piece by
  piece, `send()` waiting once 64 KiB isn't written yet; `send()` raises
  an `OSError` once the client has gone, and the scope says ASGI spec
  2.4. A declared length past `max_body` is a 413 before the application;
  a streamed one at the point it passes. `Request.body_complete`, and
  `rearm_notice` for a notice that signals many times.
- A client that leaves while an async handler works is noticed: once
  the request has arrived, a FIN or a reset cancels the handler, over
  HTTP/1.1 (cleartext and TLS) and HTTP/2, so `Context.cancelled()` and
  ASGI's `receive()` (`http.disconnect`) see it. Over TLS a close_notify
  alone counts. An earlier pipelined request is still answered; a client
  that half-closes and waits isn't. Contract case A22 covers it.
- `--loop auto|asyncio|uvloop`, as uvicorn's. HTTP/2 split cookies
  checked against the cases in `tests/compat`. A router's `Allow` lists
  HEAD where there is GET.
- The ASGI checkers report pass, fail, unsupported or not_run (`--json`),
  run over any transport, and assume no buffering
  (`tests/asgi/README.md`).
- `http_app.api`: the typed API under the portable name, and
  `examples/portable_api.mojo`, written against it.
- HTTPS (`--ssl-certfile`, `--ssl-keyfile`), HTTP/2 on by default,
  `--root-path`, proxy headers as in uvicorn (`--forwarded-allow-ips`),
  `--access-log`, and `--max-body` (1 MiB by default; uvicorn has no
  limit, so large uploads need it raised). The scope's `client` is
  filled in, and `scheme` is "https" over TLS.
- ASGI WebSockets, over HTTP/1.1 and TLS: the protocol is mojo-http's
  own (the handshake checked before the application, framing, pings,
  limits, the closing handshake), the application's accept, messages and
  close carried out in order, with a message read ahead and `send()`
  bounded as for HTTP. A close before the accept is a 403, a failure a
  500; `websocket.disconnect` carries the close code and reason, and the
  scope says spec 2.5. Checked by 20 `websocket.*` cases, with FastAPI
  by hand.
- `Notice` and `remote_wake`: a task can be woken from any thread
  (the runtime's cross-thread wake). Driven executors
  (`HttpServer.start_driven`) for a host event loop.

**Deployment**
- A Dockerfile building a small image (the binary and the libraries it
  loads, as `nobody`), a systemd example, and graceful stops on SIGTERM
  ([deploying](docs/DEPLOYING.md)).

**Tooling**
- Conformance lanes: `h2-check`, `tlsfuzzer`, `bogo`, `tls-interop`,
  `ws-check`.
- `fuzz`: differential fuzzing of the API layer's parsers (multipart,
  dates and UUIDs, numbers, floats written, JSON bodies) against
  Starlette, Pydantic and FastAPI ([tests/fuzz](tests/fuzz/README.md)).
- AddressSanitizer lanes, and a mixed-traffic soak.
- IR scans that guard against two known compiler bugs.
- Compiler-behaviour probes, and a lint for what the stock compiler gets
  wrong without an error (six shapes: an `await` in a `for`, an awaited
  helper that isn't inlined, two values carried out of a suspending
  loop, an address taken at a value's last use, a loop's condition on a
  field of what its body replaces). It runs on an application's sources
  too: `mojo-http-lint`, in the conda package.
- `package`: the packages as precompiled `.mojoc` files with a manifest,
  checked by building two examples against them alone; `package-conda`: the
  conda package `mojo-http` (rattler-build, `recipe/`), tested the same way
  in a fresh environment; `package-wheel`: the `mojo-http-asgi` wheel with
  the server and its libraries inside, run from a fresh venv.
- `compress-check`: the compressor against Python's zlib, both ways, with
  sizes and speeds.

**Known limits**
- No brotli, and no compression of files as they are sent (`Static`
  serves precompressed ones).
- HTTP/2: no server push, no h2c upgrade (prior knowledge only). HTTP/3:
  no QPACK dynamic table, not in the ASGI bridge. No CONNECT tunnels.
- TLS 1.3 only; no OCSP stapling, ECH or 0-RTT.
- gRPC: no reflection; the client doesn't retry, or balance over several
  addresses.
- The reverse proxy: no active health checks or weights, no request
  trailers, no upgrades other than WebSockets.
- Redis: no RESP3, cluster or sentinel. PostgreSQL: no COPY, text formats
  only.
- The outbound `Client` speaks HTTP/1.1 to every origin; the HTTP/2
  client is a separate, lower layer.
- Async code is written inside [the envelope](docs/ASYNC-ENVELOPE.md) the
  stock compiler lowers correctly: pull-style calls, `@always_inline`
  helpers, no `await` in a `for`.

[Protocols](docs/PROTOCOLS.md) lists the full profile and its limits.
