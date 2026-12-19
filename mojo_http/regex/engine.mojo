"""Regular expressions, first for `pattern=`: Pydantic's string regex semantics,
which are Rust's `regex` crate as pydantic-core 2.50.2 bundles it
(regex-syntax 0.8.11; tests/regex).

    var r = compile_regex("^[a-z0-9_-]{3,16}$")   # once, when a route is added
    if r.ok:
        _ = r.search("user_1")                    # True: a match anywhere

- **The syntax** is regex-syntax's: Unicode classes by default (`\\d`, `\\w`
  and `\\s` too), properties and scripts (`\\p{Greek}`, `\\p{gc=Lu}`), class
  set operations (`&&`, `--`, `~~`), POSIX classes, flags `imsUuxR`, the
  word boundaries (`\\b{start}` and the like) and counted repetition.
- **Refused, as Pydantic refuses them at schema build:** lookaround,
  backreferences, octal escapes, and anything that could match invalid
  UTF-8 with Unicode off (`(?-u:.)`, `(?-u:\\xFF)`). `ok` is False, `size`
  tells a size refusal from a syntax one, and `message` says why.
- **Matching is a search** (unanchored; `$` is the end of the text) in
  linear time: a Thompson NFA run as a set of states, each state at most
  once per position, the start state added at each one. No backtracking,
  no captures: the answer is match or no match, with no position or
  length, which is what lets a search drop a thread another one stands
  for (`Regex._keep_longest`).

The parser follows regex-syntax's (its `ast/parse.rs`), the translation
its `hir/translate.rs`, and property lookups its `unicode.rs`; the tables
are mojo_http/regex/unicode.mojo, generated from the same crate.
tests/regex/corpus.jsonl checks the lot against Pydantic."""

from std.collections import Dict

from .unicode import (
    AGE_DATA,
    AGE_NAMES,
    BOOL_DATA,
    BOOL_NAMES,
    GC_DATA,
    GC_NAMES,
    GCB_DATA,
    GCB_NAMES,
    PERL_DECIMAL,
    PERL_SPACE,
    PERL_WORD,
    PROPERTY_NAMES,
    PROPERTY_VALUES,
    SB_DATA,
    SB_NAMES,
    SC_DATA,
    SC_NAMES,
    SCX_DATA,
    SCX_NAMES,
    SIMPLE_FOLDS,
    WB_DATA,
    WB_NAMES,
)

comptime NEST_LIMIT = 250
"""regex-syntax's default: deeper patterns are refused (a syntax error)."""
comptime MAX_STATES = 1 << 20
"""This engine's compiled-size bound: more NFA states is a size refusal.
Pydantic's is 10 MiB of its own automaton, which counts differently
(tests/regex/limits.jsonl)."""
comptime MAX_SCALAR = 0x10FFFF


# --------------------------------------------------------------------------
# Character sets: sorted, merged inclusive ranges as [s0, e0, s1, e1, ...]
# --------------------------------------------------------------------------


def _normalize(var r: List[Int]) -> List[Int]:
    """Sort the ranges and merge the overlapping or adjacent ones."""
    var n = len(r) // 2
    if n <= 1:
        return r^
    # Insertion sort on starts is fine for the sizes built by hand; big
    # tables arrive sorted already.
    var sorted = True
    for i in range(1, n):
        if r[2 * i] < r[2 * i - 2]:
            sorted = False
            break
    if not sorted:
        var idx = List[Int]()
        for i in range(n):
            idx.append(i)
        _sort_by_start(idx, r)
        var s = List[Int]()
        for i in idx:
            s.append(r[2 * i])
            s.append(r[2 * i + 1])
        r = s^
    var out = List[Int]()
    for i in range(n):
        var a = r[2 * i]
        var b = r[2 * i + 1]
        if len(out) > 0 and a <= out[len(out) - 1] + 1:
            if b > out[len(out) - 1]:
                out[len(out) - 1] = b
        else:
            out.append(a)
            out.append(b)
    return out^


def _sort_by_start(mut idx: List[Int], r: List[Int]):
    """Merge sort of range indices by their start (stable)."""
    var n = len(idx)
    if n < 2:
        return
    var tmp = List[Int](length=n, fill=0)
    var width = 1
    while width < n:
        var lo = 0
        while lo < n:
            var mid = min(lo + width, n)
            var hi = min(lo + 2 * width, n)
            var i = lo
            var j = mid
            var k = lo
            while i < mid and j < hi:
                if r[2 * idx[j]] < r[2 * idx[i]]:
                    tmp[k] = idx[j]
                    j += 1
                else:
                    tmp[k] = idx[i]
                    i += 1
                k += 1
            while i < mid:
                tmp[k] = idx[i]
                i += 1
                k += 1
            while j < hi:
                tmp[k] = idx[j]
                j += 1
                k += 1
            lo += 2 * width
        for t in range(n):
            idx[t] = tmp[t]
        width *= 2


def _union(a: List[Int], b: List[Int]) -> List[Int]:
    var r = a.copy()
    for x in b:
        r.append(x)
    return _normalize(r^)


