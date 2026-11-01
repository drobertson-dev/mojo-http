# mojo-http-asgi

The `mojo-http` command: serve an ASGI application (FastAPI, Starlette, ...)
with [mojo-http](../README.md), from the Python environment the application
is installed in.

```sh
pip install -e /path/to/mojo-http/python     # once, into the application's environment
mojo-http main:app --port 8000 --workers 4
```

It runs mojo-http's `asgi_server` program (`pixi run build-examples` in the
checkout builds it) with this environment's CPython, so the application
and its packages are unchanged. See [docs/ASGI.md](../docs/ASGI.md).
