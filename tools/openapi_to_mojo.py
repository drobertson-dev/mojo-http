#!/usr/bin/env python3
"""Generate a mojo_http.api server from an OpenAPI 3 document: one struct per
schema, one Route per operation (typed Path, Query, Header and Body inputs,
the response model, the status), and the registrations. The handlers raise
501 until they are written; the API surface, validation, errors and
document are complete.

    python3 tools/openapi_to_mojo.py openapi.json -o server.mojo
    python3 tools/openapi_to_mojo.py http://127.0.0.1:8000/openapi.json -o server.mojo
    python3 tools/openapi_to_mojo.py --app main:app -o server.mojo    # a FastAPI app

A FastAPI application's own document makes the server it describes:
tests/api/codegen_check.py regenerates tests/api/fastapi_app.py's API and
checks that the generated server publishes the same document.

What maps (docs/API.md lists the layer's types): string, integer, number,
boolean, arrays, $ref to a schema (a struct), anyOf with null (Optional).
A property that isn't required, or has a default, becomes Optional (the
default is noted in a comment: the layer has no defaults yet). Operation
names come from FastAPI's summaries ("Read Item" -> ReadItem), so the
operation ids come out the same. Enums, oneOf, dictionaries and
constraints aren't supported yet: they are reported, and generation stops.
Standard library only.
"""

import argparse
import importlib
import json
import keyword
import re
import sys
import urllib.request

MOJO_KEYWORDS = {
    "alias", "comptime", "def", "deinit", "fn", "inout", "mut", "out", "owned",
    "raises", "ref", "self", "struct", "trait", "var", "read", "Self",
} | set(keyword.kwlist)

SKIP_SCHEMAS = {"HTTPValidationError", "ValidationError"}


class Unsupported(Exception):
    pass


def load(source, app):
    if app:
        sys.path.insert(0, "")
        module, _, attr = app.partition(":")
        obj = importlib.import_module(module)
        for name in (attr or "app").split("."):
            obj = getattr(obj, name)
        return obj.openapi()
    if source.startswith(("http://", "https://")):
        with urllib.request.urlopen(source) as r:
            return json.load(r)
    with open(source) as f:
        return json.load(f)


def ident(name, where):
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name) or name in MOJO_KEYWORDS:
        raise Unsupported(f"{where}: {name!r} isn't usable as a Mojo field name")
    return name


def camel(text):
    return "".join(w[:1].upper() + w[1:] for w in re.split(r"[^A-Za-z0-9]+", text) if w)


def ref_name(ref):
    return ref.rsplit("/", 1)[-1]


def mojo_type(schema, where):
    """The Mojo type of a JSON Schema, and whether it is already Optional."""
    if "$ref" in schema:
        return ref_name(schema["$ref"]), False
    if "anyOf" in schema:
        kinds = [s for s in schema["anyOf"] if s.get("type") != "null"]
        if len(kinds) == 1 and len(kinds) < len(schema["anyOf"]):
            inner, _ = mojo_type(kinds[0], where)
            return f"Optional[{inner}]", True
        raise Unsupported(f"{where}: anyOf other than one type or null")
    for key in ("enum", "oneOf", "allOf", "additionalProperties"):
        if key in schema:
            raise Unsupported(f"{where}: {key}")
    t = schema.get("type")
    if t == "string":
        return "String", False
    if t == "integer":
        return "Int", False
    if t == "number":
        return "Float64", False
    if t == "boolean":
        return "Bool", False
    if t == "array":
        inner, _ = mojo_type(schema.get("items", {}), where + "[]")
        return f"List[{inner}]", False
    if t == "null":
        return "NoneType", False
    if t is None and not schema:
        return "NoneType", False
    raise Unsupported(f"{where}: type {t!r}")


def optional(schema, required, where):
    t, already = mojo_type(schema, where)
    if already or required:
        return t
    return f"Optional[{t}]"


def model(name, schema):
    props = schema.get("properties", {})
    required = set(schema.get("required", []))
    lines = ["@fieldwise_init", f"struct {name}(Copyable):"]
    if schema.get("description"):
        lines.append(f'    """{schema["description"]}"""')
        lines.append("")
    if not props:
        lines.append("    pass")
    for prop, sub in props.items():
        where = f"{name}.{prop}"
        t = optional(sub, prop in required and "default" not in sub, where)
        note = f"  # default: {json.dumps(sub['default'])}" if "default" in sub else ""
        lines.append(f"    var {ident(prop, where)}: {t}{note}")
    return "\n".join(lines)


