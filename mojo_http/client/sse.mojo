"""Server-sent events, as a browser's EventSource reads them (the HTML
standard's "event stream interpretation"): bytes in, events out.

    var p = SseParser()
    var at = 0
    while p.feed(bytes, at):          # True: an event is complete
        ...                           # p.event, p.data, p.id

- Lines end with CRLF, LF or CR. One that starts with `:` is a comment.
- `data:` lines are gathered, a line feed between them; `event:` names the
  event (`message` if none did); `id:` sets the last event's id, which
  stays for the events after it; `retry:` (digits only) is the stream's
  reconnection time, in milliseconds. One space after the colon isn't
  part of the value. Other fields are ignored.
- An empty line ends the event. With no `data:` line there is nothing to
  give, and the event's name is forgotten.
- A byte order mark at the very start is skipped.

`data` is text: bytes that aren't UTF-8 are given as `?`. An event, or
one line, past `max_event` bytes (1 MiB unless said) sets `too_large` and
ends the parse: the reader stops there.
"""


struct SseParser(Movable):
    var _line: List[UInt8]
    var _cr: Bool
    """The last byte was a CR: a line feed next belongs to that line end."""
    var _first: Bool
    """Nothing read yet (a byte order mark may come)."""
    var _bom: Int
    """How many bytes of a byte order mark have matched so far."""
    var _data: List[UInt8]
    var _has_data: Bool
    var _event: String
    var _id: String
    var max_event: Int
    var too_large: Bool
    var retry_ms: Int
    """The stream's reconnection time, once a `retry:` gave one (else -1)."""
    var event: String
    var data: String
    var id: String

    def __init__(out self, max_event: Int = 1048576):
        self._line = List[UInt8]()
        self._cr = False
        self._first = True
        self._bom = 0
        self._data = List[UInt8]()
        self._has_data = False
        self._event = String()
        self._id = String()
        self.max_event = max_event
        self.too_large = False
        self.retry_ms = -1
        self.event = String()
        self.data = String()
        self.id = String()

    def feed(mut self, bytes: Span[UInt8, _], mut at: Int) -> Bool:
        """Read `bytes` from `at` until an event is complete (True, with
        `at` past what was read: call again for the next) or they run out
        (False)."""
        while at < len(bytes) and not self.too_large:
            var c = bytes[at]
            at += 1
            if self._first:
                # U+FEFF, as UTF-8: EF BB BF.
                if (self._bom == 0 and c == 0xEF) or (self._bom == 1 and c == 0xBB):
                    self._bom += 1
                    continue
                self._first = False
                if self._bom == 2 and c == 0xBF:
                    continue
                if self._bom == 1:
                    self._line.append(0xEF)
                elif self._bom == 2:
                    self._line.append(0xEF)
                    self._line.append(0xBB)
            if c == 0x0A and self._cr:
                self._cr = False
                continue
            self._cr = c == 0x0D
            if c == 0x0A or c == 0x0D:
                if self._end_line():
                    return True
                continue
            if len(self._line) >= self.max_event:
                self.too_large = True
                return False
            self._line.append(c)
        return False

    def _end_line(mut self) -> Bool:
        """A line is complete; True if it ended an event to give."""
        if len(self._line) == 0:
            var give = self._has_data
            if give:
                self.event = String("message") if self._event.byte_length() == 0 else self._event.copy()
                self.data = _text(self._data)
                self.id = self._id.copy()
            self._data.clear()
            self._has_data = False
            self._event = String()
            return give
        var colon = -1
        for i in range(len(self._line)):
            if self._line[i] == 0x3A:
                colon = i
                break
        if colon != 0:
            var name_end = colon if colon > 0 else len(self._line)
            var value_start = len(self._line)
            if colon > 0:
                value_start = colon + 1
                if value_start < len(self._line) and self._line[value_start] == 0x20:
                    value_start += 1
            var name = _text_of(self._line, 0, name_end)
            if name == "data":
                if self._has_data:
                    self._data.append(0x0A)
                self._has_data = True
                if len(self._data) + len(self._line) - value_start > self.max_event:
                    self.too_large = True
                else:
                    for i in range(value_start, len(self._line)):
                        self._data.append(self._line[i])
            elif name == "event":
                self._event = _text_of(self._line, value_start, len(self._line))
            elif name == "id":
                var has_nul = False
                for i in range(value_start, len(self._line)):
                    if self._line[i] == 0:
                        has_nul = True
                if not has_nul:
                    self._id = _text_of(self._line, value_start, len(self._line))
            elif name == "retry":
                var n = 0
                var digits = value_start < len(self._line)
                for i in range(value_start, len(self._line)):
                    var d = Int(self._line[i]) - 0x30
                    if d < 0 or d > 9 or n > 100_000_000_000:
                        digits = False
                    else:
                        n = n * 10 + d
                if digits:
                    self.retry_ms = n
        self._line.clear()
        return False


def _text_of(b: List[UInt8], start: Int, end: Int) -> String:
    var part = List[UInt8](capacity=end - start)
    for i in range(start, end):
        part.append(b[i])
    return _text(part)


def _text(b: List[UInt8]) -> String:
    """The bytes as text; where they aren't UTF-8, each byte past ASCII as
    `?`."""
    try:
        return String(from_utf8=Span(b))
    except:
        var out = String(capacity_bytes=len(b))
        for i in range(len(b)):
            if b[i] < 0x80:
                out += chr(Int(b[i]))
            else:
                out += "?"
        return out^
