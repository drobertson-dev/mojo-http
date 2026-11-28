"""A template's syntax, before types: the HTML tree with its directives,
and the expressions in them (docs/TEMPLATES.md has the language).

`parse_tree` reads the source into `Tree`: text spans (copied as written),
interpolations, and elements, each with its directives taken out and its
other attributes kept as written. Comments go; a `<!DOCTYPE>` stays.
`<script>`, `<style>` and anything under `v-pre` are text. Expressions
are read into `XNode`s, untyped; template.mojo resolves their names
against the data's type. Errors carry the template's name and the line
and column.
"""

comptime X_INT = 1
comptime X_FLOAT = 2
comptime X_STR = 3
comptime X_TRUE = 4
comptime X_FALSE = 5
comptime X_NULL = 6
comptime X_NAME = 7
comptime X_MEMBER = 8
comptime X_INDEX = 9
comptime X_NOT = 10
comptime X_NEG = 11
comptime X_BIN = 12
comptime X_AND = 13
comptime X_OR = 14
comptime X_COND = 15

# X_BIN's operators.
comptime OP_MUL = 1
comptime OP_DIV = 2
comptime OP_MOD = 3
comptime OP_ADD = 4
comptime OP_SUB = 5
comptime OP_LT = 6
comptime OP_LE = 7
comptime OP_GT = 8
comptime OP_GE = 9
comptime OP_EQ = 10
comptime OP_NE = 11


struct XNode(Copyable, Movable):
    """An expression's node: `a`, `b`, `c` are child nodes (or -1)."""

    var kind: Int
    var a: Int
    var b: Int
    var c: Int
    var i: Int
    """An integer literal, or X_BIN's operator."""
    var f: Float64
    var s: String
    """A string literal's value, or a name."""
    var pos: Int
    """Where it starts in the source, for errors."""

    def __init__(out self, kind: Int, pos: Int):
        self.kind = kind
        self.a = -1
        self.b = -1
        self.c = -1
        self.i = 0
        self.f = 0.0
        self.s = String()
        self.pos = pos


comptime N_TEXT = 1
"""Source bytes copied as they are: `start`, `end`."""
comptime N_OUT = 2
"""`{{ expr }}`."""
comptime N_ELEM = 3

comptime A_STATIC = 0
comptime A_BIND = 1
comptime A_DROP = 2
"""An event binding (`@click`, `v-on:`): the browser's, left out here."""


@fieldwise_init
struct Attr(Copyable, Movable):
    """An element's attribute other than a directive: `start`/`end` are
    its source bytes with the white space before it."""

    var kind: Int
    var start: Int
    var end: Int
    var name: String
    """A binding's attribute name (`:href` -> href)."""
    var expr: Int


struct HNode(Copyable, Movable):
    var kind: Int
    var start: Int
    var end: Int
    var expr: Int
    var name: String
    """An element's name, in lower case."""
    var children: List[Int]
    var attrs: List[Attr]
    var name_end: Int
    """Where `<name` ends."""
    var tag_end: Int
    """Where the open tag's attributes end and its `>` or `/>` begins."""
    var open_end: Int
    var close_start: Int
    """The close tag's start, or -1 (void, self-closing)."""
    var close_end: Int
    var if_expr: Int
    var elseif_expr: Int
    var is_else: Bool
    var for_item: String
    var for_index: String
    var for_expr: Int
    var html_expr: Int
    var text_expr: Int

    def __init__(out self, kind: Int, start: Int, end: Int):
        self.kind = kind
        self.start = start
        self.end = end
        self.expr = -1
        self.name = String()
        self.children = List[Int]()
        self.attrs = List[Attr]()
        self.name_end = start
        self.tag_end = start
        self.open_end = end
        self.close_start = -1
        self.close_end = -1
        self.if_expr = -1
        self.elseif_expr = -1
        self.is_else = False
        self.for_item = String()
        self.for_index = String()
        self.for_expr = -1
        self.html_expr = -1
        self.text_expr = -1

    def is_directive_template(self) -> Bool:
        """A `<template>` carrying a directive: only its content renders."""
        return self.name == "template" and (
            self.if_expr >= 0 or self.elseif_expr >= 0 or self.is_else or self.for_expr >= 0
        )


