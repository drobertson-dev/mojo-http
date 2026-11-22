"""Bounded RFC 6455 server framing, independent of sockets and task scheduling.

SHA-1/base64 helpers adapted from companion mojo-http at a70474f (Apache-2.0
WITH LLVM-exception). SHA-1 derives the public handshake accept value only.
The decoder and connection integration use this runtime's own ownership model.
"""
from std.collections import List, Span
from std.memory import unsafe_memcpy
from http.fields import ascii_equal_fold
from http.storage import BoundedBuffer

comptime WS_TEXT = 1
comptime WS_BINARY = 2
comptime WS_CLOSE = 8
comptime WS_PING = 9
comptime WS_PONG = 10
comptime _GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
comptime _B64 = (
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
)


@always_inline
def _byte(p: Int, i: Int) -> Int:
    return Int(
        Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[
            unsafe_offset=i
        ]
    )


@always_inline
def _rotl(x: UInt32, n: Int) -> UInt32:
    return (x << UInt32(n)) | (x >> UInt32(32 - n))


def sha1(p: Int, n: Int) -> List[UInt8]:
    """SHA-1 (FIPS 180-4) of the `n` bytes at `p`: 20 bytes."""
    var m = List[UInt8](capacity=n + 72)
    for i in range(n):
        m.append(UInt8(_byte(p, i)))
    m.append(0x80)
    while len(m) % 64 != 56:
        m.append(0)
    var bits = n * 8
    for i in range(8):
        m.append(UInt8((bits >> (56 - 8 * i)) & 0xFF))
    var h0: UInt32 = 0x67452301
    var h1: UInt32 = 0xEFCDAB89
    var h2: UInt32 = 0x98BADCFE
    var h3: UInt32 = 0x10325476
    var h4: UInt32 = 0xC3D2E1F0
    var w = Array[UInt32, 80](fill=0)
    var block = 0
    while block < len(m):
        for i in range(16):
            var j = block + 4 * i
            w[i] = (
                (UInt32(m[j]) << 24)
                | (UInt32(m[j + 1]) << 16)
                | (UInt32(m[j + 2]) << 8)
                | UInt32(m[j + 3])
            )
        for i in range(16, 80):
            w[i] = _rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1)
        var a = h0
        var b = h1
        var c = h2
        var d = h3
        var e = h4
        for i in range(80):
            var f: UInt32
            var k: UInt32
            if i < 20:
                f = (b & c) | (~b & d)
                k = 0x5A827999
            elif i < 40:
                f = b ^ c ^ d
                k = 0x6ED9EBA1
            elif i < 60:
                f = (b & c) | (b & d) | (c & d)
                k = 0x8F1BBCDC
            else:
                f = b ^ c ^ d
                k = 0xCA62C1D6
            var t = _rotl(a, 5) + f + e + k + w[i]
            e = d
            d = c
            c = _rotl(b, 30)
            b = a
            a = t
        h0 += a
        h1 += b
        h2 += c
        h3 += d
        h4 += e
        block += 64
    var out = List[UInt8](capacity=20)
    for v in [h0, h1, h2, h3, h4]:
        out.append(UInt8((v >> 24) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    return out^


def base64(p: Int, n: Int) -> String:
    """Standard base64 (RFC 4648, with padding)."""
    var t = Int(_B64.ptr())
    var out = List[UInt8](capacity=(n + 2) // 3 * 4)
    var i = 0
    while i < n:
        var b0 = _byte(p, i)
        var b1 = _byte(p, i + 1) if i + 1 < n else 0
        var b2 = _byte(p, i + 2) if i + 2 < n else 0
        out.append(UInt8(_byte(t, b0 >> 2)))
        out.append(UInt8(_byte(t, ((b0 & 3) << 4) | (b1 >> 4))))
        out.append(
            UInt8(_byte(t, ((b1 & 15) << 2) | (b2 >> 6))) if i + 1
            < n else UInt8(ord("="))
        )
        out.append(UInt8(_byte(t, b2 & 63)) if i + 2 < n else UInt8(ord("=")))
        i += 3
    return String(unsafe_from_utf8=Span(out))


def accept_value(key: StringSpan) -> String:
    """Sec-WebSocket-Accept for a client's Sec-WebSocket-Key."""
    var s = String(key, _GUID)
    var d = sha1(Int(s.unsafe_ptr()), s.byte_length())
    _ = s
    var b = base64(Int(d.unsafe_ptr()), len(d))
    _ = d^
    return b^


def _b64_char(b: Int) -> Bool:
    return (
        (b >= ord("A") and b <= ord("Z"))
        or (b >= ord("a") and b <= ord("z"))
        or (b >= ord("0") and b <= ord("9"))
        or b == ord("+")
        or b == ord("/")
    )


def _key_ok(key: StringSpan) -> Bool:
    """A Sec-WebSocket-Key: 16 bytes in base64 (24 characters, `==`)."""
    if key.byte_length() != 24:
        return False
    var p = Int(key.unsafe_ptr())
    for i in range(22):
        if not _b64_char(_byte(p, i)):
            return False
    return _byte(p, 22) == ord("=") and _byte(p, 23) == ord("=")


def has_token(value: StringSpan, token: StringSpan) -> Bool:
    """Whether a comma-separated field value lists `token` (ASCII case
    ignored; spaces and tabs around elements allowed)."""
    var p = Int(value.unsafe_ptr())
    var n = value.byte_length()
    var i = 0
    while i <= n:
        var j = i
        while j < n and _byte(p, j) != ord(","):
            j += 1
        var a = i
        var b = j
        while a < b and (_byte(p, a) == ord(" ") or _byte(p, a) == ord("\t")):
            a += 1
        while b > a and (
            _byte(p, b - 1) == ord(" ") or _byte(p, b - 1) == ord("\t")
        ):
            b -= 1
        if ascii_equal_fold(
            StringSpan(
                unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
                    unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](
                        unsafe_from_address=p + a
                    ),
                    length=b - a,
                )
            ),
            token,
        ):
            return True
        i = j + 1
    return False


def valid_utf8(address: Int, count: Int) -> Bool:
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=address)
    var i = 0
    while i < count:
        var lead = Int(p[unsafe_offset=i])
        i += 1
        if lead < 128:
            continue
        var tails = (
            1 if 194
            <= lead
            <= 223 else 2 if 224
            <= lead
            <= 239 else 3 if 240
            <= lead
            <= 244 else -1
        )
        if tails < 0 or tails > count - i:
            return False
        var first = Int(p[unsafe_offset=i])
        if (
            (lead == 224 and first < 160)
            or (lead == 237 and first >= 160)
            or (lead == 240 and first < 144)
            or (lead == 244 and first >= 144)
        ):
            return False
        for _ in range(tails):
            var b = Int(p[unsafe_offset=i])
            if b < 128 or b > 191:
                return False
            i += 1
    return True


