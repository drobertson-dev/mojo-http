"""Differential fuzzing of mojo_http.api's parsers against their references.

    uv run --no-project --with fastapi==0.162.0 --with python-multipart==0.0.33 --with httpx \\
        python -I tests/fuzz/fuzz.py [--target multipart|dates|scalars|floats|json|all] [--iterations N] [--seed S]

Random inputs go to tests/fuzz/oracle.mojo (build/fuzz/oracle, `pixi run
fuzz` builds it) and to the reference:
- multipart: Starlette's MultiPartParser (python-multipart), as FastAPI
  parses a form; and our two parsers against each other (the buffered one,
  and the streamed one fed in random pieces), which must always agree;
- dates: Pydantic's date, datetime and UUID, from text and from JSON values
  as FastAPI hands them over (json.loads, then validation);
- scalars: Pydantic's int, float and bool from text (a query parameter);
- floats: floats written as JSON, against Python's repr (json.dumps);
- json: tests/fuzz/fuzz_app.py's FastAPI body, through FastAPI itself.

Differences are grouped by kind; each kind shows its first examples, and
its seed and iteration replay it. Known, deliberate differences (KNOWN) are
counted apart. Exit status 1 if anything else differs.
"""

import asyncio
import base64
import binascii
import json
import re
import struct
import os
import random
import subprocess
import sys
from collections import defaultdict
from fractions import Fraction

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))


def arg(name, default=None):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default