struct Tree(Movable):
    var source: List[UInt8]
    var name: String
    var nodes: List[HNode]
    var exprs: List[XNode]
    var top: List[Int]
    """The top level's nodes, in order."""

    def __init__(out self, source: StringSpan, name: StringSpan):
        self.source = List[UInt8](source.as_bytes())
        self.name = String(name)
        self.nodes = List[HNode]()
        self.exprs = List[XNode]()
        self.top = List[Int]()

    def where(self, pos: Int) -> String:
        """`name:line:col` of a source offset."""
        var line = 1
        var col = 1
        var i = 0
        while i < pos and i < len(self.source):
            if self.source[i] == 10:
                line += 1
                col = 1
            elif (self.source[i] & 0xC0) != 0x80:
                col += 1
            i += 1
        return String(self.name, ":", line, ":", col)

    def fail(self, pos: Int, msg: StringSpan) raises:
        raise Error(String(self.where(pos), ": ", msg))

    @always_inline
    def at(self, i: Int) -> Int:
        return Int(self.source[i]) if i < len(self.source) else 0

    def text(self, start: Int, end: Int) -> String:
        return String(unsafe_from_utf8=Span(self.source)[start:end])


comptime _VOID: List[StaticString] = [
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
]


def _is_space(c: Int) -> Bool:
    return c == 32 or c == 9 or c == 10 or c == 13 or c == 12


def _is_alpha(c: Int) -> Bool:
    return (c >= 65 and c <= 90) or (c >= 97 and c <= 122)


def _is_digit(c: Int) -> Bool:
    return c >= 48 and c <= 57


def _is_ident_start(c: Int) -> Bool:
    return _is_alpha(c) or c == 95 or c == 36  # _ $


def _is_ident(c: Int) -> Bool:
    return _is_ident_start(c) or _is_digit(c)


def _lower(s: String) -> String:
    var out = List[UInt8](capacity=s.byte_length())
    for b in s.as_bytes():
        out.append(b + 32 if b >= 65 and b <= 90 else b)
    return String(unsafe_from_utf8=Span(out))


def _starts(t: Tree, pos: Int, lit: StringSpan) -> Bool:
    var b = lit.as_bytes()
    if pos + len(b) > len(t.source):
        return False
    for i in range(len(b)):
        if t.source[pos + i] != b[i]:
            return False
    return True


def _starts_ci(t: Tree, pos: Int, lit: StringSpan) -> Bool:
    """`lit` (lower case) at `pos`, in any case."""
    var b = lit.as_bytes()
    if pos + len(b) > len(t.source):
        return False
    for i in range(len(b)):
        var c = t.source[pos + i]
        if c >= 65 and c <= 90:
            c += 32
        if c != b[i]:
            return False
    return True


# --------------------------------------------------------------- expressions


struct _Lexer:
    """An expression's characters: `pos` within [start, end)."""

    var pos: Int
    var end: Int

    def __init__(out self, start: Int, end: Int):
        self.pos = start
        self.end = end


def _skip_ws(t: Tree, mut lx: _Lexer):
    while lx.pos < lx.end and _is_space(t.at(lx.pos)):
        lx.pos += 1


def _peek(t: Tree, mut lx: _Lexer, lit: StringSpan) -> Bool:
    _skip_ws(t, lx)
    var n = lit.byte_length()
    return lx.pos + n <= lx.end and _starts(t, lx.pos, lit)


def _eat(t: Tree, mut lx: _Lexer, lit: StringSpan) -> Bool:
    if _peek(t, lx, lit):
        lx.pos += lit.byte_length()
        return True
    return False


def _node(mut t: Tree, kind: Int, pos: Int) -> Int:
    t.exprs.append(XNode(kind, pos))
    return len(t.exprs) - 1


