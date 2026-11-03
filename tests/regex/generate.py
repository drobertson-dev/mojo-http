#!/usr/bin/env python3
"""The shared regex corpus and this core's Unicode tables, for `pattern=`
(handoffs 59-60): Pydantic's string regex semantics, which are Rust's
`regex` crate as pydantic-core bundles it.

The oracle is pydantic 2.14.2 / pydantic-core 2.50.2, whose binary bundles
regex 1.13.1, regex-automata 0.4.18 and regex-syntax 0.8.11. The Unicode
data comes from that regex-syntax itself (its `src/unicode_tables`, made by
ucd-generate from Unicode 16.0.0), not from Python's `unicodedata`, and is
then checked against Pydantic.

    uv run --no-project --with pydantic==2.14.2 --with pydantic-core==2.50.2 \\
        python -I tests/regex/generate.py --crate-file regex-syntax-0.8.11.crate \\
        --crate regex-syntax-0.8.11

Writes, deterministically for a seed:
- tests/regex/corpus.jsonl: one row per (pattern, input), or per refused
  pattern: a stable ID, the pattern, the input, `compile` ("ok", "syntax"
  or "size") and `match`.
- tests/regex/limits.jsonl: where Pydantic's implementation limits fall
  (nesting, compiled size), apart from the corpus: each core records its
  own.
- tests/regex/manifest.json: versions, the crate's checksum, the seed, this
  script's digest, each output's digest, and what was checked.
- mojo_http/api/regex_unicode.mojo: the tables, compressed (see `encode`).

Apache License 2.0, as the rest of mojo-http; mojo-native-http may use it
with attribution. regex-syntax's tables carry the Unicode license
(LICENSE-UNICODE in the crate)."""

import argparse
import hashlib
import json
import random
import re
import sys
import tarfile
import unicodedata
from pathlib import Path

ORACLE = {"pydantic": "2.14.2", "pydantic-core": "2.50.2", "regex": "1.13.1", "regex-automata": "0.4.18", "regex-syntax": "0.8.11"}
CRATE_SHA256 = "d6f6ff9a378485b298a5286656da665ba74413d36db0979633275d2e708145d4"
ROOT = Path(__file__).resolve().parents[2]
MAX = 0x10FFFF


# --------------------------------------------------------------- the crate

_CHAR = re.compile(r"'(\\u\{[0-9a-fA-F]+\}|\\x[0-9a-fA-F]{2}|\\[0nrt'\"\\]|[^'\\])'")
_ESC = {"\\0": 0, "\\n": 10, "\\r": 13, "\\t": 9, "\\'": 39, '\\"': 34, "\\\\": 92}


def rust_char(lit):
    if lit.startswith("\\u{"):
        return int(lit[3:-1], 16)
    if lit.startswith("\\x"):
        return int(lit[2:], 16)
    if lit in _ESC:
        return _ESC[lit]
    assert len(lit) == 1, lit
    return ord(lit)


def range_consts(text):
    """Every `pub const NAME: &'static [(char, char)] = &[...];`."""
    out = {}
    for m in re.finditer(r"pub const (\w+): &'static \[\(char, char\)\] =\s*&\[(.*?)\];", text, re.S):
        chars = [rust_char(c) for c in _CHAR.findall(m.group(2))]
        assert len(chars) % 2 == 0, m.group(1)
        out[m.group(1)] = [(chars[i], chars[i + 1]) for i in range(0, len(chars), 2)]
    return out


def by_name(text):
    m = re.search(r"pub const BY_NAME: &'static \[\(&'static str, &'static \[\(char, char\)\]\)\] =\s*&\[(.*?)\];", text, re.S)
    return re.findall(r'\("([^"]+)",\s*(\w+)\)', m.group(1))


def named_tables(path):
    text = path.read_text()
    consts = range_consts(text)
    return {name: consts[ident] for name, ident in by_name(text)}


def load_crate(crate):
    t = crate / "src" / "unicode_tables"
    names = re.findall(r'\("([^"]+)", "([^"]+)"\)', (t / "property_names.rs").read_text())
    values = {}
    pv = (t / "property_values.rs").read_text()
    for m in re.finditer(r'\(\s*"(\w+)",\s*&\[(.*?)\],\s*\)', pv, re.S):
        values[m.group(1)] = re.findall(r'\("([^"]+)", "([^"]+)"\)', m.group(2))
    fold = []
    ft = (t / "case_folding_simple.rs").read_text()
    for m in re.finditer(r"\((" + _CHAR.pattern + r"), &\[(.*?)\]\)", ft):
        fold.append((rust_char(m.group(2)), [rust_char(c) for c in _CHAR.findall(m.group(3))]))
    tables = {
        "gc": named_tables(t / "general_category.rs"),
        "sc": named_tables(t / "script.rs"),
        "scx": named_tables(t / "script_extension.rs"),
        "bool": named_tables(t / "property_bool.rs"),
        "age": named_tables(t / "age.rs"),
        "gcb": named_tables(t / "grapheme_cluster_break.rs"),
        "wb": named_tables(t / "word_break.rs"),
        "sb": named_tables(t / "sentence_break.rs"),
    }
    perl = {
        "word": range_consts((t / "perl_word.rs").read_text())["PERL_WORD"],
        "space": range_consts((t / "perl_space.rs").read_text())["WHITE_SPACE"],
        "decimal": range_consts((t / "perl_decimal.rs").read_text())["DECIMAL_NUMBER"],
    }
    version = re.search(r"Unicode version: ([\d.]+)\.", (t / "age.rs").read_text()).group(1)
    return names, values, fold, tables, perl, version


