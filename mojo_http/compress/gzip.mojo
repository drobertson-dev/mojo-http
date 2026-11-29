"""gzip (RFC 1952): a deflate stream between a 10-byte header and the
CRC-32 and length of what it holds. `Gzip` codes and decodes; `Gunzip` is
the decoder alone, for code that only reads and makes its own."""

from mojo_http.http.buffer import ByteBuf

from .bytes import byte_at
from .crc32 import Crc32
from .deflate import Deflater
from .inflate import INFLATE_MALFORMED, INFLATE_OK, INFLATE_TRUNCATED, Inflater

comptime _FHCRC = 2
comptime _FEXTRA = 4
comptime _FNAME = 8
comptime _FCOMMENT = 16


def _append32(mut out: ByteBuf, v: UInt32):
    for k in range(4):
        out.append_byte(UInt8((v >> UInt32(8 * k)) & 0xFF))


def _read32(addr: Int) -> UInt32:
    return UInt32(byte_at(addr) | (byte_at(addr + 1) << 8) | (byte_at(addr + 2) << 16) | (byte_at(addr + 3) << 24))


struct Gzip(Movable):
    """A gzip encoder and decoder, their tables kept between bodies (one
    per worker)."""

    var deflater: Deflater
    var inflater: Inflater
    var crc: Crc32

    def __init__(out self, level: Int = 6):
        self.deflater = Deflater(level)
        self.inflater = Inflater()
        self.crc = Crc32()

    def compress(mut self, src: Int, n: Int, mut out: ByteBuf):
        """Append the gzip member of the `n` bytes at `src` to `out`: no
        name or time, and the OS byte 255 (unknown), so the same bytes
        always give the same output."""
        out.append_byte(0x1F)
        out.append_byte(0x8B)
        out.append_byte(8)  # deflate
        for _ in range(6):
            out.append_byte(0)  # FLG, MTIME, XFL
        out.append_byte(255)
        self.deflater.compress(src, n, out)
        _append32(out, self.crc.update(0, src, n))
        _append32(out, UInt32(n & 0xFFFFFFFF))

    @staticmethod
    def start_stream(mut out: ByteBuf):
        """A gzip member's header, before the pieces of a stream."""
        out.append_byte(0x1F)
        out.append_byte(0x8B)
        out.append_byte(8)
        for _ in range(6):
            out.append_byte(0)
        out.append_byte(255)

    def piece(mut self, src: Int, n: Int, crc: UInt32, mut out: ByteBuf) -> UInt32:
        """Code the next `n` bytes of a stream (see `Deflater.compress` with
        `final` false) and return its CRC carried over them."""
        self.deflater.compress(src, n, out, final=False)
        return self.crc.update(crc, src, n)

    @staticmethod
    def end_stream(crc: UInt32, size: Int, mut out: ByteBuf):
        """A stream's last block and the member's trailer: the CRC and
        length (mod 2^32) of everything it held."""
        Deflater.finish_stream(out)
        _append32(out, crc)
        _append32(out, UInt32(size & 0xFFFFFFFF))

    def decompress(mut self, src: Int, n: Int, mut out: ByteBuf, limit: Int) -> Int:
        """Append what the gzip member at `src` holds to `out`, at most
        `limit` bytes: INFLATE_OK, or an INFLATE_ error (a bad header, a
        CRC or length that doesn't match). Bytes after the member are
        refused."""
        return gunzip(self.inflater, self.crc, src, n, out, limit)


def gunzip(mut inflater: Inflater, crc_table: Crc32, src: Int, n: Int, mut out: ByteBuf, limit: Int) -> Int:
    """`Gzip.decompress` over a decoder and a CRC table of the caller's."""
    if n < 18:
        return INFLATE_TRUNCATED
    if byte_at(src) != 0x1F or byte_at(src + 1) != 0x8B or byte_at(src + 2) != 8:
        return INFLATE_MALFORMED
    var flags = byte_at(src + 3)
    if flags & 0xE0 != 0:
        return INFLATE_MALFORMED  # reserved flags
    var pos = 10
    if flags & _FEXTRA != 0:
        if pos + 2 > n:
            return INFLATE_TRUNCATED
        pos += 2 + (byte_at(src + pos) | (byte_at(src + pos + 1) << 8))
    if flags & _FNAME != 0:
        while pos < n and byte_at(src + pos) != 0:
            pos += 1
        pos += 1
    if flags & _FCOMMENT != 0:
        while pos < n and byte_at(src + pos) != 0:
            pos += 1
        pos += 1
    if flags & _FHCRC != 0:
        pos += 2
    if pos > n:
        return INFLATE_TRUNCATED
    var base = out.readable()
    var used = 0
    var err = inflater.inflate(src + pos, n - pos, out, limit, used)
    if err != INFLATE_OK:
        return err
    pos += used
    if pos + 8 > n:
        return INFLATE_TRUNCATED
    if pos + 8 != n:
        return INFLATE_MALFORMED
    var size = out.readable() - base
    var crc = crc_table.update(0, out.read_ptr() + base, size)
    if _read32(src + pos) != crc or _read32(src + pos + 4) != UInt32(size & 0xFFFFFFFF):
        return INFLATE_MALFORMED
    return INFLATE_OK


struct Gunzip(Movable):
    """A gzip decoder alone: an `Inflater` and the CRC table, without `Gzip`'s
    encoder (whose match tables are 400 KiB to make and clear). For code that
    decodes with no worker's coder at hand."""

    var inflater: Inflater
    var crc: Crc32

    def __init__(out self):
        self.inflater = Inflater()
        self.crc = Crc32()

    def decompress(mut self, src: Int, n: Int, mut out: ByteBuf, limit: Int) -> Int:
        return gunzip(self.inflater, self.crc, src, n, out, limit)
