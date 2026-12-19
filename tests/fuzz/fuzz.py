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

    def decode(src, codec="utf-8"):  # (Starlette before 1.11 passed the part's charset)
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


def one_replacement(value):
    """`value` with each run of three U+FFFD in a dict's key made one."""
    if isinstance(value, dict):
        return {key.replace("\ufffd" * 3, "\ufffd"): one_replacement(item) for key, item in value.items()}
    if isinstance(value, list):
        return [one_replacement(item) for item in value]
    return value


def known_json_difference(body, ref, ours):
    text = body.decode("utf-8", "replace")
    if body[:1] == b"\x00" or body[1:2] == b"\x00":
        return "Python's json takes a body with a NUL in its first two bytes for UTF-16 or UTF-32; JSON is UTF-8"
    if ref["status"] == 500 and ours["status"] in (200, 422):
        return ("FastAPI fails (500) to write a response holding infinity, NaN or a lone surrogate; "
                "this layer answers (U+FFFD for the surrogate)")
    if ref["status"] == 200 and ours["status"] == 200 and same(one_replacement(ref["json"]), ours["json"]):
        return ("a lone surrogate in a map's key: FastAPI writes it as three bytes that aren't UTF-8 "
                "(read here as three U+FFFD); this layer writes U+FFFD")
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
        if kind == "int" and "ok" in ref and re.match(r"^\s*[-+]?0[0_]*__", text):
            f.known["Pydantic drops a run of underscores with the leading zeros (\"0__3\" is 3)"] += 1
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


# --------------------------------------------------------------- responses


def _h11_read(data, head_request):
    """A response as h11 reads it as a client, the connection closing after
    `data`: status, fields, body and whether the connection could serve
    another request; or an error."""
    import h11
    c = h11.Connection(h11.CLIENT, max_incomplete_event_size=65536)
    c.send(h11.Request(method="HEAD" if head_request else "GET", target="/", headers=[("Host", "x")]))
    c.send(h11.EndOfMessage())
    status, fields, body = None, [], b""
    try:
        c.receive_data(data)
        c.receive_data(b"")
        while True:
            ev = c.next_event()
            if ev is h11.NEED_DATA or isinstance(ev, h11.ConnectionClosed):
                return {"error": "closed before the response was complete"}
            if isinstance(ev, h11.InformationalResponse):
                if ev.status_code == 101:
                    return {"error": "switched protocols"}
                continue
            if isinstance(ev, h11.Response):
                status = ev.status_code
                fields = [[n.decode("latin-1"), v.hex()] for n, v in ev.headers]
            elif isinstance(ev, h11.Data):
                body += ev.data
            elif isinstance(ev, h11.EndOfMessage):
                return {"status": status, "headers": fields, "body": body.hex(), "reusable": c.their_state is h11.DONE}
    except h11.RemoteProtocolError as e:
        return {"error": str(e)}