def _negate(a: List[Int], top: Int) -> List[Int]:
    """The complement within [0, top], skipping the surrogates when `top`
    is MAX_SCALAR (Unicode scalar values only)."""
    var out = List[Int]()
    var next = 0
    for i in range(len(a) // 2):
        if a[2 * i] > next:
            out.append(next)
            out.append(a[2 * i] - 1)
        next = a[2 * i + 1] + 1
    if next <= top:
        out.append(next)
        out.append(top)
    if top == MAX_SCALAR:
        return _minus_surrogates(out)
    return out^


def _minus_surrogates(a: List[Int]) -> List[Int]:
    var out = List[Int]()
    for i in range(len(a) // 2):
        var s = a[2 * i]
        var e = a[2 * i + 1]
        if e < 0xD800 or s > 0xDFFF:
            out.append(s)
            out.append(e)
        else:
            if s < 0xD800:
                out.append(s)
                out.append(0xD7FF)
            if e > 0xDFFF:
                out.append(0xE000)
                out.append(e)
    return out^


def _intersect(a: List[Int], b: List[Int]) -> List[Int]:
    var out = List[Int]()
    var i = 0
    var j = 0
    while i < len(a) and j < len(b):
        var s = max(a[i], b[j])
        var e = min(a[i + 1], b[j + 1])
        if s <= e:
            out.append(s)
            out.append(e)
        if a[i + 1] < b[j + 1]:
            i += 2
        else:
            j += 2
    return out^


def _contains(a: List[Int], c: Int) -> Bool:
    var lo = 0
    var hi = len(a) // 2
    while lo < hi:
        var mid = (lo + hi) // 2
        if a[2 * mid + 1] < c:
            lo = mid + 1
        elif a[2 * mid] > c:
            hi = mid
        else:
            return True
    return False


def _is_ascii(a: List[Int]) -> Bool:
    return len(a) == 0 or a[len(a) - 1] <= 0x7F


def _single(c: Int) -> List[Int]:
    return [c, c]


# --------------------------------------------------------------------------
# Unicode data (mojo_http/regex/unicode.mojo)
# --------------------------------------------------------------------------

comptime _TERM = "0123456789ABCDEFGHIJKLMNOPQRSTUV"
comptime _MORE = "abcdefghijklmnopqrstuvwxyz!#$%&*"


def _digit(b: UInt8) -> Int:
    """A data character's base-32 value, plus 32 for a continuation."""
    var c = Int(b)
    if c >= 0x30 and c <= 0x39:
        return c - 0x30
    if c >= 0x41 and c <= 0x56:
        return c - 0x41 + 10
    if c >= 0x61 and c <= 0x7A:
        return 32 + c - 0x61
    if c == 0x21:
        return 32 + 26
    if c == 0x23:
        return 32 + 27
    if c == 0x24:
        return 32 + 28
    if c == 0x25:
        return 32 + 29
    if c == 0x26:
        return 32 + 30
    return 32 + 31  # '*'


def _numbers(data: StringSpan, start: Int, end: Int) -> List[Int]:
    var b = data.as_bytes()
    var out = List[Int]()
    var n = 0
    for i in range(start, end):
        var d = _digit(b[i])
        if d >= 32:
            n = n * 32 + (d - 32)
        else:
            out.append(n * 32 + d)
            n = 0
    return out^


def _decode_ranges(data: StringSpan, start: Int, end: Int) -> List[Int]:
    var nums = _numbers(data, start, end)
    var out = List[Int]()
    var prev = -1
    for i in range(len(nums) // 2):
        var s = prev + 1 + nums[2 * i]
        var e = s + nums[2 * i + 1]
        out.append(s)
        out.append(e)
        prev = e
    return out^


def _segment(names: StringSpan, data: StringSpan, name: StringSpan) -> List[Int]:
    """The ranges for `name` in a family (its names comma-separated, its
    data `|`-separated in the same order), or [-1] if there is none."""
    var nb = names.as_bytes()
    var want = name.as_bytes()
    var index = 0
    var start = 0
    var found = -1
    for i in range(len(nb) + 1):
        if i == len(nb) or nb[i] == 0x2C:
            if i - start == len(want):
                var same = True
                for k in range(len(want)):
                    if nb[start + k] != want[k]:
                        same = False
                        break
                if same:
                    found = index
                    break
            index += 1
            start = i + 1
    if found < 0:
        return [-1]
    var db = data.as_bytes()
    var seg = 0
    var s = 0
    for i in range(len(db) + 1):
        if i == len(db) or db[i] == 0x7C:
            if seg == found:
                return _decode_ranges(data, s, i)
            seg += 1
            s = i + 1
    return [-1]


def _perl_word() -> List[Int]:
    return _decode_ranges(PERL_WORD, 0, PERL_WORD.byte_length())


def _perl_space() -> List[Int]:
    return _decode_ranges(PERL_SPACE, 0, PERL_SPACE.byte_length())


def _perl_digit() -> List[Int]:
    return _decode_ranges(PERL_DECIMAL, 0, PERL_DECIMAL.byte_length())


def _lookup(table: StringSpan, key: StringSpan) -> String:
    """`key`'s value in "k=v,k=v" (normalized keys), or ""."""
    var b = table.as_bytes()
    var want = key.as_bytes()
    var i = 0
    while i < len(b):
        var eq = i
        while eq < len(b) and b[eq] != 0x3D:
            eq += 1
        var end = eq
        while end < len(b) and b[end] != 0x2C:
            end += 1
        if eq - i == len(want):
            var same = True
            for k in range(len(want)):
                if b[i + k] != want[k]:
                    same = False
                    break
            if same:
                return String(table[byte = eq + 1 : end])
        i = end + 1
    return String()


def _values_of(prop: StringSpan) -> String:
    """A canonical property's value aliases ("k=v,..."), or ""."""
    var b = PROPERTY_VALUES.as_bytes()
    var want = prop.as_bytes()
    var i = 0
    while i < len(b):
        var colon = i
        while colon < len(b) and b[colon] != 0x3A:
            colon += 1
        var end = colon
        while end < len(b) and b[end] != 0x3B:
            end += 1
        if colon - i == len(want):
            var same = True
            for k in range(len(want)):
                if b[i + k] != want[k]:
                    same = False
                    break
            if same:
                return String(PROPERTY_VALUES[byte = colon + 1 : end])
        i = end + 1
    return String()


def _normalize_name(x: StringSpan) -> String:
    """UAX44-LM3, as regex-syntax does it: an "is" prefix dropped, spaces,
    underscores and hyphens dropped, ASCII lower-cased, non-ASCII dropped
    (with its special case for "isc")."""
    var b = x.as_bytes()
    var start = 0
    var starts_with_is = False
    if len(b) >= 2:
        starts_with_is = (b[0] == 0x69 or b[0] == 0x49) and (b[1] == 0x73 or b[1] == 0x53)
        if starts_with_is:
            start = 2
    var out = String()
    for i in range(start, len(b)):
        var c = b[i]
        if c == 0x20 or c == 0x5F or c == 0x2D:
            continue
        if c >= 0x41 and c <= 0x5A:
            out += chr(Int(c) + 32)
        elif c <= 0x7F:
            out += chr(Int(c))
    if starts_with_is and out == "c":
        return String("isc")
    return out^


comptime _GROUPS = "Cased_Letter=Uppercase_Letter Lowercase_Letter Titlecase_Letter;Letter=Uppercase_Letter Lowercase_Letter Titlecase_Letter Modifier_Letter Other_Letter;Mark=Nonspacing_Mark Spacing_Mark Enclosing_Mark;Number=Decimal_Number Letter_Number Other_Number;Punctuation=Connector_Punctuation Dash_Punctuation Open_Punctuation Close_Punctuation Initial_Punctuation Final_Punctuation Other_Punctuation;Symbol=Math_Symbol Currency_Symbol Modifier_Symbol Other_Symbol;Separator=Space_Separator Line_Separator Paragraph_Separator;Other=Control Format Surrogate Private_Use Unassigned"
"""The grouped general categories, as unions of the leaves the tables keep
(the generator checks these against the crate's)."""


def _gencat(name: StringSpan) -> List[Int]:
    """A canonical general category's set, or [-1]."""
    if name == "ASCII":
        return [0, 0x7F]
    if name == "Any":
        return _minus_surrogates([0, MAX_SCALAR])
    if name == "Assigned":
        return _negate(_gencat("Unassigned"), MAX_SCALAR)
    if name == "Decimal_Number":
        return _perl_digit()
    var g = _group_leaves(name)
    if len(g) > 0:
        var acc = List[Int]()
        for leaf in g:
            if leaf == "Surrogate":
                acc = _union(acc, [0xD800, 0xDFFF])
            else:
                var r = _segment(GC_NAMES, GC_DATA, leaf)
                if len(r) == 1:
                    continue
                acc = _union(acc, r)
        return acc^
    return _segment(GC_NAMES, GC_DATA, name)


def _group_leaves(name: StringSpan) -> List[String]:
    var out = List[String]()
    var b = _GROUPS.as_bytes()
    var i = 0
    while i < len(b):
        var eq = i
        while b[eq] != 0x3D:
            eq += 1
        var end = eq
        while end < len(b) and b[end] != 0x3B:
            end += 1
        if String(_GROUPS[byte = i:eq]) == name:
            var s = eq + 1
            for k in range(eq + 1, end + 1):
                if k == end or b[k] == 0x20:
                    out.append(String(_GROUPS[byte = s:k]))
                    s = k + 1
            return out^
        i = end + 1
    return out^


comptime _AGES = "V1_1,V2_0,V2_1,V3_0,V3_1,V3_2,V4_0,V4_1,V5_0,V5_1,V5_2,V6_0,V6_1,V6_2,V6_3,V7_0,V8_0,V9_0,V10_0,V11_0,V12_0,V12_1,V13_0,V14_0,V15_0,V15_1,V16_0"


def _ages(canonical: StringSpan) -> List[Int]:
    """Every character assigned by the given version (cumulative), or [-1]."""
    var acc = List[Int]()
    var b = _AGES.as_bytes()
    var s = 0
    for i in range(len(b) + 1):
        if i == len(b) or b[i] == 0x2C:
            var v = String(_AGES[byte = s:i])
            acc = _union(acc, _segment(AGE_NAMES, AGE_DATA, v))
            if v == canonical:
                return acc^
            s = i + 1
    return [-1]


def _bool_property(canonical: StringSpan) -> List[Int]:
    if canonical == "Decimal_Number":
        return _perl_digit()
    if canonical == "White_Space":
        return _perl_space()
    return _segment(BOOL_NAMES, BOOL_DATA, canonical)


def unicode_class(one_letter: Bool, name: StringSpan, value: StringSpan, by_value: Bool) -> Tuple[List[Int], String]:
    """regex-syntax's `unicode::class`: a property query's set and "", or
    an empty set and why not."""
    if not by_value:
        var norm = _normalize_name(name)
        if norm != "cf" and norm != "sc" and norm != "lc":
            var canon = _lookup(PROPERTY_NAMES, norm)
            if canon.byte_length() > 0:
                var r = _bool_property(canon)
                if len(r) == 1:
                    return (List[Int](), String("Unicode property not found"))
                return (r^, String())
        var gc = _canonical_gencat(norm)
        if gc.byte_length() > 0:
            var r = _gencat(gc)
            if len(r) == 1:
                return (List[Int](), String("Unicode property value not found"))
            return (r^, String())
        var sc = _lookup(_values_of("Script"), norm)
        if sc.byte_length() > 0:
            var r = _segment(SC_NAMES, SC_DATA, sc)
            if len(r) == 1:
                return (List[Int](), String("Unicode property value not found"))
            return (r^, String())
        return (List[Int](), String("Unicode property not found"))
    var pname = _normalize_name(name)
    var pvalue = _normalize_name(value)
    var canon = _lookup(PROPERTY_NAMES, pname)
    if canon.byte_length() == 0:
        return (List[Int](), String("Unicode property not found"))
    var r: List[Int]
    if canon == "General_Category":
        var gc = _canonical_gencat(pvalue)
        if gc.byte_length() == 0:
            return (List[Int](), String("Unicode property value not found"))
        r = _gencat(gc)
    elif canon == "Script":
        var sc = _lookup(_values_of("Script"), pvalue)
        if sc.byte_length() == 0:
            return (List[Int](), String("Unicode property value not found"))
        r = _segment(SC_NAMES, SC_DATA, sc)
    else:
        var vals = _values_of(canon)
        if vals.byte_length() == 0:
            return (List[Int](), String("Unicode property value not found"))
        var v = _lookup(vals, pvalue)
        if v.byte_length() == 0:
            return (List[Int](), String("Unicode property value not found"))
        if canon == "Age":
            r = _ages(v)
        elif canon == "Script_Extensions":
            r = _segment(SCX_NAMES, SCX_DATA, v)
        elif canon == "Grapheme_Cluster_Break":
            r = _segment(GCB_NAMES, GCB_DATA, v)
        elif canon == "Sentence_Break":
            r = _segment(SB_NAMES, SB_DATA, v)
        elif canon == "Word_Break":
            r = _segment(WB_NAMES, WB_DATA, v)
        else:
            return (List[Int](), String("Unicode property not found"))
    if len(r) == 1:
        return (List[Int](), String("Unicode property value not found"))
    return (r^, String())


def _canonical_gencat(norm: StringSpan) -> String:
    if norm == "any":
        return String("Any")
    if norm == "assigned":
        return String("Assigned")
    if norm == "ascii":
        return String("ASCII")
    return _lookup(_values_of("General_Category"), norm)


struct _Folds(Movable):
    """Simple case folding: each character with folds, sorted, and its
    folds (`starts[i]` into `targets`)."""

    var chars: List[Int]
    var starts: List[Int]
    var targets: List[Int]

    def __init__(out self):
        var nums = _numbers(SIMPLE_FOLDS, 0, SIMPLE_FOLDS.byte_length())
        self.chars = List[Int]()
        self.starts = List[Int]()
        self.targets = List[Int]()
        var i = 0
        var prev = -1
        while i < len(nums):
            var c = prev + 1 + nums[i]
            var n = nums[i + 1]
            self.chars.append(c)
            self.starts.append(len(self.targets))
            for k in range(n):
                var z = nums[i + 2 + k]
                var off = z // 2 if z % 2 == 0 else -(z + 1) // 2
                self.targets.append(c + off)
            self.starts.append(len(self.targets))
            i += 2 + n
            prev = c
        # starts holds (begin, end) pairs

    def has(self, c: Int) -> Bool:
        return self._find(c) >= 0

    def _find(self, c: Int) -> Int:
        var lo = 0
        var hi = len(self.chars)
        while lo < hi:
            var mid = (lo + hi) // 2
            if self.chars[mid] < c:
                lo = mid + 1
            else:
                hi = mid
        return lo if lo < len(self.chars) and self.chars[lo] == c else -1

    def fold(self, a: List[Int]) -> List[Int]:
        """`a` with every simple case fold of its characters added."""
        var out = a.copy()
        for r in range(len(a) // 2):
            var s = a[2 * r]
            var e = a[2 * r + 1]
            var lo = 0
            var hi = len(self.chars)
            while lo < hi:
                var mid = (lo + hi) // 2
                if self.chars[mid] < s:
                    lo = mid + 1
                else:
                    hi = mid
            var k = lo
            while k < len(self.chars) and self.chars[k] <= e:
                for t in range(self.starts[2 * k], self.starts[2 * k + 1]):
                    out.append(self.targets[t])
                    out.append(self.targets[t])
                k += 1
        return _normalize(out^)


def _ascii_fold(a: List[Int]) -> List[Int]:
    """Byte-class case folding: ASCII letters only."""
    var out = a.copy()
    for lo in [0x41, 0x61]:
        var x = _intersect(a, [lo, lo + 25])
        for i in range(len(x)):
            out.append(x[i] + (32 if lo == 0x41 else -32))
    return _normalize(out^)


# --------------------------------------------------------------------------
# The AST (an arena), as regex-syntax's
# --------------------------------------------------------------------------

comptime _A_EMPTY = 0
comptime _A_FLAGS = 1
comptime _A_LITERAL = 2
comptime _A_DOT = 3
comptime _A_ASSERT = 4
comptime _A_UNICODE = 5
comptime _A_PERL = 6
comptime _A_CLASS = 7
comptime _A_REPEAT = 8
comptime _A_GROUP = 9
comptime _A_ALT = 10
comptime _A_CONCAT = 11

# Class set nodes
comptime _S_EMPTY = 0
comptime _S_LITERAL = 1
comptime _S_RANGE = 2
comptime _S_ASCII = 3
comptime _S_UNICODE = 4
comptime _S_PERL = 5
comptime _S_BRACKETED = 6
comptime _S_UNION = 7
comptime _S_BINOP = 8

# Literal kinds: only `\xNN` (fixed, two digits) can be a byte.
comptime _LIT_PLAIN = 0
comptime _LIT_HEX_X = 1

# Assertions
comptime _AS_START_LINE = 0
comptime _AS_END_LINE = 1
comptime _AS_START_TEXT = 2
comptime _AS_END_TEXT = 3
comptime _AS_WORD = 4
comptime _AS_NOT_WORD = 5
comptime _AS_WORD_START = 6
comptime _AS_WORD_END = 7
comptime _AS_WORD_START_HALF = 8
comptime _AS_WORD_END_HALF = 9

# Perl classes
comptime _P_DIGIT = 0
comptime _P_SPACE = 1
comptime _P_WORD = 2

# Flags, as bits
comptime _F_I = 1
comptime _F_M = 2
comptime _F_S = 4
comptime _F_U_GREED = 8
comptime _F_UNICODE = 16
comptime _F_CRLF = 32
comptime _F_X = 64


@fieldwise_init
struct _Node(Copyable, Movable):
    var kind: Int
    var a: Int
    """LITERAL: the character; ASSERT: its kind; PERL: its kind; CLASS: the
    set's root; REPEAT: min; GROUP: 1 if capturing; FLAGS, GROUP: flags on."""
    var b: Int
    """LITERAL: its kind; REPEAT: max (-1 for none); FLAGS, GROUP: flags off."""
    var negated: Bool
    var kids: List[Int]
    var name: String
    var value: String
    var by_value: Bool
    var one_letter: Bool


def _node(kind: Int, a: Int = 0, b: Int = 0, negated: Bool = False) -> _Node:
    return _Node(kind, a, b, negated, List[Int](), String(), String(), False, False)


@fieldwise_init
struct _GroupState(Copyable, Movable):
    var is_alt: Bool
    var concat: List[Int]
    var group: Int
    var ignore_ws: Bool
    var alts: List[Int]


@fieldwise_init
struct _ClassState(Copyable, Movable):
    var is_open: Bool
    var members: List[Int]
    """OPEN: the parent's union so far."""
    var set: Int
    """OPEN: the bracketed set node."""
    var op: Int
    var lhs: Int


struct _Parser(Movable):
    var cps: List[Int]
    var pos: Int
    var ignore_ws: Bool
    var nodes: List[_Node]
    var sets: List[_Node]
    var groups: List[_GroupState]
    var classes: List[_ClassState]
    var names: List[String]
    var error: String

    def __init__(out self, pattern: StringSpan):
        self.cps = _codepoints(pattern)
        self.pos = 0
        self.ignore_ws = False
        self.nodes = List[_Node]()
        self.sets = List[_Node]()
        self.groups = List[_GroupState]()
        self.classes = List[_ClassState]()
        self.names = List[String]()
        self.error = String()

    # ---- navigation

    def eof(self) -> Bool:
        return self.pos >= len(self.cps)

    def char(self) -> Int:
        return self.cps[self.pos] if self.pos < len(self.cps) else -1

    def bump(mut self) -> Bool:
        if self.eof():
            return False
        self.pos += 1
        return not self.eof()

    def bump_if(mut self, prefix: StringSpan) -> Bool:
        var p = _codepoints(prefix)
        if self.pos + len(p) > len(self.cps):
            return False
        for i in range(len(p)):
            if self.cps[self.pos + i] != p[i]:
                return False
        self.pos += len(p)
        return True

    def bump_space(mut self):
        if not self.ignore_ws:
            return
        while not self.eof():
            var c = self.char()
            if _is_whitespace(c):
                self.pos += 1
            elif c == 0x23:
                self.pos += 1
                while not self.eof():
                    var d = self.char()
                    self.pos += 1
                    if d == 0x0A:
                        break
            else:
                break

    def bump_and_bump_space(mut self) -> Bool:
        if not self.bump():
            return False
        self.bump_space()
        return not self.eof()

    def peek(self) -> Int:
        return self.cps[self.pos + 1] if self.pos + 1 < len(self.cps) else -1

    def peek_space(self) -> Int:
        if not self.ignore_ws:
            return self.peek()
        if self.eof():
            return -1
        var i = self.pos + 1
        var in_comment = False
        while i < len(self.cps):
            var c = self.cps[i]
            if _is_whitespace(c):
                i += 1
                continue
            if not in_comment and c == 0x23:
                in_comment = True
            elif in_comment and c == 0x0A:
                in_comment = False
            elif not in_comment:
                return c
            i += 1
        return -1

    def fail(mut self, why: StringSpan) -> Bool:
        if self.error.byte_length() == 0:
            self.error = String(why)
        return False

    # ---- building

    def add(mut self, var n: _Node) -> Int:
        self.nodes.append(n^)
        return len(self.nodes) - 1

    def add_set(mut self, var n: _Node) -> Int:
        self.sets.append(n^)
        return len(self.sets) - 1

    def concat_ast(mut self, var items: List[Int]) -> Int:
        if len(items) == 0:
            return self.add(_node(_A_EMPTY))
        if len(items) == 1:
            return items[0]
        var n = _node(_A_CONCAT)
        n.kids = items^
        return self.add(n^)

    def union_item(mut self, var items: List[Int]) -> Int:
        if len(items) == 0:
            return self.add_set(_node(_S_EMPTY))
        if len(items) == 1:
            return items[0]
        var n = _node(_S_UNION)
        n.kids = items^
        return self.add_set(n^)

    # ---- the top level

    def parse(mut self) -> Int:
        """The root node, or -1 with `error` set."""
        var concat = List[Int]()
        while True:
            self.bump_space()
            if self.eof():
                break
            var c = self.char()
            var ok: Bool
            if c == 0x28:
                ok = self.push_group(concat)
            elif c == 0x29:
                ok = self.pop_group(concat)
            elif c == 0x7C:
                ok = self.push_alternate(concat)
            elif c == 0x5B:
                var cls = self.parse_set_class()
                ok = cls >= 0
                if ok:
                    concat.append(cls)
            elif c == 0x3F or c == 0x2A or c == 0x2B:
                ok = self.parse_uncounted(concat, c)
            elif c == 0x7B:
                ok = self.parse_counted(concat)
            else:
                var p = self.parse_primitive()
                ok = p >= 0
                if ok:
                    concat.append(p)
            if not ok:
                return -1
        return self.pop_group_end(concat^)

    def push_alternate(mut self, mut concat: List[Int]) -> Bool:
        var branch = self.concat_ast(concat.copy())
        concat = List[Int]()
        if len(self.groups) > 0 and self.groups[len(self.groups) - 1].is_alt:
            self.groups[len(self.groups) - 1].alts.append(branch)
        else:
            self.groups.append(_GroupState(True, List[Int](), -1, False, [branch]))
        self.pos += 1
        return True

    def push_group(mut self, mut concat: List[Int]) -> Bool:
        var flags_on = 0
        var flags_off = 0
        var kind = self.parse_group(flags_on, flags_off)
        if kind < 0:
            return False
        if kind == 2:  # flags only: (?i)
            if (flags_on & _F_X) != 0:
                self.ignore_ws = True
            elif (flags_off & _F_X) != 0:
                self.ignore_ws = False
            concat.append(self.add(_node(_A_FLAGS, flags_on, flags_off)))
            return True
        var g = self.add(_node(_A_GROUP, flags_on, flags_off))
        var old = self.ignore_ws
        var new = old
        if (flags_on & _F_X) != 0:
            new = True
        elif (flags_off & _F_X) != 0:
            new = False
        self.groups.append(_GroupState(False, concat.copy(), g, old, List[Int]()))
        concat = List[Int]()
        self.ignore_ws = new
        return True

    def pop_group(mut self, mut concat: List[Int]) -> Bool:
        if len(self.groups) == 0:
            return self.fail("unopened group")
        var top = self.groups.pop()
        var alt = List[Int]()
        var had_alt = False
        if top.is_alt:
            had_alt = True
            alt = top.alts.copy()
            if len(self.groups) == 0 or self.groups[len(self.groups) - 1].is_alt:
                return self.fail("unopened group")
            top = self.groups.pop()
        self.ignore_ws = top.ignore_ws
        self.pos += 1
        var body = self.concat_ast(concat.copy())
        if had_alt:
            alt.append(body)
            var a = _node(_A_ALT)
            a.kids = alt^
            body = self.add(a^)
        self.nodes[top.group].kids = [body]
        concat = top.concat.copy()
        concat.append(top.group)
        return True

    def pop_group_end(mut self, var concat: List[Int]) -> Int:
        var body = self.concat_ast(concat^)
        if len(self.groups) == 0:
            return body
        var top = self.groups.pop()
        if not top.is_alt:
            _ = self.fail("unclosed group")
            return -1
        var alts = top.alts.copy()
        alts.append(body)
        var a = _node(_A_ALT)
        a.kids = alts^
        var r = self.add(a^)
        if len(self.groups) > 0:
            _ = self.fail("unclosed group")
            return -1
        return r

    # ---- repetition

    def parse_uncounted(mut self, mut concat: List[Int], op: Int) -> Bool:
        if len(concat) == 0:
            return self.fail("repetition operator missing expression")
        var last = concat.pop()
        var k = self.nodes[last].kind
        if k == _A_EMPTY or k == _A_FLAGS:
            return self.fail("repetition operator missing expression")
        var greedy = True
        if self.bump() and self.char() == 0x3F:
            greedy = False
            self.pos += 1
        var lo = 1 if op == 0x2B else 0
        var hi = 1 if op == 0x3F else -1
        var r = _node(_A_REPEAT, lo, hi, not greedy)
        r.kids = [last]
        concat.append(self.add(r^))
        return True

    def parse_decimal(mut self, mut value: Int) -> Int:
        """0 (value set), 1 (no digits), 2 (too large)."""
        while not self.eof() and _is_whitespace(self.char()):
            self.pos += 1
        var digits = 0
        var n = 0
        var big = False
        while not self.eof() and self.char() >= 0x30 and self.char() <= 0x39:
            n = n * 10 + (self.char() - 0x30)
            if n > 0xFFFFFFFF:
                big = True
                n = 0
            digits += 1
            _ = self.bump_and_bump_space()
        while not self.eof() and _is_whitespace(self.char()):
            _ = self.bump_and_bump_space()
        if digits == 0:
            return 1
        if big:
            return 2
        value = n
        return 0

    def parse_counted(mut self, mut concat: List[Int]) -> Bool:
        if len(concat) == 0:
            return self.fail("repetition operator missing expression")
        var last = concat.pop()
        var k = self.nodes[last].kind
        if k == _A_EMPTY or k == _A_FLAGS:
            return self.fail("repetition operator missing expression")
        if not self.bump_and_bump_space():
            return self.fail("unclosed counted repetition")
        var lo = 0
        var start = self.parse_decimal(lo)
        if self.eof():
            return self.fail("unclosed counted repetition")
        var hi = lo
        if self.char() == 0x2C:
            if not self.bump_and_bump_space():
                return self.fail("unclosed counted repetition")
            if self.char() != 0x7D:
                if start != 0:
                    return self.fail("invalid repetition count")
                var e = self.parse_decimal(hi)
                if e != 0:
                    return self.fail("invalid repetition count")
            else:
                if start != 0:
                    return self.fail("invalid repetition count")
                hi = -1
        elif start != 0:
            return self.fail("invalid repetition count")
        if self.eof() or self.char() != 0x7D:
            return self.fail("unclosed counted repetition")
        var greedy = True
        if self.bump_and_bump_space() and self.char() == 0x3F:
            greedy = False
            self.pos += 1
        if hi >= 0 and lo > hi:
            return self.fail("invalid repetition range")
        var r = _node(_A_REPEAT, lo, hi, not greedy)
        r.kids = [last]
        concat.append(self.add(r^))
        return True

    # ---- groups and flags

    def parse_group(mut self, mut on: Int, mut off: Int) -> Int:
        """0: a capturing or non-capturing group (flags in on/off); 1: a
        capturing one; 2: flags only; -1: an error."""
        self.pos += 1  # (
        self.bump_space()
        if self.bump_if("?=") or self.bump_if("?!") or self.bump_if("?<=") or self.bump_if("?<!"):
            _ = self.fail("look-around is not supported")
            return -1
        if self.bump_if("?P<") or self.bump_if("?<"):
            if not self.parse_capture_name():
                return -1
            return 1
        if self.bump_if("?"):
            if self.eof():
                _ = self.fail("unclosed group")
                return -1
            var count = 0
            if not self.parse_flags(on, off, count):
                return -1
            var end = self.char()
            self.pos += 1
            if end == 0x29:
                if count == 0:
                    _ = self.fail("repetition operator missing expression")
                    return -1
                return 2
            return 0
        return 1

    def parse_capture_name(mut self) -> Bool:
        if self.eof():
            return self.fail("unexpected end of group name")
        var start = self.pos
        while True:
            if self.char() == 0x3E:
                break
            if not _is_capture_char(self.char(), self.pos == start):
                return self.fail("invalid group name")
            if not self.bump():
                break
        var end = self.pos
        if self.eof():
            return self.fail("unexpected end of group name")
        self.pos += 1
        if end == start:
            return self.fail("empty group name")
        var name = String()
        for i in range(start, end):
            name += chr(self.cps[i])
        for n in self.names:
            if n == name:
                return self.fail("duplicate group name")
        self.names.append(name^)
        return True

    def parse_flags(mut self, mut on: Int, mut off: Int, mut count: Int) -> Bool:
        var seen = 0
        var negation_seen = False
        var last_was_negation = False
        var enable = True
        while self.char() != 0x3A and self.char() != 0x29:
            var c = self.char()
            if c == 0x2D:
                if negation_seen:
                    return self.fail("repeated flag negation")
                negation_seen = True
                last_was_negation = True
                enable = False
                count += 1
            else:
                last_was_negation = False
                var f = _flag_bit(c)
                if f == 0:
                    return self.fail("unrecognized flag")
                if (seen & f) != 0:
                    return self.fail("duplicate flag")
                seen |= f
                count += 1
                if enable:
                    on |= f
                else:
                    off |= f
            if not self.bump():
                return self.fail("unexpected end of flags")
        if last_was_negation:
            return self.fail("dangling flag negation")
        return True

    # ---- primitives

    def parse_primitive(mut self) -> Int:
        var c = self.char()
        if c == 0x5C:
            return self.parse_escape(False)
        self.pos += 1
        if c == 0x2E:
            return self.add(_node(_A_DOT))
        if c == 0x5E:
            return self.add(_node(_A_ASSERT, _AS_START_LINE))
        if c == 0x24:
            return self.add(_node(_A_ASSERT, _AS_END_LINE))
        return self.add(_node(_A_LITERAL, c, _LIT_PLAIN))

    def parse_escape(mut self, in_class: Bool) -> Int:
        """A node (in `nodes`), or -1."""
        if not self.bump():
            _ = self.fail("incomplete escape sequence")
            return -1
        var c = self.char()
        if c >= 0x30 and c <= 0x39:
            _ = self.fail("backreferences are not supported")
            return -1
        if c == 0x78 or c == 0x75 or c == 0x55:
            return self.parse_hex()
        if c == 0x70 or c == 0x50:
            return self.parse_unicode_class()
        if c == 0x64 or c == 0x73 or c == 0x77 or c == 0x44 or c == 0x53 or c == 0x57:
            self.pos += 1
            var kind = _P_DIGIT if (c == 0x64 or c == 0x44) else (_P_SPACE if (c == 0x73 or c == 0x53) else _P_WORD)
            return self.add(_node(_A_PERL, kind, 0, c < 0x60))
        self.pos += 1
        if _is_escapeable(c):
            return self.add(_node(_A_LITERAL, c, _LIT_PLAIN))
        if c == 0x61:
            return self.add(_node(_A_LITERAL, 0x07, _LIT_PLAIN))
        if c == 0x66:
            return self.add(_node(_A_LITERAL, 0x0C, _LIT_PLAIN))
        if c == 0x74:
            return self.add(_node(_A_LITERAL, 0x09, _LIT_PLAIN))
        if c == 0x6E:
            return self.add(_node(_A_LITERAL, 0x0A, _LIT_PLAIN))
        if c == 0x72:
            return self.add(_node(_A_LITERAL, 0x0D, _LIT_PLAIN))
        if c == 0x76:
            return self.add(_node(_A_LITERAL, 0x0B, _LIT_PLAIN))
        if c == 0x41:
            return self.add(_node(_A_ASSERT, _AS_START_TEXT))
        if c == 0x7A:
            return self.add(_node(_A_ASSERT, _AS_END_TEXT))
        if c == 0x62:
            var kind = _AS_WORD
            if not self.eof() and self.char() == 0x7B:
                var special = self.maybe_special_word_boundary()
                if special == -2:
                    return -1
                if special >= 0:
                    kind = special
            return self.add(_node(_A_ASSERT, kind))
        if c == 0x42:
            return self.add(_node(_A_ASSERT, _AS_NOT_WORD))
        if c == 0x3C:
            return self.add(_node(_A_ASSERT, _AS_WORD_START))
        if c == 0x3E:
            return self.add(_node(_A_ASSERT, _AS_WORD_END))
        _ = self.fail("unrecognized escape sequence")
        return -1

    def maybe_special_word_boundary(mut self) -> Int:
        """After `\\b` at `{`: a special boundary's kind, -1 if this isn't
        one (a repetition follows), or -2 on an error."""
        var start = self.pos
        if not self.bump_and_bump_space():
            _ = self.fail("unexpected end of special word boundary or repetition")
            return -2
        if not _is_word_boundary_char(self.char()):
            self.pos = start
            return -1
        var word = String()
        while not self.eof() and _is_word_boundary_char(self.char()):
            word += chr(self.char())
            _ = self.bump_and_bump_space()
        if self.eof() or self.char() != 0x7D:
            _ = self.fail("unclosed special word boundary")
            return -2
        self.pos += 1
        if word == "start":
            return _AS_WORD_START
        if word == "end":
            return _AS_WORD_END
        if word == "start-half":
            return _AS_WORD_START_HALF
        if word == "end-half":
            return _AS_WORD_END_HALF
        _ = self.fail("unrecognized special word boundary")
        return -2

    def parse_hex(mut self) -> Int:
        var c = self.char()
        var digits = 2 if c == 0x78 else (4 if c == 0x75 else 8)
        if not self.bump_and_bump_space():
            _ = self.fail("incomplete escape sequence")
            return -1
        var value = 0
        var fixed = True
        if self.char() == 0x7B:
            fixed = False
            var n = 0
            var big = False
            while self.bump_and_bump_space() and self.char() != 0x7D:
                var d = _hex(self.char())
                if d < 0:
                    _ = self.fail("invalid hexadecimal digit")
                    return -1
                value = value * 16 + d
                if value > 0x7FFFFFFF:
                    big = True
                    value = 0
                n += 1
            if self.eof():
                _ = self.fail("incomplete escape sequence")
                return -1
            _ = self.bump_and_bump_space()
            if n == 0:
                _ = self.fail("empty hexadecimal literal")
                return -1
            if big:
                value = -1
        else:
            for i in range(digits):
                if i > 0 and not self.bump_and_bump_space():
                    _ = self.fail("incomplete escape sequence")
                    return -1
                var d = _hex(self.char())
                if d < 0:
                    _ = self.fail("invalid hexadecimal digit")
                    return -1
                value = value * 16 + d
            _ = self.bump_and_bump_space()
        if value < 0 or value > MAX_SCALAR or (value >= 0xD800 and value <= 0xDFFF):
            _ = self.fail("invalid Unicode scalar value")
            return -1
        return self.add(_node(_A_LITERAL, value, _LIT_HEX_X if (fixed and digits == 2) else _LIT_PLAIN))

    def parse_unicode_class(mut self) -> Int:
        var negated = self.char() == 0x50
        if not self.bump_and_bump_space():
            _ = self.fail("incomplete escape sequence")
            return -1
        var n = _node(_A_UNICODE, 0, 0, negated)
        if self.char() == 0x7B:
            var text = List[Int]()
            while self.bump_and_bump_space() and self.char() != 0x7D:
                text.append(self.char())
            if self.eof():
                _ = self.fail("incomplete escape sequence")
                return -1
            self.pos += 1
            var neq = _find(text, 0x21, 0x3D)
            var colon = _find(text, 0x3A, -1)
            var eq = _find(text, 0x3D, -1)
            if neq >= 0:
                n.name = _string(text, 0, neq)
                n.value = _string(text, neq + 2, len(text))
                n.by_value = True
                n.negated = not negated
            elif colon >= 0:
                n.name = _string(text, 0, colon)
                n.value = _string(text, colon + 1, len(text))
                n.by_value = True
            elif eq >= 0:
                n.name = _string(text, 0, eq)
                n.value = _string(text, eq + 1, len(text))
                n.by_value = True
            else:
                n.name = _string(text, 0, len(text))
        else:
            var c = self.char()
            if c == 0x5C:
                _ = self.fail("invalid Unicode class")
                return -1
            _ = self.bump_and_bump_space()
            n.name = chr(c)
            n.one_letter = True
        return self.add(n^)

    # ---- classes

    def parse_set_class(mut self) -> Int:
        """A CLASS node, or -1."""
        var members = List[Int]()
        if not self.push_class_open(members):
            return -1
        while True:
            self.bump_space()
            if self.eof():
                _ = self.fail("unclosed character class")
                return -1
            var c = self.char()
            if c == 0x5B:
                if len(self.classes) > 0:
                    var ascii = self.maybe_parse_ascii_class()
                    if ascii >= 0:
                        members.append(ascii)
                        continue
                if not self.push_class_open(members):
                    return -1
            elif c == 0x5D:
                var done = self.pop_class(members)
                if done == -2:
                    return -1
                if done >= 0:
                    return done
            elif c == 0x26 and self.peek() == 0x26:
                self.pos += 2
                self.push_class_op(_OP_INTERSECT, members)
            elif c == 0x2D and self.peek() == 0x2D:
                self.pos += 2
                self.push_class_op(_OP_DIFFERENCE, members)
            elif c == 0x7E and self.peek() == 0x7E:
                self.pos += 2
                self.push_class_op(_OP_SYMMETRIC, members)
            else:
                var item = self.parse_set_class_range()
                if item < 0:
                    return -1
                members.append(item)

    def push_class_open(mut self, mut members: List[Int]) -> Bool:
        """At `[`: opens a nested class. `members` becomes the new class's."""
        if not self.bump_and_bump_space():
            return self.fail("unclosed character class")
        var negated = False
        if self.char() == 0x5E:
            negated = True
            if not self.bump_and_bump_space():
                return self.fail("unclosed character class")
        var nested = List[Int]()
        while self.char() == 0x2D:
            nested.append(self.add_set(_node(_S_LITERAL, 0x2D, _LIT_PLAIN)))
            if not self.bump_and_bump_space():
                return self.fail("unclosed character class")
        if len(nested) == 0 and self.char() == 0x5D:
            nested.append(self.add_set(_node(_S_LITERAL, 0x5D, _LIT_PLAIN)))
            if not self.bump_and_bump_space():
                return self.fail("unclosed character class")
        var set = self.add_set(_node(_S_BRACKETED, -1, 0, negated))
        self.classes.append(_ClassState(True, members.copy(), set, 0, -1))
        members = nested^
        return True

    def pop_class(mut self, mut members: List[Int]) -> Int:
        """At `]`: closes a class. The finished CLASS node, -1 to go on
        (nested; `members` is the parent's again), -2 on an error."""
        var item = self.union_item(members.copy())
        var setv = self.pop_class_op(item)
        var top = self.classes.pop()
        self.pos += 1
        self.sets[top.set].a = setv
        if len(self.classes) == 0:
            members = List[Int]()
            return self.add(_node(_A_CLASS, top.set))
        members = top.members.copy()
        members.append(top.set)
        return -1

    def push_class_op(mut self, op: Int, mut members: List[Int]):
        var item = self.union_item(members.copy())
        var lhs = self.pop_class_op(item)
        self.classes.append(_ClassState(False, List[Int](), -1, op, lhs))
        members = List[Int]()

    def pop_class_op(mut self, rhs: Int) -> Int:
        if len(self.classes) == 0 or self.classes[len(self.classes) - 1].is_open:
            return rhs
        var top = self.classes.pop()
        var n = _node(_S_BINOP, top.op)
        n.kids = [top.lhs, rhs]
        return self.add_set(n^)

    def parse_set_class_range(mut self) -> Int:
        var first = self.parse_set_class_item()
        if first < 0:
            return -1
        self.bump_space()
        if self.eof():
            _ = self.fail("unclosed character class")
            return -1
        if self.char() != 0x2D or self.peek_space() == 0x5D or self.peek_space() == 0x2D:
            return self.into_set_item(first)
        if not self.bump_and_bump_space():
            _ = self.fail("unclosed character class")
            return -1
        var second = self.parse_set_class_item()
        if second < 0:
            return -1
        if self.nodes[first].kind != _A_LITERAL or self.nodes[second].kind != _A_LITERAL:
            _ = self.fail("invalid range boundary, must be a literal")
            return -1
        var s = self.nodes[first].a
        var e = self.nodes[second].a
        if s > e:
            _ = self.fail("invalid character class range")
            return -1
        var r = _node(_S_RANGE, s, e)
        r.kids = [self.nodes[first].b, self.nodes[second].b]
        return self.add_set(r^)

    def parse_set_class_item(mut self) -> Int:
        """A primitive (in `nodes`) or -1."""
        if self.char() == 0x5C:
            return self.parse_escape(True)
        var c = self.char()
        self.pos += 1
        return self.add(_node(_A_LITERAL, c, _LIT_PLAIN))

    def into_set_item(mut self, prim: Int) -> Int:
        var p = self.nodes[prim].copy()
        if p.kind == _A_LITERAL:
            return self.add_set(_node(_S_LITERAL, p.a, p.b))
        if p.kind == _A_PERL:
            return self.add_set(_node(_S_PERL, p.a, 0, p.negated))
        if p.kind == _A_UNICODE:
            var n = p.copy()
            n.kind = _S_UNICODE
            return self.add_set(n^)
        _ = self.fail("invalid escape sequence in a character class")
        return -1

    def maybe_parse_ascii_class(mut self) -> Int:
        """At `[` inside a class: `[:name:]` as a set node, or -1 (the
        position unchanged)."""
        var start = self.pos
        if not self.bump() or self.char() != 0x3A:
            self.pos = start
            return -1
        if not self.bump():
            self.pos = start
            return -1
        var negated = False
        if self.char() == 0x5E:
            negated = True
            if not self.bump():
                self.pos = start
                return -1
        var name_start = self.pos
        while self.char() != 0x3A and self.bump():
            pass
        if self.eof():
            self.pos = start
            return -1
        var name = _string(self.cps, name_start, self.pos)
        if not self.bump_if(":]"):
            self.pos = start
            return -1
        var kind = _ascii_kind(name)
        if kind < 0:
            self.pos = start
            return -1
        return self.add_set(_node(_S_ASCII, kind, 0, negated))


def _flag_bit(c: Int) -> Int:
    if c == 0x69:
        return _F_I
    if c == 0x6D:
        return _F_M
    if c == 0x73:
        return _F_S
    if c == 0x55:
        return _F_U_GREED
    if c == 0x75:
        return _F_UNICODE
    if c == 0x52:
        return _F_CRLF
    if c == 0x78:
        return _F_X
    return 0


comptime _OP_INTERSECT = 0
comptime _OP_DIFFERENCE = 1
comptime _OP_SYMMETRIC = 2

comptime _ASCII_NAMES = "alnum,alpha,ascii,blank,cntrl,digit,graph,lower,print,punct,space,upper,word,xdigit"


def _ascii_kind(name: StringSpan) -> Int:
    var b = _ASCII_NAMES.as_bytes()
    var s = 0
    var k = 0
    for i in range(len(b) + 1):
        if i == len(b) or b[i] == 0x2C:
            if String(_ASCII_NAMES[byte = s:i]) == name:
                return k
            k += 1
            s = i + 1
    return -1


def _ascii_class(kind: Int) -> List[Int]:
    if kind == 0:
        return [0x30, 0x39, 0x41, 0x5A, 0x61, 0x7A]
    if kind == 1:
        return [0x41, 0x5A, 0x61, 0x7A]
    if kind == 2:
        return [0, 0x7F]
    if kind == 3:
        return [0x09, 0x09, 0x20, 0x20]
    if kind == 4:
        return [0, 0x1F, 0x7F, 0x7F]
    if kind == 5:
        return [0x30, 0x39]
    if kind == 6:
        return [0x21, 0x7E]
    if kind == 7:
        return [0x61, 0x7A]
    if kind == 8:
        return [0x20, 0x7E]
    if kind == 9:
        return [0x21, 0x2F, 0x3A, 0x40, 0x5B, 0x60, 0x7B, 0x7E]
    if kind == 10:
        return [0x09, 0x0D, 0x20, 0x20]
    if kind == 11:
        return [0x41, 0x5A]
    if kind == 12:
        return [0x30, 0x39, 0x41, 0x5A, 0x5F, 0x5F, 0x61, 0x7A]
    return [0x30, 0x39, 0x41, 0x46, 0x61, 0x66]


# --------------------------------------------------------------------------
# Character predicates (Rust's `char` methods, from the same tables)
# --------------------------------------------------------------------------


def _is_whitespace(c: Int) -> Bool:
    if c < 0x80:
        return c == 0x20 or (c >= 0x09 and c <= 0x0D)
    return _contains(_perl_space(), c)


def _is_capture_char(c: Int, first: Bool) -> Bool:
    if c == 0x5F:
        return True
    if c < 0x80:
        var alpha = (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A)
        if first:
            return alpha
        return alpha or (c >= 0x30 and c <= 0x39) or c == 0x2E or c == 0x5B or c == 0x5D
    var alphabetic = _contains(_segment(BOOL_NAMES, BOOL_DATA, "Alphabetic"), c)
    if first:
        return alphabetic
    if alphabetic:
        return True
    for leaf in ["Decimal_Number", "Letter_Number", "Other_Number"]:
        if _contains(_segment(GC_NAMES, GC_DATA, leaf), c):
            return True
    return False


def _is_word_boundary_char(c: Int) -> Bool:
    return (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A) or c == 0x2D


def _is_meta(c: Int) -> Bool:
    for m in [0x5C, 0x2E, 0x2B, 0x2A, 0x3F, 0x28, 0x29, 0x7C, 0x5B, 0x5D, 0x7B, 0x7D, 0x5E, 0x24, 0x23, 0x26, 0x2D, 0x7E]:
        if c == m:
            return True
    return False


def _is_escapeable(c: Int) -> Bool:
    if _is_meta(c):
        return True
    if c >= 0x80:
        return False
    if (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A):
        return False
    if c == 0x3C or c == 0x3E:
        return False
    return True


def _hex(c: Int) -> Int:
    if c >= 0x30 and c <= 0x39:
        return c - 0x30
    if c >= 0x61 and c <= 0x66:
        return c - 0x61 + 10
    if c >= 0x41 and c <= 0x46:
        return c - 0x41 + 10
    return -1


def _find(text: List[Int], a: Int, b: Int) -> Int:
    """The first index of `a` (followed by `b` when b >= 0), or -1."""
    for i in range(len(text)):
        if text[i] == a and (b < 0 or (i + 1 < len(text) and text[i + 1] == b)):
            return i
    return -1


def _string(cps: List[Int], start: Int, end: Int) -> String:
    var out = String()
    for i in range(start, end):
        out += chr(cps[i])
    return out^


def _codepoints(text: StringSpan) -> List[Int]:
    """Decode (valid) UTF-8."""
    var b = text.as_bytes()
    var out = List[Int](capacity=len(b))
    var i = 0
    while i < len(b):
        var c = Int(b[i])
        if c < 0x80:
            out.append(c)
            i += 1
        elif c < 0xE0:
            out.append(((c & 0x1F) << 6) | (Int(b[i + 1]) & 0x3F))
            i += 2
        elif c < 0xF0:
            out.append(((c & 0x0F) << 12) | ((Int(b[i + 1]) & 0x3F) << 6) | (Int(b[i + 2]) & 0x3F))
            i += 3
        else:
            out.append(((c & 0x07) << 18) | ((Int(b[i + 1]) & 0x3F) << 12) | ((Int(b[i + 2]) & 0x3F) << 6) | (Int(b[i + 3]) & 0x3F))
            i += 4
    return out^


# --------------------------------------------------------------------------
# The nest limit (regex-syntax's NestLimiter)
# --------------------------------------------------------------------------


def _nest_ok(p: _Parser, root: Int) -> Bool:
    """No path through the AST passes more than NEST_LIMIT nesting nodes.
    Iterative: a pattern can nest deeper than the stack would."""
    var stack = List[Int]()  # pairs: (encoded node, depth); sets are encoded as -(index+1)
    stack.append(root)
    stack.append(0)
    while len(stack) > 0:
        var depth = stack.pop()
        var id = stack.pop()
        if id >= 0:
            ref n = p.nodes[id]
            var k = n.kind
            var nests = k == _A_CLASS or k == _A_REPEAT or k == _A_GROUP or k == _A_ALT or k == _A_CONCAT
            var d = depth + 1 if nests else depth
            if d > NEST_LIMIT:
                return False
            if k == _A_CLASS:
                stack.append(-(p.sets[n.a].a + 1))
                stack.append(d)
            else:
                for kid in n.kids:
                    stack.append(kid)
                    stack.append(d)
        else:
            ref s = p.sets[-id - 1]
            var k = s.kind
            var nests = k == _S_BRACKETED or k == _S_UNION or k == _S_BINOP
            var d = depth + 1 if nests else depth
            if d > NEST_LIMIT:
                return False
            if k == _S_BRACKETED:
                stack.append(-(s.a + 1))
                stack.append(d)
            elif k == _S_UNION or k == _S_BINOP:
                for kid in s.kids:
                    stack.append(-(kid + 1))
                    stack.append(d)
    return True


# --------------------------------------------------------------------------
# Translation (regex-syntax's hir/translate.rs) into a small HIR
# --------------------------------------------------------------------------

comptime _H_EMPTY = 0
comptime _H_SET = 1
comptime _H_LOOK = 2
comptime _H_REPEAT = 3
comptime _H_CONCAT = 4
comptime _H_ALT = 5

# Looks
comptime _L_START = 0
comptime _L_END = 1
comptime _L_START_LF = 2
comptime _L_END_LF = 3
comptime _L_START_CRLF = 4
comptime _L_END_CRLF = 5
comptime _L_WORD_ASCII = 6
comptime _L_WORD_ASCII_NOT = 7
comptime _L_WORD_UNICODE = 8
comptime _L_WORD_UNICODE_NOT = 9
comptime _L_START_ASCII = 10
comptime _L_END_ASCII = 11
comptime _L_START_UNICODE = 12
comptime _L_END_UNICODE = 13
comptime _L_START_HALF_ASCII = 14
comptime _L_END_HALF_ASCII = 15
comptime _L_START_HALF_UNICODE = 16
comptime _L_END_HALF_UNICODE = 17


@fieldwise_init
struct _Hir(Copyable, Movable):
    var kind: Int
    var a: Int
    """SET: the set's index; LOOK: its kind; REPEAT: min."""
    var b: Int
    """REPEAT: max, -1 for none."""
    var kids: List[Int]


struct _Translator(Movable):
    var hir: List[_Hir]
    var sets: List[List[Int]]
    var flags_known: Int
    var flags_value: Int
    var folds: _Folds
    var error: String

    def __init__(out self):
        self.hir = List[_Hir]()
        self.sets = List[List[Int]]()
        self.flags_known = 0
        self.flags_value = 0
        self.folds = _Folds()
        self.error = String()

    def flag(self, f: Int) -> Bool:
        if (self.flags_known & f) != 0:
            return (self.flags_value & f) != 0
        return f == _F_UNICODE  # Unicode is on unless turned off

    def set_flags(mut self, on: Int, off: Int):
        self.flags_known |= on | off
        self.flags_value = (self.flags_value | on) & ~off

    def fail(mut self, why: StringSpan) -> Int:
        if self.error.byte_length() == 0:
            self.error = String(why)
        return -1

    def add(mut self, kind: Int, a: Int = 0, b: Int = 0, var kids: List[Int] = List[Int]()) -> Int:
        self.hir.append(_Hir(kind, a, b, kids^))
        return len(self.hir) - 1

    def add_set(mut self, var s: List[Int]) -> Int:
        self.sets.append(s^)
        return self.add(_H_SET, len(self.sets) - 1)

    def node(mut self, p: _Parser, id: Int) -> Int:
        """An HIR node for AST node `id`, or -1 (with `error`)."""
        ref n = p.nodes[id]
        var k = n.kind
        if k == _A_EMPTY:
            return self.add(_H_EMPTY)
        if k == _A_FLAGS:
            self.set_flags(n.a, n.b)
            return self.add(_H_EMPTY)
        if k == _A_LITERAL:
            return self.literal(n.a, n.b)
        if k == _A_DOT:
            if not self.flag(_F_UNICODE):
                return self.fail("pattern can match invalid UTF-8")
            if self.flag(_F_S):
                return self.add_set(_minus_surrogates([0, MAX_SCALAR]))
            if self.flag(_F_CRLF):
                return self.add_set(_negate([0x0A, 0x0A, 0x0D, 0x0D], MAX_SCALAR))
            return self.add_set(_negate([0x0A, 0x0A], MAX_SCALAR))
        if k == _A_ASSERT:
            return self.add(_H_LOOK, self.look(n.a))
        if k == _A_PERL:
            var r = self.perl(n.a, n.negated)
            if len(r) == 1 and r[0] == -1:
                return -1
            return self.add_set(r^)
        if k == _A_UNICODE:
            var r = self.unicode(n)
            if len(r) == 1 and r[0] == -1:
                return -1
            return self.add_set(r^)
        if k == _A_CLASS:
            var r = self.bracketed(p, n.a)
            if len(r) == 1 and r[0] == -1:
                return -1
            return self.add_set(r^)
        if k == _A_REPEAT:
            var kid = self.node(p, n.kids[0])
            if kid < 0:
                return -1
            return self.add(_H_REPEAT, n.a, n.b, [kid])
        if k == _A_GROUP:
            var known = self.flags_known
            var value = self.flags_value
            self.set_flags(n.a, n.b)
            var kid = self.node(p, n.kids[0])
            self.flags_known = known
            self.flags_value = value
            return kid
        var kids = List[Int]()
        for kid in n.kids:
            var h = self.node(p, kid)
            if h < 0:
                return -1
            kids.append(h)
        return self.add(_H_CONCAT if k == _A_CONCAT else _H_ALT, 0, 0, kids^)

    def literal(mut self, c: Int, kind: Int) -> Int:
        if not self.flag(_F_UNICODE) and kind == _LIT_HEX_X and c > 0x7F:
            return self.fail("pattern can match invalid UTF-8")
        if self.flag(_F_I):
            if self.flag(_F_UNICODE):
                if self.folds.has(c):
                    return self.add_set(self.folds.fold(_single(c)))
            elif (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A):
                return self.add_set(_ascii_fold(_single(c)))
        return self.add_set(_single(c))

    def look(self, kind: Int) -> Int:
        var unicode = self.flag(_F_UNICODE)
        if kind == _AS_START_LINE:
            if self.flag(_F_M):
                return _L_START_CRLF if self.flag(_F_CRLF) else _L_START_LF
            return _L_START
        if kind == _AS_END_LINE:
            if self.flag(_F_M):
                return _L_END_CRLF if self.flag(_F_CRLF) else _L_END_LF
            return _L_END
        if kind == _AS_START_TEXT:
            return _L_START
        if kind == _AS_END_TEXT:
            return _L_END
        if kind == _AS_WORD:
            return _L_WORD_UNICODE if unicode else _L_WORD_ASCII
        if kind == _AS_NOT_WORD:
            return _L_WORD_UNICODE_NOT if unicode else _L_WORD_ASCII_NOT
        if kind == _AS_WORD_START:
            return _L_START_UNICODE if unicode else _L_START_ASCII
        if kind == _AS_WORD_END:
            return _L_END_UNICODE if unicode else _L_END_ASCII
        if kind == _AS_WORD_START_HALF:
            return _L_START_HALF_UNICODE if unicode else _L_START_HALF_ASCII
        return _L_END_HALF_UNICODE if unicode else _L_END_HALF_ASCII

    def perl(mut self, kind: Int, negated: Bool) -> List[Int]:
        if self.flag(_F_UNICODE):
            var r = _perl_digit() if kind == _P_DIGIT else (_perl_space() if kind == _P_SPACE else _perl_word())
            if negated:
                r = _negate(r, MAX_SCALAR)
            return r^
        var r = _ascii_class(5 if kind == _P_DIGIT else (10 if kind == _P_SPACE else 12))
        if negated:
            r = _negate(r, 0xFF)
        if not _is_ascii(r):
            _ = self.fail("pattern can match invalid UTF-8")
            return [-1]
        return r^

    def unicode(mut self, n: _Node) -> List[Int]:
        if not self.flag(_F_UNICODE):
            _ = self.fail("Unicode not allowed here")
            return [-1]
        var q = unicode_class(n.one_letter, n.name, n.value, n.by_value)
        if q[1].byte_length() > 0:
            _ = self.fail(q[1])
            return [-1]
        return self.fold_negate(q[0].copy(), n.negated, True)

    def fold_negate(mut self, var r: List[Int], negated: Bool, unicode: Bool) -> List[Int]:
        if unicode:
            if self.flag(_F_I):
                r = self.folds.fold(r)
            if negated:
                r = _negate(r, MAX_SCALAR)
            return r^
        if self.flag(_F_I):
            r = _ascii_fold(r)
        if negated:
            r = _negate(r, 0xFF)
        if not _is_ascii(r):
            _ = self.fail("pattern can match invalid UTF-8")
            return [-1]
        return r^

    def bracketed(mut self, p: _Parser, set: Int) -> List[Int]:
        """A bracketed class's set (its fold and negation applied), or [-1]."""
        ref b = p.sets[set]
        var inner = self.class_set(p, b.a)
        if len(inner) == 1 and inner[0] == -1:
            return [-1]
        return self.fold_negate(inner^, b.negated, self.flag(_F_UNICODE))

    def class_set(mut self, p: _Parser, id: Int) -> List[Int]:
        """A class set node's set, before its bracket's fold and negation."""
        ref s = p.sets[id]
        var k = s.kind
        var unicode = self.flag(_F_UNICODE)
        if k == _S_EMPTY:
            return List[Int]()
        if k == _S_LITERAL:
            return self.class_literal(s.a, s.b)
        if k == _S_RANGE:
            if unicode:
                return [s.a, s.b]
            var lo = self.class_literal(s.a, s.kids[0])
            var hi = self.class_literal(s.b, s.kids[1])
            if (len(lo) == 1 and lo[0] == -1) or (len(hi) == 1 and hi[0] == -1):
                return [-1]
            return [lo[0], hi[0]]
        if k == _S_ASCII:
            return self.fold_negate(_ascii_class(s.a), s.negated, unicode)
        if k == _S_UNICODE:
            return self.unicode(s)
        if k == _S_PERL:
            return self.perl(s.a, s.negated)
        if k == _S_BRACKETED:
            return self.bracketed(p, id)
        if k == _S_UNION:
            var acc = List[Int]()
            for kid in s.kids:
                var r = self.class_set(p, kid)
                if len(r) == 1 and r[0] == -1:
                    return [-1]
                acc = _union(acc, r)
            return acc^
        # a binary operation: both sides folded first under (?i)
        var lhs = self.class_set(p, s.kids[0])
        if len(lhs) == 1 and lhs[0] == -1:
            return [-1]
        var rhs = self.class_set(p, s.kids[1])
        if len(rhs) == 1 and rhs[0] == -1:
            return [-1]
        if self.flag(_F_I):
            if unicode:
                lhs = self.folds.fold(lhs)
                rhs = self.folds.fold(rhs)
            else:
                lhs = _ascii_fold(lhs)
                rhs = _ascii_fold(rhs)
        var top = MAX_SCALAR if unicode else 0xFF
        if s.a == _OP_INTERSECT:
            return _intersect(lhs, rhs)
        if s.a == _OP_DIFFERENCE:
            return _intersect(lhs, _negate(rhs, top))
        return _intersect(_union(lhs, rhs), _negate(_intersect(lhs, rhs), top))

    def class_literal(mut self, c: Int, kind: Int) -> List[Int]:
        if self.flag(_F_UNICODE):
            return _single(c)
        if kind == _LIT_HEX_X and c > 0x7F:
            _ = self.fail("pattern can match invalid UTF-8")
            return [-1]
        if c > 0x7F:
            _ = self.fail("Unicode not allowed here")
            return [-1]
        return _single(c)


# --------------------------------------------------------------------------
# The NFA and its simulation
# --------------------------------------------------------------------------

comptime _N_SET = 0
comptime _N_SPLIT = 1
comptime _N_EMPTY = 2
comptime _N_LOOK = 3
comptime _N_MATCH = 4


struct Regex(Copyable, Movable):
    """A compiled pattern (`compile_regex`): `ok`, or why not."""

    var ok: Bool
    var size: Bool
    """Refused for its size (this engine's MAX_STATES), not its syntax."""
    var message: String
    var kind: List[Int]
    var x: List[Int]
    """SET: the set's index; SPLIT, EMPTY, LOOK: the next state; LOOK's kind
    in `y`."""
    var y: List[Int]
    var sets: List[List[Int]]
    var start: Int
    var word: List[Int]
    """Unicode word characters, for `\\b`."""
    var bounds: List[Int]
    """Where the DFA's character classes start (class 0 starts at 0): every
    set's edges, and the looks' (LF, CR, word characters)."""
    var reps: List[Int]
    """Each class's first character, which stands for all of it."""
    var class_bits: List[Int]
    var chain: List[Int]
    """For a set state that is one of the optional copies of a bounded
    repetition of a single set (`x{m,n}`, `[a-z]{1,n}`, `.{0,n}`), which
    such repetition it belongs to (as written out: a repetition inside a
    repeated group is one for each copy of the group); -1 for every other
    state. The copies of one repetition are numbered as they are made,
    last copy first: of two, the one with the larger state number has more
    copies after it."""
    var chains: Int
    """How many such repetitions the pattern has."""

    def __init__(out self):
        self.ok = False
        self.size = False
        self.message = String()
        self.kind = List[Int]()
        self.x = List[Int]()
        self.y = List[Int]()
        self.sets = List[List[Int]]()
        self.start = -1
        self.word = List[Int]()
        self.bounds = List[Int]()
        self.reps = List[Int]()
        self.class_bits = List[Int]()
        self.chain = List[Int]()
        self.chains = 0

    def state(mut self, kind: Int, x: Int, y: Int = 0) -> Int:
        self.kind.append(kind)
        self.x.append(x)
        self.y.append(y)
        self.chain.append(-1)
        return len(self.kind) - 1

    def search(self, text: StringSpan) -> Bool:
        """Whether the pattern matches anywhere in `text`: a lazy DFA, each
        of its states a set of NFA states (computed once per search, then
        reused), with stretches on the NFA itself while that cache keeps
        filling."""
        if not self.ok:
            return False
        var cps = _codepoints(text)
        if len(cps) < 16:
            return self._nfa(cps, 0, List[Int](), _B_EDGE)
        var held = 0
        var built = 0
        var walked = 0
        var tries = 0
        return self._dfa(cps, held, built, walked, tries)

    def search_with(self, text: StringSpan, dfa: Bool) -> Bool:
        """`search` on one engine, whatever the input's length (for
        tests/regex/check.py, which checks both)."""
        if not self.ok:
            return False
        var cps = _codepoints(text)
        var held = 0
        var built = 0
        var walked = 0
        var tries = 0
        return self._dfa(cps, held, built, walked, tries) if dfa else self._nfa(cps, 0, List[Int](), _B_EDGE)

    def _bits(self, c: Int) -> Int:
        """What the looks need to know of a character."""
        var b = 0
        if c == 0x0A:
            b |= _B_LF
        elif c == 0x0D:
            b |= _B_CR
        if (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A) or c == 0x5F:
            b |= _B_WA | _B_WU
        elif c >= 0x80 and _contains(self.word, c):
            b |= _B_WU
        return b

    def _class_of(self, c: Int) -> Int:
        """The equivalence class of `c`: how many class bounds are <= c."""
        var lo = 0
        var hi = len(self.bounds)
        while lo < hi:
            var mid = (lo + hi) // 2
            if self.bounds[mid] <= c:
                lo = mid + 1
            else:
                hi = mid
        return lo

    def _nfa(self, cps: List[Int], first: Int, pending: List[Int], prev_bits: Int) -> Bool:
        """The NFA simulation from position `first`, where `pending` states
        are reached (their closure not yet taken) after a character with
        `prev_bits`."""
        var at = first
        var seeds = pending.copy()
        var prev = prev_bits
        var walked = 0
        return self._nfa_some(cps, at, seeds, prev, -1, walked) == 1

    def _nfa_some(self, cps: List[Int], mut at: Int, mut seeds: List[Int], mut prev: Int, work: Int, mut walked: Int) -> Int:
        """The NFA simulation from position `at`, where `seeds` are reached
        (their closure not yet taken) after a character with `prev` bits,
        for `work` threads' steps or to the end of the text (`work` < 0):
        1 if it matched, 0 if the text ended without a match, and -1 if
        the work ran out first, `at`, `seeds` and `prev` then being where
        and what a search goes on from. `walked` counts the threads'
        steps."""
        var n = len(cps)
        var seen = List[Int](length=len(self.kind), fill=-1)
        var top = List[Int](length=self.chains, fill=-1)
        var cur = List[Int]()
        var stack = List[Int]()
        var mark = 0
        var done = 0
        var pos = at
        while pos <= n:
            if work >= 0 and done >= work:
                at = pos
                return -1
            var next = _B_EDGE if pos == n else self._bits(cps[pos])
            cur.clear()
            mark += 1
            for s in seeds:
                if self._close(s, mark, seen, cur, stack, prev, next):
                    return 1
            # The start state joins at each position: an unanchored search.
            if self._close(self.start, mark, seen, cur, stack, prev, next):
                return 1
            if pos == n:
                break
            done += len(cur) + 1
            walked += len(cur) + 1
            if self.chains > 0:
                self._keep_longest(cur, top)
            seeds.clear()
            # (A repetition's copies share their set, and lie together: the
            # character is looked up in a set once for a run of them.)
            var last_set = -1
            var last_in = False
            for s in cur:
                if self.x[s] != last_set:
                    last_set = self.x[s]
                    last_in = _contains(self.sets[last_set], cps[pos])
                if last_in:
                    seeds.append(self.y[s])
            prev = next
            pos += 1
        return 0

    def _dfa(self, cps: List[Int], mut most: Int, mut built: Int, mut walked: Int, mut tries: Int) -> Bool:
        """The lazy DFA over `cps`. `most` is left at the most NFA states
        its cache held at once, `built` at the transitions it had to
        compute, `walked` at the steps NFA threads took, and `tries` at
        the times the DFA was started (for the tests: what a search keeps,
        what it reuses, what it did the slow way, and how often it changed
        over).

        A cache that keeps filling is given up for the NFA, but not for the
        rest of the text: after a stretch of the NFA's work the DFA is
        tried again from the state the search is in then, and the stretch
        doubles each time it fails. A pattern whose states grow for a while
        and then settle (`(?:ab){1,1000}` in an unanchored search: one
        more of its 2000 states alive at each character, then all of them
        at every character) fills the cache while they grow and needs one
        state afterwards. (`x{1,2000}` did the same, and never settled on
        a text of runs of `x`: the optional copies of a repetition of one
        set now keep one thread, `_keep_longest`, and it is a few small
        states. What still grows with a count: the copies a match must
        reach (`x{2000}`, the 1000 of `x{1000,2000}`), an operand of
        several states, and a repetition of a group, each copy of which
        has its own states.)

        A try takes the search one character on for each transition it
        builds, from the closure the NFA would have taken there, with a
        sort and a cache key besides; and the tries are few (the
        logarithm of the work). So a search that never settles costs a
        constant times what the NFA alone does, whatever the text. In
        steps counted, the constant was 5 at most, on texts of a few
        hundred characters that end inside the first try (the lazy DFA as
        it was before there were stretches), and 1.0 to 1.4 on texts of
        60,000 characters and more."""
        var at = 0
        var seeds = List[Int]()
        var prev = _B_EDGE
        var stretch = (_DFA_CLEARS + 1) * _DFA_HELD
        while True:
            tries += 1
            var r = self._dfa_try(cps, at, seeds, prev, most, built)
            if r >= 0:
                return r == 1
            # (What the NFA reaches may name a state twice; a DFA state's
            # list is sorted and has each once.)
            r = self._nfa_some(cps, at, seeds, prev, stretch, walked)
            if r >= 0:
                return r == 1
            _sort_ints(seeds)
            var kept = 0
            for i in range(len(seeds)):
                if i == 0 or seeds[i] != seeds[i - 1]:
                    seeds[kept] = seeds[i]
                    kept += 1
            seeds.shrink(kept)
            stretch *= 2

    def _dfa_try(self, cps: List[Int], mut at: Int, mut seeds: List[Int], mut seeds_prev: Int, mut most: Int, mut built: Int) -> Int:
        """The lazy DFA from position `at` in the state `seeds` (NFA states
        reached, sorted, after a character with `seeds_prev` bits), with a
        cache of its own: 1 if it matched, 0 if the text ended without a
        match, and -1 if its cache kept filling, `at`, `seeds` and
        `seeds_prev` then being where and what the search goes on from."""
        var k = len(self.bounds) + 1
        var keys = Dict[String, Int]()
        var pending = List[List[Int]]()
        var prevs = List[Int]()
        var trans = Dict[Int, Int]()
        var seen = List[Int](length=len(self.kind), fill=-1)
        var step_seen = List[Int](length=len(self.kind), fill=-1)
        var top = List[Int](length=self.chains, fill=-1)
        var closed = List[Int]()
        var stack = List[Int]()
        var mark = 0
        var clears = 0
        var held = len(seeds)  # NFA states in the cache's DFA states: what it costs to keep
        most = max(most, held)
        pending.append(seeds.copy())
        prevs.append(seeds_prev)
        keys[_state_key(seeds_prev, pending[0])] = 0
        var cur = 0
        var n = len(cps)
        var pos = at
        while pos <= n:
            var cls = self._class_of(cps[pos]) if pos < n else -1
            var key = cur * k + cls
            if pos < n:
                var hit = trans.get(key)
                if hit:
                    cur = hit.value()
                    pos += 1
                    continue
            # A new transition: the closure here, then one step on the class.
            var next = _B_EDGE if pos == n else self.class_bits[cls]
            mark += 1
            closed.clear()
            var matched = False
            for s in pending[cur]:
                if self._close(s, mark, seen, closed, stack, prevs[cur], next):
                    matched = True
                    break
            if not matched and self._close(self.start, mark, seen, closed, stack, prevs[cur], next):
                matched = True
            if matched:
                return 1
            if pos == n:
                return 0
            if self.chains > 0:
                self._keep_longest(closed, top)
            var rep = self.reps[cls]
            var target = List[Int]()
            var last_set = -1
            var last_in = False
            for s in closed:
                if self.x[s] != last_set:
                    last_set = self.x[s]
                    last_in = _contains(self.sets[last_set], rep)
                if last_in:
                    var t = self.y[s]
                    if step_seen[t] != mark:
                        step_seen[t] = mark
                        target.append(t)
            _sort_ints(target)
            built += 1
            # Is the state it leads to one the cache has? Only a state that
            # has to be added is charged to the budget: a search whose
            # states are large stays on the ones it has built.
            var name = _state_key(next, target)
            var known = keys.get(name)
            var nx: Int
            if known:
                nx = known.value()
                trans[key] = nx
            else:
                var cleared = False
                if len(pending) >= _DFA_STATES or held + len(target) > _DFA_HELD:
                    clears += 1
                    if clears > _DFA_CLEARS:
                        # The cache keeps filling: to the NFA from here, for
                        # a while.
                        at = pos + 1
                        seeds = target^
                        seeds_prev = next
                        return -1
                    keys = Dict[String, Int]()
                    pending = List[List[Int]]()
                    prevs = List[Int]()
                    trans = Dict[Int, Int]()
                    cleared = True
                    held = 0
                held += len(target)
                most = max(most, held)
                pending.append(target^)
                prevs.append(next)
                nx = len(pending) - 1
                keys[name] = nx
                if not cleared:
                    trans[key] = nx  # the state it leaves from is gone after a clear
            cur = nx
            pos += 1
        return 0

    def _keep_longest(self, mut cur: List[Int], mut top: List[Int]):
        """Of the threads in `cur` (set states, at one position) that are
        optional copies of one bounded repetition of a single set, keep
        the one with the most copies after it and drop the others. `top`
        has a place for each such repetition, -1 on entry and on return.

        Nothing a search answers changes. The copies of one repetition
        test the same set and leave to the same state: a thread at the
        copy with j after it takes one to j + 1 more characters of the set
        and is then where the repetition ends; a thread at a copy with
        fewer after it can only be there after some of the same counts of
        the same characters, at the same places in the text, where the
        looks see the same characters either side. So whatever the
        dropped thread could go on to match, the kept one does. That
        holds for an answer of match or no match, which is all this
        engine gives: there is no position, length or capture that could
        tell which thread made it, and no preference between a greedy and
        a lazy repetition to keep.

        What it saves: `x{1,2000}` looked for anywhere in a run of `x` had
        a thread for every count begun at an earlier character, up to 2000
        of them a character, each DFA state a different set of them; it
        now has the one begun last, and the one a new start adds."""
        var several = False
        for s in cur:
            var c = self.chain[s]
            if c >= 0:
                if top[c] < 0:
                    top[c] = s
                else:
                    several = True
                    if s > top[c]:
                        top[c] = s
        if several:
            var kept = 0
            for i in range(len(cur)):
                var s = cur[i]
                var c = self.chain[s]
                if c < 0 or top[c] == s:
                    cur[kept] = s
                    kept += 1
            cur.shrink(kept)
        for s in cur:
            var c = self.chain[s]
            if c >= 0:
                top[c] = -1

    def _close(self, s: Int, mark: Int, mut seen: List[Int], mut out: List[Int], mut stack: List[Int], prev: Int, next: Int) -> Bool:
        """Add `s`'s epsilon closure at a position (between characters with
        `prev` and `next` bits) to `out`: True if it reaches the match."""
        stack.clear()
        stack.append(s)
        while len(stack) > 0:
            var t = stack.pop()
            if seen[t] == mark:
                continue
            seen[t] = mark
            var k = self.kind[t]
            if k == _N_SET:
                out.append(t)
            elif k == _N_MATCH:
                return True
            elif k == _N_EMPTY:
                stack.append(self.x[t])
            elif k == _N_SPLIT:
                stack.append(self.y[t])
                stack.append(self.x[t])
            elif _look(self.y[t], prev, next):
                stack.append(self.x[t])
        return False


comptime _B_EDGE = 1
"""No character: the start or the end of the text."""
comptime _B_LF = 2
comptime _B_CR = 4
comptime _B_WA = 8
"""An ASCII word character."""
comptime _B_WU = 16
"""A Unicode word character."""
comptime _DFA_STATES = 4096
"""DFA states a search keeps before it clears its cache."""
comptime _DFA_HELD = 1 << 16
"""NFA states the cached DFA states may hold between them before the cache
is cleared: its memory is this (a list entry and a key's digits each, 13
to 24 bytes: a megabyte or so), not _DFA_STATES times the pattern's size.
RE2 gives a pattern's DFAs two thirds of 8 MB by default, and Rust's
`regex` gives its lazy DFA 2 MB; theirs are kept between searches, and
this one is built per search, in every worker at once."""
comptime _DFA_CLEARS = 8
"""Clears before a search leaves the DFA for a stretch of the NFA."""


@always_inline
def _put64(mut b: List[UInt8], v: Int):
    """`v` (not negative) in digits of 64, least first: the characters from
    `0` on."""
    var d = v
    while d >= 64:
        b.append(UInt8(0x30 + (d & 63)))
        d >>= 6
    b.append(UInt8(0x30 + d))


def _state_key(prev: Int, states: List[Int]) -> String:
    """A DFA state's name in the cache: the bits of the character before
    it and a colon, then its NFA states (sorted), each as its distance from
    the one before it and a comma. Written into one buffer: a state of
    thousands of NFA states is named in as many steps, with no text made
    for each of them."""
    var b = List[UInt8](capacity=4 + 3 * len(states))
    _put64(b, prev)
    b.append(UInt8(0x3A))
    var last = 0
    for s in states:
        _put64(b, s - last)
        last = s
        b.append(UInt8(0x2C))
    return String(unsafe_from_utf8=Span(b))


def _sort_ints(mut a: List[Int]):
    """Insertion sort (DFA state sets are small), falling back to a merge
    sort for long ones."""
    var n = len(a)
    var sorted = True
    for i in range(1, n):
        if a[i - 1] > a[i]:
            sorted = False
            break
    if sorted:
        return  # as a repetition's copies come, most often
    if n < 32:
        for i in range(1, n):
            var v = a[i]
            var j = i - 1
            while j >= 0 and a[j] > v:
                a[j + 1] = a[j]
                j -= 1
            a[j + 1] = v
        return
    var idx = List[Int]()
    var pairs = List[Int]()
    for i in range(n):
        idx.append(i)
        pairs.append(a[i])
        pairs.append(a[i])
    _sort_by_start(idx, pairs)
    var out = List[Int]()
    for i in idx:
        out.append(a[i])
    a = out^


def _look(kind: Int, p: Int, n: Int) -> Bool:
    """A look's verdict between characters with bits `p` and `n`."""
    var pe = (p & _B_EDGE) != 0
    var ne = (n & _B_EDGE) != 0
    if kind == _L_START:
        return pe
    if kind == _L_END:
        return ne
    if kind == _L_START_LF:
        return pe or (p & _B_LF) != 0
    if kind == _L_END_LF:
        return ne or (n & _B_LF) != 0
    if kind == _L_START_CRLF:
        return pe or (p & _B_LF) != 0 or ((p & _B_CR) != 0 and (n & _B_LF) == 0)
    if kind == _L_END_CRLF:
        return ne or (n & _B_CR) != 0 or ((n & _B_LF) != 0 and (p & _B_CR) == 0)
    var unicode = kind == _L_WORD_UNICODE or kind == _L_WORD_UNICODE_NOT or kind == _L_START_UNICODE or kind == _L_END_UNICODE or kind == _L_START_HALF_UNICODE or kind == _L_END_HALF_UNICODE
    var bit = _B_WU if unicode else _B_WA
    var wp = (p & bit) != 0
    var wn = (n & bit) != 0
    if kind == _L_WORD_ASCII or kind == _L_WORD_UNICODE:
        return wp != wn
    if kind == _L_WORD_ASCII_NOT or kind == _L_WORD_UNICODE_NOT:
        return wp == wn
    if kind == _L_START_ASCII or kind == _L_START_UNICODE:
        return not wp and wn
    if kind == _L_END_ASCII or kind == _L_END_UNICODE:
        return wp and not wn
    if kind == _L_START_HALF_ASCII or kind == _L_START_HALF_UNICODE:
        return not wp
    return not wn


struct _Compiler(Movable):
    var r: Regex
    var too_big: Bool
    var calls: Int
    """Times `compile` was entered: the compile's work (for the tests)."""

    def __init__(out self):
        self.r = Regex()
        self.too_big = False
        self.calls = 0

    def room(mut self) -> Bool:
        if len(self.r.kind) >= MAX_STATES:
            self.too_big = True
        return not self.too_big

    def compile(mut self, t: _Translator, h: Int, next: Int) -> Int:
        """States for HIR node `h` that continue to `next`: built back to
        front, so each part's successor exists already. -1 if too big."""
        self.calls += 1
        if not self.room():
            return -1
        ref n = t.hir[h]
        var k = n.kind
        if k == _H_EMPTY:
            return next
        if k == _H_SET:
            return self.r.state(_N_SET, n.a, next)
        if k == _H_LOOK:
            return self.r.state(_N_LOOK, next, n.a)
        if k == _H_CONCAT:
            var at = next
            var i = len(n.kids) - 1
            while i >= 0:
                at = self.compile(t, n.kids[i], at)
                if at < 0:
                    return -1
                i -= 1
            return at
        if k == _H_ALT:
            var at = self.compile(t, n.kids[len(n.kids) - 1], next)
            var i = len(n.kids) - 2
            while i >= 0 and at >= 0:
                var branch = self.compile(t, n.kids[i], next)
                if branch < 0:
                    return -1
                at = self.r.state(_N_SPLIT, branch, at)
                i -= 1
            return at
        # repetition: min copies, then (max - min) optional ones or a loop
        var lo = n.a
        var hi = n.b
        var kid = n.kids[0]
        var at = next
        if hi < 0:
            var loop = self.r.state(_N_SPLIT, -1, next)
            var body = self.compile(t, kid, loop)
            if body < 0:
                return -1
            self.r.x[loop] = body
            at = loop
        else:
            # Each optional copy: take it, or leave the repetition. Leaving
            # goes straight to `next`, not to the following copy's split:
            # that chain put every remaining copy in each thread's closure,
            # so `^x{1,N}$` cost N states per position (N^2 for a text of
            # N characters, in time and in the DFA's cache).
            #
            # Where the operand is a single set, the copies are marked as
            # one chain (`Regex.chain`): a search keeps one thread among
            # them (`_keep_longest`). Two copies at least: one has nothing
            # to be kept in place of.
            var chain = -1
            if hi - lo >= 2 and t.hir[kid].kind == _H_SET:
                chain = self.r.chains
                self.r.chains += 1
            for _ in range(hi - lo):
                var states = len(self.r.kind)
                var body = self.compile(t, kid, at)
                if body < 0:
                    return -1
                if body == at and len(self.r.kind) == states:
                    break  # an empty operand: every further copy is nothing too
                if chain >= 0:
                    self.r.chain[body] = chain
                at = self.r.state(_N_SPLIT, body, next)
        for _ in range(lo):
            var states = len(self.r.kind)
            var body = self.compile(t, kid, at)
            if body < 0:
                return -1
            if body == at and len(self.r.kind) == states:
                # An empty operand (`(?:){4294967295}`): no copy adds a state,
                # so MAX_STATES never stops the loop. One copy says it all.
                break
            at = body
        return at


def _classes(mut r: Regex) -> Int:
    """The DFA's equivalence classes: characters no set and no look tells
    apart share one."""
    var edges = List[Int]()
    var unicode_word = False
    # Each set's edges once: a repetition's copies share their set, and
    # `\\w{40000}` would otherwise list \\w's 1500 edges 40 000 times.
    var listed = List[Bool](length=len(r.sets), fill=False)
    for i in range(len(r.kind)):
        if r.kind[i] == _N_SET:
            if listed[r.x[i]]:
                continue
            listed[r.x[i]] = True
            ref set = r.sets[r.x[i]]
            for j in range(len(set) // 2):
                edges.append(set[2 * j])
                edges.append(set[2 * j + 1] + 1)
        elif r.kind[i] == _N_LOOK and r.y[i] >= _L_WORD_UNICODE and (r.y[i] == _L_WORD_UNICODE or r.y[i] == _L_WORD_UNICODE_NOT or r.y[i] == _L_START_UNICODE or r.y[i] == _L_END_UNICODE or r.y[i] == _L_START_HALF_UNICODE or r.y[i] == _L_END_HALF_UNICODE):
            unicode_word = True
    for e in [0x0A, 0x0B, 0x0D, 0x0E, 0x30, 0x3A, 0x41, 0x5B, 0x5F, 0x60, 0x61, 0x7B, 0x80]:
        edges.append(e)
    if unicode_word:
        for j in range(len(r.word) // 2):
            edges.append(r.word[2 * j])
            edges.append(r.word[2 * j + 1] + 1)
    _sort_ints(edges)
    r.bounds.clear()
    for e in edges:
        if e > 0 and e <= MAX_SCALAR and (len(r.bounds) == 0 or r.bounds[len(r.bounds) - 1] != e):
            r.bounds.append(e)
    r.reps = [0]
    for b in r.bounds:
        r.reps.append(b)
    r.class_bits = List[Int]()
    for c in r.reps:
        r.class_bits.append(r._bits(c))
    return len(edges)


def compile_regex(pattern: StringSpan) -> Regex:
    """Compile `pattern` with Pydantic's semantics: `ok`, or refused
    (`size` set for a size refusal) with `message`."""
    var work = 0
    return _compile(pattern, work)


def _compile(pattern: StringSpan, mut work: Int) -> Regex:
    """`compile_regex`. `work` is left at what it took after the parse
    (for the tests): the compiler's steps and the class edges listed."""
    var p = _Parser(pattern)
    var root = p.parse()
    var r = Regex()
    if root < 0:
        r.message = p.error.copy()
        return r^
    if not _nest_ok(p, root):
        r.message = String("exceeds the nest limit of ", NEST_LIMIT)
        return r^
    var t = _Translator()
    var h = t.node(p, root)
    if h < 0:
        r.message = t.error.copy()
        return r^
    var c = _Compiler()
    c.r.sets = t.sets.copy()
    var done = c.r.state(_N_MATCH, 0)
    var start = c.compile(t, h, done)
    work = c.calls
    if start < 0 or c.too_big:
        r.size = True
        r.message = String("compiled pattern exceeds ", MAX_STATES, " states")
        return r^
    c.r.start = start
    c.r.ok = True
    c.r.word = _perl_word()
    work += _classes(c.r)
    var out = Regex()
    swap(out, c.r)
    return out^