def _ident(t: Tree, mut lx: _Lexer) -> String:
    _skip_ws(t, lx)
    var start = lx.pos
    if lx.pos >= lx.end or not _is_ident_start(t.at(lx.pos)):
        return String()
    while lx.pos < lx.end and _is_ident(t.at(lx.pos)):
        lx.pos += 1
    return t.text(start, lx.pos)


def _primary(mut t: Tree, mut lx: _Lexer) raises -> Int:
    _skip_ws(t, lx)
    if lx.pos >= lx.end:
        t.fail(lx.pos, "an expression ends too soon")
    var c = t.at(lx.pos)
    var start = lx.pos
    if c == 40:  # (
        lx.pos += 1
        var e = _expr(t, lx)
        if not _eat(t, lx, ")"):
            t.fail(lx.pos, "expected )")
        return e
    if _is_digit(c) or (c == 46 and lx.pos + 1 < lx.end and _is_digit(t.at(lx.pos + 1))):
        var is_float = False
        while lx.pos < lx.end and (_is_digit(t.at(lx.pos)) or t.at(lx.pos) == 46 or t.at(lx.pos) == 95):
            if t.at(lx.pos) == 46:
                if is_float:
                    break
                is_float = True
            lx.pos += 1
        if lx.pos < lx.end and (t.at(lx.pos) == 101 or t.at(lx.pos) == 69):  # e E
            is_float = True
            lx.pos += 1
            if lx.pos < lx.end and (t.at(lx.pos) == 43 or t.at(lx.pos) == 45):
                lx.pos += 1
            while lx.pos < lx.end and _is_digit(t.at(lx.pos)):
                lx.pos += 1
        var digits = String()
        for k in range(start, lx.pos):
            if t.at(k) != 95:
                digits += chr(t.at(k))
        var n = _node(t, X_FLOAT if is_float else X_INT, start)
        try:
            if is_float:
                t.exprs[n].f = Float64(digits)
            else:
                t.exprs[n].i = Int(digits)
        except:
            t.fail(start, String("a malformed number: ", digits))
        return n
    if c == 39 or c == 34:  # ' "
        lx.pos += 1
        var out = List[UInt8]()
        while True:
            if lx.pos >= lx.end:
                t.fail(start, "a string that isn't closed")
            var d = t.at(lx.pos)
            if d == c:
                lx.pos += 1
                break
            if d == 92:  # \
                lx.pos += 1
                var e = t.at(lx.pos)
                if e == 110:
                    out.append(10)
                elif e == 116:
                    out.append(9)
                elif e == 114:
                    out.append(13)
                else:
                    out.append(UInt8(e))
                lx.pos += 1
                continue
            out.append(UInt8(d))
            lx.pos += 1
        var n = _node(t, X_STR, start)
        t.exprs[n].s = String(unsafe_from_utf8=Span(out))
        return n
    var name = _ident(t, lx)
    if name.byte_length() == 0:
        t.fail(start, String("unexpected '", chr(c), "' in an expression"))
    if name == "true":
        return _node(t, X_TRUE, start)
    if name == "false":
        return _node(t, X_FALSE, start)
    if name == "null" or name == "undefined":
        return _node(t, X_NULL, start)
    var n = _node(t, X_NAME, start)
    t.exprs[n].s = name^
    return n


def _postfix(mut t: Tree, mut lx: _Lexer) raises -> Int:
    var e = _primary(t, lx)
    while True:
        _skip_ws(t, lx)
        var at = lx.pos
        if _eat(t, lx, "."):
            var name = _ident(t, lx)
            if name.byte_length() == 0:
                t.fail(lx.pos, "expected a name after '.'")
            var m = _node(t, X_MEMBER, at)
            t.exprs[m].a = e
            t.exprs[m].s = name^
            e = m
        elif _eat(t, lx, "["):
            var index = _expr(t, lx)
            if not _eat(t, lx, "]"):
                t.fail(lx.pos, "expected ]")
            var m = _node(t, X_INDEX, at)
            t.exprs[m].a = e
            t.exprs[m].b = index
            e = m
        else:
            return e