def _response_case(rng):
    """A response, mostly well-formed, its framing and fields varied; and
    whether it was sent to a HEAD request. The third value is True when
    bytes follow the response (a pipelined server's next one)."""
    status = rng.choice(["200 OK", "201 Created", "204 No Content", "304 Not Modified", "404 Not Found",
                         "500 Internal Server Error", "200", "299 Odd", "200 OK with words"])
    version = "HTTP/1.0" if rng.random() < 0.1 else "HTTP/1.1"
    body = bytes(rng.getrandbits(8) for _ in range(rng.randint(0, 40)))
    fields = []
    for _ in range(rng.randint(0, 3)):
        fields.append(rng.choice(["X-A: 1", "Server: test", "Set-Cookie: a=b", "X-Empty:", "X-Spaces:  v  ",
                                  "Content-Type: text/plain; charset=utf-8", "X-Obs: caf\xe9", "X-Fold: a\r\n b",
                                  "X-Fold-Empty:\r\n\tv"]))
    framing = rng.random()
    tail = b""
    if framing < 0.4:
        n = len(body) if rng.random() < 0.85 else len(body) + rng.choice([-1, 1, 5])
        fields.append(rng.choice([f"Content-Length: {n}", f"content-length:{n}", f"Content-Length: {n}, {n}",
                                  f"Content-Length:\r\n {n}"]))
        payload = body
    elif framing < 0.75:
        fields.append(rng.choice(["Transfer-Encoding: chunked", "transfer-encoding: Chunked", "Transfer-Encoding:\r\n chunked"]))
        payload = b""
        rest = body
        while rest:
            k = rng.randint(1, len(rest))
            ext = rng.choice(["", ";a=b", ";q=\"x\""]) if rng.random() < 0.2 else ""
            payload += f"{k:x}{ext}\r\n".encode() + rest[:k] + b"\r\n"
            rest = rest[k:]
        payload += b"0\r\n" + rng.choice([b"", b"", b"", b"X-Trailer: t\r\n", b"X-Trailer: t\r\n folded\r\n Content-Length: 9\r\n"]) + b"\r\n"
    else:
        payload = body
    if rng.random() < 0.15:
        fields.append(rng.choice(["Connection: close", "Connection: keep-alive", "Connection: Upgrade, close"]))
    if rng.random() < 0.06:
        fields.append(rng.choice(["Transfer-Encoding: gzip, chunked", "Content-Length: 3", "Content-Length: x",
                                  "Content-Length: 3\r\nContent-Length: 4", "Transfer-Encoding: identity"]))
    interim = "HTTP/1.1 100 Continue\r\n\r\n" if rng.random() < 0.08 else ""
    head = interim + f"{version} {status}\r\n" + "".join(f + "\r\n" for f in fields) + "\r\n"
    data = head.encode("latin-1") + payload
    if rng.random() < 0.15:
        # Mutate the head: a byte inserted, removed or replaced.
        b = bytearray(data)
        for _ in range(rng.randint(1, 3)):
            i = rng.randrange(min(len(head), len(b)))
            op = rng.random()
            c = rng.choice(b"\r\n :\t\x00\x7fAz9-\x80")
            if op < 0.33:
                b.insert(i, c)
            elif op < 0.66 and len(b) > 1:
                del b[i]
            else:
                b[i] = c
        data = bytes(b)
    if rng.random() < 0.1:
        data = data[: rng.randint(0, len(data))]  # the connection closes early
    if rng.random() < 0.08:
        tail = b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
    return data + tail, rng.random() < 0.08, bool(tail)


def _spaces(fields):
    """Fields with each run of white space in their values as one space."""
    import re
    return [[n, re.sub(rb"[ \t]+", b" ", bytes.fromhex(v)).hex()] for n, v in fields]


def _lower_hex(hexvalue):
    return bytes.fromhex(hexvalue).lower().hex()


def _heads(data):
    """The response's heads, interim ones included: up to the empty line
    that ends a final (not 1xx) one."""
    lines = data.replace(b"\r\n", b"\n").split(b"\n")
    out, in_head, status = [], True, b""
    for line in lines:
        out.append(line)
        if in_head and status == b"" and line:
            status = line[9:10]
        if line == b"":
            if status != b"1":
                break
            status = b""
    return b"\n".join(out)


def _one_length(hexvalue):
    """A Content-Length value listed again ("5, 5"), as one."""
    parts = [p.strip() for p in bytes.fromhex(hexvalue).decode("latin-1").split(",")]
    return parts[0].encode().hex() if len(set(parts)) == 1 else hexvalue


_FORBIDDEN_TRAILERS = (b"content-length", b"transfer-encoding", b"host", b"connection", b"trailer", b"expect",
                       b"upgrade", b"authorization", b"proxy-authorization", b"content-encoding", b"content-type",
                       b"content-range")


