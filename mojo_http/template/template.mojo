"""Templates in Vue's syntax, rendered on the server, over a Mojo struct.

    @fieldwise_init
    struct Fortune(Copyable):
        var id: Int
        var message: String

    @fieldwise_init
    struct Page(Copyable):
        var fortunes: List[Fortune]

    var page = Template[Page].load("templates/fortunes.html")   # once
    ...
    res.header("Content-Type", "text/html; charset=utf-8")
    res.text(page.render(Page(fortunes^)))                      # per request

The template is read and checked once: its syntax, and every name in it
against the data's type, read by reflection as the API layer's JSON is
(String, Int, Float64, Bool, List, Optional, models, and the API layer's
Field, Enum, Map, Date, DateTime and UUID). A typo is an error then, with
its line and column, not a blank on a page. Rendering runs a short list
of instructions over the data in place: static bytes copied, values
written escaped, branches and loops; no copy of the data, no per-request
parsing. docs/TEMPLATES.md has the language.
"""

from std.bit import count_trailing_zeros, pop_count
from std.memory import pack_bits
from std.sys import size_of

from mojo_http.api.json import (
    K_BOOL,
    K_CHOICE,
    K_DATE,
    K_DATETIME,
    K_DICT,
    K_FIELD,
    K_FLOAT,
    K_INT,
    K_INT_CHOICE,
    K_LIST,
    K_MAP,
    K_MODEL,
    K_NONE,
    K_OPTIONAL,
    K_OTHER,
    K_STRING,
    K_UUID,
    JsonWritable,
    encode,
    kind,
    write_float,
    write_string_bytes,
)
from mojo_http.api.rules import ModelField
from mojo_http.http.buffer import _INT_ROOM, ByteBuf, copy_bytes
from mojo_http.http.buffer import _write_int as _int_at

from .syntax import (
    A_BIND,
    A_STATIC,
    N_ELEM,
    N_OUT,
    N_TEXT,
    OP_ADD,
    OP_DIV,
    OP_EQ,
    OP_GE,
    OP_GT,
    OP_LE,
    OP_LT,
    OP_MOD,
    OP_MUL,
    OP_NE,
    OP_SUB,
    Tree,
    X_AND,
    X_BIN,
    X_COND,
    X_FALSE,
    X_FLOAT,
    X_INDEX,
    X_INT,
    X_MEMBER,
    X_NAME,
    X_NEG,
    X_NOT,
    X_NULL,
    X_OR,
    X_STR,
    X_TRUE,
    parse_tree,
)


# --------------------------------------------------------------- types


def _none1(addr: Int) -> Int:
    return 0


def _none2(addr: Int, i: Int) -> Int:
    return 0


def _no_text(addr: Int) -> String:
    return String()


def _list_len[E: Copyable](addr: Int) -> Int:
    return len(Pointer[List[E], ImmUntrackedOrigin](unsafe_from_address=addr)[])


def _list_at[E: Copyable](addr: Int, i: Int) -> Int:
    var p = Pointer[List[E], ImmUntrackedOrigin](unsafe_from_address=addr)
    return Int(p[].unsafe_ptr()) + i * size_of[E]()


def _opt_at[E: Copyable](addr: Int) -> Int:
    ref o = Pointer[Optional[E], ImmUntrackedOrigin](unsafe_from_address=addr)[]
    if o:
        return Int(Pointer(to=o.value()))
    return 0


@fieldwise_init
struct TextRef(ImplicitlyCopyable, JsonWritable, Movable):
    """Text a template writes as it writes a String, without owning it: an
    address and a length. For bytes that outlive the render (a database
    row's in the result it came in, a constant), so a page's data needn't
    copy each one into a String of its own first (and free it after)."""

    var addr: Int
    var len: Int

    def __init__(out self, s: StringSpan):
        self.addr = Int(s.unsafe_ptr())
        self.len = s.byte_length()

    def text(self) -> StringSpan[ImmUntrackedOrigin]:
        return StringSpan[ImmUntrackedOrigin](
            unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
                unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=self.addr),
                length=self.len,
            )
        )

    def write_json(self, mut out: ByteBuf):
        """As a JSON string (in data a template writes whole as JSON)."""
        write_string_bytes(self.text(), out)


comptime K_TEXT = 100
"""The template's own kind for `TextRef` (the API layer's are below it)."""


def _json_text(addr: Int) -> String:
    var out = String()
    encode(String(Pointer[TextRef, ImmUntrackedOrigin](unsafe_from_address=addr)[].text()), out)
    return out^


def _json_of[V: AnyType](addr: Int) -> String:
    var out = String()
    encode(Pointer[V, ImmUntrackedOrigin](unsafe_from_address=addr)[], out)
    return out^


def _text_of[V: Writable](addr: Int) -> String:
    return String(Pointer[V, ImmUntrackedOrigin](unsafe_from_address=addr)[])


struct _TypeInfo(Copyable, Movable):
    """A type the template reaches, at run time: how to get at its parts."""

    var kind: Int
    var name: String
    var field_names: List[String]
    var field_offsets: List[Int]
    var field_types: List[Int]
    var inner: Int
    """A list's or Optional's element, or the value a Field or Enum wraps."""
    var inner_off: Int
    var list_len: def(Int) thin -> Int
    var list_at: def(Int, Int) thin -> Int
    var opt_at: def(Int) thin -> Int
    var json: def(Int) thin -> String
    var text: def(Int) thin -> String

    def __init__(out self, kind: Int, var name: String):
        self.kind = kind
        self.name = name^
        self.field_names = List[String]()
        self.field_offsets = List[Int]()
        self.field_types = List[Int]()
        self.inner = -1
        self.inner_off = 0
        self.list_len = _none1
        self.list_at = _none2
        self.opt_at = _none1
        self.json = _no_text
        self.text = _no_text

    def short_name(self) -> String:
        """The type's name without its module path."""
        var s = self.name.copy()
        var cut = s.find("[")
        var head = String(s[byte=:cut]) if cut >= 0 else s.copy()
        var dot = head.rfind(".")
        return String(s[byte = dot + 1 :]) if dot >= 0 else s^


