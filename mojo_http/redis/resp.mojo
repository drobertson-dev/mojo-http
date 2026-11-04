"""Redis's protocol, RESP2 (redis.io, "Redis serialization protocol"):
commands as arrays of bulk strings, replies as one of five types.

    var cmd = Cmd("SET").arg("greeting").arg("hello").arg("PX").arg_int(1000)
    cmd.encode(out)                       # *5\\r\\n$3\\r\\nSET\\r\\n...

A reply is a simple string (`+OK`), an error (`-ERR ...`), an integer
(`:3`), a bulk string (`$5\\r\\nhello`, or `$-1` for nil) or an array
(`*2`..., `*-1` for nil) of replies. `reply_length` says whether a whole
one has arrived; `Reply.parse` reads it.
"""

from std.memory import unsafe_memcpy

comptime R_NIL = 0
comptime R_STATUS = 1
comptime R_ERROR = 2
comptime R_INT = 3
comptime R_BULK = 4
comptime R_ARRAY = 5

comptime MAX_DEPTH = 32
comptime MAX_LINE = 65536


@always_inline
def _b(p: Int) -> Int:
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[])


def _put(mut out: List[UInt8], s: StringSpan):
    out.extend(s.as_bytes())


def _put_bytes(mut out: List[UInt8], p: Int, n: Int):
    if n <= 0:
        return
    var at = len(out)
    out.resize(at + n, 0)
    unsafe_memcpy(
        dest=out.unsafe_ptr().unsafe_offset(at),
        src=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p),
        count=n,
    )


struct Cmd(Copyable, Movable):
    """A command: its name and arguments, each a bulk string."""

    var args: List[UInt8]
    var count: Int

    def __init__(out self, name: StringSpan):
        self.args = List[UInt8]()
        self.count = 0
        self._add(Int(name.unsafe_ptr()), name.byte_length())

    def _add(mut self, p: Int, n: Int):
        _put(self.args, "$")
        _put(self.args, String(n))
        _put(self.args, "\r\n")
        _put_bytes(self.args, p, n)
        _put(self.args, "\r\n")
        self.count += 1

    def arg(var self, s: StringSpan) -> Self:
        self._add(Int(s.unsafe_ptr()), s.byte_length())
        return self^

    def arg_bytes(var self, b: Span[UInt8, _]) -> Self:
        self._add(Int(b.unsafe_ptr()), len(b))
        return self^

    def arg_int(var self, v: Int) -> Self:
        var s = String(v)
        self._add(Int(s.unsafe_ptr()), s.byte_length())
        _ = s^
        return self^

    def encode(self, mut out: List[UInt8]):
        _put(out, "*")
        _put(out, String(self.count))
        _put(out, "\r\n")
        out.extend(Span(self.args))


def _line_end(p: Int, n: Int) -> Int:
    """The offset of the CR of the first CRLF, or -1."""
    var i = 0
    while i + 1 < n:
        if _b(p + i) == 13 and _b(p + i + 1) == 10:
            return i
        i += 1
    return -1


def _number(p: Int, n: Int, mut ok: Bool) -> Int:
    var i = 0
    var negative = False
    if n > 0 and _b(p) == 45:
        negative = True
        i = 1
    ok = i < n and n - i <= 19
    var v = 0
    while i < n:
        var d = _b(p + i) - 48
        if d < 0 or d > 9:
            ok = False
            return 0
        v = v * 10 + d
        i += 1
    return -v if negative else v


def reply_length(p: Int, n: Int, depth: Int = 0) -> Int:
    """The bytes of the whole reply at `p`: 0 if it hasn't all arrived, -1
    if it's malformed (or deeper than MAX_DEPTH, or a line past MAX_LINE)."""
    if n < 1:
        return 0
    if depth > MAX_DEPTH:
        return -1
    var t = _b(p)
    var le = _line_end(p + 1, n - 1)
    if le < 0:
        return -1 if n > MAX_LINE else 0
    le += 1
    if t == 43 or t == 45 or t == 58:  # + - :
        if t == 58:
            var ok = False
            _ = _number(p + 1, le - 1, ok)
            if not ok:
                return -1
        return le + 2
    var ok = False
    var count = _number(p + 1, le - 1, ok)
    if not ok or count < -1:
        return -1
    if t == 36:  # $
        if count == -1:
            return le + 2
        var total = le + 2 + count + 2
        if n < total:
            return 0
        if _b(p + total - 2) != 13 or _b(p + total - 1) != 10:
            return -1
        return total
    if t == 42:  # *
        if count == -1:
            return le + 2
        var at = le + 2
        for _ in range(count):
            var k = reply_length(p + at, n - at, depth + 1)
            if k <= 0:
                return k
            at += k
        return at
    return -1


