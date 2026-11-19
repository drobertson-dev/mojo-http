# Forms

A form builder's backend, in three programs. It is here to be the one
application that uses the server's parts together, as an application
would, and to be checked as one: `pixi run app-check` builds it, runs it
against PostgreSQL, and puts it through what is listed at the end. Those
checks passing is the line this project drew for its 1.0 feature freeze.

```
client ── HTTP/1.1, HTTP/2, WebSocket ──> gateway ── HTTP/1.1 ──> api ──> PostgreSQL
client ── gRPC (HTTP/2) ────────────────> gateway ── HTTP/2 ────> api
                                                                   └── HTTP (SSE) ──> summarizer
```

| Program | What it is |
|---|---|
| [api.mojo](api.mojo) | The service: forms and their submissions |
| [gateway.mojo](gateway.mojo) | The reverse proxy in front of it (`Upstream.forward`, nothing else): one upstream over HTTP/1.1, and the same API over HTTP/2 for the gRPC service's paths |
| [summarizer.mojo](summarizer.mojo) | A stand-in for a language model's API: it streams a summary a word at a time |
| [forms.proto](forms.proto), [forms_pb.mojo](forms_pb.mojo) | The gRPC side, and the bindings `tools/proto_to_mojo.py` generates from it |

## What it serves

| | | Uses |
|---|---|---|
| `POST /forms` | Make a form: a title, 1 to 50 fields (`text`, `number` or `choice`), a limit on submissions, an optional time of day and retention | `mojo_http.api`: a body model, `Field` constraints, a list's length, `Time`, `TimeDelta`; errors as FastAPI's |
| `GET /forms/{id}` | Read it, without its owner's token | a response model narrower than the record |
| `POST /forms/{id}/submissions` | Answer it | **an interactive transaction**: lock the form's row, read its fields and count, check the answers against them, take the next number, insert, count, commit; anything else rolls back. Then **published** to the form's topic |
| `GET /forms/{id}/submissions` | Its submissions, in order | a query built by PostgreSQL as JSON, read into a model |
| `GET /forms/{id}/live` | A WebSocket: each submission as it is made | a **`Hub`** mailbox on the connection's worker, fed from whichever worker took the submission |
| `GET /forms/{id}/summary` | Server-sent events: a summary of the answers, a word at a time | the **outbound client's stream** from the summarizer, each event passed on as it comes |
| `POST /forms/{id}/attachments` | A file of any size: its length and checksum back | a request body read as it comes |
| `forms.v1.Forms/GetStats` | A form's counters (gRPC) | **generated bindings**, a call's **deadline** handed to its query |
| `forms.v1.Forms/Watch` | Each submission as it is made (gRPC, server streaming) | the same `Hub` |
| `GET /docs`, `/openapi.json` | The REST side's document | |

Everything goes through the gateway, which holds none of it: a summary's
events, an attachment's bytes and the live feed's messages pass through as
they come. gRPC's calls go to the API over HTTP/2 (an upstream made with
`http2=True`), where each is a stream carried both ways at once with its
trailers, which is where a gRPC client looks for the call's status.

## Running it

```sh
docker run -d --rm -p 127.0.0.1:5432:5432 -e POSTGRES_USER=forms -e POSTGRES_PASSWORD=forms -e POSTGRES_DB=forms postgres:18
pixi run mojo build -I . examples/forms/summarizer.mojo -o build/forms/forms_summarizer  # (with the AWS-LC link flags: scripts/app-check.sh)
pixi run mojo build -I . -I examples/forms examples/forms/api.mojo -o build/forms/forms_api
pixi run mojo build -I . examples/forms/gateway.mojo -o build/forms/forms_gateway
build/forms/forms_summarizer 8092 &
FORMS_DATABASE_URL=postgres://forms:forms@127.0.0.1:5432/forms FORMS_SUMMARIZER_URL=http://127.0.0.1:8092 build/forms/forms_api 8091 2 &
build/forms/forms_gateway 8090 http://127.0.0.1:8091 2 &
curl -X POST localhost:8090/forms -H 'Content-Type: application/json' \
     -d '{"title":"Lunch","fields":[{"name":"dish","kind":"choice","choices":["soup","salad"]}]}'
```

The API makes its two tables when it starts.

## What it has to pass

`pixi run app-check` ([scripts/app-check.sh](../../scripts/app-check.sh),
[tests/app/forms_check.py](../../tests/app/forms_check.py)): PostgreSQL 18
in Docker, the three programs (the API on two workers), clients in Python
(its standard library, and grpcio with the bindings protoc generates from
`forms.proto`). `ASAN=1` builds the three with AddressSanitizer.

**It works**
1. A form is made, read back without its token, and described in the
   OpenAPI document as its models say. Six kinds of bad input are each
   refused with FastAPI's error for it.
2. Submissions are numbered from 1; answers that don't fit the form (an
   unknown field, a missing one, a word for a number, a choice not
   offered, a field twice) are refused and nothing is stored; a missing
   form is 404, a full one 409.
3. The live feed: three listeners to one form and one to another, over
   WebSockets through the gateway; twenty submissions reach the three in
   order, and the other hears nothing.
4. The summary arrives a word at a time (its first word long before its
   last), through the API and the gateway.
5. Attachments of 16 MiB, with a length and in chunks, arrive whole.
6. gRPC, through the gateway: `GetStats`, a missing form as NOT_FOUND, and
   `Watch` delivering submissions as they are made.

**Failure**
7. The summarizer breaks off mid-stream: the client's stream ends with an
   `error` event. It stops talking: the same, at the idle limit. It is
   gone: 502.
8. PostgreSQL is restarted under the API: requests fail while it is
   away (`/health` says so, quickly) and work again when it is back, with
   nothing lost.

**Cancellation**
9. A client leaves in the middle of a summary: the summarizer's stream is
   stopped (it counts those).
10. A client leaves while its submission's transaction is open: it is
    rolled back, its number is the next submission's, and the pool is
    whole.
11. A gRPC call's deadline passes while its handler waits:
    DEADLINE_EXCEEDED, through the gateway, and the next call is answered.
12. A listener closes, and another vanishes: the form's listener count
    follows.

**Concurrency**
13. Fifty submissions at once to a form that takes ten: exactly ten are
    accepted, numbered 1 to 10; forty are 409.
14. Two hundred at once across eight forms, with a listener on each: every
    form's numbers run 1 to n with none missing or twice, and each
    listener hears exactly its form's, in order.
15. One submission holds a form's row while another arrives: the second
    waits, and takes the next number.

**Stopping**
16. SIGTERM with a listener connected and a submission in its
    transaction: the submission is answered, the listener's WebSocket is
    closed with 1001, and the API exits within its grace period.