def _forbidden_trailer(data):
    """Whether a trailer section (after the last-chunk) starts a line with
    a field the client refuses there (mojo_http/http/parser.mojo)."""
    at = data.find(b"\r\n0\r\n")
    if at < 0:
        return False
    for line in data[at + 5:].split(b"\r\n"):
        name = line.split(b":", 1)[0].lower()
        if b":" in line and not line[:1].isspace() and name in _FORBIDDEN_TRAILERS:
            return True
    return False


def fuzz_response(oracle, rng, n, seed):
    """Responses as the outbound client reads them, whole and in pieces,
    against h11 (the client side of a connection that closes after them)."""
    f = Findings()
    for it in range(n):
        data, head_request, tail = _response_case(rng)
        ref = _h11_read(data, head_request)
        piece = rng.choice([1, 2, 7, 1 << 20])
        ours = oracle.ask("response", "1" if head_request else "0", str(piece), data.hex())
        f.cases += 1
        if "error" in ref and "error" in ours:
            f.agree["both refuse"] += 1
            continue
        heads = _heads(data)
        if "error" not in ref and "error" in ours:
            if b"\x7f" in heads and "malformed" in ours["why"]:
                f.known["DEL in a reason phrase or field value: h11 takes it; RFC 9110 excludes it, and this client refuses it"] += 1
                continue
            # Any of its status lines: the final response's, after an interim one.
            if ours["why"] == "unsupported response version" and re.search(rb"(?m)^HTTP/(?!1\.[01] )", heads):
                f.known["a version other than HTTP/1.0 or 1.1: h11 takes any HTTP/x.y; this client refuses it"] += 1
                continue
            if ours["why"] == "invalid Content-Length" and re.search(rb"(?im)^content-length:.*(,|\r?\n(?:.*\r?\n)*?content-length:)", heads):
                f.known["a repeated Content-Length (\"5, 5\", or the field twice): h11 takes it; this client refuses it (RFC 9110 8.6 allows either)"] += 1
                continue
            if ours["why"] == "framing fields on a response that has no body":
                f.known["Content-Length or Transfer-Encoding on a 1xx or 204: h11 ignores them; this client refuses the response (RFC 9110 8.6 and 6.1: a server must not send them)"] += 1
                continue
            if ours["why"].startswith("a bare LF") and re.search(rb"(?<!\r)\n", heads):
                f.known["a bare LF ending a head line: h11 takes it; this client refuses it (RFC 9112 2.2 allows either)"] += 1
                continue
            if ours["why"] == "malformed chunked body" and _forbidden_trailer(data):
                f.known["a framing, routing, control, auth or content field as a trailer: h11 takes it; this client refuses it (RFC 9110 6.5.1)"] += 1
                continue
            if ours["why"] == "both Transfer-Encoding and Content-Length":
                f.known["both Transfer-Encoding and Content-Length: h11 lets Transfer-Encoding win; this client refuses them (RFC 9112 6.1: ought to be an error, a smuggling sign)"] += 1
                continue
        if "error" not in ref and "error" not in ours:
            mine, seen_length = [], False
            for n_, v in ours["headers"]:
                if n_ == "content-length":
                    if seen_length:
                        continue  # h11 keeps one of several
                    seen_length = True
                    v = _one_length(v)
                elif n_ == "transfer-encoding":
                    v = _lower_hex(v)
                mine.append([n_, v])
            if mine != ours["headers"] and mine == ref["headers"]:
                f.known["h11 rewrites Transfer-Encoding (in lower case); this client keeps fields as sent"] += 1
                ours = dict(ours, headers=mine)
            if ref["headers"] != ours["headers"] and _spaces(ref["headers"]) == _spaces(ours["headers"]) and ref["body"] == ours["body"]:
                f.known["a folded line: h11 keeps the line's own trailing white space; this client joins with one space (RFC 9112 5.2 allows either)"] += 1
                continue
            same = ref["status"] == ours["status"] and ref["headers"] == ours["headers"] and ref["body"] == ours["body"]
            if same and (tail or ref["reusable"] == ours["reusable"]):
                f.agree[f"{ref['status'] // 100}xx"] += 1
                continue
            if same and ref["reusable"] and not ours["reusable"]:
                f.known["bytes after a complete response: h11 keeps the connection (they'd be the next response); this client closes it"] += 1
                continue
            if same:
                f.add("reusable differs", {"seed": seed, "it": it, "data": data.hex(), "h11": ref, "ours": ours})
                continue
        f.add(f"{'error' if 'error' in ref else 'response'} vs {'error' if 'error' in ours else 'response'}",
              {"seed": seed, "it": it, "data": data.decode("latin-1")[:300], "head": head_request, "h11": ref, "ours": ours})
    return f


