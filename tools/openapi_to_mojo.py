#!/usr/bin/env python3
"""Generate a mojo_http.api server from an OpenAPI 3 document: one struct per
schema, one Route per operation (typed Path, Query, Header and Body inputs,
the response model, the status), and the registrations. Path, query,
header and cookie parameters and form fields keep their defaults and
constraints (`Query[Int, default="10", ge=1]`). The handlers raise
501 until they are written; the API surface, validation, errors and
document are complete.

    python3 tools/openapi_to_mojo.py openapi.json -o server.mojo
    python3 tools/openapi_to_mojo.py http://127.0.0.1:8000/openapi.json -o server.mojo
    python3 tools/openapi_to_mojo.py --app main:app -o server.mojo    # a FastAPI app

A FastAPI application's own document makes the server it describes:
tests/api/codegen_check.py regenerates tests/api/fastapi_app.py's API and
checks that the generated server publishes the same document.

What maps (docs/API.md lists the layer's types): string, integer, number,
boolean, arrays, $ref to a schema (a struct), anyOf with null (Optional);
a form body's fields, urlencoded or multipart (a binary property is a
`File[UploadFile]`, or a List or Optional of them). A model's property with a default or
constraints becomes a `Field[T, default=..., gt=...]`; one that isn't
required and has no default, an Optional. Operation names come from
FastAPI's operation ids (its function names:
`read_item_items__item_id__get` -> ReadItem), or else from the summaries,
so the operation ids come out the same. An enum component becomes an
`Enum["Name", ...]` (strings) or an `IntEnum["Name", ...]` (integers), an
inline one (a Literal) a `OneOf[...]` or an `IntOneOf[...]`; an object of
string keys (`additionalProperties`) a `Map[T]`. Enums of other types,
oneOf and non-integer bounds aren't supported yet: they are reported, and
generation stops.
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


CONSTRAINTS = {"minimum": "ge", "maximum": "le", "exclusiveMinimum": "gt", "exclusiveMaximum": "lt",
               "minLength": "min_length", "maxLength": "max_length", "minItems": "min_length", "maxItems": "max_length"}


def function_name(op_id, path, method):
    """FastAPI's operation id is the function's name, the path with every
    non-word character as "_", then the method: the name, or None."""
    suffix = re.sub(r"\W", "_", path) + "_" + method
    if op_id and op_id.endswith(suffix) and len(op_id) > len(suffix):
        return op_id[: -len(suffix)]
    return None


# String formats that are types of their own (Pydantic's date, datetime, time, timedelta, UUID).
FORMATS = {"date": "Date", "date-time": "DateTime", "time": "Time", "duration": "TimeDelta", "uuid": "UUID"}


def default_text(value, where):
    """A default as the text an input's `default` parameter takes."""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float, str)):
        return str(value)
    raise Unsupported(f"{where}: default {value!r}")


def input_params(schema, where, model=False):
    """An input's, or a model field's, `default=` and constraint parameters,
    from its schema. A model field's default that isn't a string is JSON."""
    inner = schema
    if "anyOf" in schema:
        inner = next((s for s in schema["anyOf"] if s.get("type") != "null"), {})
    params = []
    if "default" in schema and schema["default"] is not None:
        value = schema["default"]
        # A model field's default is JSON, but for a plain String's.
        plain = isinstance(value, str) and "enum" not in inner and "format" not in inner
        text = value if plain or not model else json.dumps(value, separators=(",", ":"))
        params.append(f"default={json.dumps(default_text(value, where) if not model else text)}")
    for key, name in CONSTRAINTS.items():
        if key in inner:
            v = inner[key]
            if isinstance(v, float) and v.is_integer():
                v = int(v)
            if not isinstance(v, int) or isinstance(v, bool):
                raise Unsupported(f"{where}: {key} {v!r} (bounds are integers)")
            params.append(f"{name}={v}")
    if "pattern" in inner:
        # Pydantic's regular expressions, as the API layer takes them
        # (mojo_http/regex/engine.mojo); a pattern it refuses stops the server.
        params.append(f"pattern={json.dumps(inner['pattern'], ensure_ascii=False)}")
    for key in ("multipleOf", "format"):
        if key in inner and not (key == "format" and inner[key] in FORMATS):
            raise Unsupported(f"{where}: {key} {inner[key]!r}")
    return params


def binary(schema):
    """Whether a form property is a file (FastAPI writes UploadFile and bytes
    alike): UploadFile, a list of them, an optional one, or None."""
    if schema.get("contentMediaType") == "application/octet-stream" or schema.get("format") == "binary":
        return "UploadFile"
    if schema.get("type") == "array" and binary(schema.get("items", {})) == "UploadFile":
        return "List[UploadFile]"
    alts = [a for a in schema.get("anyOf", []) if a.get("type") != "null"]
    if len(alts) == 1 and len(alts) < len(schema.get("anyOf", [])) and binary(alts[0]):
        return f"Optional[{binary(alts[0])}]"
    return None