def operation(path, method, op):
    summary = op.get("summary") or op.get("operationId") or f"{method} {path}"
    name = camel(summary)
    fields = []
    for p in op.get("parameters", []):
        where = f"{name} {p['in']} {p['name']}"
        kind = {"path": "Path", "query": "Query", "header": "Header"}.get(p["in"])
        if kind is None:
            raise Unsupported(f"{where}: {p['in']} parameters")
        field = p["name"].replace("-", "_") if p["in"] == "header" else p["name"]
        t = optional(p.get("schema", {}), p.get("required", False), where)
        fields.append(f"    var {ident(field, where)}: {kind}[{t}]")
    body = op.get("requestBody")
    if body:
        content = body.get("content", {})
        if "application/json" not in content:
            raise Unsupported(f"{name}: a request body that isn't JSON")
        t = optional(content["application/json"].get("schema", {}), body.get("required", False), f"{name} body")
        fields.append(f"    var body: Body[{t}]")
    status, out = 200, "NoneType"
    for code, resp in sorted(op.get("responses", {}).items()):
        if code.startswith("2"):
            status = int(code)
            schema = resp.get("content", {}).get("application/json", {}).get("schema")
            if schema is not None:
                out, _ = mojo_type(schema, f"{name} response")
            break
    lines = [f"struct {name}(Route):"]
    lines.append(f'    """{method.upper()} {path}"""')
    lines.append("")
    lines.append(f"    comptime Out = {out}")
    if status != 200:
        lines.append(f"    comptime status = {status}")
    lines += fields
    lines.append("")
    lines.append(f"    def handle(self) raises -> {out}:")
    lines.append(f"        # TODO: {summary}")
    lines.append(f'        raise HTTPException(501, "Not implemented: {name}")')
    registration = f'    api.{method}[{name}]("{path}"'
    if op.get("tags"):
        registration += f', tags="{", ".join(op["tags"])}"'
    registration += ")"
    return name, "\n".join(lines), registration


def generate(doc):
    info = doc.get("info", {})
    schemas = doc.get("components", {}).get("schemas", {})
    parts = [
        "# Generated by tools/openapi_to_mojo.py from an OpenAPI document:",
        f"# {info.get('title', 'API')} {info.get('version', '')}. The handlers",
        "# raise 501 until they are written; the inputs, validation, errors and",
        "# the document are complete.",
        "",
        "from std.sys import argv",
        "",
        "from mojo_http.api import Api, Body, HTTPException, Header, Path, Query, Route, serve",
        "",
    ]
    for name, schema in schemas.items():
        if name in SKIP_SCHEMAS:
            continue
        parts.append("")
        parts.append(model(name, schema))
        parts.append("")
    registrations = []
    seen = set()
    for path, ops in doc.get("paths", {}).items():
        for method in ("get", "post", "put", "patch", "delete"):
            if method not in ops:
                continue
            name, code, registration = operation(path, method, ops[method])
            if name in seen:
                raise Unsupported(f"two operations named {name}")
            seen.add(name)
            parts.append("")
            parts.append(code)
            parts.append("")
            registrations.append(registration)
    parts += [
        "",
        "def main() raises:",
        "    var args = argv()",
        "    var port = Int(String(args[1])) if len(args) > 1 else 8000",
        "    var workers = Int(String(args[2])) if len(args) > 2 else 1",
        f'    var api = Api(title={json.dumps(info.get("title", "API"))}, version={json.dumps(info.get("version", "0.1.0"))})',
    ]
    parts += registrations
    parts.append('    serve(api^, "0.0.0.0", port, workers=workers)')
    return "\n".join(parts) + "\n"


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("source", nargs="?", help="an OpenAPI JSON file or URL")
    ap.add_argument("--app", help="a FastAPI application, module:attribute")
    ap.add_argument("-o", "--output", help="the Mojo file to write (default: standard output)")
    args = ap.parse_args()
    if not args.source and not args.app:
        ap.error("give an OpenAPI document or --app")
    doc = load(args.source, args.app)
    if isinstance(doc.get("openapi"), dict):
        doc = doc["openapi"]["json"]  # tests/api/fastapi_expected.json
    try:
        code = generate(doc)
    except Unsupported as e:
        print(f"openapi_to_mojo: unsupported: {e}", file=sys.stderr)
        return 1
    if args.output:
        with open(args.output, "w") as f:
            f.write(code)
    else:
        sys.stdout.write(code)
    return 0


if __name__ == "__main__":
    sys.exit(main())