# ------------------------------------------------------------- range sets


def normalize(ranges):
    out = []
    for s, e in sorted(ranges):
        if out and s <= out[-1][1] + 1:
            out[-1] = (out[-1][0], max(out[-1][1], e))
        else:
            out.append((s, e))
    return out


def union(*sets):
    return normalize([r for s in sets for r in s])


def contains(ranges, c):
    lo, hi = 0, len(ranges)
    while lo < hi:
        mid = (lo + hi) // 2
        if ranges[mid][1] < c:
            lo = mid + 1
        elif ranges[mid][0] > c:
            hi = mid
        else:
            return True
    return False


GROUPS = {
    "Cased_Letter": ["Uppercase_Letter", "Lowercase_Letter", "Titlecase_Letter"],
    "Letter": ["Uppercase_Letter", "Lowercase_Letter", "Titlecase_Letter", "Modifier_Letter", "Other_Letter"],
    "Mark": ["Nonspacing_Mark", "Spacing_Mark", "Enclosing_Mark"],
    "Number": ["Decimal_Number", "Letter_Number", "Other_Number"],
    "Punctuation": ["Connector_Punctuation", "Dash_Punctuation", "Open_Punctuation", "Close_Punctuation",
                    "Initial_Punctuation", "Final_Punctuation", "Other_Punctuation"],
    "Symbol": ["Math_Symbol", "Currency_Symbol", "Modifier_Symbol", "Other_Symbol"],
    "Separator": ["Space_Separator", "Line_Separator", "Paragraph_Separator"],
    "Other": ["Control", "Format", "Surrogate", "Private_Use", "Unassigned"],
}


def check_crate(tables, perl):
    """What the Mojo tables leave out must be derivable from what they
    keep: the grouped general categories from the leaves, Decimal_Number
    and White_Space from the Perl classes."""
    gc = tables["gc"]
    # The crate has no Surrogate table (so `\p{Cs}` is refused), but its
    # Other includes the surrogates. Matching never sees one.
    leaf = lambda name: [(0xD800, 0xDFFF)] if name == "Surrogate" else gc.get(name, [])
    for group, leaves in GROUPS.items():
        got = union(*[leaf(name) for name in leaves])
        assert got == normalize(gc[group]), f"{group} isn't the union of its leaves"
    assert normalize(perl["decimal"]) == normalize(gc["Decimal_Number"]), "Decimal_Number"
    if "White_Space" in tables["bool"]:
        assert normalize(perl["space"]) == normalize(tables["bool"]["White_Space"]), "White_Space"
    return [k for k in gc if k not in GROUPS]


# ---------------------------------------------------------------- encoding

TERM = "0123456789ABCDEFGHIJKLMNOPQRSTUV"
MORE = "abcdefghijklmnopqrstuvwxyz!#$%&*"


def encode_number(n):
    """Base 32, most significant first: each digit but the last from MORE,
    the last from TERM. Printable, and no quote or backslash."""
    assert n >= 0
    digits = []
    while True:
        digits.append(n & 31)
        n >>= 5
        if n == 0:
            break
    digits.reverse()
    return "".join(MORE[d] for d in digits[:-1]) + TERM[digits[-1]]


def encode(ranges):
    """A range set as numbers: for each range, the gap after the previous
    one's end (the first: its start), then its length minus one."""
    out, prev = [], -1
    for s, e in normalize(ranges):
        out.append(encode_number(s - prev - 1))
        out.append(encode_number(e - s))
        prev = e
    return "".join(out)


def decode(text):
    numbers, n = [], 0
    for ch in text:
        if ch in MORE:
            n = n * 32 + MORE.index(ch)
        else:
            numbers.append(n * 32 + TERM.index(ch))
            n = 0
    out, prev = [], -1
    for i in range(0, len(numbers), 2):
        s = prev + 1 + numbers[i]
        e = s + numbers[i + 1]
        out.append((s, e))
        prev = e
    return out


def zigzag(n):
    return n * 2 if n >= 0 else -n * 2 - 1


def encode_folds(fold):
    """Each character with simple case folds: the gap from the previous
    one, the count, then each fold as a zigzag offset from it."""
    out, prev = [], -1
    for c, targets in sorted(fold):
        out.append(encode_number(c - prev - 1))
        out.append(encode_number(len(targets)))
        out.extend(encode_number(zigzag(t - c)) for t in targets)
        prev = c
    return "".join(out)


def mojo_string(name, text, doc):
    lines = [f"comptime {name} = ("]
    for i in range(0, len(text), 96):
        lines.append(f'    "{text[i:i + 96]}"')
    lines.append(")")
    lines.append(f'"""{doc}"""')
    return "\n".join(lines) + "\n"