def _describe[T: AnyType](mut types: List[_TypeInfo]) -> Int:
    """`T`'s index in `types`, described (with what it holds) if new."""
    comptime name = reflect[T].name()
    for i in range(len(types)):
        if types[i].name == name:
            return i
    comptime K = K_TEXT if name == reflect[TextRef].name() else kind[T]()
    var idx = len(types)
    types.append(_TypeInfo(K, String(name)))
    comptime if K == K_LIST and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var e = _describe[E](types)
            types[idx].inner = e
            types[idx].list_len = _list_len[E]
            types[idx].list_at = _list_at[E]
    elif K == K_OPTIONAL and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        comptime if conforms_to(E, Copyable):
            var e = _describe[E](types)
            types[idx].inner = e
            types[idx].opt_at = _opt_at[E]
    elif K == K_FIELD and conforms_to(T, ModelField):
        var e = _describe[T.Value](types)
        types[idx].inner = e
        types[idx].inner_off = reflect[T].field_offset[index=0]()
    elif K == K_CHOICE or K == K_INT_CHOICE:
        comptime inner = reflect[T].field_types()
        var e = _describe[inner[0]](types)
        types[idx].inner = e
        types[idx].inner_off = reflect[T].field_offset[index=0]()
    elif K == K_MODEL:
        comptime names = reflect[T].field_names()
        comptime ftypes = reflect[T].field_types()
        comptime for f in range(reflect[T].field_count()):
            var ft = _describe[ftypes[f]](types)
            types[idx].field_names.append(String(materialize[names[f]]()))
            types[idx].field_offsets.append(reflect[T].field_offset[index=f]())
            types[idx].field_types.append(ft)
    comptime if K == K_TEXT:
        types[idx].json = _json_text
    elif K != K_OTHER:
        types[idx].json = _json_of[T]
    comptime if (K == K_DATE or K == K_DATETIME or K == K_UUID) and conforms_to(T, Writable):
        types[idx].text = _text_of[T]
    return idx


# What an expression is known to be before rendering.
comptime S_NULL = 0
comptime S_BOOL = 1
comptime S_INT = 2
comptime S_FLOAT = 3
comptime S_STR = 4
comptime S_LIST = 5
comptime S_MODEL = 6
comptime S_LEAF = 7
"""A Map, Date, DateTime or UUID: written, not looked into."""
comptime S_ANY = 8
"""Computed: known only when rendering."""
comptime S_BAD = 9
"""A type templates can't write."""


@fieldwise_init
struct _Static(ImplicitlyCopyable):
    var s: Int
    var t: Int
    """The type, for S_LIST, S_MODEL, S_LEAF, S_BAD (else -1)."""


def _static_of(types: List[_TypeInfo], t: Int) -> _Static:
    var k = types[t].kind
    if k == K_STRING or k == K_TEXT:
        return _Static(S_STR, -1)
    if k == K_INT:
        return _Static(S_INT, -1)
    if k == K_FLOAT:
        return _Static(S_FLOAT, -1)
    if k == K_BOOL:
        return _Static(S_BOOL, -1)
    if k == K_NONE:
        return _Static(S_NULL, -1)
    if k == K_OPTIONAL or k == K_FIELD or k == K_CHOICE or k == K_INT_CHOICE:
        if types[t].inner < 0:
            return _Static(S_BAD, t)
        return _static_of(types, types[t].inner)
    if k == K_LIST:
        return _Static(S_LIST, t) if types[t].inner >= 0 else _Static(S_BAD, t)
    if k == K_MODEL:
        return _Static(S_MODEL, t)
    if k == K_MAP or k == K_DICT or k == K_DATE or k == K_DATETIME or k == K_UUID:
        return _Static(S_LEAF, t)
    return _Static(S_BAD, t)


# --------------------------------------------------------------- values

comptime V_NULL = 0
comptime V_BOOL = 1
comptime V_INT = 2
comptime V_FLOAT = 3
comptime V_STR = 4
comptime V_REF = 5
"""A list, model or leaf in the data: `addr` and `type`."""


@fieldwise_init
struct _Val(TrivialRegisterPassable):
    var tag: Int
    var i: Int
    """V_BOOL's (0/1) and V_INT's value; V_STR's length."""
    var f: Float64
    var addr: Int
    var type: Int

    @staticmethod
    def null() -> _Val:
        return _Val(V_NULL, 0, 0.0, 0, -1)

    @staticmethod
    def int(v: Int) -> _Val:
        return _Val(V_INT, v, 0.0, 0, -1)

    @staticmethod
    def bool(v: Bool) -> _Val:
        return _Val(V_BOOL, 1 if v else 0, 0.0, 0, -1)

    @staticmethod
    def float(v: Float64) -> _Val:
        return _Val(V_FLOAT, 0, v, 0, -1)

    @staticmethod
    def str(addr: Int, n: Int) -> _Val:
        return _Val(V_STR, n, 0.0, addr, -1)


def _load(types: List[_TypeInfo], addr: Int, t: Int) -> _Val:
    """The value of type `t` at `addr`, as an expression sees it."""
    var k = types[t].kind
    if k == K_STRING:
        ref s = Pointer[String, ImmUntrackedOrigin](unsafe_from_address=addr)[]
        return _Val.str(Int(s.unsafe_ptr()), s.byte_length())
    if k == K_TEXT:
        var w = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=addr)
        return _Val.str(w[unsafe_offset=0], w[unsafe_offset=1])
    if k == K_INT:
        return _Val.int(Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=addr)[])
    if k == K_FLOAT:
        return _Val.float(Pointer[Float64, ImmUntrackedOrigin](unsafe_from_address=addr)[])
    if k == K_BOOL:
        return _Val.bool(Pointer[Bool, ImmUntrackedOrigin](unsafe_from_address=addr)[])
    if k == K_NONE:
        return _Val.null()
    if k == K_OPTIONAL:
        var at = types[t].opt_at(addr)
        return _load(types, at, types[t].inner) if at != 0 else _Val.null()
    if k == K_FIELD or k == K_CHOICE or k == K_INT_CHOICE:
        return _load(types, addr + types[t].inner_off, types[t].inner)
    return _Val(V_REF, 0, 0.0, addr, t)


@always_inline
def _by_address(k: Int) -> Bool:
    """Whether `_load` gives a value of kind `k` as its address and type
    (its last line): a struct, a list, a map and the rest, not the kinds it
    reads."""
    return not (
        k == K_STRING or k == K_TEXT or k == K_INT or k == K_FLOAT or k == K_BOOL or k == K_NONE
        or k == K_OPTIONAL or k == K_FIELD or k == K_CHOICE or k == K_INT_CHOICE
    )


# --------------------------------------------------------------- programs

