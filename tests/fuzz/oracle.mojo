# What mojo_http.api makes of an input, for tests/fuzz/fuzz.py to compare
# with the reference (Starlette's multipart parser, Pydantic, FastAPI). One
# command per line on stdin, payloads in hex; one JSON line per command on
# stdout:
#
#   multipart BOUNDARY CHUNK BODY   the form parser fed the body whole, and
#                                   CHUNK bytes at a time
#   date|datetime|uuid TEXT         a value read from text (a query parameter)
#   jdate|jdatetime|juuid JSON      a JSON value read in a model
#   model JSON                      a request body for tests/fuzz/fuzz_app.py's
#                                   Model, as the server reads it
#   text BYTES                      the bytes as text, as the layer decodes them
#   scalar int|float|bool TEXT      a query parameter's value of that type
#   ftext NUMBER                    the number written as JSON
#   b64 TEXT                        HTTPBasic's base64 decoding: the bytes, or
#                                   an error
#   response HEAD PIECE BYTES       a response as the outbound client reads it
#                                   (HEAD 1: to a HEAD request), PIECE bytes
#                                   at a time, then the connection closing
#   regex PATTERN INPUT             `pattern=`'s engine: the pattern compiled
#                                   (ok, syntax or size) and, unless INPUT is
#                                   "-", whether it matches the input (and
#                                   whether its NFA and DFA agree)

from std.collections import Optional
from std.ffi import external_call

from mojo_http.api import Date, DateTime, Field, IntEnum, Map, OneOf, UUID, from_json, to_json
from mojo_http.api.api import _body_bytes, _from_text, _text
from mojo_http.api.json import detail_json, quote
from mojo_http.api.multipart import _Spool, _close_spool, _feed, _spool_at, _spool_end
from mojo_http.api.regex import Regex, compile_regex
from mojo_http.api.security import b64decode
from mojo_http.client.client import read_response
from mojo_http.client.protocol import Response
from mojo_http.api.types import Invalid, date_from_text, datetime_from_text, uuid_from_text


# ------------------------------------------------------------------ hex


def _nibble(c: Int) -> Int:
    return c - 0x30 if c <= 0x39 else c - 0x61 + 10