def emit_mojo(path, names, values, fold, tables, perl, version, leaves):
    families = [
        ("GC", "general categories (the leaves; the groups are unions of them)", {k: tables["gc"][k] for k in leaves}),
        ("SC", "scripts", tables["sc"]),
        ("SCX", "script extensions", tables["scx"]),
        ("BOOL", "boolean properties", tables["bool"]),
        ("AGE", "ages, each version's additions only (an age query is the union up to it)", tables["age"]),
        ("GCB", "grapheme cluster breaks", tables["gcb"]),
        ("WB", "word breaks", tables["wb"]),
        ("SB", "sentence breaks", tables["sb"]),
    ]
    parts = [
        "# DO NOT EDIT: written by tests/regex/generate.py from regex-syntax "
        f"{ORACLE['regex-syntax']}'s unicode_tables\n# (ucd-generate, Unicode {version}), the crate Pydantic "
        f"{ORACLE['pydantic']}'s regex engine bundles. Range sets\n# are encoded as `encode` there describes: "
        "base-32 numbers, gap then length, a\n# segment per name, segments split by `|`. The data is Unicode's "
        "(Unicode license,\n# LICENSE-UNICODE in the crate).\n\n",
        f'comptime UNICODE_VERSION = "{version}"\n\n',
    ]
    for key, doc, table in families:
        order = sorted(table)
        parts.append(f'comptime {key}_NAMES = "{",".join(order)}"\n')
        parts.append(mojo_string(f"{key}_DATA", "|".join(encode(table[k]) for k in order), doc))
        parts.append("\n")
    for key, doc in (("word", "word characters"), ("space", "white space"), ("decimal", "digits")):
        parts.append(mojo_string(f"PERL_{key.upper()}", encode(perl[key]), f"Perl's {doc} class, Unicode's."))
        parts.append("\n")
    parts.append(mojo_string("SIMPLE_FOLDS", encode_folds(fold), "Simple case folding, every pair (CaseFolding.txt C and S)."))
    parts.append("\n")
    parts.append(mojo_string("PROPERTY_NAMES", ",".join(f"{a}={c}" for a, c in names),
                             "Property name aliases, normalized (UAX44-LM3), to canonical names."))
    parts.append("\n")
    parts.append(mojo_string("PROPERTY_VALUES",
                             ";".join(p + ":" + ",".join(f"{a}={c}" for a, c in vals) for p, vals in sorted(values.items())),
                             "Each property's value aliases, normalized, to canonical values."))
    path.write_text("".join(parts))
    return {key: len(table) for key, _, table in families}


# ------------------------------------------------------------------ oracle


class Oracle:
    def __init__(self):
        import pydantic
        import pydantic_core
        from pydantic import Field, TypeAdapter, ValidationError
        from typing import Annotated

        assert pydantic.VERSION == ORACLE["pydantic"], pydantic.VERSION
        assert pydantic_core.__version__ == ORACLE["pydantic-core"], pydantic_core.__version__
        self.TypeAdapter, self.Field, self.Annotated, self.ValidationError = TypeAdapter, Field, Annotated, ValidationError
        self.cache = {}

    def compile(self, pattern):
        """("ok", validator) or (kind, message): kind "syntax" or "size"."""
        if pattern not in self.cache:
            try:
                ta = self.TypeAdapter(self.Annotated[str, self.Field(pattern=pattern)])
                self.cache[pattern] = ("ok", ta)
            except Exception as e:
                text = str(e)
                kind = "size" if "exceeds size limit" in text else "syntax"
                self.cache[pattern] = (kind, text)
            if len(self.cache) > 20000:
                self.cache.clear()
        return self.cache[pattern]

    def match(self, pattern, text):
        kind, v = self.compile(pattern)
        if kind != "ok":
            return None
        try:
            v.validate_python(text)
            return True
        except self.ValidationError as e:
            assert e.errors()[0]["type"] == "string_pattern_mismatch", e.errors()
            return False


def scalars_near(ranges, rng, extra):
    """Test points for a range set: each range's ends and their
    neighbours, and some random scalar values."""
    points = set()
    for s, e in ranges:
        points.update((s - 1, s, e, e + 1))
    points.update(rng.randrange(0, MAX + 1) for _ in range(extra))
    return sorted(c for c in points if 0 <= c <= MAX and not 0xD800 <= c <= 0xDFFF)


# The properties regex-syntax queries by value (`\p{gc=Lu}`), by their
# keys in the corpus and the tables.
VALUE_PROPERTIES = {"General_Category": "gc", "Script": "sc", "Script_Extensions": "scx", "Age": "age",
                    "Grapheme_Cluster_Break": "gcb", "Word_Break": "wb", "Sentence_Break": "sb"}


