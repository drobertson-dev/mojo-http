# Mojo HTTP documentation audit

13 December 2026 · [Source snapshot `b4101f1`](https://github.com/drobertson-dev/mojo-http/tree/b4101f1f9b166764b32b6d2eee43c626b96692ee) · [Released packages `0.0.7`](https://github.com/drobertson-dev/mojo-http/releases/tag/v0.0.7)

**Start with the first request.** Both README programs build, and a fresh project can use the native package without cloning this repository. Put that route first. Give Python users a separate way in. The biggest editorial change is to separate today's behaviour from the record of how the implementation got here.

- **Remove from public guides** — dated roadmaps, compiler workarounds that applied only to stock Mojo, speculative platform support and optimisation diaries.
- **Rewrite first** — the quick starts, ASGI flag precedence, multipart limits and the portable contract version labels.
- **Reorganise** — split the API and protocol manuals by task. Keep the design decisions with the behaviour they explain and link the underlying measurements.

This is a maintainer worklist. The review covered the README and all 11 top-level guides against source, examples, test cases and release history. The [verification notes](#verification) distinguish executed checks from source review. Line links point to the audited revision so they survive the restructure.

## Fix before publishing

### 1. Give each reader one working start

[README, lines 16–57](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/README.md#L16-L57) currently takes a new user through compiler history, a checkout, checks and a nine-program build. It also suggests the wheel brings the toolchain. Split this into three choices.

| Reader | First page | Successful outcome |
| --- | --- | --- |
| Writing a Mojo app | Move the [Pixi manifest](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/BUILDING.md#L77-L114) into `pixi.toml` beside the [Router program](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/README.md#L62-L75). Save the program as `main.mojo`, run `pixi install`, `pixi run mojo-patched build main.mojo`, then `./main`. | From another terminal, `curl http://127.0.0.1:8080/hello/Mojo` returns `Hello, Mojo!`. Follow with the [typed API](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/README.md#L79-L109). |
| Running an existing ASGI app | Install `mojo-http-asgi` in the app's Python environment. Explain what `main:app` imports and include a tiny working app for anyone starting from scratch. | A request to a route defined by the example returns its expected body. The wheel carries the server and runtime libraries. No compiler install is needed. |
| Changing the server | Keep the locked checkout, toolchain install, build and test instructions together in Contributing. | Run a selected example and test before taking on the full suite. |

Keep platform requirements beside each install. The distributed toolchain targets Linux x86-64, with glibc 2.35+ and GCC 12's libstdc++ or newer. A checkout also needs C/C++ build tools. The wheel targets **x86-64-v3** and requires CPython 3.12+ with a shared libpython. [The launcher](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/python/mojo_http_asgi/launcher.py#L167-L194) checks several CPU features beyond AVX2. Align [ASGI](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/ASGI.md#L19-L24), [Python package copy](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/python/README.md#L23-L35) and [Building](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/BUILDING.md#L3-L14). Drop predictions about ARM, macOS and retiring the toolchain.

Two examples need immediate corrections.

- [API, lines 33–55](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/API.md#L33-L55) defines `main` but fails standalone with unknown `Route`, `Api` and `serve`. Adding the following import made this exact example build.

  ```mojo
  from mojo_http.api import Api, HTTPException, Path, Query, Route, serve
  ```

  Use the same four requests for this program and the README typed API. Both returned the following results locally. The guide example also includes a `tags` list.

  | Request | Response | What it teaches |
  | --- | --- | --- |
  | `GET /items/1?q=blue` | 200, a pen with the description `blue` | Path and query inputs |
  | `GET /items/2` | 404, `Item not found` | An application error |
  | `GET /items/pen` | 422, `int_parsing` at `path.item_id` | Validation before the handler runs |
  | `GET /openapi.json` | 200, an OpenAPI 3.1.0 document | The schema generated from the same route |

- [Hello server, line 3](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/examples/hello_server.mojo#L1-L14) omits AWS-LC. The advertised direct build failed at link time. The example includes a TLS path even when run over cleartext. Use [`pixi run build-examples`](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/pixi.toml#L74) in the checkout guide until a single-example task exists. Keep the simpler Router program for the package path.

### 2. Correct what an operator can rely on

**ASGI option precedence.** [ASGI, lines 79–82](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/ASGI.md#L79-L82) promises that command-line options override file settings. The published 0.0.7 launcher forwards only [one direction of each Boolean option](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/python/mojo_http_asgi/launcher.py#L245-L275). [The server](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/examples/asgi_server.mojo#L52-L85) loads the file first. These results held with both the bundled server and the server built from this checkout.

| File setting | Explicit flag | Observed | Working instruction for 0.0.7 |
| --- | --- | --- | --- |
| `h2 = false` | `--http2` | HTTP/2 stayed off | Set `h2 = true` or remove the false setting. |
| `h2 = true` | `--no-http2` | HTTP/2 turned off | The flag works. |
| `ws_deflate = true` | `--no-ws-per-message-deflate` | WebSocket compression was still negotiated | Set `ws_deflate = false` or remove the true setting. |
| `ws_deflate = false` | `--ws-per-message-deflate` | Compression was negotiated | The flag works. |

With flags omitted, both settings followed the file. Track the precedence issue separately in the launcher. Add regression tests for omitted, positive and negative flags against both file values before promising unconditional overrides.

**Settings.** [Deploying, lines 29–91](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/DEPLOYING.md#L29-L91) lists selected tuning choices. ASGI points to it for every field. Use one reference with units, zero semantics and entry-point overrides, checked against [all 23 fields and defaults](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/http/server.mojo#L212-L346) and the [file loader](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/http/settings.mojo#L19-L77). Five names are missing from the guide.

| Native setting | Default | Explain |
| --- | --- | --- |
| `max_head` | 16 KiB | Request head size, separate from the body limit |
| `max_requests_per_conn` | 0 | No request-count cap |
| `h2` | true | HTTP/2 availability |
| `reuse_port` | false | Listener sharing and platform behaviour |
| `ws_deflate` | false | WebSocket compression negotiation |

Show overrides beside the native default. For example, [the ASGI server](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/examples/asgi_server.mojo#L52-L56) starts with a 16 MiB WebSocket message limit while native `ws_max_message` defaults to 1 MiB. Keep the practical tuning advice on a separate page. Link performance claims to the workloads that measured them.

**Multipart accounting.** The first explanation in [API, lines 411–423](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/API.md#L411-L423) is accurate. The paragraph that follows and [Deploying, line 57](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/DEPLOYING.md#L57) imply one shared memory ceiling. Use this wording in one place and link to it.

> By default a multipart body can contain up to 256 MiB. The server keeps up to 8 MiB of file data in memory and allows another 8 MiB for text fields. A file that would exceed the file budget goes to temporary storage. Exceeding the aggregate field budget returns 413. The server receives the body before running route dependencies.

[Multipart counters](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/api/multipart.mojo#L236-L242) · [Limit handling](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/api/multipart.mojo#L433-L465) · [Upload tests](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/tests/api/test_uploads.mojo#L887-L924). Retain the separate per-part limits and the `Api.max_upload` override.

**Containers.** [Deploying, lines 162–166](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/DEPLOYING.md#L162-L166) suggests passing just the port and worker count after the image name. [The Dockerfile](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/Dockerfile) sets `CMD` with no `ENTRYPOINT`. An override must include the executable, for example `docker run --rm --init -p 8080:8080 mojo-http-app /app/server 8080 2`. In [the Linux notes](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/DEPLOYING.md#L212-L219), describe the supported epoll fallback and remove the general advice to disable the container's default security profile.

### 3. Separate guarantees, implementation and release status

- **Portable contract.** [APP-CONTRACT](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/APP-CONTRACT.md#L1-L14) and [`http_app`](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/http_app/__init__.mojo#L1-L4) say v1.1, while [client departure](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/APP-CONTRACT.md#L262-L274) is marked v1.2. A22 has a [passing cancellation test](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/tests/http/test_app.mojo#L1852-L1864). Reconcile the contract header, version history and module docstring together. Keep the behaviour visible while confirming the intended version. Do not infer a contract version from the package version.
- **Scope.** Replace [“left for later”](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/APP-CONTRACT.md#L473-L481) with a table of portable guarantees and native extensions. [Trailers](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/http/handles.mojo#L1046), [middleware](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/http/middleware.mojo), [WebSockets](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/http/websocket.mojo) and [ASGI](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/asgi/bridge.mojo) exist. Their availability does not make them part of v1. Explain the scope of [`http_app.api`](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/http_app/api/__init__.mojo) separately. Keep handle lifetime, error meanings, cancellation, deadlines and shutdown normative. Link the case matrix to [compatibility tests](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/tests/compat/README.md).
- **HTTP/3.** Label version-sensitive limits. [0.0.7](https://github.com/drobertson-dev/mojo-http/blob/0eb50bba6db4ee2d7953bb3675a0c0a9c3d0ce8c/mojo_http/quic/conn.mojo#L165) allows 100 concurrent request streams per connection. [This checkout](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/quic/conn.mojo#L165) allows 256. [The changelog](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/CHANGELOG.md#L3-L24) places this under Unreleased. [HTTP/2 has its own limit](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/h2/server.mojo#L171). Qualify [the QPACK explanation](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/PROTOCOLS.md#L231-L234) for development builds, which [skip Huffman coding for the response date](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/h3/server.mojo#L469-L477).

## What to keep, move or retire

### Architecture and the runtime

**Retire [MODULARITY](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/MODULARITY.md#L20-L100) as a current guide.** Remove the dated checklist, crossed-out work and proposed interfaces from reader navigation. Merge the useful boundaries into Architecture. The text describes io_uring and the ASGI adapter as future work. [Server defaults](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/http/server.mojo#L278-L285), [connection setup](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/http/lifecycle.mojo#L317-L324) and the packaged bridge show both are present. Explain when eligible Linux connections use io_uring and when they fall back to epoll. Keep the actual constraints, including a concrete executor and distinct protocol drivers.

**Rewrite [ARCHITECTURE's layer map](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/ARCHITECTURE.md#L24-L52).** Follow one request from the listener to a worker, handler and response. Branch for HTTP/2 multiplexing and HTTP/3 over QUIC. Place gRPC, the outbound clients, middleware, data stores and cache where an application uses them. Preserve the reasons behind worker ownership, borrowed buffers, backpressure and cancellation. Correct three misleading boundaries.

- [HTTP lifecycle code](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/http/lifecycle.mojo#L49-L73) uses runtime internals. Show the distinction between the public application interface and the internal scheduler integration.
- [The ASGI bridge](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/asgi/bridge.mojo#L1910-L1931) can run Python event loops on additional threads with free-threaded CPython. The normal [launcher path](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/python/mojo_http_asgi/launcher.py#L245-L250) uses processes for multiple workers. Explain both execution modes.
- A call to `start_tls` is too narrow a test for linking AWS-LC. [The outbound example](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/examples/outbound_app.mojo#L35-L70) serves cleartext, constructs a client trust configuration and links `libcrypto-awslc.so.1`. Describe the linked features and point to their working build tasks.

**First animated diagram.** Use [the one-worker ticker](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/examples/hello_server.mojo#L17-L37). Start a streaming response, pause it after `tick 0`, then show a second connection receiving `Hello, World!` before the timer resumes the first at `tick 1`. This sequence was observed locally. It explains why a waiting coroutine leaves the worker free and why a blocking call would stall both requests. Supply the same sequence as static steps. A second diagram can follow a borrowed request buffer from read to release and explain why a handler copies data it needs to retain.

**Condense [ASYNC-ENVELOPE](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/ASYNC-ENVELOPE.md#L1-L39).** Teach the remaining ownership rule using [the small reproduction](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/probes/p31_stack_value_address.mojo) and [the linter](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/tools/lint.mojo). An address stored in an `Int` does not extend the owner's lifetime. Move the old workaround catalogue and optimisation history to compiler notes, clearly labelled by compiler revision. Keep the reproducible cases intact.

### Writing applications

**Split [API](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/API.md).** Give the first route its own page with commands, a successful request, a missing item and a validation error before the handler runs. Use [the full server](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/examples/api_server.mojo) and [the in-process test client](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/tests/testing/test_api_with_test_client.mojo) as the next steps. Group the rest into models and validation, forms and files, dependencies and authentication, middleware, errors, and OpenAPI. Keep [intentional FastAPI differences](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/API.md#L1322-L1370) and current limits easy to find.

Move [the comparison procedure](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/API.md#L1198-L1313) to contributor docs. The inputs section says 93 cases. [The harness](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/tests/api/api_check.py#L147-L261) defines 103 input cases plus an OpenAPI check. [Its suite selection](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/tests/api/api_check.py#L701-L716) spans 13 suites and [the runner](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/scripts/api-check.sh#L162-L198) also checks generated code for models alongside items and inputs. Generate counts if needed. Remove speculative language changes and move historical throughput to Benchmarks.

**Split [ASGI](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/ASGI.md)** into installing and serving an app, launcher settings, supported ASGI behaviour, and bridge internals. Keep Python middleware separate from native middleware. Replace the [whole-body handoff description](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/ASGI.md#L248-L267) with [the actual decision](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/asgi/bridge.mojo#L594-L613). Already complete bodies and known lengths up to [64 KiB](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/asgi/bridge.mojo#L311) can arrive as one message. Larger or unknown-length bodies can stream, subject to the configured body limit. Keep HTTP/3 out of the wheel's supported protocol list. Move comparison timings to dated results.

**Lead [OUTBOUND](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/OUTBOUND.md#L9-L27) with a running upstream.** The opening fragment needs undeclared application types. Move the [portable example](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/OUTBOUND.md#L468-L481) up and label the terminals. After `pixi run build-examples`, run each server in its own terminal.

1. Run `./build/hello_server 8080 1`.
2. Run `./build/outbound_app http://127.0.0.1:8080/ 8090`.
3. Run `curl http://127.0.0.1:8090/upstream` twice. With one worker and the upstream still open, both responses reported status 200 and 13 bytes. `reused` changed from `false` to `true`.

Keep worker-local pools, deadlines, URL handling, trust and current limits. Distinguish the HTTP/1.1 `Client` from the lower-level HTTP/2 pool. [The HTTP/2 fragment](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/OUTBOUND.md#L178-L188) reads at most one piece. Label it an excerpt or show the loop to end-of-stream, error handling, stream release and eventual [pool release](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/client/h2.mojo#L391-L414). Describe the pull API directly. Retire the [stock compiler rationale](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/OUTBOUND.md#L125-L127) from user instructions given [patch 0019](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/toolchain/patches/mojo-1.2/0019-support-indirect-async-calls.patch). Replace “Not yet” with supported behaviour and limits.

**Keep [TEMPLATES](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/TEMPLATES.md) compact.** Start with a self-contained `Template.parse` example and the rendered HTML. The opening `templates/fortunes.html` is an illustrative path. Link the [actual benchmark template](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/bench/httparena/fortunes.html) separately. Preserve escaping, trusted `v-html` usage and startup errors. Correct [“indexing anything but a list”](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/TEMPLATES.md#L110-L135). Dynamic integer indexing applies to lists. A literal key like `item['name']` also selects a struct field, as the [parser](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/template/template.mojo#L577-L590) and [tests](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/tests/template/test_template.mojo#L280-L299) show.

### Protocols and contributing

**Split [PROTOCOLS](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/PROTOCOLS.md) by the question being answered.** Its 14 top-level sections mix wire behaviour with application features. Keep the precise limits and failure modes. Make the index a support table with separate columns for native server, native client, proxy and ASGI.

- Put HTTP/1.1, HTTP/2, HTTP/3 and QUIC, TLS, WebSockets and trailers under protocol reference. Distinguish protocol support from exposed application APIs.
- Give gRPC a page with separate server and client sections. [The current title](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/PROTOCOLS.md#L802) mentions only HTTP/2. [The body](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/PROTOCOLS.md#L877-L885) and [HTTP/3 integration cases](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/tests/h3/h3_grpc_ws_check.py) also cover the server over HTTP/3. `GrpcChannel` uses HTTP/2.
- Move PostgreSQL, Redis, the process-wide cache, reverse proxy and static files to individual guides with their own reference links.

**Divide [BUILDING](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/BUILDING.md)** into consumer install, contributor setup, task reference, and a release runbook. Keep [Contributing](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/CONTRIBUTING.md) as the entry point. Three corrections belong in the same pass.

1. [The task list](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/BUILDING.md#L142-L186) omits five of 43 default [Pixi tasks](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/pixi.toml). Include `hpack-tables`, `qpack-table`, `regex-check`, `outbound-check` and `mtls-check` or generate the list. Separate package and stock environments.
2. Align the wheel test description with [the script](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/scripts/package-wheel-check.sh#L31-L34), which covers CPython 3.12, 3.13, 3.14 and 3.14t. Mark [the default ARM64 benchmark VM](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/BUILDING.md#L249-L257) as unavailable with the distributed compiler.
3. Replace [literal 0.0.4 release commands](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/BUILDING.md#L278-L316) with a version parameter. Keep publishing instructions alongside [the release workflow](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/.github/workflows/release.yml).

**Preserve compiler evidence.** The [upstream reports index](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/upstream-reports/INDEX.md) is a dated snapshot. Label it as such. [Its introduction](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/docs/upstream-reports/README.md#L10-L15) still puts the patches for reports 13–17 in the next release. They fall within the [0047–0076 range already shipped in 0.0.6](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/CHANGELOG.md#L158-L165). Keep upstream status distinct from local patch availability.

## Can examples use plain async and await?

**Yes, with a compiler warning.** The [pinned upstream revision](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/toolchain/toolchain.lock.json#L3-L6) already maps [`async` and `await` to the same tokens as the underscored forms](https://github.com/modular/modular/blob/527d069ee11a41ac5320af1f9402db0a66b2b868/Mojo/lib/MojoParser/Lexer.cpp#L434-L443). The underscores acknowledge the experimental feature and suppress the diagnostic. They convey no access restriction or stability guarantee.

| Source spelling | Normal build with the project's compiler | `--Werror` |
| --- | --- | --- |
| `async def` and `await` | Warned, ran and returned 7 | Failed on the experimental diagnostic |
| `__async def` and `__await` | Ran and returned 7 without that warning | Passed |

The test used `Runtime.block_on` with a coroutine awaiting `sleep_ms(1)`. A temporary copy of the full hello server using plain spellings also built and passed the one-worker streaming check. [The test runner](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/tests/run.sh#L99-L116) treats library warnings as failures.

Use “async” and “await” in explanations and keep warning-free spellings in runnable Mojo examples for now. A proxy, macro or text substitution adds no value. If the toolchain team wants the shorter spelling without warnings, consider a narrowly scoped opt-in for this diagnostic. Keep the upstream default and verify that unrelated warnings still fail under `--Werror`.

## Benchmarks and changelog

**Give each result a date and build.** Keep a short link in the README and a dedicated HttpArena page. Separate these records.

| Record | What it establishes |
| --- | --- |
| [Official run, 30 November 2026](https://github.com/http-arena/HttpArena/pull/1893#issuecomment-7278567672) · [entry details](https://github.com/http-arena/HttpArena/pull/1893) | The 0.0.5 submission covered 26 distinct profiles across the direct server and proxy entries. Label the [README charts](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/README.md#L145-L164) with their run and comparison date. Avoid calling a stored comparison “current”. |
| [Current submission pin](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/bench/httparena/Dockerfile#L9-L12) and [direct](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/bench/httparena/meta.json#L16-L27), [nginx](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/bench/httparena/nginx/meta.json), [Caddy](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/bench/httparena/caddy/meta.json) metadata | The image pins 0.0.7. There are 25 direct and three further distinct proxy profiles, 28 in total including `connections-1m` and `connections-1m-tls`. These are configured workloads. They establish no scores for the new build. |
| [Local benchmark history](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/bench/README.md) | Retain the measurements, negative results and optimisation diary for contributors. Extract only reproducible design explanations for the guides. |

Publish the metric, units, direction of improvement, machine, concurrency, stack, build and source link together. A comparison with a live leaderboard needs its own timestamp. Keep [the staging instructions](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/bench/httparena/README.md#L56-L75) and the entry READMEs in place because the submission process uses them.

**Use [CHANGELOG.md](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/CHANGELOG.md) for release history.** Show Unreleased separately from 0.0.7 of 8 December 2026. Lead each release with user-visible changes, migration steps and fixes. Keep the full technical record linked. Removed APIs belong in the version where they changed. Only currently supported usage belongs in the default guides.

## Proposed site structure and migration

| Destination | Reader's task | Material |
| --- | --- | --- |
| Get started | Serve a first request | Native Mojo, existing ASGI app, choosing an interface |
| Guides | Build a feature | Typed API, routing, templates, uploads, streaming, outbound calls, data and the [Forms application](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/examples/forms/README.md) |
| Concepts | Understand a design decision | Request lifecycle, ownership, worker-local state, backpressure, cancellation |
| Reference | Check exact behaviour | Portable contract, native extensions, settings, protocol support, ASGI flags and limits |
| Operations | Run a service | Deployment, logging, metrics, graceful shutdown, troubleshooting |
| Benchmarks and changelog | Evaluate a version | Separate `/benchmarks` and `/changelog` routes, linked from `/docs` |
| Contributing | Build, check or release | Contributor setup, tasks, toolchain, tests, probes and historical reports |

**Inventory at the snapshot.** The 56 tracked Markdown files comprise 11 guides, 20 upstream-report files, five root files, five benchmark files, five toolchain files, seven test READMEs, and one each for probes, Python and Forms. Keep [security reporting](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/SECURITY.md) and [third-party notices](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/THIRD_PARTY.md) accessible. Leave fixture notes and test instructions with the code that consumes them. Exclude the audit, raw reports and engineering logs from public navigation and search.

1. Fix runnable starts, settings and version labels in place. Mark each code block as a complete program, command, expected output or excerpt. Compile programs and check observable responses in CI.
2. Split the large guides, retaining the existing paths and linked section anchors as indexes until links migrate. Check [Python metadata](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/python/pyproject.toml#L28-L29), [library recipe](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/recipe/recipe.yaml#L66), [toolchain recipe](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/recipe/toolchain/recipe.yaml#L62) and [source references](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/mojo_http/platform/poller.mojo). Keep original reproduction fixtures unchanged.
3. Build the Nuxt site in `site/` in this repository. Use an explicit content list for Markdown, examples, benchmark data and changelog. On Vercel, include the required files outside the site root or stage them before generating the static site. Keep Mojo builds and example tests in CI. Check a preview for missing assets, old links, code readability and reduced-motion behaviour before publication.

## Verification

Checks ran on Linux x86-64 using the locked environment and pinned project compiler, with separate clean environments for the published packages.

- `pixi run toolchain-check` and `pixi run build-examples` passed. All nine example binaries built. Both README Mojo programs compiled verbatim. The two failed copy-and-run instructions and their working alternatives are recorded above.
- In a clean Pixi consumer project, `mojo-http` 0.0.7 installed with `mojo-http-toolchain` 1.2.0.3. The README Router compiled and returned `200 Hello, Mojo!`. In a separate CPython 3.12 environment, the 0.0.7 wheel served the local ASGI app. The option checks used HTTP/1.1, cleartext HTTP/2 and a WebSocket compression offer.
- The streaming and outbound checks ran on loopback with one worker per server. The [default recorded API comparison](https://github.com/drobertson-dev/mojo-http/blob/b4101f1f9b166764b32b6d2eee43c626b96692ee/tests/api/api_check.py#L701-L716) passed 42/42 for each of `api_server` and `portable_api`, including OpenAPI and the harness's explicit allowances for differences.
- Filtered `pixi run test` runs passed 86 tests with no skips. Settings accounted for 4, templates 11, multipart uploads 23 and application behaviour 48.
- The remaining findings are based on source, manifests, tests and release records. This review did not run every code fragment, the full test or interoperability suites, a live FastAPI comparison, container deployment or fresh benchmarks.
