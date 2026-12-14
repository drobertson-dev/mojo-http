# Serve your first request

Build a small Mojo app with two routes. One greets a visitor by name.
The other streams three lines, pausing between them. Both run on one worker.

If you already have a Python application, start with the
[ASGI guide](ASGI.md). To work on the server itself, follow the
[checkout instructions](BUILDING.md#building).

## Install the package

On Linux x86-64, install [Pixi](https://pixi.sh/latest/installation/)
and the system C/C++ build tools (`build-essential` on Ubuntu). The
published toolchain needs glibc 2.35 or later and GCC 12's libstdc++ or newer.

Create an empty directory and save this as `pixi.toml`.

```toml
[workspace]
channels = ["https://prefix.dev/drobertson-dev/mojo-http", "conda-forge"]
platforms = ["linux-64"]

[dependencies]
mojo-http = "*"
```

Run `pixi install` in that directory. Pixi installs the library and the
compiler that built it. Use `mojo-patched` in this environment so your
app and the precompiled packages use the same compiler.

## Define the routes

Save this as `main.mojo` beside `pixi.toml`.

```mojo
from mojo_http.http import Request, Response, Router, serve


def hello(req: Request, res: Response):
    res.text(String("Hello, ", req.param("name"), "!"))


async def ticks(req: Request, res: Response) -> Int:
    res.header("Content-Type", "text/plain")
    for i in range(3):
        if i > 0:
            var status = await req.context().sleep_ms(500)
            if not status.ok():
                return 1
        if await res.send(String("tick ", i, "\n")) != 0:
            return 1
    return 0


def main() raises:
    var app = Router()
    app.get("/hello/:name", hello)
    app.get[ticks]("/ticks")
    serve(app^, "127.0.0.1", 8080, workers=1)
```

`:name` captures a path segment. The synchronous handler reads it with
`req.param("name")` and writes one response. The async handler sends each
line separately and stops if the wait is cancelled or the write fails.

## Run the server

```sh
pixi run mojo-patched build main.mojo
./main
```

Leave the server running. In a second terminal, send a request.

```sh
curl -s http://127.0.0.1:8080/hello/Mojo
```

You should see `Hello, Mojo!`. Change the last part of the URL to try a
different name.

## Watch one worker handle two connections

In the second terminal, run these commands together. The first `curl`
runs in the background. The `-N` option prints each line as it arrives.

```sh
curl -sN http://127.0.0.1:8080/ticks &
stream=$!
sleep 0.1
curl -s http://127.0.0.1:8080/hello/Mojo
echo
wait "$stream"
```

A typical run looks like this.

```text
tick 0
Hello, Mojo!
tick 1
tick 2
```

While `ticks` waits for its timer, the worker can run `hello` on another
connection. A blocking sleep would keep the worker busy and delay the
second request. The exact order depends on when the requests arrive.

Press Ctrl+C in the server terminal to stop it.

## Next steps

- [Build a JSON API](API.md#side-by-side) with typed inputs and an OpenAPI document.
- [Serve a static site](STATIC-SITES.md) from a generated directory.
- [Follow a request through the server](ARCHITECTURE.md) to see how a worker schedules work.