def check_tables(oracle, tables, perl, values, names, fold, rng):
    """Every table against Pydantic at its ends and random points; every
    property name alias and value alias, in several spellings (see
    `aliases` in the result); every fold pair both ways. Nothing here but
    the table points draws from `rng`, so the corpus after doesn't move."""
    checked = {"tables": 0, "points": 0, "folds": 0}
    aliases = {
        "boolean_names": {"aliases": 0, "checks": 0,
                          "spellings": "as listed, upper case, an Is prefix, the long form, the long form spaced"},
        "value_property_names": {"aliases": 0, "values": 0, "checks": 0,
                                 "spellings": "as listed, the long form, the long form in upper case, the long form spaced",
                                 "with": "every value that has a table"},
        "value_aliases": {"records": 0, "checks": 0, "spellings": "as listed, and upper case with spaces (compiles)"},
        "unsupported_names": {"aliases": 0, "refused": 0, "form": "name=x"},
    }
    queries = []
    for key, prefix in (("gc", "gc"), ("sc", "sc"), ("scx", "scx"), ("gcb", "gcb"), ("wb", "wb"), ("sb", "sb")):
        for name, ranges in tables[key].items():
            queries.append((f"\\p{{{prefix}={name}}}", normalize(ranges)))
    for name, ranges in tables["bool"].items():
        queries.append((f"\\p{{{name}}}", normalize(ranges)))
    cumulative = []
    for _, v in sorted(((float(v[1:].replace("_", ".")), v) for v in tables["age"])):
        cumulative = union(cumulative, tables["age"][v])
        queries.append((f"\\p{{age={v}}}", cumulative))
    queries += [(r"\w", normalize(perl["word"])), (r"\s", normalize(perl["space"])), (r"\d", normalize(perl["decimal"]))]
    checked["unreachable"] = []
    reachable = {canon for _, canon in names}
    for pattern, ranges in queries:
        anchored = "^" + pattern + "$"
        if oracle.compile(anchored)[0] != "ok":
            # A table no alias resolves to (the crate's InCB, whose
            # property is Indic_Conjunct_Break): refused, so left out.
            name = pattern[3:-1]
            assert name in tables["bool"] and name not in reachable, pattern
            checked["unreachable"].append(name)
            continue
        for c in scalars_near(ranges, rng, 40):
            want = contains(ranges, c)
            got = oracle.match(anchored, chr(c))
            assert got == want, f"{pattern} at U+{c:04X}: Pydantic {got}, table {want}"
            checked["points"] += 1
        checked["tables"] += 1
    # Aliases: each as listed (normalized) and in a spelling with case,
    # underscores and spaces put back, must name the same set.
    sample = [0x41, 0x61, 0x3B1, 0x5D0, 0x627, 0x4E00, 0x1F600, 0x30, 0x660, 0x20, 0xA0, 0x10FFFF]
    def same_set(p, q):
        return all(oracle.match("^" + p + "$", chr(c)) == oracle.match("^" + q + "$", chr(c)) for c in sample)
    def family_of(key):
        return tables[key] if key != "gc" else dict(tables["gc"], Any=1, Assigned=1, ASCII=1)
    for alias, canon in names:
        if canon in tables["bool"]:
            aliases["boolean_names"]["aliases"] += 1
            for spelled in (alias, alias.upper(), "Is" + alias, canon, canon.replace("_", " ")):
                p = f"\\p{{{spelled}}}"
                assert oracle.compile(p)[0] == "ok", p
                assert same_set(p, f"\\p{{{canon}}}"), (p, canon)
                aliases["boolean_names"]["checks"] += 1
        elif canon in VALUE_PROPERTIES:
            # The property's own name, in each spelling, with each of its
            # values against the key the corpus uses.
            key = VALUE_PROPERTIES[canon]
            aliases["value_property_names"]["aliases"] += 1
            for value in sorted(family_of(key)):
                for spelled in (alias, canon, canon.upper(), canon.replace("_", " ")):
                    p = f"\\p{{{spelled}={value}}}"
                    assert oracle.compile(p)[0] == "ok", p
                    assert same_set(p, f"\\p{{{key}={value}}}"), (p, key, value)
                    aliases["value_property_names"]["checks"] += 1
        else:
            # A property regex-syntax doesn't support (Block, Bidi_Class,
            # ...): refused with a value. (Alone, some alias another value:
            # Lowercase_Mapping's `lc` is also gc=LC.)
            aliases["unsupported_names"]["aliases"] += 1
            p = f"\\p{{{alias}=x}}"
            assert oracle.compile(p)[0] == "syntax", p
            aliases["unsupported_names"]["refused"] += 1
    aliases["value_property_names"]["values"] = sum(len(family_of(k)) for k in set(VALUE_PROPERTIES.values()))
    for prop, vals in values.items():
        key = VALUE_PROPERTIES.get(prop)
        if key is None:
            continue
        family = family_of(key)
        for alias, canon in vals:
            p, q = f"\\p{{{key}={alias}}}", f"\\p{{{key}={canon}}}"
            if canon not in family:
                # A value with no table (Age's Unassigned, gc's Surrogate):
                # refused, as the crate's lookup fails.
                assert oracle.compile(p)[0] == "syntax", p
                checked.setdefault("values_without_tables", []).append(f"{key}={canon}")
                continue
            assert oracle.compile(p)[0] == "ok", p
            assert same_set(p, q), (p, q)
            spaced = f"\\p{{ {key} = {alias.upper()} }}"
            assert oracle.compile(spaced)[0] == "ok", spaced
            aliases["value_aliases"]["records"] += 1
            aliases["value_aliases"]["checks"] += 2
    for c, targets in fold:
        for t in targets:
            pc = "(?i)^" + esc(c) + "$"
            assert oracle.match(pc, chr(t)), f"(?i) U+{c:04X} should match U+{t:04X}"
            checked["folds"] += 1
    checked["aliases"] = aliases
    return checked