class Oracle:
    def __init__(self, path):
        self.p = subprocess.Popen([path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)

    def ask(self, *words):
        self.p.stdin.write((" ".join(words) + "\n").encode())
        line = self.p.stdout.readline()
        if not line:
            raise RuntimeError(f"the oracle stopped (status {self.p.wait()}) on: {' '.join(words)[:200]}")
        try:
            return json.loads(line)
        except ValueError:
            raise RuntimeError(f"the oracle answered {line[:300]!r} to: {' '.join(words)[:300]}") from None

    def close(self):
        self.p.stdin.close()
        self.p.wait()


class Findings:
    def __init__(self):
        self.kinds = defaultdict(list)
        self.known = defaultdict(int)
        self.agree = defaultdict(int)
        self.cases = 0

    def add(self, kind, example):
        if len(self.kinds[kind]) < 3:
            self.kinds[kind].append(example)
        else:
            self.kinds[kind].append(None)

    def report(self, target):
        print(f"== {target}: {self.cases} cases", flush=True)
        for kind, n in sorted(self.agree.items()):
            print(f"   agree: {kind}: {n}")
        for kind, n in sorted(self.known.items()):
            print(f"   known: {kind}: {n}")
        for kind, examples in sorted(self.kinds.items()):
            print(f"   DIFFERS: {kind}: {len(examples)}")
            for e in examples:
                if e is not None:
                    print("      " + json.dumps(e, ensure_ascii=False)[:1200])
        return len(self.kinds) == 0


# ------------------------------------------------------------- multipart

TOKEN = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
BOUNDARY_CHARS = TOKEN + "'()+_,-./:=?"


def boundary(rng):
    if rng.random() < 0.3:
        return "XyZ"
    n = rng.choice([1, 2, 5, 16, 40, 70])
    return "".join(rng.choice(BOUNDARY_CHARS) for _ in range(n))


def content(rng, b):
    """Part content: random bytes, text with CRLFs, and the boundary's
    prefixes with suffixes that don't make a delimiter."""
    pieces = []
    for _ in range(rng.randint(0, 6)):
        k = rng.random()
        if k < 0.2:
            pieces.append(bytes(rng.randrange(256) for _ in range(rng.randint(0, 40))))
        elif k < 0.4:
            pieces.append(rng.choice([b"\r\n", b"\r", b"\n", b"--", b"\r\n--", b"\r\n\r\n", b"-"]))
        elif k < 0.7:
            cut = rng.randint(0, len(b))
            tail = rng.choice([b"", b"x", b"-", b" ", b"\r", b"\n", b"-x", b"\rx"])
            pieces.append(b"\r\n--" + b[:cut].encode() + tail)
        else:
            pieces.append("".join(rng.choice("abc é€😀\t") for _ in range(rng.randint(0, 12))).encode())
    data = b"".join(pieces)
    delim = b"\r\n--" + b.encode()
    # A real delimiter inside the content would end the part: leave it out.
    while delim + b"--" in data or delim + b"\r\n" in data or data.endswith(delim) or data.endswith(delim + b"-"):
        data = data.replace(delim, b"\r\n-x")
        if data.endswith(delim[:-1]) or data.endswith(b"\r\n--" + b.encode()[: len(b) - 1]):
            data += b"!"
    return data


def disposition(rng, name, filename):
    q = rng.choice(['"{}"', '"{}"', "{}"]) if all(c in TOKEN for c in name) and name else '"{}"'
    out = "form-data; name=" + q.format(name)
    if filename is not None:
        out += '; filename="' + filename + '"'
    return out


def multipart_case(rng):
    b = boundary(rng)
    parts = []
    body = b""
    if rng.random() < 0.2:
        body += rng.choice([b"preamble\r\n", b"\r\n", b"--" + b.encode() + b"x\r\n"])
    for _ in range(rng.randint(0, 4)):
        name = rng.choice(["a", "file", "title", "x y", "é", "", "na;me", "f" * 30])
        is_file = rng.random() < 0.5
        filename = rng.choice(["a.txt", "", "café.bin", "x y.dat", "a;b.txt"]) if is_file else None
        disp = disposition(rng, name, filename)
        if rng.random() < 0.05:
            disp = rng.choice(["form-data", "form-data; filename=\"a\"", "form-data; name*=utf-8''a", "form-data;name=a;name=b"])
        head = "Content-Disposition: " + disp + "\r\n"
        if is_file and rng.random() < 0.6:
            head += "Content-Type: " + rng.choice(["text/plain", "application/octet-stream", "image/png"]) + "\r\n"
        if rng.random() < 0.15:
            for _ in range(rng.randint(1, 9)):  # past 8 headers, python-multipart refuses
                head += rng.choice(["X-A: 1", "X-Long: " + "v" * rng.choice([4000, 4214, 4215, 4300]), "x:", "X-B:  spaced "]) + "\r\n"
        if rng.random() < 0.05:
            head = rng.choice([head.replace("Content-Disposition", "Content Disposition"), "Bad-Line\r\n" + head,
                               head.replace("\r\n", "\n", 1), ": x\r\n" + head])
        if rng.random() < 0.1:
            head = head.lower()
        data = content(rng, b)
        if not is_file and rng.random() < 0.8:
            data = data.decode("utf-8", "replace").encode()  # text fields: mostly valid UTF-8
        body += b"--" + b.encode() + b"\r\n" + head.encode() + b"\r\n" + data + b"\r\n"
    body += b"--" + b.encode() + b"--\r\n"
    if rng.random() < 0.15:
        body += rng.choice([b"epilogue", b"\r\n", b"--" + b.encode() + b"\r\n"])
    if rng.random() < 0.1:
        body = body[: rng.randint(0, len(body))]  # cut short
    chunk = rng.choice([1, 2, 3, 7, 64, 1000, max(1, len(body))])
    return b, body, chunk


LATIN1 = {"fell back": False}


def patch_starlette():
    """Starlette decodes a name, filename or text that isn't UTF-8 as
    Latin-1; this layer makes U+FFFD of its bad bytes (a known difference).
    Its decoder is replaced to note that, and to decode as this layer does."""
    import starlette.formparsers as fp

    def decode(src, codec):
        try:
            return bytes(src).decode(codec)
        except (UnicodeDecodeError, LookupError):
            LATIN1["fell back"] = True
            return bytes(src).decode("utf-8", "replace")

    fp._user_safe_decode = decode


async def starlette_parse(b, body):
    """Starlette's form, from the body whole (python-multipart's skip of a
    leading CRLF depends on how the body is cut; the whole is its intent)."""
    from starlette.datastructures import Headers, UploadFile
    from starlette.formparsers import MultiPartException, MultiPartParser

    async def stream():
        yield body
        yield b""

    headers = Headers({"content-type": f"multipart/form-data; boundary={b}"})
    LATIN1["fell back"] = False
    try:
        form = await MultiPartParser(headers, stream()).parse()
    except MultiPartException as e:
        return {"error": e.message}
    except Exception as e:  # FastAPI answers any other with this
        return {"error": "There was an error parsing the body", "why": f"{type(e).__name__}: {e}"}
    items = []
    for name, v in form.multi_items():
        if isinstance(v, UploadFile):
            items.append([name, True, v.filename, v.content_type, (await v.read()).hex()])
            await v.close()
        else:
            items.append([name, False, "", None, v.encode().hex()])
    return {"parts": items, "latin1": LATIN1["fell back"]}


def fuzz_multipart(oracle, rng, n, seed):
    patch_starlette()
    f = Findings()
    for it in range(n):
        b, body, chunk = multipart_case(rng)
        ours = oracle.ask("multipart", b.encode().hex(), str(chunk), body.hex())
        ref = asyncio.run(starlette_parse(b, body))
        f.cases += 1
        example = {"seed": seed, "it": it, "boundary": b, "chunk": chunk, "body": body.decode("latin-1")}
        if ours["buffered"] != ours["streamed"] or ours["problem"] != ours["problem_whole"]:
            f.add("whole and in pieces, our parser disagrees", {**example, "whole": [ours["buffered"], ours["problem_whole"]],
                                                                 "pieces": [ours["streamed"], ours["problem"]]})
            continue
        if "error" in ref:
            if ours["problem"] == ref["error"]:
                f.agree[f"both refuse: {ref['error']}"] += 1
                continue
            f.add("Starlette refuses the body" if not ours["problem"] else "different refusals",
                  {**example, "starlette": ref, "ours": ours["streamed"], "problem": ours["problem"]})
            continue
        if ours["problem"]:
            f.add("we refuse, Starlette doesn't", {**example, "problem": ours["problem"], "starlette": ref["parts"]})
            continue
        if ref["parts"] != ours["streamed"]:
            kind = "parts differ"
            if len(ref["parts"]) == len(ours["streamed"]):
                for r, o in zip(ref["parts"], ours["streamed"]):
                    if r != o:
                        field = ["name", "file", "filename", "content type", "data"][[i for i in range(5) if r[i] != o[i]][0]]
                        kind = f"a part's {field} differs" + (" (text)" if not r[1] else "")
                        break
            f.add(kind, {**example, "starlette": ref["parts"], "ours": ours["streamed"]})
        elif ref["latin1"]:
            f.known["Starlette decodes bytes that aren't UTF-8 as Latin-1; here they become U+FFFD"] += 1
        else:
            f.agree[f"both accept: {min(len(ref['parts']), 3)}{'+' if len(ref['parts']) >= 3 else ''} parts"] += 1
    return f


# ----------------------------------------------------------------- dates

DATE_ALPHABET = "0123456789-:+.,TtZz_ e−"


def mutate(rng, s, alphabet):
    for _ in range(rng.choice([0, 0, 1, 1, 2, 3])):
        k = rng.random()
        i = rng.randint(0, len(s))
        c = rng.choice(alphabet) if rng.random() < 0.9 else chr(rng.choice([0x2D, 0x30, 0x7F, 0xE9, 0x2212, 0xFF11, 0x1F600]))
        if k < 0.4 and s:
            i = min(i, len(s) - 1)
            s = s[:i] + c + s[i + 1 :]
        elif k < 0.7:
            s = s[:i] + c + s[i:]
        elif s:
            i = min(i, len(s) - 1)
            s = s[:i] + s[i + 1 :]
    return s


def date_seed(rng):
    y, m, d = rng.randint(0, 9999), rng.randint(0, 13), rng.randint(0, 32)
    date = f"{y:04d}-{m:02d}-{d:02d}" if rng.random() < 0.9 else f"{y}-{m}-{d}"
    k = rng.random()
    if k < 0.3:
        return date
    if k < 0.75:
        t = f"{rng.randint(0, 25):02d}:{rng.randint(0, 61):02d}"
        if rng.random() < 0.8:
            t += f":{rng.randint(0, 61):02d}"
            if rng.random() < 0.4:
                t += rng.choice([".", ","]) + "".join(rng.choice("0123456789") for _ in range(rng.randint(0, 10)))
        tz = rng.choice(["", "", "Z", "z", f"+{rng.randint(0, 25):02d}:{rng.randint(0, 61):02d}",
                         f"-{rng.randint(0, 25):02d}{rng.randint(0, 61):02d}", "+05", "−05:00"])
        return date + rng.choice(["T", "t", " ", "_"]) + t + tz
    # a timestamp, as text
    n = rng.choice([0, 1, 86400, 1705276800, 1700000000, 20000000000, 20000000001, 253402300799,
                    253402300800000, 62167219200, 9223372036854775807, 10 ** rng.randint(0, 25)])
    n = n * rng.choice([1, 1, -1]) + rng.choice([0, 0, 1, -1])
    s = str(n)
    if rng.random() < 0.3:
        s += "." + "".join(rng.choice("0123456789") for _ in range(rng.randint(0, 9)))
    if rng.random() < 0.1:
        s = "+" + s
    return s


def uuid_seed(rng):
    h = "".join(rng.choice("0123456789abcdefABCDEF") for _ in range(32))
    hy = f"{h[:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:]}"
    return rng.choice([h, hy, hy, "{" + hy + "}", "urn:uuid:" + hy, "{" + h + "}", "urn:uuid:" + h, hy.upper()])


def json_number(rng):
    k = rng.random()
    if k < 0.4:
        n = rng.choice([0, 1, 86400, 1705276800, 1700000000, 20000000000, 20000000001, 253402300799,
                        253402300800, -62135596800, 9223372036854775807, 9223372036854775808, 10 ** rng.randint(0, 22)])
        return str(n * rng.choice([1, -1]) + rng.choice([0, 1, -1]))
    if k < 0.8:
        return repr(rng.choice([86400.0, 0.5, 1700000000.5, 1e10, 1.5e9, 1e20, 1e-7, 86399.9999996]) * rng.choice([1, -1])
                    + rng.choice([0, 0.25, 1e-6]))
    return rng.choice(["true", "false", "null", "[]", "{}", '"x"', "1e400"])


def pydantic_answer(tp, value):
    from pydantic import TypeAdapter, ValidationError

    ta = TypeAdapter(tp)
    try:
        return {"ok": json.loads(ta.dump_json(ta.validate_python(value)))}
    except ValidationError as e:
        x = e.errors(include_url=False)[0]
        out = {"type": x["type"], "msg": x["msg"]}
        if "ctx" in x and "error" in x["ctx"]:
            out["ctx"] = str(x["ctx"]["error"])
        return out


def first_error(ours):
    if "detail" not in ours:
        return ours
    x = ours["detail"]["detail"][0]
    out = {"type": x["type"], "msg": x["msg"]}
    if "ctx" in x and "error" in x["ctx"]:
        out["ctx"] = x["ctx"]["error"]
    return out


def fuzz_dates(oracle, rng, n, seed):
    from datetime import date, datetime
    from uuid import UUID

    types = {"date": date, "datetime": datetime, "uuid": UUID}
    f = Findings()
    for it in range(n):
        kind = rng.choice(["date", "datetime", "uuid", "jdate", "jdatetime", "juuid"])
        if kind in types:
            text = mutate(rng, uuid_seed(rng), "0123456789abcdefABCDEFg-{}:urn") if kind == "uuid" else mutate(rng, date_seed(rng), DATE_ALPHABET)
            ref = pydantic_answer(types[kind], text)
            ours = oracle.ask(kind, text.encode().hex())
            example = {"seed": seed, "it": it, "kind": kind, "text": text}
        else:
            src = json_number(rng) if kind != "juuid" or rng.random() < 0.3 else json.dumps(mutate(rng, uuid_seed(rng), "0123456789abcdef-{}"))
            if kind != "juuid" and rng.random() < 0.3:
                src = json.dumps(mutate(rng, date_seed(rng), DATE_ALPHABET))
            try:
                value = json.loads(src)
            except ValueError:
                continue
            ref = pydantic_answer(types[kind[1:]], value)
            ours = first_error(oracle.ask(kind, src.encode().hex()))
            example = {"seed": seed, "it": it, "kind": kind, "json": src}
        f.cases += 1
        if ours != ref:
            if "ok" in ref and "ok" not in ours and ours.get("type") in ("date_type", "datetime_type", "int_parsing_size") and "e" not in example.get("json", "e"):
                pass
            kind_name = f"{kind}: " + (f"{ref.get('type', 'ok')} vs {ours.get('type', 'ok')}")
            if known_date_difference(kind, example, ref, ours):
                f.known[known_date_difference(kind, example, ref, ours)] += 1
                continue
            f.add(kind_name, {**example, "pydantic": ref, "ours": ours})
    return f


def known_date_difference(kind, example, ref, ours):
    src = example.get("json", "")
    if src == "1e400":
        return "1e400: Python's json reads infinity, which this layer's JSON refuses"
    return None


# ------------------------------------------------------------------ JSON

def json_value(rng, depth=0):
    k = rng.random()
    if k < 0.15:
        return rng.choice([0, 1, -1, 2, 100, 101, 2 ** 63 - 1, 2 ** 63, -(2 ** 63) - 1, 10 ** 20])
    if k < 0.3:
        return rng.choice([0.0, 1.5, -2.5, 1e300, 1e-300, 2.0, 1e16, 0.1])
    if k < 0.45:
        return rng.choice(["", "x", "red", "green", "Red", "1", "2", "2.0", "true", "yes", "abcdef", "é" * 6, "2024-01-15", "1e3", " 1"])
    if k < 0.55:
        return rng.choice([True, False, None])
    if k < 0.75 and depth < 3:
        return [json_value(rng, depth + 1) for _ in range(rng.randint(0, 3))]
    if depth < 3:
        return {rng.choice(["x", "tags", "a", "b", "é"]): json_value(rng, depth + 1) for _ in range(rng.randint(0, 3))}
    return None


def valid_model(rng):
    return {
        "i": rng.randint(-5, 5), "f": rng.choice([1.5, -0.25, 3.0]), "b": rng.random() < 0.5, "s": "hi",
        "o": rng.choice([None, 7]), "l": [1, 2], "inner": {"x": 1, "tags": ["a"]}, "m": {"a": 1.5},
        "n": rng.randint(0, 100), "t": "abc", "c": rng.choice(["red", "green"]), "e": rng.choice([1, 2]),
        "d": rng.choice([None, "2024-01-15"]),
    }


def json_case(rng):
    doc = valid_model(rng)
    for _ in range(rng.choice([0, 1, 1, 2, 3])):
        key = rng.choice(list(doc.keys()) + ["extra"])
        k = rng.random()
        if k < 0.6:
            doc[key] = json_value(rng)
        elif k < 0.8:
            doc.pop(key, None)
        elif isinstance(doc.get("inner"), dict):
            doc["inner"][rng.choice(["x", "tags", "y"])] = json_value(rng)
    text = json.dumps(doc, ensure_ascii=rng.random() < 0.5, separators=rng.choice([(",", ":"), (", ", ": ")]))
    k = rng.random()
    if k < 0.05:
        text = text[: rng.randint(0, len(text))]  # cut short
    elif k < 0.1:
        i = rng.randint(0, len(text))
        text = text[:i] + rng.choice([",", "}", "]", '"', "\\", "x", "\x00", "NaN", " ", "\\u12", "\\ud800", "\\q", "1.", "1e", "-", ",]", ",}"]) + text[i:]
    elif k < 0.15:
        text = text.replace('"i":', '"i": 1, "i":', 1)  # a repeated field
    out = text.encode("utf-8", "surrogatepass")
    if rng.random() < 0.03:
        out = b"\xef\xbb\xbf" + out  # a byte order mark
    return out


def fuzz_json(oracle, rng, n, seed):
    sys.path.insert(0, HERE)
    from fastapi.testclient import TestClient
    from fuzz_app import app

    client = TestClient(app, raise_server_exceptions=False)
    f = Findings()
    for it in range(n):
        body = json_case(rng)
        r = client.post("/model", content=body, headers={"content-type": "application/json"})
        ref = {"status": r.status_code, "json": r.json() if r.status_code != 500 else r.text}
        ours = oracle.ask("model", body.hex())
        f.cases += 1
        if same(ref, ours):
            f.agree["200" if ref["status"] == 200 else ("422 json_invalid" if ref["json"]["detail"][0]["type"] == "json_invalid" else "422")] += 1
            continue
        example = {"seed": seed, "it": it, "body": body.decode("utf-8", "replace"), "fastapi": ref, "ours": ours}
        known = known_json_difference(body, ref, ours)
        if known:
            f.known[known] += 1
            continue
        f.add(json_kind(ref, ours), example)
    return f


def same(a, b):
    """Equal as JSON, numbers by value (1.0 == 1, but True != 1)."""
    if isinstance(a, bool) or isinstance(b, bool):
        return a is b if isinstance(a, bool) and isinstance(b, bool) else False
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return a == b
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(same(a[k], b[k]) for k in a)
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    return a == b


def json_kind(ref, ours):
    if ref["status"] != ours["status"]:
        return f"status {ref['status']} vs {ours['status']}"
    if ref["status"] == 422:
        rt = [e["type"] for e in ref["json"]["detail"]]
        ot = [e["type"] for e in ours["json"]["detail"]]
        if rt != ot:
            return f"422 types {rt} vs {ot}"[:160]
        for re_, oe in zip(ref["json"]["detail"], ours["json"]["detail"]):
            for key in ("loc", "msg", "input", "ctx"):
                if not same(re_.get(key), oe.get(key)):
                    return f"422 {re_['type']}: {key} differs"
        return "422 differs"
    return "200 body differs"


def known_json_difference(body, ref, ours):
    text = body.decode("utf-8", "replace")
    if body[:1] == b"\x00" or body[1:2] == b"\x00":
        return "Python's json takes a body with a NUL in its first two bytes for UTF-16 or UTF-32; JSON is UTF-8"
    if ref["status"] == 500 and ours["status"] in (200, 422):
        return ("FastAPI fails (500) to write a response holding infinity, NaN or a lone surrogate; "
                "this layer answers (U+FFFD for the surrogate)")
    ours_types = [e["type"] for e in ours["json"]["detail"]] if ours["status"] == 422 else []
    big = any(s in text for s in ("9223372036854775808", "-9223372036854775809", "100000000000000000000"))
    if big and "int_parsing_size" in ours_types:
        return "integers past 64 bits: Pydantic's are unbounded"
    if "NaN" in text and ours_types == ["json_invalid"]:
        return "NaN: Python's json reads it; it isn't JSON"
    return None


# --------------------------------------------------------------- scalars

SCALAR_ALPHABET = "0123456789_.eE+- \t\u00a0\u2003\x1cinfatyINFNAxTFrueslof"


def scalar_seed(rng, kind):
    if kind == "bool":
        return rng.choice(["true", "false", "1", "0", "yes", "no", "on", "off", "t", "f", "y", "n", "TRUE", " true", "2", ""])
    k = rng.random()
    if k < 0.3:
        return str(rng.choice([0, 1, -1, 7, 100, 2 ** 63 - 1, 2 ** 63, -(2 ** 63), 10 ** 20, 1000]))
    if k < 0.6:
        return rng.choice(["2.0", "2.00", "-0.0", "1.5", "1e3", "1_000", "1__0", "_1", "1_", ".5", "5.", "inf", "nan", "-Infinity", "0x10", "007"])
    return "".join(rng.choice(SCALAR_ALPHABET) for _ in range(rng.randint(0, 8)))


def fuzz_scalars(oracle, rng, n, seed):
    """Int, Float64 and Bool from text, as a query parameter is read."""
    types = {"int": int, "float": float, "bool": bool}
    f = Findings()
    for it in range(n):
        kind = rng.choice(["int", "float", "bool"])
        text = mutate(rng, scalar_seed(rng, kind), SCALAR_ALPHABET)
        ref = pydantic_answer(types[kind], text)
        ours = oracle.ask("scalar", kind, text.encode().hex())
        f.cases += 1
        if same(ref, ours):
            f.agree[f"{kind} {'ok' if 'ok' in ref else ref['type']}"] += 1
            continue
        if kind == "int" and ours.get("type") == "int_parsing_size" and "ok" in ref:
            f.known["integers past 64 bits: Pydantic's are unbounded"] += 1
            continue
        if kind == "int" and "ok" in ref and re.match(r"^\s*0+[-+]", text):
            f.known["Pydantic drops leading zeros before a sign (\"0-1\" is -1)"] += 1
            continue
        f.add(f"{kind}: {ref.get('type', 'ok')} vs {ours.get('type', 'ok')}", {"seed": seed, "it": it, "kind": kind, "text": text, "pydantic": ref, "ours": ours})
    return f


# ---------------------------------------------------------------- floats

def _beside_midpoint(rng):
    """A double beside a midpoint that is a short decimal: m * 2^s, m odd
    with 54 bits and a multiple of 5^k, is halfway between two doubles."""
    k = rng.randint(0, 23)
    lo = -(-(2 ** 53) // 5 ** k)
    hi = (2 ** 54 - 1) // 5 ** k
    m = (rng.randint(lo, hi) | 1) * 5 ** k
    if m >= 2 ** 54:
        m -= 2 * 5 ** k
    try:
        x = float(m * Fraction(2) ** rng.randint(-60, 100))
    except OverflowError:
        return 1.0
    b = struct.unpack("Q", struct.pack("d", x))[0] + rng.choice((-1, 1))
    return struct.unpack("d", struct.pack("Q", b))[0]


def _tie(rng):
    """odd / 2^j with 18 digits: exactly halfway between two 17-digit
    decimals."""
    j = rng.randint(2, 25)
    lo, hi = -(-(10 ** 17) // 5 ** j), 10 ** 18 // 5 ** j
    odd = rng.randrange(lo, hi) | 1
    return odd / 2 ** j


def fuzz_floats(oracle, rng, n, seed):
    """Floats written as JSON: the text Python's repr gives (FastAPI's
    responses go through json.dumps). Random doubles, and the ones a
    shortest-digits writer gets wrong when it breaks a tie inexactly:
    those beside a short-decimal midpoint, and exact ties."""
    f = Findings()
    for it in range(n):
        k = rng.random()
        if k < 0.4:
            v = struct.unpack("d", struct.pack("Q", rng.getrandbits(64)))[0]
        elif k < 0.6:
            v = rng.uniform(1, 10) * 10.0 ** rng.randint(-30, 30)
        elif k < 0.7:
            v = float(rng.randint(-(10 ** 20), 10 ** 20))
        elif k < 0.9:
            v = _beside_midpoint(rng)
        else:
            v = _tie(rng)
        v = -v if rng.random() < 0.5 else v
        if v != v or v in (float("inf"), float("-inf")):
            continue
        ours = oracle.ask("ftext", repr(v).encode().hex())["text"]
        f.cases += 1
        if ours == json.dumps(v):
            f.agree["the same text"] += 1
        elif float(ours) == v:
            f.add("other digits, the same double", {"seed": seed, "it": it, "python": json.dumps(v), "ours": ours})
        else:
            f.add("ANOTHER DOUBLE", {"seed": seed, "it": it, "python": json.dumps(v), "ours": ours})
    return f


# ------------------------------------------------------------------ base64

_B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"


def fuzz_base64(oracle, rng, n, seed):
    """HTTPBasic's credentials: Python's base64.b64decode (not strict, as
    FastAPI calls it) on text that is mostly base64, with padding, white
    space, other characters and the odd non-ASCII one mixed in."""
    f = Findings()
    for it in range(n):
        k = rng.random()
        if k < 0.4:
            text = base64.b64encode(bytes(rng.getrandbits(8) for _ in range(rng.randint(0, 12)))).decode()
            chars = list(text)
            for _ in range(rng.randint(0, 3)):
                at = rng.randint(0, len(chars))
                chars.insert(at, rng.choice(["=", " ", "\t", "!", "-", "_", ".", rng.choice(_B64)]))
            for _ in range(rng.randint(0, 2)):
                if chars:
                    del chars[rng.randrange(len(chars))]
            text = "".join(chars)
        else:
            alphabet = _B64 + "====" + " \t\n!-_.:*" + ("\u00e9\u00a0" if rng.random() < 0.1 else "")
            text = "".join(rng.choice(alphabet) for _ in range(rng.randint(0, 14)))
        try:
            ref = {"bytes": base64.b64decode(text).hex()}
        except (binascii.Error, ValueError):
            ref = {"error": True}
        ours = oracle.ask("b64", text.encode().hex())
        f.cases += 1
        if ours == ref:
            f.agree["error" if "error" in ref else "decoded"] += 1
        else:
            f.add(f"{'error' if 'error' in ref else 'bytes'} vs {'error' if 'error' in ours else 'bytes'}", {"seed": seed, "it": it, "text": text, "python": ref, "ours": ours})
    return f


# ------------------------------------------------------------------ main

def main():
    target = arg("--target", "all")
    n = int(arg("--iterations", "2000"))
    seed = int(arg("--seed", str(random.randrange(1 << 30))))
    oracle = Oracle(arg("--oracle", os.path.join(ROOT, "build", "fuzz", "oracle")))
    ok = True
    print(f"seed {seed}", flush=True)
    for name, fn in (("multipart", fuzz_multipart), ("dates", fuzz_dates), ("scalars", fuzz_scalars), ("floats", fuzz_floats), ("json", fuzz_json), ("base64", fuzz_base64)):
        if target in (name, "all"):
            ok = fn(oracle, random.Random(f"{seed}-{name}"), n, seed).report(name) and ok
    oracle.close()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
