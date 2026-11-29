"""Compression in Mojo: deflate (RFC 1951) and gzip (RFC 1952) with CRC-32,
for HTTP response bodies (see `mojo_http.http.Compress`). Brotli is
planned."""

from .crc32 import Crc32
from .deflate import Deflater
from .gzip import Gunzip, Gzip
from .inflate import INFLATE_MALFORMED, INFLATE_OK, INFLATE_TOO_LARGE, INFLATE_TRUNCATED, Inflater