def esc(c):
    return "\\x{%X}" % c


# ------------------------------------------------------------------ corpus

# Each case: a pattern, then inputs. One or more per syntax feature, and
# the refusals. Inputs are chosen to sit on each feature's edges.
CASES = [
    # literals and escapes
    ("abc", ["abc", "xabcx", "ab", ""]),
    (r"a\.b", ["a.b", "axb"]),
    (r"\*\+\?\(\)\[\]\{\}\|\^\$\\", ["*+?()[]{}|^$\\"]),
    (r"\x41\x{1F600}\u0042\u{43}\U0001F601\U{1F602}", ["A😀BC😁😂"]),
    (r"\n\t\r\a\f\v", ["\n\t\r\x07\x0c\x0b"]),
    (r"\-\&\~\#", ["-&~#"]),
    (r"\0", ["\x00"]),
    (r"\1", ["a"]),
    (r"\8", ["8"]),
    (r"\e", ["\x1b"]),
    (r"\Q", ["Q"]),
    (r"\x{110000}", ["a"]),
    (r"\x{D800}", ["a"]),
    (r"\u{D7FF}\u{E000}", ["\ud7ff\ue000"]),
    (r"\xF", ["a"]),
    ("é", ["é", "e\u0301", "É"]),
    # the dot and perl classes
    (".", ["a", "\n", "", "😀"]),
    ("^.$", ["a", "\n", "😀", "\r"]),
    ("(?s)^.$", ["\n"]),
    ("(?R)^.$", ["\r", "\n", "a"]),
    ("(?Rs)^.$", ["\r"]),
    (r"^\d+$", ["0123", "٣", "１２", "x"]),
    (r"^\D$", ["a", "1", "٣"]),
    (r"^\w+$", ["été", "a_1", "Ⓐ", "a-b", "\u200d"]),
    (r"^\W$", [" ", "a", "-"]),
    (r"^\s$", [" ", "\u00a0", "\u2028", "\u200b", "\x85", "\x1c"]),
    (r"^\S$", ["a", " "]),
    (r"(?-u:\w+)", ["abc", "été"]),
    (r"^(?-u:\w)$", ["é", "a"]),
    (r"(?-u:\d)", ["5", "٣"]),
    (r"(?-u:\s)", [" ", "\u00a0"]),
    (r"(?-u:.)", ["a"]),
    (r"(?-u:\xFF)", ["ÿ"]),
    (r"(?-u:\x7F)", ["\x7f"]),
    (r"(?-u:[^a])", ["b"]),
    (r"(?-u:\W)", ["!"]),
    (r"(?-u)(?s:.)", ["a"]),
    # classes
    ("^[abc]$", ["a", "d"]),
    ("^[^abc]$", ["d", "a", "\n"]),
    ("^[a-z]$", ["m", "M"]),
    ("[z-a]", ["a"]),
    ("^[]a]$", ["]", "a"]),
    ("^[^]a]$", ["b", "]"]),
    ("^[a-]$", ["-", "a"]),
    ("^[-a]$", ["-"]),
    ("^[a&&b]$", ["a", "b"]),
    ("^[a-z&&[^aeiou]]+$", ["bcd", "bad"]),
    ("^[a-z--[aeiou]]+$", ["bcd", "bad"]),
    ("^[a-z~~[m-z0-9]]+$", ["abc", "mno", "05"]),
    (r"^[\d\s]+$", ["1 2", "a"]),
    ("^[[:alpha:]]+$", ["abc", "é"]),
    ("^[[:^alpha:]]$", ["1", "a"]),
    ("^[[:word:]]$", ["_", "é"]),
    ("[[:foo:]]", ["a"]),
    ("^[a[bc]]$", ["c"]),
    ("[]", ["a"]),
    ("[^]", ["a"]),
    (r"^[\w&&\p{Greek}]+$", ["αβ", "ab"]),
    (r"^[\x00-\x{10FFFF}]$", ["\U0010ffff"]),
    (r"[\u{D800}]", ["a"]),
    (r"^[\p{L}--\p{Lu}]$", ["a", "A"]),
    ("[a", ["a"]),
    ("a]", ["a]"]),
    (r"^[\]]$", ["]"]),
    (r"^[\[]$", ["["]),
    ("^[&&a]$", ["a", "&"]),
    ("^[a&&]$", ["a"]),
    ("^[--a]$", ["a", "-"]),
    ("^[~]$", ["~"]),
    ("^[a-a]$", ["a"]),
    (r"^[\--z]$", ["-", "a"]),
    ("^[!-#]$", ["\"", "$"]),
    # Unicode properties
    (r"^\pL$", ["a", "1"]),
    (r"^\p{L}$", ["é"]),
    (r"^\PL$", ["1", "a"]),
    (r"^\P{L}$", ["1"]),
    (r"^\p{^L}$", ["1", "a"]),
    (r"^\P{^L}$", ["a"]),
    (r"^\p{gc=Lu}$", ["A", "a"]),
    (r"^\p{gc:Lu}$", ["A"]),
    (r"^\p{gc!=Lu}$", ["a", "A"]),
    (r"^\p{General_Category=Uppercase_Letter}$", ["A"]),
    (r"^\p{Greek}+$", ["αβγ", "abc"]),
    (r"^\p{IsGreek}$", ["α"]),
    (r"^\p{sc=Greek}$", ["α", "\u0342"]),
    (r"^\p{scx=Greek}$", ["\u0342", "α"]),
    (r"^\p{Script_Extensions=Greek}$", ["\u0342"]),
    (r"^\p{ L }$", ["a"]),
    (r"^\p{Age=3.0}$", ["a", "\U0001F600"]),
    (r"^\p{age=V3_0}$", ["a"]),
    (r"^\p{Any}$", ["\U0010ffff"]),
    (r"^\p{Assigned}$", ["a", "\U0010ffff"]),
    (r"^\p{ASCII}$", ["a", "é"]),
    (r"^\p{Emoji}$", ["😀", "a", "1"]),
    (r"^\p{alpha}$", ["Ⓐ", "1"]),
    (r"^\p{White_Space}$", ["\u2028", "\u200b"]),
    (r"^\p{wb=ALetter}$", ["a", "1"]),
    (r"^\p{gcb=CR}$", ["\r"]),
    (r"^\p{sb=ATerm}$", ["."]),
    (r"^\p{Lc}$", ["a"]),
    (r"^\p{LC}$", ["a", "ʰ"]),
    (r"^\p{cf}$", ["a"]),
    (r"^\p{sc}$", ["$"]),
    (r"^\p{isc}$", ["\x00"]),
    (r"^\p{Nope}$", ["a"]),
    (r"\p{sc=Nope}", ["a"]),
    (r"\p{blk=Basic_Latin}", ["a"]),
    (r"\p{L", ["a"]),
    (r"\p", ["a"]),
    (r"^\p{Decimal_Number}$", ["٣"]),
    (r"^\p{Cn}$", ["\U0010fffd", "a"]),
    (r"^\p{Other}$", ["\x00", "\U0010fffd"]),
    (r"\p{Cs}", ["a"]),
    (r"\p{Surrogate}", ["a"]),
    # anchors and boundaries
    ("^abc", ["abc", "xabc"]),
    ("abc$", ["xabc", "abc\n"]),
    ("$", [""]),
    ("^$", ["", "\n"]),
    ("(?m)^b", ["a\nb", "ab"]),
    ("(?m)a$", ["a\nb", "ab"]),
    ("(?m)^$", ["a\n\nb", "ab"]),
    ("(?Rm)^b$", ["a\r\nb\r\n", "a\rb"]),
    ("(?Rm)a$", ["a\r", "a\rb"]),
    (r"\Aabc\z", ["abc", "abc\n"]),
    (r"\Z", ["a"]),
    (r"\bfoo\b", ["a foo b", "afoob", "été foo"]),
    (r"\Bfoo", ["afoo", "foo"]),
    (r"\bé", ["é", "aé"]),
    (r"(?-u:\b)é", ["é", "aé", " é"]),
    (r"\<foo\>", ["a foo b", "foob"]),
    (r"\b{start}foo\b{end}", ["foo", "xfoo"]),
    (r"foo\b{start-half}", ["foo bar"]),
    (r"\b{end-half}foo", [" foo", "afoo"]),
    (r"\b{foo}", ["a"]),
    (r"^\b$", ["", "a"]),
    # groups and names
    ("^(a)$", ["a"]),
    ("^(?:a|b)$", ["b"]),
    ("^(?P<name>a)$", ["a"]),
    ("^(?<name>a)$", ["a"]),
    ("(?P<1n>a)", ["a"]),
    ("(?P<n.x>a)", ["a"]),
    ("(?P<n[1]>a)", ["a"]),
    ("(?P<_x>a)", ["a"]),
    ("(?P<é>a)", ["a"]),
    ("(?<n>a)(?<n>b)", ["ab"]),
    ("(?P=n)", ["a"]),
    ("(?P<>a)", ["a"]),
    ("(a", ["a"]),
    ("a)", ["a"]),
    ("()", [""]),
    ("(?:)", ["a"]),
    # flags
    ("(?i)abc", ["ABC", "aBc"]),
    ("(?i:a)b", ["Ab", "AB"]),
    ("(?i)a(?-i)b", ["Ab", "AB"]),
    ("(?i)k", ["K", "\u212a"]),
    ("(?i)\u212a", ["k"]),
    ("(?i)ß", ["ẞ", "SS"]),
    ("(?i)straße", ["STRASSE", "STRAẞE"]),
    ("(?i)σ", ["Σ", "ς"]),
    ("(?i)^[a-z]+$", ["ABC", "\u212a", "ſ"]),
    (r"(?i)^\p{Lu}$", ["a", "1"]),
    (r"(?i)^[^a]$", ["A", "b"]),
    (r"(?i)^\x{1E9E}$", ["ß"]),
    ("(?x)a b c", ["abc", "a b c"]),
    ("(?x)a\\ b", ["a b"]),
    ("(?x)a # comment\nb", ["ab"]),
    ("(?x)[a b]", [" ", "b"]),
    ("(?x)a{ 2 }", ["aa"]),
    ("(?x)\\p{ L }", ["a"]),
    ("(?U)a+", ["aaa"]),
    ("(?u)\\w", ["é"]),
    ("(?i-u:k)", ["\u212a", "K"]),
    ("(?a)", ["a"]),
    ("(?i-i)a", ["a"]),
    ("(?ii)a", ["a"]),
    ("(?-)a", ["a"]),
    ("(?)a", ["a"]),
    ("(?i", ["a"]),
    ("(?is:a.)", ["A\n"]),
    ("(?ims-x:^a.)", ["x\nA\n"]),
    # alternation
    ("^a|b$", ["ax", "xb", "x"]),
    ("|a", ["", "x"]),
    ("a|", ["x"]),
    ("a||b", ["x"]),
    ("^(|a)$", ["", "a", "b"]),
    ("^(?:a|ab)c$", ["abc", "ac"]),
    # repetition
    ("^a*$", ["", "aaa", "b"]),
    ("^a+$", ["", "a"]),
    ("^a?$", ["", "a", "aa"]),
    ("^a*?$", ["aa"]),
    ("^a+?$", ["aa"]),
    ("^a??$", ["a"]),
    ("^a{2}$", ["a", "aa", "aaa"]),
    ("^a{2,}$", ["a", "aaaa"]),
    ("^a{2,4}$", ["aaaaa", "aaa"]),
    ("^a{,4}$", ["a{,4}", "aaa"]),
    ("a{4,2}", ["a"]),
    ("^a{2}?$", ["aa"]),
    ("^a{ 2 }$", ["aa", "a{ 2 }"]),
    ("a{", ["a{"]),
    ("a{2", ["a{2"]),
    ("a{x}", ["a{x}"]),
    ("a**", ["a"]),
    ("a*+", ["a"]),
    ("*a", ["a"]),
    ("+", ["+"]),
    ("^(a*)*$", ["", "aaa"]),
    ("^(a|)*b$", ["aab", "b"]),
    ("^(?:)*$", [""]),
    ("^(?:a*|b)+c$", ["abc", "c"]),
    (r"\b*", ["a"]),
    ("^x{1000}$", ["x" * 1000, "x" * 999]),
    ("^(?:a{0})b$", ["b"]),
    ("^a{0,0}$", [""]),
    ("a{4294967296}", ["a"]),
    ("a{100001}", ["a"]),
    # misc
    ("^(?:[a-z0-9_-]{3,16})$", ["user_1", "ab", "UPPER"]),
    (r"^\d{5}(?:-\d{4})?$", ["12345", "12345-6789", "1234"]),
    (r"^[A-Z]{2}$", ["US", "us"]),
    ("^(asc|desc)$", ["asc", "ascending"]),
    (r"^[^@\s]+@[^@\s]+\.[a-z]{2,}$", ["a@b.co", "a@b"]),
    (r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", ["123e4567-e89b-12d3-a456-426614174000"]),
    ("(?<=a)b", ["ab"]),
    ("(?=a)", ["a"]),
    ("(?!a)", ["b"]),
    ("(?<!a)b", ["b"]),
    ("(?>a)", ["a"]),
    ("a++", ["a"]),
    ("(a)\\1", ["aa"]),
    ("(?#comment)a", ["a"]),
    ("(?P<n>a)(?P=n)", ["aa"]),
    ("", ["", "anything"]),
    ("^", [""]),
]


def random_pattern(rng, depth=0):
    """A random pattern from the syntax most patterns use, for the corpus's
    generated part."""
    atoms = ["a", "b", "ab", ".", r"\d", r"\w", r"\s", r"\D", "[a-c]", "[^a]", r"\p{L}", r"\p{Greek}", "é", "😀",
             r"\x{3B1}", "[[:digit:]]", r"[\w&&[^_]]", "\\.", "(?i:k)", r"\b", "^", "$", "(?m:^)", "(?m:$)", ""]
    if depth > 2 or rng.random() < 0.4:
        node = rng.choice(atoms)
    else:
        n = rng.randint(1, 3)
        parts = [random_pattern(rng, depth + 1) for _ in range(n)]
        kind = rng.random()
        if kind < 0.4:
            node = "".join(parts)
        elif kind < 0.7:
            node = "(?:" + "|".join(parts) + ")"
        else:
            node = "(" + "".join(parts) + ")"
    if rng.random() < 0.3:
        node = "(?:" + node + ")" + rng.choice(["*", "+", "?", "{2}", "{1,3}", "{0,2}", "*?", "{2,}"])
    return node


def random_inputs(rng, n):
    alphabet = ["a", "b", "c", "k", "K", "\u212a", "é", "1", "٣", " ", "\n", "\r", "_", ".", "α", "Σ", "😀", "-", "x"]
    return ["".join(rng.choice(alphabet) for _ in range(rng.randint(0, 8))) for _ in range(n)]


def row_id(pattern, text):
    key = pattern + "\x00" + ("\x01" if text is None else text)
    return hashlib.sha256(key.encode("utf-8", "surrogatepass")).hexdigest()[:16]


def corpus(oracle, rng, generated):
    rows, seen = [], set()
    def add(pattern, inputs, source):
        kind, _ = oracle.compile(pattern)
        if kind != "ok":
            if (pattern, None) not in seen:
                seen.add((pattern, None))
                rows.append({"id": row_id(pattern, None), "source": source, "pattern": pattern, "input": None, "compile": kind, "match": None})
            return
        for text in inputs:
            if (pattern, text) in seen:
                continue
            seen.add((pattern, text))
            rows.append({"id": row_id(pattern, text), "source": source, "pattern": pattern, "input": text, "compile": "ok", "match": oracle.match(pattern, text)})
    for pattern, inputs in CASES:
        add(pattern, inputs, "case")
    for _ in range(generated):
        add(random_pattern(rng), random_inputs(rng, 6), "generated")
    return rows


def limits(oracle):
    rows = []
    for depth in (249, 250, 251):
        p = "(" * depth + "a" + ")" * depth
        rows.append({"limit": "nesting", "groups": depth, "compile": oracle.compile(p)[0]})
    for depth in (249, 250, 251):
        p = "(?:" * depth + "a" + ")" * depth
        rows.append({"limit": "nesting", "non_capturing": depth, "compile": oracle.compile(p)[0]})
    for depth in (124, 125, 126, 250, 251):
        p = "(?:" * depth + "a" + ")*" * depth
        rows.append({"limit": "nesting", "repeated_groups": depth, "compile": oracle.compile(p)[0]})
    for depth in (124, 125, 126, 250, 251):
        p = "[" * depth + "a" + "]" * depth
        rows.append({"limit": "nesting", "classes": depth, "compile": oracle.compile(p)[0]})
    for p in ("x{100000}", "x{1000}{1000}", r"\w{100}", r"\w{1000}", r"\p{L}{500}", r"[\w\d]{2000}", "(?:a|b){100000}"):
        rows.append({"limit": "size", "pattern": p, "compile": oracle.compile(p)[0]})
    return rows


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--crate", type=Path, required=True, help="the extracted regex-syntax-0.8.11 directory")
    ap.add_argument("--crate-file", type=Path, required=True, help="regex-syntax-0.8.11.crate, for its checksum")
    ap.add_argument("--out", type=Path, default=ROOT / "tests" / "regex")
    ap.add_argument("--mojo", type=Path, default=ROOT / "mojo_http" / "api" / "regex_unicode.mojo")
    ap.add_argument("--seed", type=int, default=59)
    ap.add_argument("--generated", type=int, default=1500)
    args = ap.parse_args()
    assert hashlib.sha256(args.crate_file.read_bytes()).hexdigest() == CRATE_SHA256, "not regex-syntax 0.8.11"
    names, values, fold, tables, perl, version = load_crate(args.crate)
    leaves = check_crate(tables, perl)
    reachable = {canon for _, canon in names}
    unreachable = sorted(n for n in tables["bool"] if n not in reachable)
    for name in unreachable:
        del tables["bool"][name]  # no alias names it, so the engine can't reach it
    counts = emit_mojo(args.mojo, names, values, fold, tables, perl, version, leaves)
    # The encoding reads back as written.
    for table in tables.values():
        for ranges in table.values():
            assert decode(encode(ranges)) == normalize(ranges)
    rng = random.Random(args.seed)
    oracle = Oracle()
    checked = check_tables(oracle, tables, perl, values, names, fold, rng)
    rows = corpus(oracle, rng, args.generated)
    args.out.mkdir(parents=True, exist_ok=True)
    with (args.out / "corpus.jsonl").open("w") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    with (args.out / "limits.jsonl").open("w") as f:
        for r in limits(oracle):
            f.write(json.dumps(r) + "\n")
    manifest = {
        "format": 1,
        "oracle": ORACLE,
        "unicode": {"tables": version, "python_unicodedata": unicodedata.unidata_version},
        "crate_sha256": CRATE_SHA256,
        "python": sys.version.split()[0],
        "seed": args.seed,
        "generated_patterns": args.generated,
        "generator_sha256": digest(Path(__file__)),
        "rows": len(rows),
        "rows_by_compile": {k: sum(1 for r in rows if r["compile"] == k) for k in ("ok", "syntax", "size")},
        "tables": counts,
        "checked_against_oracle": dict(checked, unreachable=unreachable,
                                       values_without_tables=sorted(set(checked.get("values_without_tables", [])))),
        "outputs": {
            "corpus.jsonl": digest(args.out / "corpus.jsonl"),
            "limits.jsonl": digest(args.out / "limits.jsonl"),
            str(args.mojo.relative_to(ROOT)): digest(args.mojo),
        },
    }
    (args.out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(json.dumps({k: manifest[k] for k in ("rows", "rows_by_compile", "tables", "checked_against_oracle")}))


if __name__ == "__main__":
    main()