# ------------------------------------------------------------------ regexes

_RX_LITERALS = ["a", "b", "k", "K", "é", "ß", "σ", "α", "1", "_", "-", " ", "😀", "K", "ſ"]
_RX_ESCAPES = [r"\d", r"\w", r"\s", r"\D", r"\W", r"\S", r"\b", r"\B", r"\A", r"\z", r"\pL", r"\p{Greek}", r"\P{L}",
               r"\p{Lu}", r"\p{gc=Nd}", r"\p{scx=Grek}", r"\p{Alphabetic}", r"\x41", r"\u{3B1}", r"\n", r"\t", r"\.",
               r"\*", r"\-", r"\b{start}", r"\b{end}", r"\<", r"\>", r"\y", r"\e", r"\0", r"\x{110000}", r"\p{Nope}"]
_RX_FLAGS = ["i", "m", "s", "U", "u", "x", "R", "-i", "-u", "i-s", "is", "-x"]


def _rx_class(rng, depth):
    parts = []
    for _ in range(rng.randint(1, 3)):
        r = rng.random()
        if r < 0.3:
            parts.append(rng.choice(["a-z", "0-9", "A-Z", "α-ω", "a-c", "x-z"]))
        elif r < 0.5:
            parts.append(rng.choice(_RX_LITERALS))
        elif r < 0.65:
            parts.append(rng.choice([r"\d", r"\w", r"\s", r"\W", r"\pL", r"\p{Greek}", r"\x41", r"\-", r"\]", r"\["]))
        elif r < 0.75:
            parts.append(rng.choice(["[:alpha:]", "[:digit:]", "[:^space:]", "[:word:]", "[:foo:]"]))
        elif r < 0.85 and depth < 2:
            parts.append(_rx_class(rng, depth + 1))
        else:
            parts.append(rng.choice(["&&", "--", "~~"]) + rng.choice(["a-m", "[aeiou]", r"\d", "k"]))
    body = "".join(parts)
    if rng.random() < 0.05:
        body = rng.choice(["", "]", "-", "^"])
    return "[" + ("^" if rng.random() < 0.25 else "") + body + "]"


def _rx_pattern(rng, depth=0):
    r = rng.random()
    if depth > 3 or r < 0.35:
        k = rng.random()
        if k < 0.35:
            node = rng.choice(_RX_LITERALS)
        elif k < 0.6:
            node = rng.choice(_RX_ESCAPES)
        elif k < 0.75:
            node = _rx_class(rng, 0)
        else:
            node = rng.choice([".", "^", "$", ""])
    elif r < 0.55:
        node = "".join(_rx_pattern(rng, depth + 1) for _ in range(rng.randint(1, 3)))
    elif r < 0.7:
        node = "|".join(_rx_pattern(rng, depth + 1) for _ in range(rng.randint(2, 3)))
    else:
        inner = _rx_pattern(rng, depth + 1)
        g = rng.random()
        if g < 0.3:
            node = "(" + inner + ")"
        elif g < 0.55:
            node = "(?:" + inner + ")"
        elif g < 0.75:
            node = "(?" + rng.choice(_RX_FLAGS) + ":" + inner + ")"
        elif g < 0.85:
            node = "(?" + rng.choice(_RX_FLAGS) + ")" + inner
        else:
            node = "(?P<n" + str(rng.randint(0, 99)) + ">" + inner + ")"
    if rng.random() < 0.25:
        node = node + rng.choice(["*", "+", "?", "*?", "+?", "{2}", "{0,3}", "{1,}", "{3,1}", "{,2}", "{2", "**"])
    return node


