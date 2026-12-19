# Fuzzing

Two harnesses:
- **Differential** (`pixi run fuzz`, below): the API layer's parsers
  against the references they follow.
- **Protocol** (`pixi run proto-fuzz`, [after it](#protocol-fuzzing)):
  the parsers that read network bytes, under AddressSanitizer, each one's
  guarantees checked on every input.
- **Network** (`pixi run net-fuzz`, [last](#network-fuzzing)): whole
  HTTP/1.1, HTTP/2 and WebSocket conversations against servers built with
  AddressSanitizer, for the parts that only run inside a connection (HTTP/2's
  frame handling, WebSocket framing, the handlers' streams).

## Differential fuzzing

`pixi run fuzz` sends random inputs to mojo_http.api's parsers and to the
reference each one follows, and groups the answers that differ. It needs
[uv](https://docs.astral.sh/uv/) for the references (FastAPI 0.162.0,
python-multipart 0.0.33, Pydantic 2.14).

```sh
pixi run fuzz                                         # every target, 2000 cases each
pixi run fuzz --target json --iterations 20000 --seed 7
```

### Targets

| Target | Ours | Reference |
|---|---|---|
| `multipart` | the multipart parser, fed the body whole and in random pieces (the two must agree) | Starlette's `MultiPartParser` (python-multipart): the parts, or its 400 |
| `dates` | `Date`, `DateTime`, `UUID` from text and from JSON values | Pydantic's `date`, `datetime`, `UUID`, the JSON values as FastAPI hands them over (`json.loads`, then validation) |
| `scalars` | `Int`, `Float64`, `Bool` from text (a query parameter) | Pydantic's `int`, `float`, `bool` |
| `floats` | a `Float64` written as JSON | Python's `repr` (FastAPI's responses go through `json.dumps`) |
| `json` | a JSON request body, as the server reads it (`_body_bytes`) | FastAPI itself (`TestClient`), with tests/fuzz/fuzz_app.py's model |
| `base64` | HTTPBasic's credentials, decoded (`b64decode`) | Python's `base64.b64decode`, not strict, as FastAPI calls it |
| `response` | a response as the outbound client reads it, whole and in pieces (`read_response`), and again with its body read as a stream, which must agree | h11, as a client whose connection closes after it |
| `regex` | `pattern=`'s engine (mojo_http/regex/engine.mojo): random patterns (some with syntax noise) compiled, then random inputs matched, by both its matchers | Pydantic (pydantic-core's Rust regex) |

[oracle.mojo](oracle.mojo) answers for mojo_http (one command per line on
stdin); [fuzz.py](fuzz.py) generates the inputs, asks both sides, and
reports. Each difference prints its seed and iteration: the same `--seed`
with at least that many `--iterations` replays it.

### What it found (2026-11-02)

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
  ([upstream report 06](../../docs/upstream-reports/06-float-written-reads-back-as-another-double/README.md)).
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

### Known differences

They are counted apart, as `known`. Each is deliberate, and docs/API.md
lists it:

- Starlette decodes a part that isn't UTF-8 as Latin-1; here bad bytes
  become U+FFFD.
- Pydantic's integers are unbounded; here they are 64-bit
  (`int_parsing_size` past them).
- Pydantic drops leading zeros before a sign (`"0-1"` is -1).
- Pydantic drops a run of underscores with the leading zeros (`"0__3"` is 3,
  where `"1__3"` is refused).
- Python's json reads `NaN` and `Infinity`, which aren't JSON, and takes a
  body with a NUL in its first two bytes for UTF-16 or UTF-32.
- FastAPI fails with a 500 to write a response holding infinity, NaN or a
  lone surrogate; this layer answers. A lone surrogate in a map's key
  FastAPI does write, as three bytes that aren't UTF-8; this layer writes
  U+FFFD there too.

## Protocol fuzzing

`pixi run proto-fuzz` builds [proto.mojo](proto.mojo) under
AddressSanitizer and runs each target over mutated seeds: valid messages
of each protocol, flipped, cut, spliced, reordered and salted with the
protocol's own tokens (lengths, varints, CRLFs, field names). A
negative control runs first: a read one byte past an allocation, which the
build must report, or the lane isn't instrumented.

```sh
pixi run proto-fuzz                        # every target, 100000 inputs, seed 1
pixi run proto-fuzz 1000000 7 hpack qpack  # ITERATIONS SEED [TARGET...]
ASAN=0 pixi run proto-fuzz                 # without the sanitizer, faster
```

Every input is copied into an allocation of exactly its length, so a read
past its end is a heap-buffer-overflow rather than a read of spare
capacity. A broken guarantee prints the target, seed, iteration and the
input in hex: the same seed with at least that many iterations replays it.

| Target | Parser | Checked on every input |
|---|---|---|
| `h1` | `parse_head` | a head it takes: the method a token, the target visible ASCII, every field inside the head with a token name and a trimmed value free of controls, one Host on HTTP/1.1, never Transfer-Encoding with Content-Length or on HTTP/1.0; the terminator found the same fed in pieces (from three bytes before the last end, as the server scans); a chunked body after it, as below |
| `chunked` | `ChunkedDecoder` | fed whole and in pieces (one piece, bytes, random sizes), the same outcome and body; an unfinished body consumes everything; the body never past the read position or `max_body` |
| `hpack` | `HpackDecoder` | one connection's blocks decoded in turn: every field inside the decoded bytes, the table within its size, a status the server knows |
| `hpack-roundtrip` | `HpackEncoder` then `HpackDecoder` | random field lists, block after block, with size updates: the same fields back, the tables in step |
| `qpack` | `qpack_decode` | every field inside the decoded bytes |
| `quic-frames` | `read_frame`, `next_ack_range` | each frame inside the payload and moving forward; ACK ranges descending and never below zero |
| `quic-header` | `parse_header` | the connection IDs, token, packet number and end inside the datagram; connection IDs at most 20 bytes but in Version Negotiation |
| `quic-params` | `read_params` | no crash, from either side |
| `h3-settings` | `frame_header`, `read_settings` | the header inside the input |
| `hello` | `parse_client_hello` | every field and key share inside the message; a session ID of at most 32 bytes |
| `inflate` | `Inflater` | the input consumed at most, the output within its limit |
| `deflate-roundtrip` | `Deflater` then `Inflater` | random text, bytes and runs at levels 0 to 9: the same bytes back, the whole stream consumed |
| `inflate-message` | `Inflater.inflate_message` | a WebSocket message's payload (permessage-deflate) against a random dictionary of up to 32 KiB, each in an exact allocation: the output within its limit |
| `message-roundtrip` | `Deflater` (a sync flush, 8- to 15-bit windows) then `inflate_message` | random text at levels 0 to 9: the flush's 00 00 FF FF at the end, the same bytes back |
| `proto` | `ProtoReader` | each length-delimited field inside the message |
| `resp` | `reply_length`, `Reply` | a whole reply's length within the input, and every prefix of it incomplete (never malformed) |
| `tls-record` | `RecordKeys.open` (and `seal`) | records a peer seals (any content, type, padding and sequence number; damaged now and then) opened: the result RFC 8446 5.2 and 5.4 give, the content back, the sequence number moving only when a record authenticates; and the library's own `seal` opened by its twin |
| `tls-session` | `TlsConn` (as `TlsTransport.recv` drives it) | the server session fed its own client's handshake, the records rebuilt, reordered, fragmented, padded and damaged, then post-handshake messages (Finished, alerts, KeyUpdate, CCS, junk); a model of RFC 8446's record and handshake rules says the state and the alert; no over-read, application data only from authentic records and in order, every refusal one alert, and the connection carries data both ways afterwards |
| `client-response` | `parse_response_head`, `_Call` (`read_response`) | a response head: fields inside it with token names and trimmed control-free values, one of each framing field, the framing right for the status, HTTP/1.0 and `close` not reusable; every prefix incomplete and bytes after it ignored; the whole response the same fed whole and in pieces, the body within `max_body` and the length when given; and the same again read as a stream (`_stream_step`), in a buffer of exactly what the stream holds |
| `quic-conn` | `QuicConn` (`on_datagram`, `next_datagram`, `on_timer`) | a real handshake (an in-process client built from the server's own secrets), then mutated and adversarial 1-RTT datagrams: streams within and past the limits, ACKs for packets never sent, undefined frames, out-of-order, duplicated, coalesced, truncated and garbage; no crash or over-read, never more than three times what it received before the path is proven, every datagram within the room it was given, the state always valid |

### What it found (2026-11-03)

- **HPACK and QPACK integers wrapped negative.** A prefix integer's
  continuation bytes were added without a bound on the shift (HPACK) or
  on the sum (QPACK). HPACK's nine `0x80` bytes took the shift to 63, so
  the next byte landed in the sign bit: a negative string length passed
  the length check and moved the read position back before the block. A
  QPACK static index past 2^63 wrapped negative, passed the table's bound,
  and indexed before the static table. Either was one HEADERS frame (or
  HTTP/3 field section) from any client. Both now check before adding:
  2^31 - 1 for HPACK, 2^62 - 1 for QPACK (RFC 9204 4.1.1).
- **Deflate wrote codes no decoder takes.** Limiting Huffman code lengths
  counted only the leaves pushed past the limit; zlib counts every node.
  A tree two or more levels too deep came out over-subscribed, and zlib
  refused the stream ("invalid code lengths set"): a gzip response some
  inputs made undecodable. Skewed frequencies trigger it, as long runs do
  in the 7-bit code-length code.

### TLS after the ClientHello, a QUIC connection, the client's responses (2026-11-04)

`tls-record`, `tls-session`, `client-response` and `quic-conn`, a million
inputs each under AddressSanitizer (seed 20261104), and half a million to
three million more each without it: clean, no library bug found. What
they reach:

- **`tls-session`**: every alert the server sends (10, 20, 22, 47, 50, 51)
  and the peer's own, as the model predicts, on the first flight and the
  second; ClientHellos fragmented across records, with early_data
  (records that fail to authenticate skipped, up to 16 KiB, before the
  Finished), padding and psk_key_exchange_modes added; runs of up to 34
  ChangeCipherSpecs, empty records and KeyUpdates (the 33rd refused);
  several KeyUpdates in a session, answered and followed by the client.
- **`quic-conn`**: the handshake completes on every input; the server's
  client is in process and takes its Handshake and 1-RTT secrets, and the
  Finished the server expects, from the server's own TLS session, so the
  client side of TLS isn't independent here (aioquic covers that in
  `pixi run quic-check`). What the server sends is checked for size and
  the three-times limit, not decrypted.
- **`client-response`**: complements the differential `response` target
  (generated responses against h11) with mutated ones, any piece sizes,
  and the call's buffer exactly what has arrived.

## Network fuzzing

`pixi run net-fuzz` builds tests/h2/h2_server.mojo and
tests/ws/ws_server.mojo with AddressSanitizer, starts them (HTTP/2 in
cleartext and over TLS, WebSockets), and has [net_fuzz.py](net_fuzz.py)
send each lane's cases, one connection each:

- **h1**: one to four pipelined requests, with bodies by length, chunked
  (extensions, trailers) and none, `Expect`, upgrades, and fields good and
  bad;
- **h2**: the preface, SETTINGS, then requests on the test server's routes
  (synchronous and asynchronous handlers, streamed bodies, trailers, gRPC),
  their DATA, and SETTINGS, WINDOW_UPDATE, PING, PRIORITY, RST_STREAM,
  GOAWAY, CONTINUATION and unknown frames in between;
- **ws**: an upgrade, then text, binary, fragmented, control and close
  frames, unmasked, reserved bits, oversized lengths and broken UTF-8;
- **h3**, and **h3 with Retry** ([h3_fuzz.py](h3_fuzz.py), on aioquic,
  against tests/h3/h3_server.mojo as it starts and with `h3_retry`): half
  the cases a datagram with no connection (aioquic's real Initial
  mutated, or carrying a token of its own, Retry's and NEW_TOKEN's kinds
  included; long headers of the other types; short headers aimed at a
  connection kept open, which must go on answering; random bytes), half a
  connection whose HTTP/3 bytes the case writes: request streams of
  HEADERS (QPACK field sections with dynamic references, impossible
  static indexes, truncated integers, Huffman garbage, pseudo-headers out
  of place), DATA and frames no request stream carries, with lying
  lengths; control, QPACK and unknown unidirectional streams; resets and
  STOP_SENDING.

Each case picks how often its parts go wrong (never, rarely, or often), so
most get past the first check into the handlers and stream states, and a
quarter are mutated after they're built. The bytes go out in random
pieces; the answer is read briefly and dropped, and some connections end
with a reset. Every 25 cases a well-formed request on a new connection must
be answered, or the lane fails, keeping the last cases' bytes in
`build/fuzz/net/cases` (`net_fuzz.py --replay FILE`). After the lanes, the
servers' logs must hold no sanitizer report. `--stats` (on in the script)
counts what came back: status codes, frame types with their error codes,
WebSocket close codes.

```sh
pixi run net-fuzz                # 2000 cases per lane, seed 1
pixi run net-fuzz 20000 7        # CASES SEED
ASAN=0 pixi run net-fuzz         # without the sanitizer
```

### What the HTTP/3 lanes found (2026-11-05)

In its first 75 cases: a field section that doesn't decode closes the
connection (QPACK_DECOMPRESSION_FAILED), but the request stream had taken
a context and not yet a request handle, and the connection, closing
rather than closed, still had its HTTP/3 turns: the next one read the
stream's FIN and ran the handler with no request to run it for (a null
handle; a worker's crash for one packet from any client). Fixed: no
HTTP/3 turn once a connection is closing, the failed request's context
given back at once, and the dispatch refusing a context without a
request. quic-check keeps the case (`bad_qpack`). Since: 2000 cases a
lane clean.
