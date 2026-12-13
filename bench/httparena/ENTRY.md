# mojo-http

An HTTP server and framework written in [Mojo](https://www.modular.com/mojo):
its own HTTP/1.1, HTTP/2 and HTTP/3 (QUIC), TLS 1.3 and WebSockets, an
async runtime, routing, static files, templates, gRPC and a PostgreSQL
driver. This entry is an application on its `Router`.

## Stack

- **Language:** Mojo 1.2.0
- **Framework and engine:** [mojo-http](https://github.com/drobertson-dev/mojo-http),
  at the commit the Dockerfile pins
- **TLS:** mojo-http's TLS 1.3, on AWS-LC's primitives
- **Build:** `ubuntu:24.04`. The Dockerfile fetches mojo-http by its
  commit's hash, installs AWS-LC from its lock file with Pixi, and
  downloads the compiler that commit pins (Mojo 1.2.0 with mojo-http's
  patches, checked against its SHA-256). The server is compiled for the
  machine the image is built on. Linux x86-64.

## Endpoints

| Endpoint | Method | Description |
|---|---|---|
| `/pipeline` | GET | Returns `ok` |
| `/baseline11` | GET | Sums the query's integers |
| `/baseline11` | POST | Sums the query's integers and the body's (Content-Length or chunked) |
| `/baseline2` | GET | The same sum, for the HTTP/2 and HTTP/3 profiles |
| `/delay/{ms}` | GET | Waits that long without holding a worker, then answers |
| `/json?k=N` | POST | Parse the document, reverse each array and rotate it right by N, then encode the result as JSON |
| `/json/{count}?m=N` | GET | `count` items of the dataset as JSON, written by the framework's JSON writer; gzip-coded by its `Compress` middleware for a client that takes it |
| `/echo` | POST | The request body, back as it came |
| `/async-db?min=&max=&limit=` | GET | A range query on PostgreSQL through the framework's driver: prepared once a connection, pipelined over each worker's pool |
| `/fortunes` | GET | The fortunes table and one more row, sorted, rendered by the framework's template engine (`fortunes.html`), escaped |
| `/static/*` | GET | `/data/static` through the framework's `Static`: cached by each worker, a `.br` or `.gz` twin for a client that takes it |
| `/benchmark.BenchmarkService/GetSum` | POST | gRPC's unary call, through the framework's gRPC layer |
| `/ws` | GET | WebSocket echo |
| `/public/*`, `/api/items/{id}`, `/api/me` | GET, POST | What `production-stack` calls, for the entry that puts this image behind nginx |

## Notes

- `entrypoint.sh` starts one server per listener. Each normally uses
  one worker per available CPU. With eight CPUs detected automatically,
  port 8081 uses five workers. Set `WORKERS` to fix the count for all
  listeners. The individual overrides below take precedence.

  | Port | Protocols | Worker override |
  |---|---|---|
  | 8080 | HTTP/1.1, h2c by prior knowledge, WebSockets | `H1_WORKERS` |
  | 8082 | The same, used for h2c profiles | |
  | 8081 | TLS 1.3, HTTP/1.1 only | `H1_TLS_WORKERS` |
  | 8443 | HTTP/2 over TLS 1.3 and HTTP/3 over QUIC on UDP | |

  The two TLS listeners start only when the certificate and key are
  mounted (`$TLS_CERT`, `$TLS_KEY`; `/certs/server.crt` and
  `/certs/server.key` by default). If one server exits, the launcher stops
  the others and the container exits with a failure.
- Workers share nothing: each has its own listener (`SO_REUSEPORT`), its
  own tasks and its own connections. Socket I/O goes through io_uring,
  where the container may use it, and through epoll where it may not.
- The database pool is `DATABASE_MAX_CONN`, less three, divided among the
  workers.
- The image uses the linked AWS-LC SHA-1 routine for the WebSocket
  handshake. On Linux it sets `MOJO_HTTP_DELAY_ACK=1` so a plaintext
  TCP response can acknowledge the request. An incomplete request or
  frame asks for an immediate ACK before waiting for more bytes.
  The launcher uses the same settings across profiles.
- The gateway profiles and `production-stack` run this image behind a
  proxy: `mojo-http_nginx` and `mojo-http_caddy`.