def unhex(h: StringSpan) -> List[UInt8]:
    var b = h.as_bytes()
    var out = List[UInt8](capacity=len(b) // 2)
    var i = 0
    while i + 1 < len(b):
        out.append(UInt8(_nibble(Int(b[i])) * 16 + _nibble(Int(b[i + 1]))))
        i += 2
    return out^


def tohex(b: Span[UInt8, _]) -> String:
    comptime DIGITS = "0123456789abcdef"
    var out = String(capacity_bytes=len(b) * 2)
    for c in b:
        var v = Int(c)
        out += String(DIGITS[byte = v >> 4 : (v >> 4) + 1])
        out += String(DIGITS[byte = v & 15 : (v & 15) + 1])
    return out^


def text_of(b: List[UInt8]) -> String:
    """Bytes as text, invalid UTF-8 as U+FFFD (as the layer decodes)."""
    return _text(StringSlice(unsafe_from_utf8=Span(b)))


# ------------------------------------------------------------ multipart


def part_json(name: String, file: Bool, filename: String, ctype: Optional[String], data: Span[UInt8, _]) -> String:
    return String(
        "[", quote(name), ",", "true" if file else "false", ",", quote(filename), ",",
        quote(ctype.value()) if ctype else "null", ',"', tohex(data), '"]',
    )


def spooled(boundary: List[UInt8], chunk: Int, body: List[UInt8], mut problem: String) raises -> String:
    """The parts the streamed parser finds, fed `chunk` bytes at a time."""
    from std.memory.alloc import unsafe_alloc

    var addr = unsafe_alloc[_Spool](1)
    addr.unsafe_write(_Spool(Span(boundary), 1 << 40))
    var s = Int(addr)
    var i = 0
    while i < len(body) and _spool_at(s)[].error == 0:
        var j = min(i + chunk, len(body))
        _feed(_spool_at(s)[], Span(body)[i:j])
        i = j
    if _spool_at(s)[].error == 0:
        _spool_end(_spool_at(s)[])
    ref sp = _spool_at(s)[]
    var out = String("[")
    if sp.error == 0:
        for k in range(len(sp.parts)):
            ref p = sp.parts[k]
            if k > 0:
                out += ","
            if p.file:
                ref f = sp.files[p.start]
                var data = f.data.copy()
                if f.path.byte_length() > 0:
                    var h = open(f.path, "r")
                    data = h.read_bytes()
                    h.close()
                out += part_json(p.name, True, p.filename, p.content_type, Span(data))
            else:
                out += part_json(p.name, False, String(), None, p.text.as_bytes())
    out += "]"
    problem = sp.problem.copy()
    _close_spool(s)
    return out^


def multipart(boundary: List[UInt8], chunk: Int, body: List[UInt8]) raises -> String:
    """The body whole, and in pieces of `chunk` bytes: they must agree."""
    var p1 = String()
    var p2 = String()
    var whole = spooled(boundary, max(len(body), 1), body, p1)
    var pieces = spooled(boundary, chunk, body, p2)
    return String('{"buffered":', whole, ',"streamed":', pieces, ',"problem":', quote(p2), ',"problem_whole":', quote(p1), "}")


# ------------------------------------------------------- dates and UUIDs


def answer(ok: Bool, value: String, why: Invalid) -> String:
    if ok:
        return String('{"ok":', quote(value), "}")
    var out = String('{"type":', quote(why.type), ',"msg":', quote(why.message()))
    if why.detail.byte_length() > 0:
        out += String(',"ctx":', quote(why.detail))
    return out + "}"


def text_value(kind: String, text: String) -> String:
    var why = Invalid()
    if kind == "date":
        var d = Date(1970, 1, 1)
        var ok = date_from_text(text, d, why)
        return answer(ok, String(d), why)
    if kind == "datetime":
        var dt = DateTime(1970, 1, 1)
        var ok = datetime_from_text(text, dt, why)
        return answer(ok, String(dt), why)
    var u = UUID(0, 0)
    var ok = uuid_from_text(text, u, why)
    return answer(ok, String(u), why)


@fieldwise_init
struct OnDate(Copyable):
    var v: Date


@fieldwise_init
struct OnDateTime(Copyable):
    var v: DateTime


@fieldwise_init
struct OnUUID(Copyable):
    var v: UUID


def json_value(kind: String, json: String) -> String:
    var doc = String('{"v":', json, "}")
    try:
        var out: String
        if kind == "jdate":
            out = to_json(from_json[OnDate](doc))
        elif kind == "jdatetime":
            out = to_json(from_json[OnDateTime](doc))
        else:
            out = to_json(from_json[OnUUID](doc))
        return String('{"ok":', out[byte = 5 : out.byte_length() - 1], "}")
    except e:
        return String('{"detail":', String(e), "}")


# -------------------------------------------------------------- scalars


def first(errors: List[String]) raises -> String:
    """The first error, as {type, msg}."""
    var d = from_json[Detail](detail_json(errors))
    return String('{"type":', quote(d.detail[0].type), ',"msg":', quote(d.detail[0].msg), "}")


@fieldwise_init
struct Item(Copyable):
    var type: String
    var msg: String


@fieldwise_init
struct Detail(Copyable):
    var detail: List[Item]


def scalar(kind: String, text: String) raises -> String:
    from std.memory.alloc import unsafe_alloc

    var errors = List[String]()
    if kind == "int":
        var slot = unsafe_alloc[Int](1)
        _from_text[Int](text, errors, "query", "q", -1, Int(slot))
        var v = slot.unsafe_take_pointee()
        slot.unsafe_free()
        return first(errors) if len(errors) > 0 else String('{"ok":', v, "}")
    if kind == "float":
        var slot = unsafe_alloc[Float64](1)
        _from_text[Float64](text, errors, "query", "q", -1, Int(slot))
        var v = slot.unsafe_take_pointee()
        slot.unsafe_free()
        if len(errors) > 0:
            return first(errors)
        return String('{"ok":', to_json(v), "}")
    var slot = unsafe_alloc[Bool](1)
    _from_text[Bool](text, errors, "query", "q", -1, Int(slot))
    var v = slot.unsafe_take_pointee()
    slot.unsafe_free()
    return first(errors) if len(errors) > 0 else String('{"ok":', "true" if v else "false", "}")


# ---------------------------------------------------------------- model

comptime Level = IntEnum["Level", 1, 2]


@fieldwise_init
struct Inner(Copyable):
    var x: Int
    var tags: List[String]


@fieldwise_init
struct Model(Copyable):
    """The Model of tests/fuzz/fuzz_app.py."""

    var i: Int
    var f: Float64
    var b: Bool
    var s: String
    var o: Optional[Int]
    var l: List[Int]
    var inner: Inner
    var m: Map[Float64]
    var n: Field[Int, ge=0, le=100]
    var t: Field[String, min_length=1, max_length=5]
    var c: OneOf["red", "green"]
    var e: Level
    var d: Optional[Date]


def model(body: List[UInt8]) -> String:
    from std.memory.alloc import unsafe_alloc

    var errors = List[String]()
    var slot = unsafe_alloc[Model](1)
    _body_bytes[Model](Span(body), errors, Int(slot))
    var m = slot.unsafe_take_pointee()
    slot.unsafe_free()
    if len(errors) > 0:
        return String('{"status":422,"json":', detail_json(errors), "}")
    return String('{"status":200,"json":', to_json(m), "}")


# ------------------------------------------------------------------ main


struct Lines:
    """Lines from stdin, read with read(2) (`input()` keeps what it
    buffered past the first line to itself)."""

    var buf: List[UInt8]
    var eof: Bool

    def __init__(out self):
        self.buf = List[UInt8]()
        self.eof = False

    def next(mut self, mut line: String) -> Bool:
        while True:
            for k in range(len(self.buf)):
                if self.buf[k] == 0x0A:
                    line = String(StringSlice(unsafe_from_utf8=Span(self.buf)[0:k]))
                    var rest = List[UInt8](capacity=len(self.buf) - k - 1)
                    for j in range(k + 1, len(self.buf)):
                        rest.append(self.buf[j])
                    self.buf = rest^
                    return True
            if self.eof:
                return False
            var chunk = List[UInt8](length=1 << 16, fill=0)
            var n = external_call["read", Int](Int32(0), chunk.unsafe_ptr(), 1 << 16)
            _ = chunk
            if n <= 0:
                self.eof = True
                if len(self.buf) == 0:
                    return False
                self.buf.append(0x0A)
                continue
            for j in range(n):
                self.buf.append(chunk[j])


def main() raises:
    var lines = Lines()
    var last_pattern = String("\x00none")
    var last = Regex()
    while True:
        var line = String()
        if not lines.next(line):
            break
        var words = line.split(" ")
        if len(words) == 0 or line.byte_length() == 0:
            continue
        var cmd = String(words[0])
        var out: String
        if cmd == "multipart":
            out = multipart(unhex(words[1]), Int(String(words[2])), unhex(words[3]))
        elif cmd == "date" or cmd == "datetime" or cmd == "uuid":
            out = text_value(cmd, text_of(unhex(words[1])))
        elif cmd == "jdate" or cmd == "jdatetime" or cmd == "juuid":
            out = json_value(cmd, text_of(unhex(words[1])))
        elif cmd == "model":
            out = model(unhex(words[1]))
        elif cmd == "scalar":
            out = scalar(String(words[1]), text_of(unhex(words[2])))
        elif cmd == "b64":
            var decoded = b64decode(text_of(unhex(words[1])))
            out = String('{"bytes":"', tohex(decoded.value()), '"}') if decoded else String('{"error":true}')
        elif cmd == "response":
            var data = unhex(words[3])
            var o = read_response(Span(data), String(words[1]) == "1", 1 << 20, Int(String(words[2])))
            # The same bytes with the body read as a stream: the pieces
            # are the body, and the two agree on whether there is one.
            var s = read_response(Span(data), String(words[1]) == "1", 1 << 20, Int(String(words[2])), True)
            var agree = o.is_success() == s.is_success()
            if o.is_success() and s.is_success():
                var streamed = s.take_value()
                ref whole = Pointer[Response, MutUntrackedOrigin](unsafe_from_address=o._value)[]
                agree = whole.status == streamed.status and whole.body == streamed.body and whole.reusable == streamed.reusable
            if not agree:
                out = String('{"error":-1,"why":"the stream and the whole response disagree"}')
            elif o.is_success():
                var r = o.take_value()
                var fields = String()
                for h in r.headers:
                    fields += String("," if fields.byte_length() > 0 else "", '["', h.name, '","', tohex(Span(h.value)), '"]')
                out = String('{"status":', r.status, ',"headers":[', fields, '],"body":"', tohex(Span(r.body)), '","reusable":', "true" if r.reusable else "false", "}")
            else:
                out = String('{"error":', o.error.code, ',"why":', quote(o.error.message), "}")
        elif cmd == "regex":
            var pattern = text_of(unhex(words[1]))
            if pattern != last_pattern:
                last = compile_regex(pattern)
                last_pattern = pattern
            var kind = "ok" if last.ok else ("size" if last.size else "syntax")
            var matched = "null"
            var both = "null"
            if last.ok and String(words[2]) != "-":
                var text = text_of(unhex(words[2]))
                var nfa = last.search_with(text, False)
                var dfa = last.search_with(text, True)
                matched = "true" if last.search(text) else "false"
                both = "true" if nfa == dfa else "false"
            out = String('{"compile":"', kind, '","match":', matched, ',"engines_agree":', both, ',"why":', quote(last.message), "}")
        elif cmd == "ftext":
            out = String('{"text":', quote(to_json(atof(text_of(unhex(words[1]))))), "}")
        elif cmd == "text":
            out = String('{"text":"', tohex(text_of(unhex(words[1])).as_bytes()), '"}')
        else:
            out = String('{"error":', quote(String("unknown command ", cmd)), "}")
        print(out, flush=True)
