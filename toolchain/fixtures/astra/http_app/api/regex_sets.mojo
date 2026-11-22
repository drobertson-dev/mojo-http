"""Sorted scalar intervals and lookup of the pinned Unicode 16 regex data.

The tables are shared generated data. Set algebra, decoding and lookups here
are native implementations; no foreign regex engine is linked.
"""
from .regex_unicode import (
    GC_NAMES,
    GC_DATA,
    SC_NAMES,
    SC_DATA,
    SCX_NAMES,
    SCX_DATA,
    BOOL_NAMES,
    BOOL_DATA,
    AGE_NAMES,
    AGE_DATA,
    GCB_NAMES,
    GCB_DATA,
    WB_NAMES,
    WB_DATA,
    SB_NAMES,
    SB_DATA,
    PERL_WORD,
    PERL_SPACE,
    PERL_DECIMAL,
    SIMPLE_FOLDS,
    PROPERTY_NAMES,
    PROPERTY_VALUES,
)


@fieldwise_init
struct Interval(Copyable):
    var lo: Int
    var hi: Int


struct Ranges(Copyable):
    var values: List[Interval]

    def __init__(out self):
        self.values = List[Interval]()

    def append(mut self, lo: Int, hi: Int):
        # Callers append in increasing order. Coalesce adjacent intervals.
        if hi < lo:
            return
        if len(self.values) and lo <= self.values[len(self.values) - 1].hi + 1:
            self.values[len(self.values) - 1].hi = max(
                hi, self.values[len(self.values) - 1].hi
            )
        else:
            self.values.append(Interval(lo, hi))

    def contains(self, value: Int) -> Bool:
        var lo = 0
        var hi = len(self.values)
        while lo < hi:
            var mid = lo + (hi - lo) // 2
            if value < self.values[mid].lo:
                hi = mid
            elif value > self.values[mid].hi:
                lo = mid + 1
            else:
                return True
        return False


def interval(lo: Int, hi: Int) -> Ranges:
    var out = Ranges()
    out.append(lo, hi)
    return out^


def unite(a: Ranges, b: Ranges) -> Ranges:
    var out = Ranges()
    var i = 0
    var j = 0
    while i < len(a.values) or j < len(b.values):
        if j == len(b.values) or (
            i < len(a.values) and a.values[i].lo <= b.values[j].lo
        ):
            out.append(a.values[i].lo, a.values[i].hi)
            i += 1
        else:
            out.append(b.values[j].lo, b.values[j].hi)
            j += 1
    return out^


def intersect(a: Ranges, b: Ranges) -> Ranges:
    var out = Ranges()
    var i = 0
    var j = 0
    while i < len(a.values) and j < len(b.values):
        out.append(
            max(a.values[i].lo, b.values[j].lo),
            min(a.values[i].hi, b.values[j].hi),
        )
        if a.values[i].hi < b.values[j].hi:
            i += 1
        else:
            j += 1
    return out^


def subtract(a: Ranges, b: Ranges) -> Ranges:
    var out = Ranges()
    var j = 0
    for r in a.values:
        var at = r.lo
        while j < len(b.values) and b.values[j].hi < at:
            j += 1
        var k = j
        while k < len(b.values) and b.values[k].lo <= r.hi:
            out.append(at, min(r.hi, b.values[k].lo - 1))
            at = max(at, b.values[k].hi + 1)
            k += 1
        out.append(at, r.hi)
    return out^


def complement(a: Ranges, unicode: Bool = True) -> Ranges:
    var all = interval(0, 255)
    if unicode:
        all = interval(0, 0xD7FF)
        all.append(0xE000, 0x10FFFF)
    return subtract(all, a)


def _number(text: StringSpan, mut at: Int) -> Int:
    comptime MORE = "abcdefghijklmnopqrstuvwxyz!#$%&*"
    comptime TERM = "0123456789ABCDEFGHIJKLMNOPQRSTUV"
    var value = 0
    var b = text.as_bytes()
    while at < len(b):
        var c = b[at]
        at += 1
        for i in range(32):
            if c == TERM.as_bytes()[i]:
                return value * 32 + i
        for i in range(32):
            if c == MORE.as_bytes()[i]:
                value = value * 32 + i
                break
    return value


def decode_ranges(text: StringSpan) -> Ranges:
    var out = Ranges()
    var at = 0
    var previous = -1
    while at < text.byte_length():
        var lo = previous + 1 + _number(text, at)
        var hi = lo + _number(text, at)
        out.append(lo, hi)
        previous = hi
    return out^


def normalize_name(text: StringSpan) -> String:
    var out = String()
    var b = text.as_bytes()
    var prefix = (
        len(b) >= 2
        and (b[0] == 73 or b[0] == 105)
        and (b[1] == 83 or b[1] == 115)
    )
    for i in range(2 if prefix else 0, len(b)):
        var c = Int(b[i])
        if c == 45 or c == 95 or c == 32 or c > 127:
            continue
        if 65 <= c <= 90:
            c += 32
        out += chr(c)
    if prefix and out == "c":
        return "isc"
    return out^


def _alias(entries: StringSpan, name: StringSpan) -> String:
    for entry in String(entries).split(","):
        var parts = entry.split("=")
        if len(parts) == 2 and parts[0] == name:
            return String(parts[1])
    return String()


def _value_alias(property: StringSpan, name: StringSpan) -> String:
    for family in String(PROPERTY_VALUES).split(";"):
        var parts = family.split(":")
        if len(parts) == 2 and parts[0] == property:
            return _alias(parts[1], name)
    return String()


def _table(
    names: StringSpan, data: StringSpan, name: StringSpan
) raises -> Ranges:
    var labels = String(names).split(",")
    var sets = String(data).split("|")
    for i in range(len(labels)):
        if labels[i] == name:
            return decode_ranges(sets[i])
    raise Error("syntax: unknown Unicode property value")