comptime OP_TEXT = 1
"""a, b: pool bytes [a, a + b)."""
comptime OP_OUT = 2
"""a: expression; b: 1 to write it unescaped (v-html)."""
comptime OP_ATTR = 3
"""a: expression; b, c: the attribute's name in the pool."""
comptime OP_IF = 4
"""a: expression; b: where to go when it's false."""
comptime OP_JUMP = 5
comptime OP_FOR = 6
"""a: expression; b: the item's slot; c: the index's slot (or -1); d:
past the loop."""
comptime OP_NEXT = 7
"""a: the loop's OP_FOR."""
comptime OP_FIELD = 8
"""`{{ item.field }}` where the field is text or an integer (the commonest
output, as in a loop's rows), written straight from the field: no
expression walk, no value in between. a: the expression (the general way,
if the slot holds no address); b: 1 unescaped; c: the item's slot; d: four
times the field's offset, plus 0 for a String, 1 for a TextRef, 2 for an
Int."""


@fieldwise_init
struct _Op(Copyable, Movable):
    var code: Int
    var a: Int
    var b: Int
    var c: Int
    var d: Int


comptime E_INT = 1
comptime E_FLOAT = 2
comptime E_STR = 3
comptime E_BOOL = 4
comptime E_NULL = 5
comptime E_ROOT = 6
comptime E_SLOT = 7
comptime E_FIELD = 8
comptime E_INDEX = 9
comptime E_LENGTH = 10
comptime E_NOT = 11
comptime E_NEG = 12
comptime E_BIN = 13
comptime E_AND = 14
comptime E_OR = 15
comptime E_COND = 16


@fieldwise_init
struct _Expr(Copyable, Movable):
    var op: Int
    var a: Int
    var b: Int
    var c: Int
    var i: Int
    """A literal's value, a field's offset, a slot, an operator."""
    var f: Float64
    var t: Int
    """A field's type, or a list's element type for E_INDEX."""


struct _Program(Movable):
    var pool: List[UInt8]
    var ops: List[_Op]
    var exprs: List[_Expr]
    var types: List[_TypeInfo]
    var slots: Int

    def __init__(out self, var types: List[_TypeInfo]):
        self.pool = List[UInt8]()
        self.ops = List[_Op]()
        self.exprs = List[_Expr]()
        self.types = types^
        self.slots = 0


@fieldwise_init
struct _Scope(Copyable, Movable):
    var name: String
    var slot: Int
    var st: _Static