def _unary(mut t: Tree, mut lx: _Lexer) raises -> Int:
    _skip_ws(t, lx)
    var at = lx.pos
    if _peek(t, lx, "!") and not _peek(t, lx, "!="):
        lx.pos += 1
        var n = _node(t, X_NOT, at)
        var inner = _unary(t, lx)
        t.exprs[n].a = inner
        return n
    if _peek(t, lx, "-"):
        lx.pos += 1
        var n = _node(t, X_NEG, at)
        var inner = _unary(t, lx)
        t.exprs[n].a = inner
        return n
    if _peek(t, lx, "+"):
        lx.pos += 1
        return _unary(t, lx)
    return _postfix(t, lx)


def _bin(mut t: Tree, op: Int, a: Int, b: Int, at: Int) -> Int:
    var n = _node(t, X_BIN, at)
    t.exprs[n].i = op
    t.exprs[n].a = a
    t.exprs[n].b = b
    return n


def _mul(mut t: Tree, mut lx: _Lexer) raises -> Int:
    var e = _unary(t, lx)
    while True:
        _skip_ws(t, lx)
        var at = lx.pos
        if _eat(t, lx, "*"):
            var r = _unary(t, lx)
            e = _bin(t, OP_MUL, e, r, at)
        elif _eat(t, lx, "/"):
            var r = _unary(t, lx)
            e = _bin(t, OP_DIV, e, r, at)
        elif _eat(t, lx, "%"):
            var r = _unary(t, lx)
            e = _bin(t, OP_MOD, e, r, at)
        else:
            return e


def _add(mut t: Tree, mut lx: _Lexer) raises -> Int:
    var e = _mul(t, lx)
    while True:
        _skip_ws(t, lx)
        var at = lx.pos
        if _eat(t, lx, "+"):
            var r = _mul(t, lx)
            e = _bin(t, OP_ADD, e, r, at)
        elif _eat(t, lx, "-"):
            var r = _mul(t, lx)
            e = _bin(t, OP_SUB, e, r, at)
        else:
            return e


def _rel(mut t: Tree, mut lx: _Lexer) raises -> Int:
    var e = _add(t, lx)
    while True:
        _skip_ws(t, lx)
        var at = lx.pos
        if _eat(t, lx, "<="):
            var r = _add(t, lx)
            e = _bin(t, OP_LE, e, r, at)
        elif _eat(t, lx, ">="):
            var r = _add(t, lx)
            e = _bin(t, OP_GE, e, r, at)
        elif _eat(t, lx, "<"):
            var r = _add(t, lx)
            e = _bin(t, OP_LT, e, r, at)
        elif _eat(t, lx, ">"):
            var r = _add(t, lx)
            e = _bin(t, OP_GT, e, r, at)
        else:
            return e


def _equality(mut t: Tree, mut lx: _Lexer) raises -> Int:
    var e = _rel(t, lx)
    while True:
        _skip_ws(t, lx)
        var at = lx.pos
        if _eat(t, lx, "===") or _eat(t, lx, "=="):
            var r = _rel(t, lx)
            e = _bin(t, OP_EQ, e, r, at)
        elif _eat(t, lx, "!==") or _eat(t, lx, "!="):
            var r = _rel(t, lx)
            e = _bin(t, OP_NE, e, r, at)
        else:
            return e


def _and(mut t: Tree, mut lx: _Lexer) raises -> Int:
    var e = _equality(t, lx)
    while True:
        _skip_ws(t, lx)
        var at = lx.pos
        if not _eat(t, lx, "&&"):
            return e
        var r = _equality(t, lx)
        var n = _node(t, X_AND, at)
        t.exprs[n].a = e
        t.exprs[n].b = r
        e = n


def _or(mut t: Tree, mut lx: _Lexer) raises -> Int:
    var e = _and(t, lx)
    while True:
        _skip_ws(t, lx)
        var at = lx.pos
        if not (_peek(t, lx, "||")):
            return e
        lx.pos += 2
        var r = _and(t, lx)
        var n = _node(t, X_OR, at)
        t.exprs[n].a = e
        t.exprs[n].b = r
        e = n