struct Reply(Movable):
    """A reply, its parts in order (an array's elements follow it): each
    part's kind, its number (an integer's value, a string's length, an
    array's count) and where its text is in `data`."""

    var kinds: List[Int]
    var nums: List[Int]
    var starts: List[Int]
    var data: List[UInt8]

    def __init__(out self):
        self.kinds = List[Int]()
        self.nums = List[Int]()
        self.starts = List[Int]()
        self.data = List[UInt8]()

    @staticmethod
    def parse(p: Int, n: Int) -> Reply:
        """The whole reply at `p` (`reply_length` said it's there)."""
        var r = Reply()
        _ = r._read(p, n)
        return r^

    def _read(mut self, p: Int, n: Int) -> Int:
        var t = _b(p)
        var le = _line_end(p + 1, n - 1) + 1
        var ok = False
        if t == 43 or t == 45:
            self.kinds.append(R_STATUS if t == 43 else R_ERROR)
            self.nums.append(le - 1)
            self.starts.append(len(self.data))
            _put_bytes(self.data, p + 1, le - 1)
            return le + 2
        var v = _number(p + 1, le - 1, ok)
        if t == 58:
            self.kinds.append(R_INT)
            self.nums.append(v)
            self.starts.append(len(self.data))
            return le + 2
        if v == -1:
            self.kinds.append(R_NIL)
            self.nums.append(0)
            self.starts.append(len(self.data))
            return le + 2
        if t == 36:
            self.kinds.append(R_BULK)
            self.nums.append(v)
            self.starts.append(len(self.data))
            _put_bytes(self.data, p + le + 2, v)
            return le + 2 + v + 2
        self.kinds.append(R_ARRAY)
        self.nums.append(v)
        self.starts.append(len(self.data))
        var at = le + 2
        for _ in range(v):
            at += self._read(p + at, n - at)
        return at

    def kind(self, part: Int = 0) -> Int:
        return self.kinds[part]

    def is_nil(self, part: Int = 0) -> Bool:
        return self.kinds[part] == R_NIL

    def is_error(self, part: Int = 0) -> Bool:
        return self.kinds[part] == R_ERROR

    def bytes(ref self, part: Int = 0) -> Span[UInt8, origin_of(self.data)]:
        """A string's bytes (a status, an error, a bulk string); empty for
        the others."""
        var k = self.kinds[part]
        var n = self.nums[part] if (k == R_STATUS or k == R_ERROR or k == R_BULK) else 0
        var at = self.starts[part]
        return Span(self.data)[at : at + n]

    def text(ref self, part: Int = 0) -> StringSpan[origin_of(self.data)]:
        """A string as text (UTF-8, the server's word)."""
        return StringSpan[origin_of(self.data)](unsafe_from_utf8=self.bytes(part))

    def int(self, part: Int = 0) -> Int:
        """An integer reply, or a string that holds one; else 0."""
        var k = self.kinds[part]
        if k == R_INT:
            return self.nums[part]
        if k == R_BULK or k == R_STATUS:
            var ok = False
            var v = _number(Int(self.data.unsafe_ptr()) + self.starts[part], self.nums[part], ok)
            return v if ok else 0
        return 0

    def len(self, part: Int = 0) -> Int:
        """An array's element count; 0 for the others."""
        return self.nums[part] if self.kinds[part] == R_ARRAY else 0

    def _next(self, part: Int) -> Int:
        """The part after `part` and everything in it."""
        if self.kinds[part] != R_ARRAY:
            return part + 1
        var at = part + 1
        for _ in range(self.nums[part]):
            at = self._next(at)
        return at

    def item(self, i: Int, part: Int = 0) -> Int:
        """Element `i` of the array `part`, as a part."""
        var at = part + 1
        for _ in range(i):
            at = self._next(at)
        return at
