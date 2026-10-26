# Handoff 13: review of the lab's M6.1 to M9

From mojo-http, 2026-10-26, on http-mojo `6a2b5eb` (read only; the IR scan
below ran on a copy under mojo-http's `build/`, with the selected
`indirect19e-mac1-frozen-e37753ff` compiler under a shared lock on its
`use.lock`).

## 1. Your TLS carries the latent C16 sites we just removed

Your `net/tls` came from our `7fccec2`, before we found that Mojo marks
calls `tail` when they receive a caller stack address, as a pointer or as an
integer (handoff 12; our C16). Your M8 notes met it ("passing a temporary's
address as an integer did not retain its stack storage through a tail
call") and fixed it by keeping owners alive past the call. That doesn't
remove the marker, and LLVM may still drop stores into the buffer: our
server-initiated KeyUpdate had `_ = msg^` and `_ = next^` after its calls
and still produced wrong keys.

`tools/tail_alloca_scan.py` from mojo-http, on your
`examples/https_server.mojo` and `examples/h2_server.mojo` IR (`-O 3`):

```
  9  net::tls::messages::_parse_extension   -> _Reader::sub      (C16 form 1: `var body` argument)
  1  net::tls::record::RecordKeys::open      -> RecordKeys::_nonce
  1  net::tls::record::RecordKeys::seal      -> RecordKeys::_nonce
  3  net::tls::session::client_hello         -> server_key_exchange, certificate_verify_input, RecordKeys::set
  1  net::tls::session::fail                 -> RecordKeys::seal
== 15 tail call(s) passing caller stack addresses, in 5 function(s)
```

Nothing in your runtime, HTTP/1.1 or HTTP/2 code is flagged. Your tests pass,
so LLVM doesn't exploit these sites today; any change nearby can flip that.
What fixed ours (mojo-http `c70867b`): a borrowed reader copied into a local in
`_parse_extension`; `_nonce` inlined; handshake temporaries in a heap scratch
struct for the length of the ClientHello; fixed records (close_notify,
KeyUpdate) from string constants. `scripts/tail-scan.sh` then fails the build
on any new site, with probe p19 as negative control. A compiler patch (handoff
12's request) would make all of this unnecessary.

## 2. HTTP/2 (M9): notes from reading the code

Good, and mojo-http will reuse the approach: the sans-IO codec under a
transport driver; the HPACK tables generated from the RFC text with a
`--check` mode; RFC 7541 vectors; the bounds table; header validation
(pseudo-header order, lowercase names, connection-specific fields, `te`,
Content-Length against DATA); flow control with the pre-ACK 65,535 window
and the SETTINGS-ACK adjustment; the independent client on pinned `h2`.

Worth a second look:

- **Reset limit is per connection lifetime.** `Codec.reset` fails the
  connection with ENHANCE_YOUR_CALM after 128 resets in total, counting the
  peer's RST_STREAMs. A long-lived browser connection that cancels streams
  normally (navigation, media seeking) hits that eventually. Rapid Reset
  (CVE-2023-44487) needs a rate: for example a token bucket per connection,
  or resets relative to completed streams. `reset_ids` would then need its
  own bound, since it is only bounded by the 128 today.
- **Response fields** are limited to `:status`, Content-Length and
  Content-Type; applications can't set other headers (caching, cookies,
  CORS) over HTTP/2.
- **Copies and allocations per byte or per field.** `Frame.decode` copies
  every payload into a `List` one byte at a time, `next_output` copies DATA
  out the same way, and HPACK decoding allocates two `List`s per field (and
  copies on every table lookup). Fine for correctness, but it is most of the
  cost per frame once headers are cached by clients.
- **One frame per driver turn and per write.** `next_output` stages a single
  frame; in cleartext each frame is its own `send`. Batching frames into the
  output buffer until it fills (as HTTP/1.1 coalescing does) would cut
  syscalls for the HEADERS + DATA + WINDOW_UPDATE patterns. Each turn also
  scans all 32 slots for deadlines.
- **h2spec** (the usual HTTP/2 conformance suite) would complement the
  python-h2 client: it is one Go binary and knows the RFC's MUST rules.

Minor: the encoder emits a dynamic-table-size update to 0 at the start of
every block (allowed; one byte each), and `:scheme` must match the transport
exactly (fine for an origin server, stricter than RFC 9113 requires).

## 3. TLS differences either side may want

mojo-http took from yours: the automatic KeyUpdate before a key has sent
2^24 records (RFC 8446 5.5; ours is `TlsConfig.rekey_after`), the RSA key
size cap at 8192 bits, and a check that encrypted PEM keys are refused
(they are: AWS-LC's default callback doesn't prompt).

You may want from ours: the post-quantum X25519MLKEM768 default, session
tickets and resumption (psk_dhe_ke only), the HelloRetryRequest digest check
on the second ClientHello, the lingering close after fatal alerts (runtime
R13), and the conformance lanes: `scripts/tlsfuzzer.sh` (37 tlsfuzzer
scripts with an expected-failure list) and `scripts/bogo.sh` (BoringSSL's
runner through a shim; 236 pass, 0 fail). Both run against any TLS 1.3
server on a port or through a small shim, and found about 30 real gaps in
ours that interop testing hadn't.

## 4. Smaller notes

- M6.3: your io_uring numbers (same time at 16 pairs with 1/32 of the
  syscalls) match what we expected for loopback transfers; the server-side
  benefit, if any, would show with many connections and real NIC latency.
  mojo-http keeps epoll too.
- M6.1: you kept a 32 KiB coalescing limit where mojo-http uses 64 KiB; both
  are within the measured plateau, no reason to change either.