def _expr(mut t: Tree, mut lx: _Lexer) raises -> Int:
    var cond = _or(t, lx)
    _skip_ws(t, lx)
    var at = lx.pos
    if not _eat(t, lx, "?"):
        return cond
    var yes = _expr(t, lx)
    if not _eat(t, lx, ":"):
        t.fail(lx.pos, "expected : in a ? : expression")
    var no = _expr(t, lx)
    var n = _node(t, X_COND, at)
    t.exprs[n].a = cond
    t.exprs[n].b = yes
    t.exprs[n].c = no
    return n


def parse_expr(mut t: Tree, start: Int, end: Int) raises -> Int:
    """The expression in source bytes [start, end), all of them."""
    var lx = _Lexer(start, end)
    _skip_ws(t, lx)
    if lx.pos >= end:
        t.fail(start, "an empty expression")
    var e = _expr(t, lx)
    _skip_ws(t, lx)
    if lx.pos < end:
        t.fail(lx.pos, String("unexpected '", chr(t.at(lx.pos)), "' after the expression"))
    return e


# --------------------------------------------------------------- the tree


def _add_child(mut t: Tree, parent: Int, n: Int):
    if parent < 0:
        t.top.append(n)
    else:
        t.nodes[parent].children.append(n)


def _children_of(t: Tree, parent: Int) -> Int:
    return len(t.top) if parent < 0 else len(t.nodes[parent].children)


def _last_child(t: Tree, parent: Int) -> Int:
    if parent < 0:
        return t.top[len(t.top) - 1] if len(t.top) > 0 else -1
    var n = len(t.nodes[parent].children)
    return t.nodes[parent].children[n - 1] if n > 0 else -1


def _text(mut t: Tree, parent: Int, start: Int, end: Int):
    """Source bytes [start, end) as text, joined to the text before if it
    ends where this starts."""
    if end <= start:
        return
    var last = _last_child(t, parent)
    if last >= 0 and t.nodes[last].kind == N_TEXT and t.nodes[last].end == start:
        t.nodes[last].end = end
        return
    t.nodes.append(HNode(N_TEXT, start, end))
    _add_child(t, parent, len(t.nodes) - 1)


def _expr_end(t: Tree, start: Int, close: StringSpan) -> Int:
    """Where `close` ends an expression starting at `start` (quotes
    skipped), or -1."""
    var i = start
    var quote = 0
    while i < len(t.source):
        var c = t.at(i)
        if quote != 0:
            if c == 92:
                i += 2
                continue
            if c == quote:
                quote = 0
        elif c == 39 or c == 34:
            quote = c
        elif _starts(t, i, close):
            return i
        i += 1
    return -1


def _directive(mut t: Tree, el: Int, name: String, vstart: Int, vend: Int, attr_start: Int) raises:
    """A `v-` attribute on element `el`."""
    if name == "v-if":
        var e = parse_expr(t, vstart, vend)
        t.nodes[el].if_expr = e
    elif name == "v-else-if":
        var e = parse_expr(t, vstart, vend)
        t.nodes[el].elseif_expr = e
    elif name == "v-else":
        t.nodes[el].is_else = True
    elif name == "v-html":
        var e = parse_expr(t, vstart, vend)
        t.nodes[el].html_expr = e
    elif name == "v-text":
        var e = parse_expr(t, vstart, vend)
        t.nodes[el].text_expr = e
    elif name == "v-for":
        var lx = _Lexer(vstart, vend)
        var paren = _eat(t, lx, "(")
        var item = _ident(t, lx)
        if item.byte_length() == 0:
            t.fail(lx.pos, "v-for wants `item in list` (or `(item, index) in list`)")
        var index = String()
        if paren:
            if _eat(t, lx, ","):
                index = _ident(t, lx)
                if index.byte_length() == 0:
                    t.fail(lx.pos, "expected the index's name")
            if not _eat(t, lx, ")"):
                t.fail(lx.pos, "expected )")
        var word = _ident(t, lx)
        if word != "in" and word != "of":
            t.fail(lx.pos, "v-for wants `in` (or `of`) after its names")
        var e = parse_expr(t, lx.pos, vend)
        t.nodes[el].for_item = item^
        t.nodes[el].for_index = index^
        t.nodes[el].for_expr = e
    else:
        t.fail(attr_start, String("`", name, "` isn't supported in server-rendered templates"))


