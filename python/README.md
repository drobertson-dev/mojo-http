# mojo-http-asgi

The `mojo-http` command: serve an ASGI application (FastAPI, Starlette, ...)
with [mojo-http](https://github.com/drobertson-dev/mojo-http), an HTTP
server written in Mojo, from the Python environment the application is
installed in. It is run as uvicorn is:

```sh
pip install mojo-http-asgi                    # once, into the application's environment
mojo-http main:app --port 8000 --workers 4    # instead of: uvicorn main:app --port 8000 --workers 4
```

The application and its packages are unchanged: its middleware, sessions
and dependencies run in CPython as they do under any ASGI server, and
mojo-http carries HTTP/1.1, HTTP/2 and WebSockets to it. `mojo-http --help`
lists the options (HTTPS, worker processes or free-threaded worker threads,
proxy headers, a Unix socket);
[the ASGI bridge's guide](https://github.com/drobertson-dev/mojo-http/blob/main/docs/ASGI.md)
has the details and the differences from uvicorn.

**What it needs:**

- Linux on x86-64 with glibc 2.35 or later (Ubuntu 22.04, Debian 12,
  Fedora 36 and later), and a CPU with AVX2 (x86-64-v3: Intel from 2013,
  AMD from 2015). The launcher says so on an older CPU.
- CPython 3.12 or later with a shared libpython, which the server loads:
  Python from uv, python.org, pyenv with `--enable-shared`, or a
  distribution's `libpython3.X` package. Free-threaded CPython (3.14t)
  works, with `--worker-mode thread`.

The wheel carries the server program and the libraries it loads (Mojo's
runtime, AWS-LC's libcrypto), with their license files; it needs no Mojo
toolchain. In a checkout of mojo-http, `pixi run package-wheel` builds it
and `pip install -e python/` uses the server `pixi run build-examples`
builds.
