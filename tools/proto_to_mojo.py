#!/usr/bin/env python3
"""Generate mojo_http.grpc bindings from a proto3 file: a struct per message
(its fields, `write`/`encode` and `parse`), constants per enum, and per
service a trait to implement, the handlers that call it and the routes,
and a client to call it with.

    python3 tools/proto_to_mojo.py greeter.proto -o greeter_pb.mojo

    # greeter.proto
    service Greeter { rpc SayHello(HelloRequest) returns (HelloReply); }

    # the application
    from greeter_pb import GreeterService, HelloReply, HelloRequest, add_greeter

    struct Greeter(GreeterService):
        @staticmethod
        @always_inline
        __async def say_hello(request: HelloRequest, mut reply: HelloReply, mut call: GrpcCall) -> Int:
            reply.message = String("Hello, ", request.name)
            return GRPC_OK

    add_greeter[Greeter](router)

A service's methods are `@staticmethod @always_inline __async def`s (the
decorators are the implementation's to write: Mojo 1.2 awaits only a
coroutine it can inline) that return a gRPC status; anything but GRPC_OK
fails the call with it (`call.fail(code, "why")` first, for a message):

    rpc Unary(Req) returns (Resp)                  unary(request: Req, mut reply: Resp, mut call: GrpcCall) -> Int
    rpc Down(Req) returns (stream Resp)            down(request: Req, call: GrpcStream) -> Int        # __await call.send(reply.encode())
    rpc Up(stream Req) returns (Resp)              up(call: GrpcStream, mut reply: Resp) -> Int       # __await call.recv(), m.parse(call.message())
    rpc Both(stream Req) returns (stream Resp)     both(call: GrpcStream) -> Int

To call a service, its client over a `GrpcChannel`:

    from greeter_pb import GreeterClient, HelloRequest

    var greeter = GreeterClient(GrpcChannel("http://127.0.0.1:50051"))
    var request = HelloRequest()
    request.name = "Mojo"
    var o = __await greeter.say_hello(request)        # TaskOutcome[HelloReply]

A unary method takes the request and gives the reply, or the call's
failure (`grpc_status(o.error.code)`, `o.error.message`). A streaming
method gives the call itself (`GrpcClientCall`: `send`, `finish`, `recv`),
its messages encoded and parsed with the generated types
(`request.encode()`, `reply.parse(call.message())`).

What maps: every scalar type (the integers are `Int`; a uint64 past 2^63
keeps its bits), string (`String`, checked as UTF-8), bytes
(`List[UInt8]`), enums (`Int`, with `Enum_VALUE` constants), messages
(the struct, with `has_name` beside it), nested messages and enums
(`Outer_Inner`), `repeated` (a `List`;
numbers packed unless `[packed = false]`, read either way), `optional`
(`has_name`), `oneof` (its members as fields, and `which_name`, the
number of the one set, or 0), and `map<K, V>` (a `Dict`). A message
inside itself, directly or through others, can't be a Mojo struct's
field: such a field is kept as its bytes (`List[UInt8]`; `T().parse(...)`
reads them, `t.encode().buf` makes them), checked as its message when
read. Fields a message doesn't know are kept as they came
(`unknown_fields`) and written back after the others, as protobuf's own
libraries do. Not supported, and reported: proto2, imports, groups,
extensions.

Field names that Mojo keeps for itself, or that a message's own methods
use, get a trailing underscore (`in` -> `in_`).
"""

import argparse
import re
import sys

SCALARS = {
    # proto type: (mojo type, default, wire, read, write if not default, write always, packed write, packed read)
    "int32": ("Int", "0", "WIRE_VARINT", "r.int32()", "w.int32({n}, {v})", "w.put_varint({n}, {v})", "p.raw_varint({v})", "as_int32(p.varint())"),
    "int64": ("Int", "0", "WIRE_VARINT", "r.int64()", "w.int64({n}, {v})", "w.put_varint({n}, {v})", "p.raw_varint({v})", "p.varint()"),
    "uint32": ("Int", "0", "WIRE_VARINT", "r.uint32()", "w.uint32({n}, {v})", "w.put_varint({n}, {v} & 0xFFFFFFFF)", "p.raw_varint({v} & 0xFFFFFFFF)", "p.varint() & 0xFFFFFFFF"),
    "uint64": ("Int", "0", "WIRE_VARINT", "r.uint64()", "w.uint64({n}, {v})", "w.put_varint({n}, {v})", "p.raw_varint({v})", "p.varint()"),
    "sint32": ("Int", "0", "WIRE_VARINT", "r.sint32()", "w.sint32({n}, {v})", "w.put_varint({n}, zigzag32({v}))", "p.raw_varint(zigzag32({v}))", "as_sint32(p.varint())"),
    "sint64": ("Int", "0", "WIRE_VARINT", "r.sint64()", "w.sint64({n}, {v})", "w.put_varint({n}, zigzag64({v}))", "p.raw_varint(zigzag64({v}))", "as_sint64(p.varint())"),
    "bool": ("Bool", "False", "WIRE_VARINT", "r.bool()", "w.bool({n}, {v})", "w.put_varint({n}, 1 if {v} else 0)", "p.raw_varint(1 if {v} else 0)", "p.varint() != 0"),
    "fixed32": ("Int", "0", "WIRE_I32", "r.fixed32()", "w.fixed32({n}, {v})", "w.put_fixed32({n}, {v})", "p.raw_fixed32({v})", "p.fixed32()"),
    "sfixed32": ("Int", "0", "WIRE_I32", "r.sfixed32()", "w.fixed32({n}, {v})", "w.put_fixed32({n}, {v})", "p.raw_fixed32({v})", "as_int32(p.fixed32())"),
    "fixed64": ("Int", "0", "WIRE_I64", "r.fixed64()", "w.fixed64({n}, {v})", "w.put_fixed64({n}, {v})", "p.raw_fixed64({v})", "p.fixed64()"),
    "sfixed64": ("Int", "0", "WIRE_I64", "r.fixed64()", "w.fixed64({n}, {v})", "w.put_fixed64({n}, {v})", "p.raw_fixed64({v})", "p.fixed64()"),
    "double": ("Float64", "0.0", "WIRE_I64", "r.double()", "w.double({n}, {v})", "w.put_fixed64({n}, double_bits({v}))", "p.raw_fixed64(double_bits({v}))", "as_double(p.fixed64())"),
    "float": ("Float32", "0.0", "WIRE_I32", "r.float()", "w.float({n}, {v})", "w.put_fixed32({n}, float_bits({v}))", "p.raw_fixed32(float_bits({v}))", "as_float(p.fixed32())"),
    "string": ("String", "String()", "WIRE_LEN", "String(r.text())", "w.string({n}, {v})", "w.put_bytes({n}, Int({v}.unsafe_ptr()), {v}.byte_length())", None, None),
    "bytes": ("List[UInt8]", "List[UInt8]()", "WIRE_LEN", "List[UInt8](r.bytes())", "w.bytes({n}, Span({v}))", "w.put_bytes({n}, Int({v}.unsafe_ptr()), len({v}))", None, None),
}
ENUM = ("Int", "0", "WIRE_VARINT", "r.int32()", "w.enum({n}, {v})", "w.put_varint({n}, {v})", "p.raw_varint({v})", "as_int32(p.varint())")
MAP_KEYS = ("int32", "int64", "uint32", "uint64", "sint32", "sint64", "fixed32", "fixed64", "sfixed32", "sfixed64", "bool", "string")