struct _Compiler(Movable):
    var tree: Tree
    var prog: _Program
    var scope: List[_Scope]
    var block: Int
    """Where the current straight run of instructions starts: text joins
    the text before it only within one (a jump may land in between)."""

    def __init__(out self, var tree: Tree, var types: List[_TypeInfo]):
        self.tree = tree^
        self.prog = _Program(types^)
        self.prog.pool = self.tree.source.copy()
        self.scope = List[_Scope]()
        self.block = 0

    def fail(self, pos: Int, msg: StringSpan) raises:
        self.tree.fail(pos, msg)

    def finish(deinit self) -> _Program:
        # Sixteen bytes past the last text: a short piece is read as
        # sixteen (`render_into`, OP_TEXT).
        for _ in range(16):
            self.prog.pool.append(0)
        return self.prog^

    def _expr(mut self, op: Int, a: Int = -1, b: Int = -1, c: Int = -1, i: Int = 0, f: Float64 = 0.0, t: Int = -1) -> Int:
        self.prog.exprs.append(_Expr(op, a, b, c, i, f, t))
        return len(self.prog.exprs) - 1

    def _pool(mut self, s: StringSpan) -> Int:
        var at = len(self.prog.pool)
        self.prog.pool.extend(s.as_bytes())
        return at

    def _type_name(self, t: Int) -> String:
        return self.prog.types[t].short_name() if t >= 0 else String("a value")

    def _field(mut self, base: Int, st: _Static, name: String, pos: Int) raises -> _Typed:
        """`base.name`."""
        if st.s == S_MODEL:
            ref ti = self.prog.types[st.t]
            for k in range(len(ti.field_names)):
                if ti.field_names[k] == name:
                    var off = ti.field_offsets[k]
                    var ft = ti.field_types[k]
                    var e = self._expr(E_FIELD, a=base, i=off, t=ft)
                    return _Typed(e, _static_of(self.prog.types, ft))
            var have = String()
            for k in range(len(ti.field_names)):
                have += (", " if k > 0 else "") + ti.field_names[k]
            self.fail(pos, String("`", name, "` isn't a field of ", ti.short_name(), " (it has ", have, ")"))
        if name == "length" and (st.s == S_LIST or st.s == S_STR or st.s == S_ANY):
            var e = self._expr(E_LENGTH, a=base)
            return _Typed(e, _Static(S_INT, -1))
        if st.s == S_ANY:
            self.fail(pos, String("`.", name, "` on a computed value: only `.length` is known there"))
        self.fail(pos, String("`.", name, "` on ", self._kind_name(st), ", which has no fields"))
        return _Typed(-1, _Static(S_NULL, -1))

    def _kind_name(self, st: _Static) -> String:
        if st.s == S_STR:
            return "a string"
        if st.s == S_INT:
            return "an integer"
        if st.s == S_FLOAT:
            return "a number"
        if st.s == S_BOOL:
            return "a boolean"
        if st.s == S_NULL:
            return "null"
        if st.s == S_LIST:
            return String("a list (", self._type_name(st.t), ")")
        return self._type_name(st.t)

    def typed(mut self, x: Int) raises -> _Typed:
        """The syntax tree's expression `x`, its names resolved."""
        var kind = self.tree.exprs[x].kind
        var pos = self.tree.exprs[x].pos
        if kind == X_INT:
            return _Typed(self._expr(E_INT, i=self.tree.exprs[x].i), _Static(S_INT, -1))
        if kind == X_FLOAT:
            return _Typed(self._expr(E_FLOAT, f=self.tree.exprs[x].f), _Static(S_FLOAT, -1))
        if kind == X_STR:
            var s = self.tree.exprs[x].s.copy()
            var at = self._pool(s)
            return _Typed(self._expr(E_STR, a=at, i=s.byte_length()), _Static(S_STR, -1))
        if kind == X_TRUE or kind == X_FALSE:
            return _Typed(self._expr(E_BOOL, i=1 if kind == X_TRUE else 0), _Static(S_BOOL, -1))
        if kind == X_NULL:
            return _Typed(self._expr(E_NULL), _Static(S_NULL, -1))
        if kind == X_NAME:
            var name = self.tree.exprs[x].s.copy()
            var k = len(self.scope) - 1
            while k >= 0:
                if self.scope[k].name == name:
                    var sc = self.scope[k].st
                    return _Typed(self._expr(E_SLOT, i=self.scope[k].slot), sc)
                k -= 1
            var root = self._expr(E_ROOT)
            return self._field(root, _Static(S_MODEL, 0), name, pos)
        if kind == X_MEMBER:
            var base = self.typed(self.tree.exprs[x].a)
            var name = self.tree.exprs[x].s.copy()
            return self._field(base.e, base.st, name, pos)
        if kind == X_INDEX:
            var base = self.typed(self.tree.exprs[x].a)
            var bx = self.tree.exprs[x].b
            if base.st.s == S_MODEL and self.tree.exprs[bx].kind == X_STR:
                var key = self.tree.exprs[bx].s.copy()
                return self._field(base.e, base.st, key, pos)
            if base.st.s != S_LIST:
                self.fail(pos, String("[...] on ", self._kind_name(base.st), ": only lists are indexed"))
            var index = self.typed(bx)
            if index.st.s != S_INT and index.st.s != S_ANY:
                self.fail(self.tree.exprs[bx].pos, "a list's index is an integer")
            var elem = self.prog.types[base.st.t].inner
            var e = self._expr(E_INDEX, a=base.e, b=index.e, t=elem)
            return _Typed(e, _static_of(self.prog.types, elem))
        if kind == X_NOT:
            var a = self.typed(self.tree.exprs[x].a)
            return _Typed(self._expr(E_NOT, a=a.e), _Static(S_BOOL, -1))
        if kind == X_NEG:
            var a = self.typed(self.tree.exprs[x].a)
            return _Typed(self._expr(E_NEG, a=a.e), _Static(S_ANY, -1))
        if kind == X_BIN:
            var a = self.typed(self.tree.exprs[x].a)
            var b = self.typed(self.tree.exprs[x].b)
            var op = self.tree.exprs[x].i
            var st = _Static(S_ANY, -1)
            if op >= OP_LT:
                st = _Static(S_BOOL, -1)
            return _Typed(self._expr(E_BIN, a=a.e, b=b.e, i=op), st)
        if kind == X_AND or kind == X_OR:
            var a = self.typed(self.tree.exprs[x].a)
            var b = self.typed(self.tree.exprs[x].b)
            return _Typed(self._expr(E_AND if kind == X_AND else E_OR, a=a.e, b=b.e), _Static(S_ANY, -1))
        if kind == X_COND:
            var a = self.typed(self.tree.exprs[x].a)
            var b = self.typed(self.tree.exprs[x].b)
            var c = self.typed(self.tree.exprs[x].c)
            return _Typed(self._expr(E_COND, a=a.e, b=b.e, c=c.e), _Static(S_ANY, -1))
        self.fail(pos, "an expression this compiler doesn't know")
        return _Typed(-1, _Static(S_NULL, -1))

    def _writable(self, t: _Typed, pos: Int) raises:
        if t.st.s == S_BAD:
            self.fail(pos, String("a value of type ", self._type_name(t.st.t), " can't be written in a template"))

    # ----------------------------------------------------------- emitting

    def _emit(mut self, code: Int, a: Int = 0, b: Int = 0, c: Int = 0, d: Int = 0) -> Int:
        self.prog.ops.append(_Op(code, a, b, c, d))
        return len(self.prog.ops) - 1

    def _emit_text(mut self, start: Int, end: Int):
        """Pool bytes [start, end), joined to the text before when they
        follow it."""
        if end <= start:
            return
        var n = len(self.prog.ops)
        if n > self.block and self.prog.ops[n - 1].code == OP_TEXT:
            ref last = self.prog.ops[n - 1]
            if last.a + last.b == start:
                last.b += end - start
                return
        _ = self._emit(OP_TEXT, start, end - start)

    def _emit_literal(mut self, s: StringSpan):
        var at = self._pool(s)
        self._emit_text(at, at + s.byte_length())

    def _out(mut self, x: Int, raw: Bool) raises:
        var pos = self.tree.exprs[x].pos
        var t = self.typed(x)
        self._writable(t, pos)
        ref ex = self.prog.exprs[t.e]
        if ex.op == E_FIELD and self.prog.exprs[ex.a].op == E_SLOT:
            var k = self.prog.types[ex.t].kind
            var what = 0 if k == K_STRING else (1 if k == K_TEXT else (2 if k == K_INT else -1))
            if what >= 0:
                _ = self._emit(OP_FIELD, t.e, 1 if raw else 0, self.prog.exprs[ex.a].i, 4 * ex.i + what)
                return
        _ = self._emit(OP_OUT, t.e, 1 if raw else 0)

    def _whitespace(self, n: Int) -> Bool:
        ref node = self.tree.nodes[n]
        if node.kind != N_TEXT:
            return False
        for i in range(node.start, node.end):
            var c = self.tree.source[i]
            if not (c == 32 or c == 9 or c == 10 or c == 13):
                return False
        return True

    def nodes(mut self, list: List[Int]) raises:
        var i = 0
        while i < len(list):
            var n = list[i]
            ref node = self.tree.nodes[n]
            if node.kind == N_ELEM and (node.elseif_expr >= 0 or node.is_else):
                self.fail(node.start, "v-else-if and v-else follow an element with v-if (or v-else-if)")
            if node.kind == N_ELEM and node.if_expr >= 0:
                var chain = List[Int]()
                chain.append(n)
                var j = i + 1
                var last = i
                while j < len(list):
                    var m = list[j]
                    if self._whitespace(m):
                        j += 1
                        continue
                    ref next = self.tree.nodes[m]
                    if next.kind == N_ELEM and (next.elseif_expr >= 0 or next.is_else):
                        chain.append(m)
                        last = j
                        j += 1
                        if next.is_else:
                            break
                        continue
                    break
                self._chain(chain)
                i = last + 1
                continue
            self.node(n)
            i += 1

    def _chain(mut self, chain: List[Int]) raises:
        var ends = List[Int]()
        for k in range(len(chain)):
            var n = chain[k]
            var cond = self.tree.nodes[n].if_expr if k == 0 else self.tree.nodes[n].elseif_expr
            if self.tree.nodes[n].for_expr >= 0:
                self.fail(self.tree.nodes[n].start, "v-if and v-for go on separate elements (put a <template v-for> around it)")
            if cond >= 0:
                var t = self.typed(cond)
                var test = self._emit(OP_IF, t.e, -1)
                self.element(n)
                if k + 1 < len(chain):
                    ends.append(self._emit(OP_JUMP, -1))
                self.prog.ops[test].b = len(self.prog.ops)
                self.block = len(self.prog.ops)
            else:
                self.element(n)
        for k in range(len(ends)):
            self.prog.ops[ends[k]].a = len(self.prog.ops)
        self.block = len(self.prog.ops)

    def node(mut self, n: Int) raises:
        ref node = self.tree.nodes[n]
        if node.kind == N_TEXT:
            self._emit_text(node.start, node.end)
        elif node.kind == N_OUT:
            self._out(node.expr, False)
        elif node.for_expr >= 0:
            self._for(n)
        else:
            self.element(n)

    def _for(mut self, n: Int) raises:
        var fx = self.tree.nodes[n].for_expr
        var item = self.tree.nodes[n].for_item.copy()
        var index = self.tree.nodes[n].for_index.copy()
        var it = self.typed(fx)
        var item_st: _Static
        if it.st.s == S_LIST:
            item_st = _static_of(self.prog.types, self.prog.types[it.st.t].inner)
        elif it.st.s == S_INT or it.st.s == S_ANY:
            item_st = _Static(S_ANY if it.st.s == S_ANY else S_INT, -1)
        else:
            self.fail(self.tree.exprs[fx].pos, String("v-for goes over a list or a count, not ", self._kind_name(it.st)))
            item_st = _Static(S_NULL, -1)
        var depth = len(self.scope)
        var slot = self.prog.slots
        self.prog.slots += 1
        self.scope.append(_Scope(item^, slot, item_st))
        var islot = -1
        if index.byte_length() > 0:
            islot = self.prog.slots
            self.prog.slots += 1
            self.scope.append(_Scope(index^, islot, _Static(S_INT, -1)))
        var head = self._emit(OP_FOR, it.e, slot, islot, -1)
        self.block = len(self.prog.ops)
        self.element(n)
        _ = self._emit(OP_NEXT, head)
        self.prog.ops[head].d = len(self.prog.ops)
        self.block = len(self.prog.ops)
        while len(self.scope) > depth:
            _ = self.scope.pop()

    def element(mut self, n: Int) raises:
        """An element without its v-if/v-for: its tag (unless it's a
        directive's <template>), its content, its close tag."""
        var bare = self.tree.nodes[n].is_directive_template()
        ref node = self.tree.nodes[n]
        var html = node.html_expr
        var text = node.text_expr
        if (html >= 0 or text >= 0) and len(node.children) > 0:
            self.fail(node.start, "v-html and v-text replace the element's content: leave it empty")
        if html >= 0 and text >= 0:
            self.fail(node.start, "v-html or v-text, not both")
        if not bare:
            self._emit_text(node.start, node.name_end)
            for k in range(len(self.tree.nodes[n].attrs)):
                ref a = self.tree.nodes[n].attrs[k]
                if a.kind == A_STATIC:
                    self._emit_text(a.start, a.end)
                elif a.kind == A_BIND:
                    var expr = a.expr
                    var name = a.name.copy()
                    var pos = self.tree.exprs[expr].pos
                    var t = self.typed(expr)
                    self._writable(t, pos)
                    var at = self._pool(name)
                    _ = self._emit(OP_ATTR, t.e, at, name.byte_length())
            self._emit_text(self.tree.nodes[n].tag_end, self.tree.nodes[n].open_end)
        if html >= 0:
            self._out(html, True)
        elif text >= 0:
            self._out(text, False)
        else:
            var kids = self.tree.nodes[n].children.copy()
            self.nodes(kids)
        if not bare and self.tree.nodes[n].close_start >= 0:
            self._emit_text(self.tree.nodes[n].close_start, self.tree.nodes[n].close_end)