def _scan_raw(t: Tree, start: Int, name: String, nested: Bool) -> Int:
    """Where `</name` closes raw content from `start` (same-name elements
    inside counted when `nested`), or -1."""
    var depth = 0
    var i = start
    var open = String("<", name)
    var close = String("</", name)
    while i < len(t.source):
        if t.at(i) == 60:
            if _starts_ci(t, i, close) and not _is_ident(t.at(i + close.byte_length())) and t.at(i + close.byte_length()) != 45:
                if depth == 0:
                    return i
                depth -= 1
            elif nested and _starts_ci(t, i, open) and not _is_ident(t.at(i + open.byte_length())) and t.at(i + open.byte_length()) != 45:
                depth += 1
        i += 1
    return -1


def _close_tag_end(mut t: Tree, start: Int) raises -> Int:
    """The end of the close tag at `start` (`</name ... >`)."""
    var i = start
    while i < len(t.source) and t.at(i) != 62:
        i += 1
    if i >= len(t.source):
        t.fail(start, "a close tag that doesn't end")
    return i + 1


def _open_tag(mut t: Tree, start: Int, parent: Int, mut stack: List[Int]) raises -> Int:
    """An element's open tag at `start` (`<` then a letter): returns where
    parsing goes on."""
    var i = start + 1
    while i < len(t.source) and (_is_ident(t.at(i)) or t.at(i) == 45 or t.at(i) == 58 or t.at(i) == 46):
        i += 1
    var el = len(t.nodes)
    t.nodes.append(HNode(N_ELEM, start, i))
    t.nodes[el].name = _lower(t.text(start + 1, i))
    t.nodes[el].name_end = i
    var pre = False
    var self_closing = False
    while True:
        var ws = i
        while i < len(t.source) and _is_space(t.at(i)):
            i += 1
        if i >= len(t.source):
            t.fail(start, String("<", t.nodes[el].name, "> isn't closed"))
        var c = t.at(i)
        if c == 62:  # >
            t.nodes[el].tag_end = ws
            i += 1
            break
        if c == 47 and t.at(i + 1) == 62:  # />
            t.nodes[el].tag_end = ws
            self_closing = True
            i += 2
            break
        var nstart = i
        while i < len(t.source) and not _is_space(t.at(i)) and t.at(i) != 61 and t.at(i) != 62 and not (t.at(i) == 47 and t.at(i + 1) == 62):
            i += 1
        var name = t.text(nstart, i)
        if name.byte_length() == 0:
            t.fail(i, "an attribute without a name")
        var vstart = -1
        var vend = -1
        var j = i
        while j < len(t.source) and _is_space(t.at(j)):
            j += 1
        if t.at(j) == 61:  # =
            j += 1
            while j < len(t.source) and _is_space(t.at(j)):
                j += 1
            var q = t.at(j)
            if q == 34 or q == 39:
                vstart = j + 1
                var k = vstart
                while k < len(t.source) and t.at(k) != q:
                    k += 1
                if k >= len(t.source):
                    t.fail(j, "an attribute value that isn't closed")
                vend = k
                i = k + 1
            else:
                vstart = j
                var k = j
                while k < len(t.source) and not _is_space(t.at(k)) and t.at(k) != 62:
                    k += 1
                vend = k
                i = k
        if name.startswith("v-bind:") or name.startswith(":"):
            var bare = String(name[byte = 7 if name.startswith("v-bind:") else 1 :])
            if vstart < 0 or bare.byte_length() == 0:
                t.fail(nstart, String("`", name, "` wants an expression"))
            var e = parse_expr(t, vstart, vend)
            t.nodes[el].attrs.append(Attr(A_BIND, ws, i, bare^, e))
        elif name.startswith("@") or name.startswith("v-on:"):
            t.nodes[el].attrs.append(Attr(A_DROP, ws, i, String(), -1))
        elif name == "v-pre":
            pre = True
            t.nodes[el].attrs.append(Attr(A_DROP, ws, i, String(), -1))
        elif name.startswith("v-"):
            if vstart < 0 and name != "v-else":
                t.fail(nstart, String("`", name, "` wants a value"))
            _directive(t, el, name, vstart, vend, nstart)
        else:
            t.nodes[el].attrs.append(Attr(A_STATIC, ws, i, String(), -1))
    t.nodes[el].open_end = i
    var nm = t.nodes[el].name.copy()
    var void = False
    for v in materialize[_VOID]():
        if nm == v:
            void = True
    _add_child(t, parent, el)
    if void or self_closing:
        return i
    var raw = nm == "script" or nm == "style"
    if raw or pre:
        var close = _scan_raw(t, i, nm, pre)
        if close < 0:
            t.fail(start, String("<", nm, "> isn't closed"))
        if close > i:
            t.nodes.append(HNode(N_TEXT, i, close))
            t.nodes[el].children.append(len(t.nodes) - 1)
        t.nodes[el].close_start = close
        var end = _close_tag_end(t, close)
        t.nodes[el].close_end = end
        t.nodes[el].end = end
        return end
    stack.append(el)
    return i