RESERVED = set(
    """and as assert async await break class comptime continue def del elif else except False finally for from global if
    import imm in is lambda mut None nonlocal not or out owned pass raise read ref return struct trait True try type var
    while with yield self Self write encode parse""".split()
)


class Unsupported(Exception):
    pass


# ----------------------------------------------------------------- parsing

TOKEN = re.compile(
    r"""\s+|//[^\n]*|/\*.*?\*/|(?P<str>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|(?P<word>[A-Za-z_][\w.]*|\.[A-Za-z_][\w.]*)"""
    r"""|(?P<num>-?(?:0[xX][0-9a-fA-F]+|\d+(?:\.\d+)?(?:[eE][-+]?\d+)?|inf|nan))|(?P<sym>[{}()\[\]<>=;,-])""",
    re.S,
)


def tokens(text):
    out = []
    at = 0
    line = 1
    while at < len(text):
        m = TOKEN.match(text, at)
        if not m:
            raise Unsupported("line %d: can't read %r" % (line, text[at : at + 20]))
        if m.lastgroup:
            out.append((m.lastgroup, m.group(m.lastgroup), line))
        line += text.count("\n", at, m.end())
        at = m.end()
    return out


class Parser:
    def __init__(self, text):
        self.toks = tokens(text)
        self.at = 0

    def peek(self):
        return self.toks[self.at][1] if self.at < len(self.toks) else None

    def line(self):
        return self.toks[min(self.at, len(self.toks) - 1)][2] if self.toks else 0

    def take(self, want=None):
        if self.at >= len(self.toks):
            raise Unsupported("the file ends too soon")
        kind, value, line = self.toks[self.at]
        if want is not None and value != want:
            raise Unsupported("line %d: %r expected, %r found" % (line, want, value))
        self.at += 1
        return value

    def name(self):
        kind, value, line = self.toks[self.at]
        if kind != "word":
            raise Unsupported("line %d: a name expected, %r found" % (line, value))
        self.at += 1
        return value

    def number(self):
        kind, value, line = self.toks[self.at]
        if kind != "num":
            raise Unsupported("line %d: a number expected, %r found" % (line, value))
        self.at += 1
        return int(value, 0)

    def skip_statement(self):
        """An `option`, `reserved` or `extensions` statement, to its `;`."""
        depth = 0
        while True:
            t = self.take()
            if t == "{":
                depth += 1
            elif t == "}":
                depth -= 1
            elif t == ";" and depth == 0:
                return

    def field_options(self):
        """`[name = value, ...]` after a field: as a dict."""
        out = {}
        if self.peek() != "[":
            return out
        self.take("[")
        while True:
            key = self.take()
            if key == "(":
                key = "(" + self.name() + ")"
                self.take(")")
                while self.peek() not in ("=",):
                    key += self.take()
            self.take("=")
            value = self.take()
            if value == "{":
                depth = 1
                while depth:
                    t = self.take()
                    depth += (t == "{") - (t == "}")
            out[key] = value
            if self.peek() == ",":
                self.take(",")
                continue
            self.take("]")
            return out

    def file(self):
        doc = {"package": "", "messages": [], "enums": [], "services": []}
        while self.peek() is not None:
            t = self.take()
            if t == "syntax":
                self.take("=")
                syntax = self.take().strip("\"'")
                if syntax != "proto3":
                    raise Unsupported('syntax "%s": only proto3 is generated for' % syntax)
                self.take(";")
            elif t == "edition":
                raise Unsupported("editions: only proto3 is generated for")
            elif t == "package":
                doc["package"] = self.name()
                self.take(";")
            elif t == "import":
                raise Unsupported("line %d: imports aren't followed (put the messages in one file)" % self.line())
            elif t == "option":
                self.skip_statement()
            elif t == "message":
                doc["messages"].append(self.message(""))
            elif t == "enum":
                doc["enums"].append(self.enum(""))
            elif t == "service":
                doc["services"].append(self.service())
            elif t == "extend":
                raise Unsupported("line %d: extensions aren't supported" % self.line())
            elif t != ";":
                raise Unsupported("line %d: %r where a definition was expected" % (self.line(), t))
        return doc

    def message(self, scope):
        name = self.name()
        full = scope + name
        m = {"name": full, "fields": [], "messages": [], "enums": [], "oneofs": []}
        self.take("{")
        while self.peek() != "}":
            t = self.peek()
            if t == "message":
                self.take()
                m["messages"].append(self.message(full + "."))
            elif t == "enum":
                self.take()
                m["enums"].append(self.enum(full + "."))
            elif t == "oneof":
                self.take()
                oneof = self.name()
                m["oneofs"].append(oneof)
                self.take("{")
                while self.peek() != "}":
                    if self.peek() == "option":
                        self.take()
                        self.skip_statement()
                        continue
                    f = self.field(label="")
                    f["oneof"] = oneof
                    m["fields"].append(f)
                self.take("}")
            elif t in ("option", "reserved", "extensions"):
                self.take()
                self.skip_statement()
            elif t == "group" or t == "extend":
                raise Unsupported("line %d: %ss aren't supported" % (self.line(), t))
            elif t == ";":
                self.take()
            else:
                label = ""
                if t in ("repeated", "optional"):
                    label = self.take()
                elif t == "required":
                    raise Unsupported("line %d: `required` is proto2's" % self.line())
                m["fields"].append(self.field(label))
        self.take("}")
        numbers = [f["number"] for f in m["fields"]]
        if len(set(numbers)) != len(numbers):
            raise Unsupported("message %s: a field number is used twice" % full)
        return m

    def field(self, label):
        line = self.line()
        f = {"label": label, "oneof": None, "map": None, "line": line}
        if self.peek() == "map":
            self.take()
            self.take("<")
            key = self.name()
            self.take(",")
            value = self.name()
            self.take(">")
            if key not in MAP_KEYS:
                raise Unsupported("line %d: a map's key can't be %s" % (line, key))
            if label:
                raise Unsupported("line %d: a map field takes no label" % line)
            f["map"] = (key, value)
            f["type"] = "map"
        else:
            f["type"] = self.name()
            if f["type"] == "group":
                raise Unsupported("line %d: groups aren't supported" % line)
        f["name"] = self.name()
        self.take("=")
        f["number"] = self.number()
        if not 1 <= f["number"] <= 536870911 or 19000 <= f["number"] <= 19999:
            raise Unsupported("line %d: field number %d" % (line, f["number"]))
        f["options"] = self.field_options()
        self.take(";")
        return f

    def enum(self, scope):
        name = self.name()
        e = {"name": scope + name, "values": []}
        self.take("{")
        while self.peek() != "}":
            t = self.peek()
            if t in ("option", "reserved"):
                self.take()
                self.skip_statement()
                continue
            if t == ";":
                self.take()
                continue
            value = self.name()
            self.take("=")
            e["values"].append((value, self.number()))
            self.field_options()
            self.take(";")
        self.take("}")
        if not e["values"] or e["values"][0][1] != 0:
            raise Unsupported("enum %s: proto3's first value is 0" % e["name"])
        return e

    def service(self):
        s = {"name": self.name(), "rpcs": []}
        self.take("{")
        while self.peek() != "}":
            t = self.take()
            if t == "option":
                self.skip_statement()
            elif t == "rpc":
                rpc = {"name": self.name()}
                self.take("(")
                rpc["up"] = self.peek() == "stream"
                if rpc["up"]:
                    self.take()
                rpc["request"] = self.name()
                self.take(")")
                self.take("returns")
                self.take("(")
                rpc["down"] = self.peek() == "stream"
                if rpc["down"]:
                    self.take()
                rpc["reply"] = self.name()
                self.take(")")
                if self.peek() == "{":
                    self.take()
                    depth = 1
                    while depth:
                        x = self.take()
                        depth += (x == "{") - (x == "}")
                else:
                    self.take(";")
                s["rpcs"].append(rpc)
            elif t != ";":
                raise Unsupported("line %d: %r in a service" % (self.line(), t))
        self.take("}")
        return s