def _category(name: StringSpan) raises -> Ranges:
    if name == "Any":
        return complement(Ranges())
    if name == "ASCII":
        return interval(0, 127)
    if name == "Assigned":
        return complement(_category("Unassigned"))
    var members: String
    if name == "Letter":
        members = "Lowercase_Letter,Uppercase_Letter,Titlecase_Letter,Modifier_Letter,Other_Letter"
    elif name == "Cased_Letter":
        members = "Lowercase_Letter,Uppercase_Letter,Titlecase_Letter"
    elif name == "Mark":
        members = "Nonspacing_Mark,Spacing_Mark,Enclosing_Mark"
    elif name == "Number":
        members = "Decimal_Number,Letter_Number,Other_Number"
    elif name == "Punctuation":
        members = "Connector_Punctuation,Dash_Punctuation,Open_Punctuation,Close_Punctuation,Initial_Punctuation,Final_Punctuation,Other_Punctuation"
    elif name == "Symbol":
        members = "Math_Symbol,Currency_Symbol,Modifier_Symbol,Other_Symbol"
    elif name == "Separator":
        members = "Space_Separator,Line_Separator,Paragraph_Separator"
    elif name == "Other":
        members = "Control,Format,Private_Use,Unassigned"
    else:
        return _table(GC_NAMES, GC_DATA, name)
    var out = Ranges()
    for member in members.split(","):
        out = unite(out, _table(GC_NAMES, GC_DATA, member))
    return out^


def _binary(name: StringSpan) raises -> Ranges:
    if name == "Any":
        return complement(Ranges())
    if name == "ASCII":
        return interval(0, 127)
    if name == "Assigned":
        return complement(_category("Unassigned"))
    return _table(BOOL_NAMES, BOOL_DATA, name)


def property_set(name: StringSpan, value: StringSpan = "") raises -> Ranges:
    var normalized = normalize_name(name)
    if not value.byte_length():
        if normalized == "any":
            return _binary("Any")
        if normalized == "ascii":
            return _binary("ASCII")
        if normalized == "assigned":
            return _binary("Assigned")
        if normalized != "cf" and normalized != "sc" and normalized != "lc":
            var prop = _alias(PROPERTY_NAMES, normalized)
            if prop.byte_length():
                return _binary(prop)
        var category = _value_alias("General_Category", normalized)
        if category.byte_length():
            return _category(category)
        var script = _value_alias("Script", normalized)
        if script.byte_length():
            return _table(SC_NAMES, SC_DATA, script)
        raise Error("syntax: unknown Unicode property")
    var prop = _alias(PROPERTY_NAMES, normalized)
    var normalized_value = normalize_name(value)
    if prop == "General_Category":
        if normalized_value == "any":
            return _category("Any")
        if normalized_value == "ascii":
            return _category("ASCII")
        if normalized_value == "assigned":
            return _category("Assigned")
    var canonical = _value_alias(prop, normalized_value)
    if not canonical.byte_length():
        raise Error("syntax: unknown Unicode property value")
    if prop == "General_Category":
        return _category(canonical)
    if prop == "Script":
        return _table(SC_NAMES, SC_DATA, canonical)
    if prop == "Script_Extensions":
        return _table(SCX_NAMES, SCX_DATA, canonical)
    if prop == "Grapheme_Cluster_Break":
        return _table(GCB_NAMES, GCB_DATA, canonical)
    if prop == "Word_Break":
        return _table(WB_NAMES, WB_DATA, canonical)
    if prop == "Sentence_Break":
        return _table(SB_NAMES, SB_DATA, canonical)
    if prop == "Age":
        var parts = canonical.split("_")
        var major = Int(String(parts[0])[byte=1:])
        var minor = Int(parts[1])
        var out = Ranges()
        for label in String(AGE_NAMES).split(","):
            var age = label.split("_")
            var m = Int(String(age[0])[byte=1:])
            var n = Int(age[1])
            if m < major or (m == major and n <= minor):
                out = unite(out, _table(AGE_NAMES, AGE_DATA, label))
        return out^
    raise Error("syntax: unsupported Unicode property")


def perl_set(kind: Int, unicode: Bool) -> Ranges:
    if unicode:
        if kind == 100:
            return decode_ranges(PERL_DECIMAL)
        if kind == 115:
            return decode_ranges(PERL_SPACE)
        return decode_ranges(PERL_WORD)
    if kind == 100:
        return interval(48, 57)
    if kind == 115:
        var out = interval(9, 13)
        out.append(32, 32)
        return out^
    var out = interval(48, 57)
    out.append(65, 90)
    out.append(95, 95)
    out.append(97, 122)
    return out^


def folded(source: Ranges, unicode: Bool) -> Ranges:
    var out = source.copy()
    if not unicode:
        for c in range(65, 91):
            if source.contains(c) or source.contains(c + 32):
                out = unite(out, interval(c, c))
                out = unite(out, interval(c + 32, c + 32))
        return out^
    var at = 0
    var previous = -1
    while at < SIMPLE_FOLDS.byte_length():
        var c = previous + 1 + _number(SIMPLE_FOLDS, at)
        var n = _number(SIMPLE_FOLDS, at)
        var targets = List[Int]()
        var found = source.contains(c)
        for _ in range(n):
            var encoded = _number(SIMPLE_FOLDS, at)
            var target = c + (
                encoded // 2 if encoded % 2 == 0 else -(encoded // 2) - 1
            )
            targets.append(target)
            found = found or source.contains(target)
        if found:
            out = unite(out, interval(c, c))
            for target in targets:
                out = unite(out, interval(target, target))
        previous = c
    return out^