def input_field(kind, field, schema, required, where):
    """`var field: Kind[T, default=..., ...]`: Optional when it may be absent
    with no default."""
    t, already = mojo_type(schema, where)
    if not required and "default" not in schema and not already:
        t = f"Optional[{t}]"
    if "default" in schema and schema["default"] is None and not already:
        t = f"Optional[{t}]"
    params = input_params(schema, where)
    return f"    var {ident(field, where)}: {kind}[{', '.join([t] + params)}]"


def choice_type(values, where, name=None):
    """An enum's type: Enum/OneOf for strings, IntEnum/IntOneOf for
    integers; named for a component, inline (a Literal) otherwise."""
    if values and all(isinstance(v, str) for v in values):
        kind = "Enum" if name else "OneOf"
        args = [json.dumps(v) for v in values]
    elif values and all(isinstance(v, int) and not isinstance(v, bool) for v in values):
        kind = "IntEnum" if name else "IntOneOf"
        args = [str(v) for v in values]
    else:
        raise Unsupported(f"{where}: an enum of values other than all strings or all integers")
    return f"{kind}[" + ", ".join(([json.dumps(name)] if name else []) + args) + "]"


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
    if "enum" in schema:
        return choice_type(schema["enum"], where), False
    if isinstance(schema.get("additionalProperties"), dict) and not schema.get("properties"):
        inner, _ = mojo_type(schema["additionalProperties"], where + "{}")
        return f"Map[{inner}]", False
    for key in ("oneOf", "allOf", "additionalProperties"):
        if key in schema:
            raise Unsupported(f"{where}: {key}")
    t = schema.get("type")
    if t == "string" and schema.get("format") in FORMATS:
        return FORMATS[schema["format"]], False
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
        t, already = mojo_type(sub, where)
        has_default = "default" in sub and sub["default"] is not None
        if not already and (sub.get("default", 0) is None or (prop not in required and not has_default)):
            t = f"Optional[{t}]"
        params = input_params(sub, where, model=True)
        field = f"Field[{', '.join([t] + params)}]" if params else t
        lines.append(f"    var {ident(prop, where)}: {field}")
    return "\n".join(lines)


def operation(path, method, op, schemas):
    summary = op.get("summary") or op.get("operationId") or f"{method} {path}"
    function = function_name(op.get("operationId"), path, method)
    name = camel(function) if function else camel(summary)
    if name in schemas:
        # `def order(...) -> Order`: the route can't share the model's name
        # (its operation id then ends in "_route").
        name += "Route"
    fields = []
    for p in op.get("parameters", []):
        where = f"{name} {p['in']} {p['name']}"
        kind = {"path": "Path", "query": "Query", "header": "Header", "cookie": "Cookie"}.get(p["in"])
        if kind is None:
            raise Unsupported(f"{where}: {p['in']} parameters")
        field = p["name"].replace("-", "_") if p["in"] == "header" else p["name"]
        fields.append(input_field(kind, field, p.get("schema", {}), p.get("required", False), where))
    body = op.get("requestBody")
    if body:
        content = body.get("content", {})
        kind = next((k for k in ("application/x-www-form-urlencoded", "multipart/form-data") if k in content), None)
        if kind:
            # A form: the fields of its Body_... component, files among them.
            ref = content[kind].get("schema", {}).get("$ref", "")
            form = schemas.get(ref_name(ref), {})
            required = set(form.get("required", []))
            for prop, sub in form.get("properties", {}).items():
                file = binary(sub)
                if file:
                    fields.append(f"    var {ident(prop, name)}: File[{file}]")
                else:
                    fields.append(input_field("Form", prop, sub, prop in required, f"{name} form {prop}"))
        elif "application/json" in content:
            t = optional(content["application/json"].get("schema", {}), body.get("required", False), f"{name} body")
            fields.append(f"    var body: Body[{t}]")
        else:
            raise Unsupported(f"{name}: a request body that is neither JSON nor a form")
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
    if function and op.get("summary") and op["summary"] != function.replace("_", " ").title():
        registration += f", summary={json.dumps(op['summary'])}"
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
        "from mojo_http.api import (",
        "    Api, Body, Cookie, Date, DateTime, Enum, Field, File, Form, HTTPException, Header, IntEnum, IntOneOf, Map,",
        "    OneOf, Path, Query, Route, Time, TimeDelta, UUID, UploadFile, serve,",
        ")",
        "",
    ]
    forms = set()
    for ops in doc.get("paths", {}).values():
        for op in ops.values():
            content = op.get("requestBody", {}).get("content", {}) if isinstance(op, dict) else {}
            ref = (content.get("application/x-www-form-urlencoded") or content.get("multipart/form-data") or {}).get("schema", {}).get("$ref")
            if ref:
                forms.add(ref_name(ref))  # a form's fields become Form inputs, not a model
    for name, schema in schemas.items():
        if "enum" in schema and "properties" not in schema:
            # An Enum class: a choice, named as its component.
            parts.append("")
            parts.append(f"comptime {name} = {choice_type(schema['enum'], name, name)}")
            parts.append("")
    for name, schema in schemas.items():
        if name in SKIP_SCHEMAS or name in forms or ("enum" in schema and "properties" not in schema):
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
            name, code, registration = operation(path, method, ops[method], schemas)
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