# --------------------------------------------------------------- the model


def flatten(doc):
    """Every message and enum, nested ones too, by full name (without the
    package)."""
    messages = {}
    enums = {}

    def walk(m):
        messages[m["name"]] = m
        for e in m["enums"]:
            enums[e["name"]] = e
        for inner in m["messages"]:
            walk(inner)

    for m in doc["messages"]:
        walk(m)
    for e in doc["enums"]:
        enums[e["name"]] = e
    return messages, enums


def resolve(name, scope, package, messages, enums):
    """The full name a type name means where it is used (protobuf's
    scoping: innermost first), and whether it is a message or an enum."""
    if name.startswith("."):
        name = name[1:]
        if package and name.startswith(package + "."):
            name = name[len(package) + 1 :]
        candidates = [name]
    else:
        if package and name.startswith(package + "."):
            name = name[len(package) + 1 :]
        parts = scope.split(".") if scope else []
        candidates = [".".join(parts[:i] + [name]) for i in range(len(parts), -1, -1)]
    for c in candidates:
        if c in messages:
            return c, "message"
        if c in enums:
            return c, "enum"
    raise Unsupported("type %s (used in %s) isn't defined in this file" % (name, scope or "the file"))


def mojo_name(full):
    return full.replace(".", "_")


def field_name(name):
    return name + "_" if name in RESERVED else name


def snake(name):
    out = re.sub(r"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])", "_", name).lower()
    return out + "_" if out in RESERVED else out


def boxed_fields(messages, kinds):
    """The message fields (alone, repeated or a map's values) that would
    hold their own message, on some path: those are kept encoded."""
    edges = {}
    for name, m in messages.items():
        edges[name] = [(f["name"], kinds[(name, f["name"])][1]) for f in m["fields"] if kinds[(name, f["name"])][0] == "message"]
    boxed = set()

    def reaches(start, goal, seen):
        for fname, target in edges[start]:
            if (start, fname) in boxed:
                continue
            if target == goal:
                return True
            if target not in seen:
                seen.add(target)
                if reaches(target, goal, seen):
                    return True
        return False

    for name in sorted(edges):
        for fname, target in edges[name]:
            if target == name or reaches(target, name, {target}):
                boxed.add((name, fname))
    return boxed


def order(messages, kinds, boxed):
    """Messages with those they hold first."""
    done = []
    seen = set()

    def visit(name):
        if name in seen:
            return
        seen.add(name)
        for f in messages[name]["fields"]:
            kind, target = kinds[(name, f["name"])][:2]
            if kind == "message" and (name, f["name"]) not in boxed:
                visit(target)
        done.append(name)

    for name in messages:
        visit(name)
    return done


# -------------------------------------------------------------- generation


def spec(type_name, kind):
    return ENUM if kind == "enum" else SCALARS[type_name]


def value_type(value, kind):
    """A map's value type."""
    if kind[0] == "message":
        return mojo_name(kind[1])
    if kind[0] == "encoded":
        return "List[UInt8]"
    return spec(value, kind[0])[0]