@fieldwise_init
struct _Typed(ImplicitlyCopyable):
    var e: Int
    var st: _Static


# --------------------------------------------------------------- rendering


@fieldwise_init
struct _Loop(Copyable, Movable):
    var head: Int
    var addr: Int
    var type: Int
    var n: Int
    var i: Int
    var range: Bool
    var base: Int
    """A list's first element."""
    var stride: Int
    """From one element to the next."""
    var inner: Int
    """The elements' type."""
    var direct: Bool
    """The item is its element's address (`_by_address`): nothing to load
    each time round."""


struct _State(Movable):
    var root: Int
    var slots: List[_Val]
    var loops: List[_Loop]
    var arena: List[List[UInt8]]
    """Strings an expression made (`+`), until the render ends."""

    def __init__(out self, root: Int, slots: Int):
        self.root = root
        self.slots = List[_Val](length=slots, fill=_Val.null())
        self.loops = List[_Loop]()
        self.arena = List[List[UInt8]]()


@always_inline
def _byte(p: Int, i: Int) -> UInt8:
    return Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=p)[unsafe_offset=i]


@always_inline
def _append(mut out: List[UInt8], p: Int, n: Int):
    if n <= 0:
        return
    var at = len(out)
    out.resize(unsafe_uninit_length=at + n)  # written just below
    copy_bytes(Int(out.unsafe_ptr()) + at, p, n)


def _append_str(mut out: List[UInt8], s: StringSpan):
    out.extend(s.as_bytes())


@always_inline
def _open(mut out: List[UInt8], room: Int) -> Int:
    """`room` bytes at the end of `out` to write into; where they start.
    The list's length covers them until `_close` says how many were used
    (so a write there is one into the list, for a build that checks), and
    where the list has to grow it at least doubles: a page written piece by
    piece is copied a few times, not once a piece."""
    var at = len(out)
    out.resize(unsafe_uninit_length=at + room)
    return Int(out.unsafe_ptr()) + at


@always_inline
def _close(mut out: List[UInt8], end: Int):
    """After `_open`: the bytes written stop at address `end`."""
    out.resize(unsafe_uninit_length=end - Int(out.unsafe_ptr()))


comptime _ENTITY = "                &quot;                          &amp;   &#39;                                                                                                                                                                   &lt;            &gt;            "
"""The entity for each of & < > " and ', eight bytes for every value of a
byte's low five bits (which tell the five apart): its text, then spaces."""
comptime _ENTITY_LEN = "00600055000000000000000000004040"
"""Each entity's length, a digit."""
comptime _ESCAPE_ONCE = 1024
"""The longest text `escape_html` makes room for without counting first
(six times its length: 6 KiB at most)."""