def close_code_ok(code: Int) -> Bool:
    return 1000 <= code <= 1003 or 1007 <= code <= 1014 or 3000 <= code <= 4999


def key_ok(key: StringSpan) -> Bool:
    if not _key_ok(key):
        return False
    # A 16-byte nonce has four zero pad bits in its last base64 digit.
    var last = _byte(Int(key.unsafe_ptr()), 21)
    return (
        last == ord("A")
        or last == ord("Q")
        or last == ord("g")
        or last == ord("w")
    )


def token_ok(value: StringSpan) -> Bool:
    if value.byte_length() == 0:
        return False
    for raw in value.as_bytes():
        var b = Int(raw)
        if not (
            48 <= b <= 57
            or 65 <= b <= 90
            or 97 <= b <= 122
            or b == 33
            or b == 35
            or b == 36
            or b == 37
            or b == 38
            or b == 39
            or b == 42
            or b == 43
            or b == 45
            or b == 46
            or b == 94
            or b == 95
            or b == 96
            or b == 124
            or b == 126
        ):
            return False
    return True


@always_inline
def _unmask(address: Int, count: Int, mask: UInt32, start: Int):
    # Supported hosts are little-endian. Copying through a tracked local
    # permits any byte alignment without overreading the live payload. The
    # caller retains its buffer for this synchronous operation.
    var shift = UInt32((start & 3) * 8)
    var rotated = (mask >> shift) | (mask << ((32 - shift) & 31))
    var repeated = UInt64(rotated) | (UInt64(rotated) << 32)
    var i = 0
    while count - i >= 8:
        var word = UInt64(0)
        unsafe_memcpy(
            dest=Pointer(to=word).unsafe_bitcast[UInt8](),
            src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=address+i),
            count=8,
        )
        word ^= repeated
        unsafe_memcpy(
            dest=Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=address+i),
            src=Pointer(to=word).unsafe_bitcast[UInt8](),
            count=8,
        )
        i += 8
    var bytes = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=address)
    while i < count:
        bytes[unsafe_offset=i] ^= UInt8(rotated >> UInt32(8 * (i & 3)))
        i += 1


