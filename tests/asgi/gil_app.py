"""tests/asgi/asgi_app.py, after importing gil_ext (tests/asgi/gil_ext.c), an
extension module that turns a free-threaded CPython's GIL on."""

import gil_ext  # noqa: F401

from asgi_app import app  # noqa: F401
