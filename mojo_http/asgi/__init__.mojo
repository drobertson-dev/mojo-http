"""Serve a Python ASGI application (FastAPI, Starlette, ...) with mojo-http.
See `bridge.mojo`."""

from .bridge import AsgiApp, serve_asgi