@always_inline
def _special(c: UInt8) -> Bool:
    return c == 38 or c == 60 or c == 62 or c == 34 or c == 39


@always_inline
def _specials16(addr: Int) -> Int:
    """A bit for each of the sixteen bytes at `addr` that is & < > " or '."""
    var v = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=addr).unsafe_load[width=16](0)
    var hit = (
        v.eq(SIMD[DType.uint8, 16](38))
        | v.eq(SIMD[DType.uint8, 16](60))
        | v.eq(SIMD[DType.uint8, 16](62))
        | v.eq(SIMD[DType.uint8, 16](34))
        | v.eq(SIMD[DType.uint8, 16](39))
    )
    return Int(pack_bits(hit))


@always_inline
def _put_entity(q: Int, c: UInt8) -> Int:
    """The entity for `c` (one of the five) at `q`, where eight bytes may be
    written; its length."""
    var k = Int(c) & 31
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=q)[] = Pointer[UInt64, ImmUntrackedOrigin](
        unsafe_from_address=Int(_ENTITY.ptr()) + 8 * k
    )[]
    return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=Int(_ENTITY_LEN.ptr()) + k)[]) - 48


def _escape_short(p: Int, n: Int, mut out: List[UInt8]):
    """`escape_html` for fewer than sixteen bytes: one at a time."""
    if n <= 0:
        return
    var q = _open(out, 6 * n + 8)
    for i in range(n):
        var c = _byte(p, i)
        if _special(c):
            q += _put_entity(q, c)
        else:
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=q)[] = c
            q += 1
    _close(out, q)


def escape_html(p: Int, n: Int, mut out: List[UInt8]):
    """`n` bytes at `p` as HTML text or an attribute's value: & < > " '
    as entities, the rest as they are. Sixteen bytes at a time, into room
    made once: for the worst case when the text is short (to _ESCAPE_ONCE
    bytes), and for a longer one by a first pass that counts the bytes
    needing an entity (most text has none, and is then one copy)."""
    if n < 16:
        _escape_short(p, n, out)
        return
    var i = 0
    var room = 6 * n + 16  # the worst (six bytes for each), and one pass
    if n > _ESCAPE_ONCE:
        var count = 0
        while i + 16 <= n:
            count += Int(pop_count(_specials16(p + i)))
            i += 16
        if i < n:
            # The last sixteen, over some already counted: twice counted
            # is only more room.
            count += Int(pop_count(_specials16(p + n - 16)))
        if count == 0:
            _append(out, p, n)
            return
        # An entity is at most five bytes more than its byte. Sixteen are
        # written for a window and eight for an entity, whatever they
        # hold: sixteen to spare.
        room = n + 5 * count + 16
    var q = _open(out, room)
    i = 0
    while i < n:
        var take = n - i
        var m: Int
        if take >= 16:
            take = 16
            m = _specials16(p + i)
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=q)[] = Pointer[UInt64, ImmUntrackedOrigin](
                unsafe_from_address=p + i
            )[]
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=q + 8)[] = Pointer[UInt64, ImmUntrackedOrigin](
                unsafe_from_address=p + i + 8
            )[]
        else:
            # Fewer than sixteen left: their bits out of the text's last sixteen.
            m = _specials16(p + n - 16) >> (16 - take)
            copy_bytes(q, p + i, take)
        if m == 0:
            q += take
            i += take
            continue
        # Up to the first of them as it is (already written), then its
        # entity; the window starts again after it.
        var k = Int(count_trailing_zeros(m))
        q += k
        q += _put_entity(q, _byte(p, i + k))
        i += k + 1
    _close(out, q)


def _write_int(v: Int, mut out: List[UInt8]):
    var q = _open(out, _INT_ROOM)
    _close(out, q + _int_at(q, v))


def _write_float(f: Float64, mut out: List[UInt8]):
    if f != f:
        _append_str(out, "NaN")
    elif f - f != 0:
        _append_str(out, "Infinity" if f > 0 else "-Infinity")
    else:
        var s = String()
        write_float(f, s)
        _append_str(out, s)


def _nan() -> Float64:
    var zero = Float64(0)
    return zero / zero


def _truthy(v: _Val) -> Bool:
    if v.tag == V_NULL:
        return False
    if v.tag == V_BOOL or v.tag == V_INT:
        return v.i != 0
    if v.tag == V_FLOAT:
        return v.f != 0.0 and v.f == v.f
    if v.tag == V_STR:
        return v.i > 0
    return True


