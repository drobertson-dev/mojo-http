# mojo-http-asgi

The `mojo-http` command: serve an ASGI application (FastAPI, Starlette, ...)
with [mojo-http](../README.md), from the Python environment the application
is installed in.

```sh
pip install mojo_http_asgi-0.0.1-py3-none-macosx_13_0_arm64.whl   # once, into the application's environment
mojo-http main:app --port 8000 --workers 4
```

It runs mojo-http's `asgi_server` program with this environment's CPython,
so the application and its packages are unchanged. The wheel carries the
program and the libraries it loads (`pixi run package-wheel` in the checkout
builds it for that platform); an editable install from a checkout
(`pip install -e /path/to/mojo-http/python`) uses the one
`pixi run build-examples` builds. See [docs/ASGI.md](../docs/ASGI.md).