def parse_tree(source: StringSpan, name: StringSpan) raises -> Tree:
    var t = Tree(source, name)
    var stack = List[Int]()
    var i = 0
    var n = len(t.source)
    var text_start = 0
    while i < n:
        var parent = stack[len(stack) - 1] if len(stack) > 0 else -1
        var c = t.at(i)
        if c == 123 and t.at(i + 1) == 123:  # {{
            _text(t, parent, text_start, i)
            var end = _expr_end(t, i + 2, "}}")
            if end < 0:
                t.fail(i, "{{ isn't closed with }}")
            var e = parse_expr(t, i + 2, end)
            var node = HNode(N_OUT, i, end + 2)
            node.expr = e
            t.nodes.append(node^)
            _add_child(t, parent, len(t.nodes) - 1)
            i = end + 2
            text_start = i
            continue
        if c != 60:  # <
            i += 1
            continue
        if _starts(t, i, "<!--"):
            _text(t, parent, text_start, i)
            var k = i + 4
            while k < n and not _starts(t, k, "-->"):
                k += 1
            if k >= n:
                t.fail(i, "a comment that isn't closed")
            i = k + 3
            text_start = i
            continue
        if t.at(i + 1) == 47 and _is_alpha(t.at(i + 2)):  # </x
            _text(t, parent, text_start, i)
            var k = i + 2
            while k < n and (_is_ident(t.at(k)) or t.at(k) == 45 or t.at(k) == 58 or t.at(k) == 46):
                k += 1
            var cname = _lower(t.text(i + 2, k))
            if parent < 0:
                t.fail(i, String("</", cname, "> closes nothing"))
            if cname != t.nodes[parent].name:
                t.fail(i, String("</", cname, "> where <", t.nodes[parent].name, "> (", t.where(t.nodes[parent].start), ") wants closing"))
            var end = _close_tag_end(t, i)
            t.nodes[parent].close_start = i
            t.nodes[parent].close_end = end
            t.nodes[parent].end = end
            _ = stack.pop()
            i = end
            text_start = i
            continue
        if _is_alpha(t.at(i + 1)):
            _text(t, parent, text_start, i)
            i = _open_tag(t, i, parent, stack)
            text_start = i
            continue
        i += 1  # `<!DOCTYPE`, `<?`, a lone `<`: text
    var parent = stack[len(stack) - 1] if len(stack) > 0 else -1
    _text(t, parent, text_start, n)
    if len(stack) > 0:
        var open = stack[len(stack) - 1]
        t.fail(t.nodes[open].start, String("<", t.nodes[open].name, "> isn't closed"))
    return t^