struct Template[T: AnyType](Movable):
    """A template over data of type `T` (a struct), checked once and
    rendered any number of times, from any worker."""

    var _p: _Program

    def __init__(out self, var program: _Program):
        self._p = program^

    @staticmethod
    def parse(source: StringSpan, name: StringSpan = "template") raises -> Self:
        """A template from its text (`name` is for errors)."""
        var types = List[_TypeInfo]()
        _ = _describe[Self.T](types)
        if types[0].kind != K_MODEL:
            raise Error(String(name, ": a template's data is a struct, not ", types[0].short_name()))
        var tree = parse_tree(source, name)
        var c = _Compiler(tree^, types^)
        var top = c.tree.top.copy()
        c.nodes(top)
        return Self(c^.finish())

    @staticmethod
    def load(path: StringSpan) raises -> Self:
        """A template from a file."""
        var text: String
        with open(path, "r") as f:
            text = f.read()
        return Self.parse(text, path)

    def render(self, ref data: Self.T) -> String:
        var out = List[UInt8](capacity=len(self._p.pool) + 1024)
        self.render_into(data, out)
        return String(unsafe_from_utf8=Span(out))

    def render_into(self, ref data: Self.T, mut out: List[UInt8]):
        """Append the page for `data` to `out`."""
        var st = _State(Int(Pointer(to=data)), self._p.slots)
        var pool = Int(self._p.pool.unsafe_ptr())
        var pc = 0
        var n = len(self._p.ops)
        while pc < n:
            # (Unchecked, here and for the slots: every index in a program
            # is one its compiler made.)
            ref op = self._p.ops.unsafe_get(pc)
            var code = op.code
            if code == OP_TEXT:
                if op.b <= 16:
                    # A few bytes between two values (most of a table's
                    # text): sixteen moved whatever the length, which the
                    # pool's end has to spare (`_Compiler.finish`).
                    var q = _open(out, 16)
                    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=q)[] = Pointer[UInt64, ImmUntrackedOrigin](
                        unsafe_from_address=pool + op.a
                    )[]
                    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=q + 8)[] = Pointer[UInt64, ImmUntrackedOrigin](
                        unsafe_from_address=pool + op.a + 8
                    )[]
                    _close(out, q + op.b)
                else:
                    _append(out, pool + op.a, op.b)
                pc += 1
            elif code == OP_FIELD:
                ref item = st.slots.unsafe_get(op.c)
                if item.tag == V_REF:
                    var w = Pointer[Int, ImmUntrackedOrigin](unsafe_from_address=item.addr + (op.d >> 2))
                    var what = op.d & 3
                    if what == 2:
                        _write_int(w[], out)
                    else:
                        var text = w[unsafe_offset=0]
                        var size = w[unsafe_offset=1]
                        if what == 0:
                            ref s = Pointer[String, ImmUntrackedOrigin](unsafe_from_address=item.addr + (op.d >> 2))[]
                            text = Int(s.unsafe_ptr())
                            size = s.byte_length()
                        if op.b == 1:
                            _append(out, text, size)
                        else:
                            escape_html(text, size, out)
                    pc += 1
                    continue
                var v = self._eval(op.a, st)
                if op.b == 1:
                    self._string(v, out, False)
                else:
                    self._escaped(v, out)
                pc += 1
            elif code == OP_OUT:
                var v = self._eval(op.a, st)
                if op.b == 1:
                    self._string(v, out, False)
                else:
                    self._escaped(v, out)
                pc += 1
            elif code == OP_ATTR:
                var v = self._eval(op.a, st)
                if v.tag == V_NULL or (v.tag == V_BOOL and v.i == 0):
                    pass
                else:
                    out.append(32)
                    _append(out, pool + op.b, op.c)
                    if not (v.tag == V_BOOL):
                        _append_str(out, '="')
                        self._escaped(v, out)
                        out.append(34)
                pc += 1
            elif code == OP_IF:
                pc = pc + 1 if _truthy(self._eval(op.a, st)) else op.b
            elif code == OP_JUMP:
                pc = op.a
            elif code == OP_FOR:
                var v = self._eval(op.a, st)
                var count = 0
                var is_range = False
                var base = 0
                var stride = 0
                var inner = -1
                var direct = False
                if v.tag == V_REF and self._p.types[v.type].kind == K_LIST:
                    ref ti = self._p.types[v.type]
                    count = ti.list_len(v.addr)
                    # A list's elements are one after another: the first and
                    # the step, asked for once.
                    base = ti.list_at(v.addr, 0)
                    stride = ti.list_at(v.addr, 1) - base
                    inner = ti.inner
                    direct = _by_address(self._p.types[inner].kind)
                elif v.tag == V_INT:
                    count = v.i
                    is_range = True
                if count <= 0:
                    pc = op.d
                    continue
                st.loops.append(_Loop(pc, v.addr, v.type, count, 0, is_range, base, stride, inner, direct))
                self._set_item(st, op.b, op.c, len(st.loops) - 1)
                pc += 1
            else:  # OP_NEXT
                var top = len(st.loops) - 1
                ref lp = st.loops.unsafe_get(top)
                lp.i += 1
                if lp.i < lp.n:
                    ref head = self._p.ops.unsafe_get(op.a)
                    self._set_item(st, head.b, head.c, top)
                    pc = op.a + 1
                else:
                    _ = st.loops.pop()
                    pc += 1
        _ = st^

    @always_inline
    def _set_item(self, mut st: _State, slot: Int, islot: Int, k: Int):
        ref lp = st.loops.unsafe_get(k)
        if lp.direct:
            st.slots.unsafe_get(slot) = _Val(V_REF, 0, 0.0, lp.base + lp.i * lp.stride, lp.inner)
        elif lp.range:
            st.slots[slot] = _Val.int(lp.i + 1)
        else:
            st.slots[slot] = _load(self._p.types, lp.base + lp.i * lp.stride, lp.inner)
        if islot >= 0:
            st.slots[islot] = _Val.int(lp.i)

    def _escaped(self, v: _Val, mut out: List[UInt8]):
        """`v` as escaped text (null as nothing). Numbers and booleans have
        nothing to escape."""
        if v.tag == V_STR:
            escape_html(v.addr, v.i, out)
        elif v.tag == V_REF:
            var s = List[UInt8]()
            self._string(v, s, False)
            escape_html(Int(s.unsafe_ptr()), len(s), out)
            _ = s^  # the address doesn't keep it alive (ASYNC-ENVELOPE.md, rule 8)
        else:
            self._string(v, out, False)

    def _string(self, v: _Val, mut out: List[UInt8], null_text: Bool):
        """`v` as text, unescaped (null as "null" when `null_text`, else
        nothing)."""
        if v.tag == V_STR:
            _append(out, v.addr, v.i)
        elif v.tag == V_INT:
            _write_int(v.i, out)
        elif v.tag == V_FLOAT:
            _write_float(v.f, out)
        elif v.tag == V_BOOL:
            _append_str(out, "true" if v.i != 0 else "false")
        elif v.tag == V_NULL:
            if null_text:
                _append_str(out, "null")
        else:
            ref ti = self._p.types[v.type]
            var k = ti.kind
            var s = ti.text(v.addr) if (k == K_DATE or k == K_DATETIME or k == K_UUID) else ti.json(v.addr)
            _append_str(out, s)

    def _number(self, v: _Val, mut i: Int, mut f: Float64) -> Int:
        """0: not a number; 1: an integer (`i`); 2: a float (`f`). Booleans
        and null count as 0/1 and 0, as in JavaScript."""
        if v.tag == V_INT or v.tag == V_BOOL:
            i = v.i
            return 1
        if v.tag == V_NULL:
            i = 0
            return 1
        if v.tag == V_FLOAT:
            f = v.f
            return 2
        return 0

    def _equal(self, a: _Val, b: _Val) -> Bool:
        var ai = 0
        var af = 0.0
        var bi = 0
        var bf = 0.0
        if (a.tag == V_INT or a.tag == V_FLOAT) and (b.tag == V_INT or b.tag == V_FLOAT):
            var ka = self._number(a, ai, af)
            var kb = self._number(b, bi, bf)
            if ka == 1 and kb == 1:
                return ai == bi
            return (Float64(ai) if ka == 1 else af) == (Float64(bi) if kb == 1 else bf)
        if a.tag != b.tag:
            return False
        if a.tag == V_NULL:
            return True
        if a.tag == V_BOOL:
            return a.i == b.i
        if a.tag == V_STR:
            if a.i != b.i:
                return False
            for k in range(a.i):
                if _byte(a.addr, k) != _byte(b.addr, k):
                    return False
            return True
        return a.addr == b.addr and a.type == b.type

    def _compare(self, a: _Val, b: _Val) -> Int:
        """-1, 0 or 1; 2 when they don't compare (then every test is
        false, as JavaScript's NaN)."""
        if a.tag == V_STR and b.tag == V_STR:
            var n = min(a.i, b.i)
            for k in range(n):
                var x = _byte(a.addr, k)
                var y = _byte(b.addr, k)
                if x != y:
                    return -1 if x < y else 1
            return -1 if a.i < b.i else (1 if a.i > b.i else 0)
        var ai = 0
        var af = 0.0
        var bi = 0
        var bf = 0.0
        var ka = self._number(a, ai, af)
        var kb = self._number(b, bi, bf)
        if ka == 0 or kb == 0:
            return 2
        if ka == 1 and kb == 1:
            return -1 if ai < bi else (1 if ai > bi else 0)
        var x = Float64(ai) if ka == 1 else af
        var y = Float64(bi) if kb == 1 else bf
        if x != x or y != y:
            return 2
        return -1 if x < y else (1 if x > y else 0)

    def _arith(self, op: Int, a: _Val, b: _Val, mut st: _State) -> _Val:
        if op == OP_ADD and (a.tag == V_STR or b.tag == V_STR or a.tag == V_REF or b.tag == V_REF):
            var s = List[UInt8]()
            self._string(a, s, True)
            self._string(b, s, True)
            var at = Int(s.unsafe_ptr())
            var n = len(s)
            st.arena.append(s^)
            return _Val.str(at, n)
        var ai = 0
        var af = 0.0
        var bi = 0
        var bf = 0.0
        var ka = self._number(a, ai, af)
        var kb = self._number(b, bi, bf)
        if ka == 0 or kb == 0:
            return _Val.float(_nan())
        if ka == 1 and kb == 1 and op != OP_DIV:
            if op == OP_ADD:
                return _Val.int(ai + bi)
            if op == OP_SUB:
                return _Val.int(ai - bi)
            if op == OP_MUL:
                return _Val.int(ai * bi)
            if bi == 0:
                return _Val.float(_nan())
            var r = ai % bi
            if r != 0 and (r < 0) != (ai < 0):
                r -= bi  # JavaScript's %: the dividend's sign
            return _Val.int(r)
        var x = Float64(ai) if ka == 1 else af
        var y = Float64(bi) if kb == 1 else bf
        if op == OP_ADD:
            return _Val.float(x + y)
        if op == OP_SUB:
            return _Val.float(x - y)
        if op == OP_MUL:
            return _Val.float(x * y)
        if op == OP_DIV:
            return _Val.float(x / y)
        if y == 0.0:
            return _Val.float(_nan())
        return _Val.float(x - y * Float64(Int(x / y)))

    def _eval(self, e: Int, mut st: _State) -> _Val:
        ref x = self._p.exprs[e]
        var op = x.op
        if op == E_FIELD:
            var base = self._eval(x.a, st)
            if base.tag != V_REF:
                return _Val.null()
            return _load(self._p.types, base.addr + x.i, x.t)
        if op == E_SLOT:
            return st.slots[x.i]
        if op == E_ROOT:
            return _Val(V_REF, 0, 0.0, st.root, 0)
        if op == E_STR:
            return _Val.str(Int(self._p.pool.unsafe_ptr()) + x.a, x.i)
        if op == E_INT:
            return _Val.int(x.i)
        if op == E_FLOAT:
            return _Val.float(x.f)
        if op == E_BOOL:
            return _Val.bool(x.i != 0)
        if op == E_NULL:
            return _Val.null()
        if op == E_INDEX:
            var base = self._eval(x.a, st)
            var index = self._eval(x.b, st)
            if base.tag != V_REF or index.tag != V_INT:
                return _Val.null()
            ref ti = self._p.types[base.type]
            if ti.kind != K_LIST:
                return _Val.null()
            var count = ti.list_len(base.addr)
            if index.i < 0 or index.i >= count:
                return _Val.null()
            return _load(self._p.types, ti.list_at(base.addr, index.i), x.t)
        if op == E_LENGTH:
            var base = self._eval(x.a, st)
            if base.tag == V_STR:
                var chars = 0
                for k in range(base.i):
                    if (_byte(base.addr, k) & 0xC0) != 0x80:
                        chars += 1
                return _Val.int(chars)
            if base.tag == V_REF and self._p.types[base.type].kind == K_LIST:
                return _Val.int(self._p.types[base.type].list_len(base.addr))
            return _Val.null()
        if op == E_NOT:
            return _Val.bool(not _truthy(self._eval(x.a, st)))
        if op == E_NEG:
            var v = self._eval(x.a, st)
            var i = 0
            var f = 0.0
            var k = self._number(v, i, f)
            if k == 1:
                return _Val.int(-i)
            if k == 2:
                return _Val.float(-f)
            return _Val.float(_nan())
        if op == E_AND:
            var a = self._eval(x.a, st)
            return self._eval(x.b, st) if _truthy(a) else a
        if op == E_OR:
            var a = self._eval(x.a, st)
            return a if _truthy(a) else self._eval(x.b, st)
        if op == E_COND:
            return self._eval(x.b, st) if _truthy(self._eval(x.a, st)) else self._eval(x.c, st)
        # E_BIN
        var a = self._eval(x.a, st)
        var b = self._eval(x.b, st)
        var bop = x.i
        if bop == OP_EQ:
            return _Val.bool(self._equal(a, b))
        if bop == OP_NE:
            return _Val.bool(not self._equal(a, b))
        if bop >= OP_LT:
            var c = self._compare(a, b)
            if c == 2:
                return _Val.bool(False)
            if bop == OP_LT:
                return _Val.bool(c < 0)
            if bop == OP_LE:
                return _Val.bool(c <= 0)
            if bop == OP_GT:
                return _Val.bool(c > 0)
            return _Val.bool(c >= 0)
        return self._arith(bop, a, b, st)