struct Decoder:
    var message: BoundedBuffer
    var control: BoundedBuffer
    var header: Array[UInt8, 14]
    var header_size: Int
    var header_needed: Int
    var active: Bool
    var frame_op: Int
    var frame_final: Bool
    var remaining: Int
    var seen: Int
    var mask: UInt32
    var message_op: Int
    var fragments: Int
    var used: Int
    var failure: Int

    def __init__(out self, maximum: Int):
        self.message = BoundedBuffer(maximum, initial=0)
        self.control = BoundedBuffer(125, initial=125)
        self.header = Array[UInt8, 14](fill=0)
        self.header_size = 0
        self.header_needed = 2
        self.active = False
        self.frame_op = 0
        self.frame_final = False
        self.remaining = 0
        self.seen = 0
        self.mask = 0
        self.message_op = 0
        self.fragments = 0
        self.used = 0
        self.failure = 0

    def fail(mut self, code: Int) -> Int:
        self.failure = code
        return -code

    def begin_frame(mut self) -> Int:
        var a = Int(self.header[0])
        var b = Int(self.header[1])
        var op = a & 15
        var fin = (a & 128) != 0
        var n7 = b & 127
        if a & 112 or not (b & 128):
            return self.fail(1002)
        if op >= 8:
            if op > 10 or not fin or n7 > 125:
                return self.fail(1002)
        elif op > 2 or (op == 0) == (self.message_op == 0):
            return self.fail(1002)
        var length = n7
        var h = 2
        if n7 == 126:
            length = (Int(self.header[2]) << 8) | Int(self.header[3])
            if length < 126:
                return self.fail(1002)
            h = 4
        elif n7 == 127:
            if self.header[2] >= 128:
                return self.fail(1002)
            length = 0
            for i in range(8):
                length = (length << 8) | Int(self.header[2 + i])
            if length < 65536:
                return self.fail(1002)
            h = 10
        if op < 8:
            var have = self.message.length if op == 0 else 0
            if length > self.message.limit - have:
                return self.fail(1009)
            if op:
                self.message.clear()
                self.message_op = op
                self.fragments = 0
            self.fragments += 1
            if self.fragments > 4096:
                return self.fail(1008)
        else:
            self.control.clear()
        self.mask = 0
        for i in range(4):
            self.mask |= UInt32(self.header[h + i]) << UInt32(8 * i)
        self.frame_op = op
        self.frame_final = fin
        self.remaining = length
        self.seen = 0
        self.active = True
        return 0

    def feed(mut self, address: Int, count: Int) -> Int:
        """Consume up to count bytes; used reports consumption. Return one
        complete message/control event, zero for more input, or -close-code.
        No borrowed pointer survives this synchronous call.
        """
        self.used = 0
        if self.failure:
            return -self.failure
        while True:
            if not self.active:
                while (
                    self.header_size < self.header_needed and self.used < count
                ):
                    self.header[self.header_size] = UInt8(
                        _byte(address, self.used)
                    )
                    self.header_size += 1
                    self.used += 1
                    if self.header_size == 2:
                        var n = Int(self.header[1]) & 127
                        self.header_needed = (
                            14 if n == 127 else 8 if n == 126 else 6
                        )
                if self.header_size < self.header_needed:
                    return 0
                var result = self.begin_frame()
                if result:
                    return result
            var take = min(count - self.used, self.remaining)
            var out = Pointer(
                to=self.control
            ) if self.frame_op >= 8 else Pointer(to=self.message)
            var offset = out[].length
            if not out[].append_raw(address + self.used, take):
                return self.fail(1009)
            _unmask(out[].bytes._address(offset), take, self.mask, self.seen)
            self.used += take
            self.seen += take
            self.remaining -= take
            if self.remaining:
                return 0
            self.active = False
            self.header_size = 0
            self.header_needed = 2
            if self.frame_op >= 8:
                if self.frame_op == WS_CLOSE:
                    var n = self.control.length
                    var p = self.control.bytes._address(0)
                    if n == 1:
                        return self.fail(1002)
                    if n >= 2:
                        if not close_code_ok((_byte(p, 0) << 8) | _byte(p, 1)):
                            return self.fail(1002)
                        if not valid_utf8(p + 2, n - 2):
                            return self.fail(1007)
                return self.frame_op
            if self.frame_final:
                var kind = self.message_op
                self.message_op = 0
                if kind == WS_TEXT and not valid_utf8(
                    self.message.bytes._address(0), self.message.length
                ):
                    return self.fail(1007)
                return kind
            if self.used == count:
                return 0