def gen_message(name, m, messages, enums, kinds, boxed, out):
    mojo = mojo_name(name)
    fields = []
    members = set()
    for f in m["fields"]:
        kind = kinds[(name, f["name"])]
        if (name, f["name"]) in boxed:
            kind = ("encoded", kind[1])
        fields.append((f, kind, field_name(f["name"])))
        made = [field_name(f["name"])]
        if f["label"] == "optional" or (kind[0] in ("message", "encoded") and f["label"] != "repeated" and not f["map"] and not f["oneof"]):
            made.append("has_" + f["name"])
        for member in made:
            if member in members:
                raise Unsupported("message %s: two members would be named %s" % (name, member))
            members.add(member)
    for oneof in m["oneofs"]:
        if "which_" + oneof in members:
            raise Unsupported("message %s: two members would be named which_%s" % (name, oneof))
    if "unknown_fields" in members:
        raise Unsupported("message %s: `unknown_fields` is the generated code's own" % name)
    # Each oneof's reset helper has a name no member has (a schema may well
    # call a field `_reset_x`: the field keeps its name, the helper moves).
    resets = {}
    for oneof in m["oneofs"]:
        helper = "_reset_" + oneof
        while helper in members or helper in resets.values():
            helper += "_"
        resets[oneof] = helper
    out.append("struct %s(Copyable, Movable):" % mojo)
    # ---- the fields
    for f, kind, fn in fields:
        if f["map"]:
            key, value = f["map"]
            out.append("    var %s: Dict[%s, %s]" % (fn, SCALARS[key][0], value_type(value, kind)))
            if kind[0] == "encoded":
                out.append('    """Each value a %s, as its bytes (it holds this message)."""' % mojo_name(kind[1]))
        elif kind[0] == "encoded":
            out.append("    var %s: %s" % (fn, "List[List[UInt8]]" if f["label"] == "repeated" else "List[UInt8]"))
            out.append('    """%s, as %s bytes (it holds this message): `%s().parse(...)`."""' % (
                "Each a " + mojo_name(kind[1]) if f["label"] == "repeated" else "A " + mojo_name(kind[1]),
                "its", mojo_name(kind[1])))
            if f["label"] != "repeated" and not f["oneof"]:
                out.append("    var has_%s: Bool" % f["name"])
        elif kind[0] == "message":
            t = mojo_name(kind[1])
            if f["label"] == "repeated":
                out.append("    var %s: List[%s]" % (fn, t))
            else:
                out.append("    var %s: %s" % (fn, t))
                if not f["oneof"]:
                    out.append("    var has_%s: Bool" % f["name"])
        else:
            t = spec(f["type"], kind[0])[0]
            if f["label"] == "repeated":
                out.append("    var %s: List[%s]" % (fn, t))
            else:
                out.append("    var %s: %s" % (fn, t))
                if f["label"] == "optional":
                    out.append("    var has_%s: Bool" % f["name"])
    for oneof in m["oneofs"]:
        out.append("    var which_%s: Int" % oneof)
        listed = ", ".join("%d %s" % (f["number"], f["name"]) for f, _, _ in fields if f["oneof"] == oneof)
        out.append('    """The number of the member set (%s), or 0."""' % listed)
    out.append("    var unknown_fields: List[UInt8]")
    out.append('    """Fields this message doesn\'t know, as they came: written back."""')
    # ---- defaults
    out.append("")
    out.append("    def __init__(out self):")
    for f, kind, fn in fields:
        if f["map"]:
            key, value = f["map"]
            out.append("        self.%s = Dict[%s, %s]()" % (fn, SCALARS[key][0], value_type(value, kind)))
        elif kind[0] == "encoded":
            out.append("        self.%s = %s()" % (fn, "List[List[UInt8]]" if f["label"] == "repeated" else "List[UInt8]"))
            if f["label"] != "repeated" and not f["oneof"]:
                out.append("        self.has_%s = False" % f["name"])
        elif kind[0] == "message":
            t = mojo_name(kind[1])
            if f["label"] == "repeated":
                out.append("        self.%s = List[%s]()" % (fn, t))
            else:
                out.append("        self.%s = %s()" % (fn, t))
                if not f["oneof"]:
                    out.append("        self.has_%s = False" % f["name"])
        else:
            s = spec(f["type"], kind[0])
            if f["label"] == "repeated":
                out.append("        self.%s = List[%s]()" % (fn, s[0]))
            else:
                out.append("        self.%s = %s" % (fn, s[1]))
                if f["label"] == "optional":
                    out.append("        self.has_%s = False" % f["name"])
    for oneof in m["oneofs"]:
        out.append("        self.which_%s = 0" % oneof)
    out.append("        self.unknown_fields = List[UInt8]()")
    # ---- writing
    out.append("")
    out.append("    def write(self, mut w: ProtoWriter):")
    out.append('        """This message\'s fields, appended to `w`."""')
    for f, kind, fn in sorted(fields, key=lambda x: x[0]["number"]):
        n = f["number"]
        v = "self." + fn
        if f["map"]:
            key, value = f["map"]
            ks = SCALARS[key]
            out.append("        for entry in %s.items():" % v)
            out.append("            var e = ProtoWriter()")
            out.append("            " + ks[5].format(n=1, v="entry.key").replace("w.", "e."))
            if kind[0] == "message":
                out.append("            var m = ProtoWriter()")
                out.append("            entry.value.write(m)")
                out.append("            e.message(2, m)")
            elif kind[0] == "encoded":
                out.append("            e.put_bytes(2, Int(entry.value.unsafe_ptr()), len(entry.value))")
            else:
                out.append("            " + spec(value, kind[0])[5].format(n=2, v="entry.value").replace("w.", "e."))
            out.append("            w.message(%d, e)" % n)
        elif kind[0] == "encoded":
            if f["label"] == "repeated":
                out.append("        for i in range(len(%s)):" % v)
                out.append("            w.put_bytes(%d, Int(%s[i].unsafe_ptr()), len(%s[i]))" % (n, v, v))
            else:
                cond = "self.which_%s == %d" % (f["oneof"], n) if f["oneof"] else "self.has_%s" % f["name"]
                out.append("        if %s:" % cond)
                out.append("            w.put_bytes(%d, Int(%s.unsafe_ptr()), len(%s))" % (n, v, v))
        elif kind[0] == "message":
            if f["label"] == "repeated":
                out.append("        for i in range(len(%s)):" % v)
                out.append("            var m = ProtoWriter()")
                out.append("            %s[i].write(m)" % v)
                out.append("            w.message(%d, m)" % n)
            else:
                cond = "self.which_%s == %d" % (f["oneof"], n) if f["oneof"] else "self.has_%s" % f["name"]
                out.append("        if %s:" % cond)
                out.append("            var m = ProtoWriter()")
                out.append("            %s.write(m)" % v)
                out.append("            w.message(%d, m)" % n)
        else:
            s = spec(f["type"], kind[0])
            if f["label"] == "repeated":
                packable = s[6] is not None and f["options"].get("packed", "true") != "false"
                if packable:
                    out.append("        if len(%s) > 0:" % v)
                    out.append("            var p = ProtoWriter()")
                    out.append("            for i in range(len(%s)):" % v)
                    out.append("                " + s[6].format(v=v + "[i]"))
                    out.append("            w.message(%d, p)" % n)
                else:
                    out.append("        for i in range(len(%s)):" % v)
                    out.append("            " + s[5].format(n=n, v=v + "[i]"))
            elif f["oneof"]:
                out.append("        if self.which_%s == %d:" % (f["oneof"], n))
                out.append("            " + s[5].format(n=n, v=v))
            elif f["label"] == "optional":
                out.append("        if self.has_%s:" % f["name"])
                out.append("            " + s[5].format(n=n, v=v))
            else:
                out.append("        " + s[4].format(n=n, v=v))
    out.append("        w.raw(Span(self.unknown_fields))")
    out.append("")
    out.append("    def encode(self) -> ProtoWriter:")
    out.append('        """This message, written."""')
    out.append("        var w = ProtoWriter()")
    out.append("        self.write(w)")
    out.append("        return w^")
    # ---- reading
    for oneof in m["oneofs"]:
        # A oneof holds one member: when another is met, what the others
        # held is gone (a message met after it starts anew, as protobuf's
        # own readers have it), not merged with what is met later.
        out.append("")
        out.append("    def %s(mut self):" % resets[oneof])
        out.append('        """The members of `%s` as they are with none set."""' % oneof)
        for f, kind, fn in fields:
            if f["oneof"] != oneof:
                continue
            if kind[0] == "encoded":
                out.append("        self.%s = List[UInt8]()" % fn)
            elif kind[0] == "message":
                out.append("        self.%s = %s()" % (fn, mojo_name(kind[1])))
            else:
                out.append("        self.%s = %s" % (fn, spec(f["type"], kind[0])[1]))
    out.append("")
    out.append("    def parse(mut self, data: Span[UInt8, _], depth: Int = 0) -> Bool:")
    out.append('        """Take the fields in `data` (a field met again replaces, or')
    out.append("        adds to a repeated one). False if the bytes aren't a message")
    out.append('        of this kind, or it nests past 64 deep."""')
    out.append("        if depth > 64:")
    out.append("            return False")
    out.append("        var r = ProtoReader(data)")
    out.append("        while r.next():")
    first = True
    for f, kind, fn in sorted(fields, key=lambda x: x[0]["number"]):
        n = f["number"]
        v = "self." + fn
        kw = "if" if first else "elif"
        first = False
        if f["map"]:
            key, value = f["map"]
            ks = SCALARS[key]
            out.append("            %s r.field == %d and r.wire == WIRE_LEN:" % (kw, n))
            out.append("                var e = ProtoReader(r.bytes())")
            out.append("                var key = %s" % ks[1])
            if kind[0] == "message":
                out.append("                var value = %s()" % mojo_name(kind[1]))
            elif kind[0] == "encoded":
                out.append("                var value = List[UInt8]()")
            else:
                out.append("                var value = %s" % spec(value, kind[0])[1])
            out.append("                while e.next():")
            out.append("                    if e.field == 1 and e.wire == %s:" % ks[2])
            if key == "string":
                out.append("                        if not e.text_ok():")
                out.append("                            return False")
            out.append("                        key = %s" % ks[3].replace("r.", "e."))
            if kind[0] == "message":
                out.append("                    elif e.field == 2 and e.wire == WIRE_LEN:")
                out.append("                        if not value.parse(e.bytes(), depth + 1):")
                out.append("                            return False")
            elif kind[0] == "encoded":
                out.append("                    elif e.field == 2 and e.wire == WIRE_LEN:")
                out.append("                        var check = %s()" % mojo_name(kind[1]))
                out.append("                        if not check.parse(e.bytes(), depth + 1):")
                out.append("                            return False")
                out.append("                        value = List[UInt8](e.bytes())")
            else:
                vs = spec(value, kind[0])
                out.append("                    elif e.field == 2 and e.wire == %s:" % vs[2])
                if value == "string":
                    out.append("                        if not e.text_ok():")
                    out.append("                            return False")
                out.append("                        value = %s" % vs[3].replace("r.", "e."))
            out.append("                if e.bad:")
            out.append("                    return False")
            moved = kind[0] in ("message", "encoded") or value in ("string", "bytes")
            out.append("                %s[%s] = %s" % (v, "key^" if key == "string" else "key", "value^" if moved else "value"))
        elif kind[0] == "encoded":
            t = mojo_name(kind[1])
            out.append("            %s r.field == %d and r.wire == WIRE_LEN:" % (kw, n))
            out.append("                var check = %s()" % t)
            out.append("                if not check.parse(r.bytes(), depth + 1):")
            out.append("                    return False")
            if f["label"] == "repeated":
                out.append("                %s.append(List[UInt8](r.bytes()))" % v)
            else:
                if f["oneof"]:
                    out.append("                if self.which_%s != %d:" % (f["oneof"], n))
                    out.append("                    self.%s()" % resets[f["oneof"]])
                # (Met again, a message merges: its encodings, one after another, are that.)
                out.append("                %s.extend(r.bytes())" % v)
                if f["oneof"]:
                    out.append("                self.which_%s = %d" % (f["oneof"], n))
                else:
                    out.append("                self.has_%s = True" % f["name"])
        elif kind[0] == "message":
            t = mojo_name(kind[1])
            out.append("            %s r.field == %d and r.wire == WIRE_LEN:" % (kw, n))
            if f["label"] == "repeated":
                out.append("                var item = %s()" % t)
                out.append("                if not item.parse(r.bytes(), depth + 1):")
                out.append("                    return False")
                out.append("                %s.append(item^)" % v)
            else:
                if f["oneof"]:
                    out.append("                if self.which_%s != %d:" % (f["oneof"], n))
                    out.append("                    self.%s()" % resets[f["oneof"]])
                out.append("                if not %s.parse(r.bytes(), depth + 1):" % v)
                out.append("                    return False")
                if f["oneof"]:
                    out.append("                self.which_%s = %d" % (f["oneof"], n))
                else:
                    out.append("                self.has_%s = True" % f["name"])
        else:
            s = spec(f["type"], kind[0])
            if f["label"] == "repeated" and s[6] is not None:
                # Packed or not, whatever the field says: a reader takes both.
                out.append("            %s r.field == %d and r.wire == WIRE_LEN:" % (kw, n))
                out.append("                var p = r.packed()")
                out.append("                while p.more():")
                out.append("                    %s.append(%s)" % (v, s[7]))
                out.append("                if p.bad:")
                out.append("                    return False")
                out.append("            elif r.field == %d and r.wire == %s:" % (n, s[2]))
                out.append("                %s.append(%s)" % (v, s[3]))
            else:
                out.append("            %s r.field == %d and r.wire == %s:" % (kw, n, s[2]))
                if f["type"] == "string":
                    out.append("                if not r.text_ok():")
                    out.append("                    return False")
                if f["label"] == "repeated":
                    out.append("                %s.append(%s)" % (v, s[3]))
                else:
                    if f["oneof"]:
                        out.append("                if self.which_%s != %d:" % (f["oneof"], n))
                        out.append("                    self.%s()" % resets[f["oneof"]])
                    out.append("                %s = %s" % (v, s[3]))
                    if f["oneof"]:
                        out.append("                self.which_%s = %d" % (f["oneof"], n))
                    elif f["label"] == "optional":
                        out.append("                self.has_%s = True" % f["name"])
    if fields:
        out.append("            else:")
        out.append("                self.unknown_fields.extend(r.field_bytes())")
    else:
        out.append("            self.unknown_fields.extend(r.field_bytes())")
    out.append("        return not r.bad")
    out.append("")
    out.append("")