def _rx_mutate(rng, p):
    """Syntax noise: a character inserted, deleted or replaced."""
    b = list(p)
    for _ in range(rng.randint(1, 2)):
        i = rng.randrange(len(b) + 1)
        c = rng.choice("()[]{}|\\^$.*+?-&~:#<>=! ")
        op = rng.random()
        if op < 0.4 or not b:
            b.insert(i, c)
        elif op < 0.7:
            del b[min(i, len(b) - 1)]
        else:
            b[min(i, len(b) - 1)] = c
    return "".join(b)


def _rx_inputs(rng, pattern, n):
    alphabet = [c for c in pattern if c not in "()[]{}|\\^$.*+?"] + _RX_LITERALS + ["\n", "\r", "!", "0", "Z"]
    return ["".join(rng.choice(alphabet) for _ in range(rng.randint(0, 12))) for _ in range(n)]


def fuzz_regex(oracle, rng, n, seed):
    """`pattern=`'s engine against Pydantic's (pydantic-core's Rust regex):
    random patterns, some with syntax noise, then random inputs; both
    matchers (NFA and lazy DFA) checked too."""
    from pydantic import Field, TypeAdapter, ValidationError
    from typing import Annotated
    f = Findings()
    for it in range(n):
        pattern = _rx_pattern(rng)
        if rng.random() < 0.3:
            pattern = _rx_mutate(rng, pattern)
        try:
            ta = TypeAdapter(Annotated[str, Field(pattern=pattern)])
            ref_kind = "ok"
        except Exception as e:
            ta = None
            ref_kind = "size" if "exceeds size limit" in str(e) else "syntax"
        ours = oracle.ask("regex", pattern.encode().hex(), "-")
        f.cases += 1
        if ref_kind == "size" and ours["compile"] in ("ok", "size"):
            f.known["Pydantic's size limit (10 MiB of its automaton) is its own; this engine's counts NFA states"] += 1
            continue
        if (ref_kind == "ok") != (ours["compile"] == "ok"):
            f.add(f"compile: Pydantic {ref_kind}, ours {ours['compile']}", {"seed": seed, "it": it, "pattern": pattern, "why": ours["why"]})
            continue
        if ta is None:
            f.agree["both refuse"] += 1
            continue
        same = True
        for text in _rx_inputs(rng, pattern, 4):
            try:
                ta.validate_python(text)
                want = True
            except ValidationError:
                want = False
            got = oracle.ask("regex", pattern.encode().hex(), text.encode().hex())
            if got["engines_agree"] is False:
                f.add("NFA and DFA disagree", {"seed": seed, "it": it, "pattern": pattern, "input": text})
                same = False
                break
            if got["match"] != want:
                f.add(f"match: Pydantic {want}, ours {got['match']}", {"seed": seed, "it": it, "pattern": pattern, "input": text})
                same = False
                break
        if same:
            f.agree["compiled, inputs agree"] += 1
    return f


# ------------------------------------------------------------------ main

def main():
    target = arg("--target", "all")
    n = int(arg("--iterations", "2000"))
    seed = int(arg("--seed", str(random.randrange(1 << 30))))
    oracle = Oracle(arg("--oracle", os.path.join(ROOT, "build", "fuzz", "oracle")))
    ok = True
    print(f"seed {seed}", flush=True)
    for name, fn in (("multipart", fuzz_multipart), ("dates", fuzz_dates), ("scalars", fuzz_scalars), ("floats", fuzz_floats), ("json", fuzz_json), ("base64", fuzz_base64), ("response", fuzz_response), ("regex", fuzz_regex)):
        if target in (name, "all"):
            ok = fn(oracle, random.Random(f"{seed}-{name}"), n, seed).report(name) and ok
    oracle.close()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
