# Adapted from mojo-http e3148e190811c89bab5d431c5fc279b2eb666a7d.
# Apache-2.0 WITH LLVM-exception; see licenses/mojo-http.txt.
"""Compression in Mojo: deflate (RFC 1951) and gzip (RFC 1952) with CRC-32,
for HTTP response bodies (see `http_app.compression.Compress`). Brotli is
planned."""

from .crc32 import Crc32
from .deflate import Deflater
from .gzip import Gzip
from .inflate import (
    INFLATE_MALFORMED,
    INFLATE_OK,
    INFLATE_TOO_LARGE,
    INFLATE_TRUNCATED,
    Inflater,
)