def gen_service(s, package, messages, enums, out, out_helpers):
    name = s["name"]
    trait = name + "Service"
    low = snake(name)
    full = (package + "." if package else "") + name
    out.append("# " + "-" * 74)
    out.append("# service %s" % full)
    out.append("")
    out.append("")
    out.append("trait %s:" % trait)
    out.append('    """%s, to implement: each method a `@staticmethod @always_inline' % full)
    out.append("    __async def` returning a gRPC status (GRPC_OK, or the code the call")
    out.append('    fails with)."""')
    plans = []
    for rpc in s["rpcs"]:
        req = mojo_name(resolve(rpc["request"], "", package, messages, enums)[0])
        rep = mojo_name(resolve(rpc["reply"], "", package, messages, enums)[0])
        method = snake(rpc["name"])
        if not rpc["up"] and not rpc["down"]:
            sig = "request: %s, mut reply: %s, mut call: GrpcCall" % (req, rep)
        elif not rpc["up"]:
            sig = "request: %s, call: GrpcStream" % req
        elif not rpc["down"]:
            sig = "call: GrpcStream, mut reply: %s" % rep
        else:
            sig = "call: GrpcStream"
        out.append("")
        out.append("    @staticmethod")
        out.append("    __async def %s(%s) -> Int:" % (method, sig))
        shape = {(False, False): "unary", (False, True): "server streaming", (True, False): "client streaming",
                 (True, True): "bidirectional streaming"}[(rpc["up"], rpc["down"])]
        out.append('        """rpc %s(%s%s) returns (%s%s): %s."""' % (
            rpc["name"], "stream " if rpc["up"] else "", rpc["request"], "stream " if rpc["down"] else "", rpc["reply"], shape))
        out.append("        ...")
        plans.append((rpc, req, rep, method))
    out.append("")
    out.append("")
    for rpc, req, rep, method in plans:
        const = "%s_%s" % (snake(name).upper().rstrip("_"), snake(rpc["name"]).upper().rstrip("_"))
        out.append('comptime %s = "/%s/%s"' % (const, full, rpc["name"]))
    out.append("")
    out.append("")
    # The request and the reply live on the heap while the method runs, the
    # handler's frame holding their addresses: Mojo 1.2 miscompiles a
    # struct's fields kept in a coroutine's frame across an await when
    # they came back from a call that changes the struct (docs/ASYNC-ENVELOPE.md).
    held = []
    for rpc, req, rep, method in plans:
        for t in (req, rep):
            if t not in held:
                held.append(t)
    for t in held:
        if t in out_helpers:
            continue
        out_helpers.add(t)
        out.append("@no_inline")
        out.append("def _new_%s() -> Int:" % t)
        out.append("    var p = unsafe_alloc[%s](1)" % t)
        out.append("    p.unsafe_write(%s())" % t)
        out.append("    return Int(p)")
        out.append("")
        out.append("")
        out.append("@always_inline")
        out.append("def _at_%s(addr: Int) -> Pointer[%s, MutUntrackedOrigin]:" % (t, t))
        out.append("    return Pointer[%s, MutUntrackedOrigin](unsafe_from_address=addr)" % t)
        out.append("")
        out.append("")
        out.append("@no_inline")
        out.append("def _free_%s(addr: Int):" % t)
        out.append("    if addr != 0:")
        out.append("        var p = _at_%s(addr)" % t)
        out.append("        p.unsafe_deinit_pointee()")
        out.append("        dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[%s].single()))" % t)
        out.append("")
        out.append("")
        out.append("@no_inline")
        out.append("def _parsed_%s(data: Span[UInt8, _]) -> Int:" % t)
        out.append('    """A %s parsed from `data`, on the heap: its address, or 0 if the' % t)
        out.append('    bytes aren\'t one."""')
        out.append("    var addr = _new_%s()" % t)
        out.append("    if _at_%s(addr)[].parse(data):" % t)
        out.append("        return addr")
        out.append("    _free_%s(addr)" % t)
        out.append("    return 0")
        out.append("")
        out.append("")
        out.append("@no_inline")
        out.append("def _encoded_%s(addr: Int) -> ProtoWriter:" % t)
        out.append("    return _at_%s(addr)[].encode()" % t)
        out.append("")
        out.append("")
    for rpc, req, rep, method in plans:
        fn = "_%s_%s" % (low.rstrip("_"), method.rstrip("_"))
        why = "the request isn't a %s" % rpc["request"]
        if not rpc["up"] and not rpc["down"]:
            out.append("@no_inline")
            out.append("def %s_done(mut call: GrpcCall, code: Int, reply: Int):" % fn)
            out.append("    if code == GRPC_OK:")
            out.append("        call.reply(_encoded_%s(reply))" % rep)
            out.append("    else:")
            out.append("        call.fail(code)")
            out.append("")
            out.append("")
            out.append("__async def %s[S: %s](req: Request, res: Response) -> Int:" % (fn, trait))
            out.append("    var body = __await req.read_body()")
            out.append("    if body != 0:")
            out.append("        return grpc_body_failed(res, body)")
            out.append("    var call = GrpcCall(req, res)")
            out.append("    if not call.ok():")
            out.append("        return 0")
            out.append("    var request = _parsed_%s(call.message())" % req)
            out.append("    if request == 0:")
            out.append('        call.fail(GRPC_INTERNAL, "%s")' % why)
            out.append("        return 0")
            out.append("    var reply = _new_%s()" % rep)
            out.append("    var code = __await S.%s(_at_%s(request)[], _at_%s(reply)[], call)" % (method, req, rep))
            out.append("    %s_done(call, code, reply)" % fn)
            out.append("    _free_%s(request)" % req)
            out.append("    _free_%s(reply)" % rep)
            out.append("    return 0")
        elif not rpc["up"]:
            out.append("@no_inline")
            out.append("def %s_request(call: GrpcStream, got: Int) -> Int:" % fn)
            out.append('    """The one request, parsed onto the heap; 0 with the call failed if')
            out.append('    it isn\'t there."""')
            out.append("    var request = _parsed_%s(call.message()) if got == 1 else 0" % req)
            out.append("    if request == 0 and got >= 0:")
            out.append('        call.fail(GRPC_INTERNAL, "%s")' % why)
            out.append("    return request")
            out.append("")
            out.append("")
            out.append("__async def %s[S: %s](req: Request, res: Response) -> Int:" % (fn, trait))
            out.append("    var call = GrpcStream(req, res)")
            out.append("    if not call.ok():")
            out.append("        return 0")
            out.append("    var got = __await call.recv()")
            out.append("    var request = %s_request(call, got)" % fn)
            out.append("    if request == 0:")
            out.append("        return 1 if got < 0 else 0")
            out.append("    var code = __await S.%s(_at_%s(request)[], call)" % (method, req))
            out.append("    _free_%s(request)" % req)
            out.append("    if code == GRPC_OK:")
            out.append("        call.finish()")
            out.append("    else:")
            out.append("        call.fail(code)")
            out.append("    return 0")
        elif not rpc["down"]:
            out.append("__async def %s[S: %s](req: Request, res: Response) -> Int:" % (fn, trait))
            out.append("    var call = GrpcStream(req, res)")
            out.append("    if not call.ok():")
            out.append("        return 0")
            out.append("    var reply = _new_%s()" % rep)
            out.append("    var code = __await S.%s(call, _at_%s(reply)[])" % (method, rep))
            out.append("    if code == GRPC_OK and call.ok():")
            out.append("        _ = __await call.send(_encoded_%s(reply))" % rep)
            out.append("    _free_%s(reply)" % rep)
            out.append("    if code == GRPC_OK:")
            out.append("        call.finish()")
            out.append("    else:")
            out.append("        call.fail(code)")
            out.append("    return 0")
        else:
            out.append("__async def %s[S: %s](req: Request, res: Response) -> Int:" % (fn, trait))
            out.append("    var call = GrpcStream(req, res)")
            out.append("    if not call.ok():")
            out.append("        return 0")
            out.append("    var code = __await S.%s(call)" % method)
            out.append("    if code == GRPC_OK:")
            out.append("        call.finish()")
            out.append("    else:")
            out.append("        call.fail(code)")
            out.append("    return 0")
        out.append("")
        out.append("")
    out.append("def add_%s[S: %s](mut router: Router):" % (low.rstrip("_"), trait))
    out.append('    """Route %s\'s methods to `S`."""' % full)
    for rpc, req, rep, method in plans:
        const = "%s_%s" % (snake(name).upper().rstrip("_"), snake(rpc["name"]).upper().rstrip("_"))
        out.append("    router.post[_%s_%s[S]](%s)" % (low.rstrip("_"), method.rstrip("_"), const))
    if not plans:
        out.append("    pass")
    out.append("")
    out.append("")
    gen_client(s, name, full, plans, out, out_helpers)


def gen_client(s, name, full, plans, out, out_helpers):
    """The service's client: a unary method takes the request and gives the
    reply's outcome; a streaming one gives the call."""
    for rpc, req, rep, method in plans:
        if rpc["up"] or rpc["down"] or ("reply", rep) in out_helpers:
            continue
        out_helpers.add(("reply", rep))
        out.append("@no_inline")
        out.append("def _reply_%s(var o: TaskOutcome[GrpcReply]) -> TaskOutcome[%s]:" % (rep, rep))
        out.append('    """A unary call\'s reply read as %s, or the call\'s failure."""' % rep)
        out.append("    if not o.is_success():")
        out.append("        if o.kind == TaskOutcome[GrpcReply].CANCELLED:")
        out.append("            return TaskOutcome[%s].cancelled()" % rep)
        out.append("        return TaskOutcome[%s].failed(o.error.code, o.error.message.copy())" % rep)
        out.append("    var reply = o.take_value()")
        out.append("    var m = %s()" % rep)
        out.append("    if not m.parse(reply.bytes()):")
        out.append('        return TaskOutcome[%s].failed(ERR_GRPC + GRPC_INTERNAL, "the reply doesn\'t read as %s")' % (rep, rep))
        out.append("    return TaskOutcome[%s].success(m^)" % rep)
        out.append("")
        out.append("")
    out.append("struct %sClient(Copyable, Movable):" % name)
    out.append('    """%s, called through a `GrpcChannel`: a unary method gives its reply' % full)
    out.append("    (or the call's failure: `grpc_status(o.error.code)`), a streaming one")
    out.append("    the call (`send`, `finish`, `recv`). Deadlines are absolute, on the")
    out.append('    executor\'s clock (-1: none)."""')
    out.append("")
    out.append("    var channel: GrpcChannel")
    out.append("")
    out.append("    def __init__(out self, channel: GrpcChannel):")
    out.append("        self.channel = channel")
    for rpc, req, rep, method in plans:
        const = "%s_%s" % (snake(name).upper().rstrip("_"), snake(rpc["name"]).upper().rstrip("_"))
        shape = {(False, False): "unary", (False, True): "server streaming", (True, False): "client streaming",
                 (True, True): "bidirectional streaming"}[(rpc["up"], rpc["down"])]
        head = "rpc %s(%s%s) returns (%s%s): %s." % (
            rpc["name"], "stream " if rpc["up"] else "", rpc["request"], "stream " if rpc["down"] else "", rpc["reply"], shape)
        out.append("")
        if not rpc["up"] and not rpc["down"]:
            out.append("    @always_inline")
            out.append("    __async def %s(self, request: %s, deadline_ns: Int = -1) -> TaskOutcome[%s]:" % (method, req, rep))
            out.append('        """%s"""' % head)
            out.append("        var message = request.encode()")
            out.append("        var o = __await self.channel.unary(%s, message, deadline_ns)" % const)
            out.append("        return _reply_%s(o^)" % rep)
        else:
            out.append("    def %s(self, deadline_ns: Int = -1) -> GrpcClientCall:" % method)
            out.append('        """%s The call, not yet begun:' % head)
            if rpc["up"]:
                out.append("        `send` each %s (`m.encode()`), then `finish`;" % req)
            else:
                out.append("        `send` the %s (`request.encode()`) and `finish`;" % req)
            if rpc["down"]:
                out.append("        `recv` each %s (`m.parse(call.message())`) until it gives 0." % rep)
            else:
                out.append("        then `recv` once for the %s (`m.parse(call.message())`)." % rep)
            out.append('        """')
            out.append("        return self.channel.call(%s, deadline_ns)" % const)
    if not plans:
        out.append("")
        out.append("    pass")
    out.append("")
    out.append("")


def generate(text, source="a .proto file"):
    doc = Parser(text).file()
    package = doc["package"]
    messages, enums = flatten(doc)
    kinds = {}
    for name, m in messages.items():
        seen = set()
        for f in m["fields"]:
            if f["name"] in seen:
                raise Unsupported("message %s: field %s twice" % (name, f["name"]))
            seen.add(f["name"])
            if f["map"]:
                value = f["map"][1]
                if value in SCALARS:
                    kinds[(name, f["name"])] = ("scalar", value)
                else:
                    target, kind = resolve(value, name, package, messages, enums)
                    kinds[(name, f["name"])] = (kind, target)
            elif f["type"] in SCALARS:
                kinds[(name, f["name"])] = ("scalar", f["type"])
            else:
                target, kind = resolve(f["type"], name, package, messages, enums)
                kinds[(name, f["name"])] = (kind, target)
            kind = kinds[(name, f["name"])]
            if f["label"] == "optional" and kind[0] == "message":
                f["label"] = ""  # a message field has presence already
            if f["oneof"] and f["label"]:
                raise Unsupported("message %s: a oneof's member takes no label" % name)
    boxed = boxed_fields(messages, kinds)
    out = []
    out.append('"""Generated by tools/proto_to_mojo.py from %s: don\'t edit.' % source)
    out.append("")
    if package:
        out.append("package %s" % package)
    for name in messages:
        out.append("  message %s -> %s" % (name, mojo_name(name)))
    for name in enums:
        out.append("  enum %s -> %s_*" % (name, mojo_name(name)))
    for s in doc["services"]:
        out.append("  service %s -> %sService, add_%s, %sClient" % (s["name"], s["name"], snake(s["name"]).rstrip("_"), s["name"]))
    out.append('"""')
    out.append("")
    out.append("from mojo_http.grpc import (")
    for item in ("ERR_GRPC", "GRPC_INTERNAL", "GRPC_OK", "GrpcCall", "GrpcChannel", "GrpcClientCall", "GrpcReply", "GrpcStream",
                 "ProtoPacked", "ProtoReader", "ProtoWriter",
                 "WIRE_I32", "WIRE_I64", "WIRE_LEN", "WIRE_VARINT", "as_double", "as_float", "as_int32", "as_sint32",
                 "as_sint64", "double_bits", "float_bits", "grpc_body_failed", "zigzag32", "zigzag64"):
        out.append("    %s," % item)
    out.append(")")
    out.append("from mojo_http.http import Request, Response, Router")
    if doc["services"]:
        out.append("from mojo_http.client.outcome import TaskOutcome")
        out.append("from std.memory import dealloc, Layout, ThinAllocation")
        out.append("from std.memory.alloc import unsafe_alloc")
    out.append("")
    for name, e in enums.items():
        for value, number in e["values"]:
            out.append("comptime %s_%s = %d" % (mojo_name(name), value, number))
        out.append("")
    out.append("")
    for name in order(messages, kinds, boxed):
        gen_message(name, messages[name], messages, enums, kinds, boxed, out)
    helpers = set()
    for s in doc["services"]:
        gen_service(s, package, messages, enums, out, helpers)
    while out and out[-1] == "":
        out.pop()
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description="Generate mojo_http.grpc bindings from a proto3 file.")
    parser.add_argument("proto")
    parser.add_argument("-o", "--output", required=True)
    args = parser.parse_args()
    with open(args.proto) as f:
        text = f.read()
    try:
        code = generate(text, args.proto.rsplit("/", 1)[-1])
    except Unsupported as e:
        print("proto_to_mojo: %s: %s" % (args.proto, e), file=sys.stderr)
        sys.exit(1)
    with open(args.output, "w") as f:
        f.write(code)


if __name__ == "__main__":
    main()
