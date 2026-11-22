# Adapted from mojo-http 5b955c8d4228e6ace001458de6dfb45508b38d9c (mojo_http/api/schema.mojo).
# Choice additions adapted from mojo-http efc4a99; integer choices and maps from a7df516.
# Date/DateTime/UUID additions adapted from mojo-http 0b423d2.
# Apache-2.0 WITH LLVM-exception; see licenses/mojo-http.txt.
"""OpenAPI 3.1 for the API layer: JSON Schemas of the supported types by
reflection, named components for models, and the Swagger UI page. The
output follows FastAPI's (Pydantic v2's schemas), so tools that read a
FastAPI document read this one."""

from std.os import abort

from .json import (
    K_BOOL,
    K_CHOICE,
    K_DATE,
    K_DATETIME,
    K_FIELD,
    K_INT_CHOICE,
    K_MAP,
    K_FLOAT,
    K_INT,
    K_LIST,
    K_MODEL,
    K_NONE,
    K_OPTIONAL,
    K_STRING,
    K_UUID,
    kind,
    field_default_json,
    parse_bool,
    parse_float,
    parse_int,
    parse_choice_int,
    quote,
)
from .rules import (
    HIGH,
    LOW,
    NO_DEFAULT,
    NO_PATTERN,
    pattern_refusal,
    Checked,
    Choice,
    IntChoice,
    ModelField,
    StrMap,
)


struct Schemas(Copyable):
    """The models a document refers to (`#/components/schemas/...`)."""

    var _keys: List[String]
    """Each model's full type name, so that two models with one name stay
    apart."""
    var _names: List[String]
    var _bodies: List[String]

    def __init__(out self):
        self._keys = List[String]()
        self._names = List[String]()
        self._bodies = List[String]()

    def add(mut self, key: StringSpan, var name: String, var body: String):
        self._keys.append(String(key))
        self._names.append(name^)
        self._bodies.append(body^)

    def json(self) -> String:
        """`{"Name":{...},...}`, sorted by name as FastAPI sorts them."""
        var order = List[Int]()
        for i in range(len(self._names)):
            var k = len(order)
            while k > 0 and self._names[order[k - 1]] > self._names[i]:
                k -= 1
            order.insert(k, i)
        var out = String("{")
        for k in range(len(order)):
            if k > 0:
                out += ","
            out += quote(self._names[order[k]])
            out += ":"
            out += self._bodies[order[k]]
        out += "}"
        return out^

    def count(self) -> Int:
        return len(self._names)


def title(name: StringSpan) -> String:
    """Pydantic's field title: `item_id` becomes "Item Id" (Python's
    `str.title` of the name with spaces for underscores)."""
    var out = String()
    var prev_letter = False
    for b in name.as_bytes():
        var c = Int(b)
        if c == 0x5F:
            c = 0x20
        var letter = (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A)
        if letter and not prev_letter and c >= 0x61:
            c -= 0x20
        elif letter and prev_letter and c <= 0x5A:
            c += 0x20
        out += chr(c)
        prev_letter = letter
    return out^


def words(name: StringSpan) -> String:
    """A type name as words, for a summary: `GetItem` -> "Get Item",
    `HTTPStatus` -> "HTTP Status"."""
    var b = name.as_bytes()
    var out = String()
    for i in range(len(b)):
        var c = Int(b[i])
        var upper = c >= 0x41 and c <= 0x5A
        if i > 0 and upper:
            var prev = Int(b[i - 1])
            var prev_lower = prev >= 0x61 and prev <= 0x7A
            var next_lower = (
                i + 1 < len(b)
                and Int(b[i + 1]) >= 0x61
                and Int(b[i + 1]) <= 0x7A
            )
            var prev_upper = prev >= 0x41 and prev <= 0x5A
            if prev_lower or (prev_upper and next_lower):
                out += " "
        out += chr(c)
    return out^


def snake(name: StringSpan) -> String:
    """`GetItem` -> `get_item`, for an operation id."""
    return words(name).lower().replace(" ", "_")


def with_title(schema: String, title: StringSpan, field: Bool = True) -> String:
    """Add a title to a schema, as Pydantic does for a model's field: not to
    a model's reference, nor to an optional one (`anyOf` it and null), which
    Pydantic leaves untitled (`field_title_should_be_set`). Not a field (a
    body FastAPI documents alone): only a bare reference is left as is."""
    if schema.startswith('{"$ref"') or schema.byte_length() < 2:
        return schema
    if (
        field
        and schema.startswith('{"anyOf":[{"$ref":')
        and schema.endswith(',{"type":"null"}]}')
        and schema.count('"$ref"') == 1
    ):
        return schema
    var out = String(schema[byte = 0 : schema.byte_length() - 1])
    if schema.byte_length() > 2:
        out += ","
    out += '"title":'
    out += quote(title)
    out += "}"
    return out^


def constraint_keys[FT: Checked, V: AnyType]() -> String:
    """FT's constraints as JSON Schema keys (one order everywhere; FastAPI's
    varies between parameters and form bodies, which means nothing)."""
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        return constraint_keys[FT, V.IteratorType[ImmutAnyOrigin].Element]()
    var out = String()
    comptime if K == K_STRING:
        comptime if FT.matching != NO_PATTERN:
            var problem = pattern_refusal[FT.matching]()
            if problem.byte_length():
                abort(String("http_app.api: invalid field pattern: ", problem))
            out += String(',"pattern":', quote(FT.matching))
        comptime if FT.shortest >= 0:
            out += String(',"minLength":', FT.shortest)
        comptime if FT.longest >= 0:
            out += String(',"maxLength":', FT.longest)
    elif K == K_INT or K == K_FLOAT:
        comptime if FT.at_least != LOW:
            out += String(',"minimum":', FT.at_least)
        comptime if FT.at_most != HIGH:
            out += String(',"maximum":', FT.at_most)
        comptime if FT.above != LOW:
            out += String(',"exclusiveMinimum":', FT.above)
        comptime if FT.below != HIGH:
            out += String(',"exclusiveMaximum":', FT.below)
    if out.byte_length() > 0:
        return String(out[byte=1:])
    return out^


def default_json[FT: Checked, V: AnyType]() -> String:
    """FT's default as JSON, empty if it has none."""
    comptime if FT.fallback == NO_DEFAULT:
        return String()
    comptime if conforms_to(FT, ModelField):
        return field_default_json[FT]()
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        return default_json[FT, V.IteratorType[ImmutAnyOrigin].Element]()
    elif K == K_STRING or K == K_CHOICE or K == K_DATE or K == K_DATETIME or K == K_UUID:
        return quote(FT.fallback)
    elif K == K_INT:
        return String(parse_int(FT.fallback).or_else(0))
    elif K == K_INT_CHOICE:
        return String(parse_choice_int(FT.fallback).or_else(0))
    elif K == K_FLOAT:
        return String(parse_float(FT.fallback).or_else(0.0))
    elif K == K_BOOL:
        return "true" if parse_bool(FT.fallback).or_else(False) else "false"
    return String(FT.fallback)  # a list's or a model's: JSON already


def inject(schema: String, keys: String) -> String:
    """`keys` added to a schema: inside its first alternative if it is an
    anyOf (an Optional's), else at its end."""
    if keys.byte_length() == 0:
        return schema
    if schema.startswith('{"anyOf":['):
        var close = schema.find("}")
        return String(schema[byte=:close], ",", keys, schema[byte=close:])
    return String(schema[byte = 0 : schema.byte_length() - 1], ",", keys, "}")


def with_default(schema: String, default: String) -> String:
    if default.byte_length() == 0:
        return schema
    return String(
        schema[byte = 0 : schema.byte_length() - 1], ',"default":', default, "}"
    )


def schema[T: AnyType](mut s: Schemas) -> String:
    """The JSON Schema of `T`; a model becomes a reference, with its own
    schema added to `s`."""
    comptime K = kind[T]()
    comptime if K == K_STRING:
        return '{"type":"string"}'
    elif K == K_DATE:
        return '{"type":"string","format":"date"}'
    elif K == K_DATETIME:
        return '{"type":"string","format":"date-time"}'
    elif K == K_UUID:
        return '{"type":"string","format":"uuid"}'
    elif K == K_INT:
        return '{"type":"integer"}'
    elif K == K_FLOAT:
        return '{"type":"number"}'
    elif K == K_BOOL:
        return '{"type":"boolean"}'
    elif K == K_NONE:
        return '{"type":"null"}'
    elif K == K_LIST and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        return String('{"items":', schema[E](s), ',"type":"array"}')
    elif K == K_OPTIONAL and conforms_to(T, Iterable):
        comptime E = T.IteratorType[ImmutAnyOrigin].Element
        return String('{"anyOf":[', schema[E](s), ',{"type":"null"}]}')
    elif K == K_CHOICE and conforms_to(T, Choice):
        var values = String()
        for i in range(T.count()):
            values += String("," if i > 0 else "", quote(T.choice(i)))
        comptime if T.choice_name.byte_length() == 0:
            if T.count() == 1:
                return String(
                    '{"const":', quote(T.choice(0)), ',"type":"string"}'
                )
            return String('{"enum":[', values, '],"type":"string"}')
        else:
            # An Enum class's: a component of its own.
            var key = String(reflect[T].name())
            var name = String(T.choice_name)
            var known = False
            for i in range(len(s._keys)):
                known = known or s._keys[i] == key
            if not known:
                s.add(
                    key,
                    name.copy(),
                    String(
                        '{"type":"string","enum":[',
                        values,
                        '],"title":',
                        quote(name),
                        "}",
                    ),
                )
            return String('{"$ref":"#/components/schemas/', name, '"}')
    elif K == K_INT_CHOICE and conforms_to(T, IntChoice):
        var values = String()
        for i in range(T.count()):
            values += String("," if i > 0 else "", T.choice(i))
        comptime if T.choice_name.byte_length() == 0:
            if T.count() == 1:
                return String('{"const":', T.choice(0), ',"type":"integer"}')
            return String('{"enum":[', values, '],"type":"integer"}')
        else:
            var key = String(reflect[T].name())
            var name = String(T.choice_name)
            var known = False
            for i in range(len(s._keys)):
                known = known or s._keys[i] == key
            if not known:
                s.add(
                    key,
                    name.copy(),
                    String(
                        '{"type":"integer","enum":[',
                        values,
                        '],"title":',
                        quote(name),
                        "}",
                    ),
                )
            return String('{"$ref":"#/components/schemas/', name, '"}')
    elif K == K_MAP and conforms_to(T, StrMap):
        return String(
            '{"additionalProperties":', schema[T.Value](s), ',"type":"object"}'
        )
    elif K == K_FIELD and conforms_to(T, ModelField):
        # The value's schema, with the field's constraints and default.
        var sch = inject(schema[T.Value](s), constraint_keys[T, T.Value]())
        return with_default(sch, default_json[T, T.Value]())
    elif K == K_MODEL:
        return String('{"$ref":"#/components/schemas/', component[T](s), '"}')
    else:
        comptime assert False, (
            "http_app.api: unsupported type (String, Int, Float64, Bool, Date,"
            " DateTime, UUID, List, Optional or a model)"
        )


def _required[T: AnyType]() -> Bool:
    """Whether a model's field must be given: not an Optional, nor a Field
    with a default or of an Optional."""
    comptime if kind[T]() == K_FIELD and conforms_to(T, ModelField):
        return T.fallback == NO_DEFAULT and kind[T.Value]() != K_OPTIONAL
    return kind[T]() != K_OPTIONAL


def component[T: AnyType](mut s: Schemas) -> String:
    """The component name of model `T`, adding its schema on first use."""
    var key = String(reflect[T].name())
    for i in range(len(s._keys)):
        if s._keys[i] == key:
            return s._names[i].copy()
    var name = String(reflect[T].base_name())
    for i in range(len(s._names)):
        if s._names[i] == name:
            # Another model has this name (two modules, or another
            # instance of a generic model): use the full name.
            name = String()
            for b in key.as_bytes():
                var c = Int(b)
                var word = (
                    (c >= 0x30 and c <= 0x39)
                    or (c >= 0x41 and c <= 0x5A)
                    or (c >= 0x61 and c <= 0x7A)
                )
                name += chr(c) if word else "_"
            break
    # Recorded before the fields, so a model that refers to itself ends.
    var at = len(s._keys)
    s.add(key, name.copy(), String())
    comptime names = reflect[T].field_names()
    comptime types = reflect[T].field_types()
    var props = String()
    var required = String()
    comptime for f in range(reflect[T].field_count()):
        var fname = materialize[names[f]]()
        if props.byte_length() > 0:
            props += ","
        props += quote(fname)
        props += ":"
        props += with_title(schema[types[f]](s), title(fname))
        if _required[types[f]]():
            if required.byte_length() > 0:
                required += ","
            required += quote(fname)
    var body = String('{"properties":{', props, '},"type":"object"')
    if required.byte_length() > 0:
        body += String(',"required":[', required, "]")
    body += String(',"title":', quote(name), "}")
    s._bodies[at] = body^
    return name^


comptime VALIDATION_ERROR = (
    '{"properties":{"loc":{"items":{"anyOf":[{"type":"string"},{"type":"integer"}]},'
    '"type":"array","title":"Location"},"msg":{"type":"string","title":"Message"},'
    '"type":{"type":"string","title":"Error Type"},"input":{"title":"Input"},'
    '"ctx":{"type":"object","title":"Context"}},"type":"object",'
    '"required":["loc","msg","type"],"title":"ValidationError"}'
)

comptime HTTP_VALIDATION_ERROR = (
    '{"properties":{"detail":{"items":{"$ref":"#/components/schemas/ValidationError"},'
    '"type":"array","title":"Detail"}},"type":"object","title":"HTTPValidationError"}'
)


def html_escape(s: StringSpan) -> String:
    return (
        String(s)
        .replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace('"', "&quot;")
        .replace("'", "&#x27;")
    )


comptime SWAGGER_UI = "https://cdn.jsdelivr.net/npm/swagger-ui-dist@5.17.14"


def swagger_page(
    title: StringSpan,
    openapi_url: StringSpan,
    oauth2_redirect_url: StringSpan = "",
) -> String:
    """FastAPI's `/docs`: Swagger UI from a CDN, reading the document, and
    told where its OAuth2 redirect page is (`oauth2_redirect_page`), if
    anywhere."""
    var t = html_escape(title)
    var redirect = String()
    if oauth2_redirect_url.byte_length() > 0:
        redirect = String(
            " oauth2RedirectUrl: window.location.origin + ",
            _script_string(oauth2_redirect_url),
            ",",
        )
    return String(
        "<!DOCTYPE html>\n<html>\n<head>\n",
        '<link type="text/css" rel="stylesheet" href="',
        SWAGGER_UI,
        '/swagger-ui.css">\n',
        "<title>",
        t,
        " - Swagger UI</title>\n</head>\n<body>\n",
        '<div id="swagger-ui"></div>\n',
        '<script src="',
        SWAGGER_UI,
        '/swagger-ui-bundle.js"></script>\n',
        "<script>\nconst ui = SwaggerUIBundle({url: ",
        _script_string(openapi_url),
        ", dom_id: '#swagger-ui', layout: 'BaseLayout', deepLinking: true,",
        " showExtensions: true, showCommonExtensions: true,",
        redirect,
        (
            " presets: [SwaggerUIBundle.presets.apis,"
            " SwaggerUIBundle.SwaggerUIStandalonePreset]})\n"
        ),
        "</script>\n</body>\n</html>\n",
    )


def _script_string(s: StringSpan) -> String:
    """A JavaScript string literal safe inside a `<script>` element: JSON's,
    with `<` escaped, so no `</script>` can end the element early."""
    return quote(s).replace("<", "\\u003c")


def oauth2_redirect_page() -> String:
    """Where Swagger UI's OAuth2 authorization comes back to (FastAPI's
    `/docs/oauth2-redirect`): hands the code, or the token, to the `/docs`
    window that opened it (`window.opener.swaggerUIRedirectOauth2`), then
    closes. Swagger UI's redirect protocol, written here."""
    return String(
        (
            '<!doctype html>\n<html lang="en-US">\n<head>\n<title>Swagger UI:'
            " OAuth2 Redirect</title>\n</head>\n<body>\n"
        ),
        "<script>\n'use strict';\n(function () {\n",
        (
            "  var oauth2 = window.opener &&"
            " window.opener.swaggerUIRedirectOauth2;\n"
        ),
        (
            "  if (!oauth2) {\n    document.body.textContent = 'No OAuth2"
            " authorization is in progress.';\n    return;\n  }\n"
        ),
        "  var flow = oauth2.auth.schema.get('flow');\n",
        (
            "  var text = /code|token|error/.test(window.location.hash) ?"
            " window.location.hash.substring(1)"
        ),
        " : window.location.search.substring(1);\n",
        (
            "  var params = {};\n  new URLSearchParams(text).forEach(function"
            " (v, k) { params[k] = v; });\n"
        ),
        "  var stateOk = params.state === oauth2.state;\n",
        (
            "  if ((flow === 'accessCode' || flow === 'authorizationCode' ||"
            " flow === 'authorization_code') && !oauth2.auth.code) {\n"
        ),
        "    if (!stateOk) {\n",
        (
            "      oauth2.errCb({authId: oauth2.auth.name, source: 'auth',"
            " level: 'warning',"
        ),
        (
            " message: 'Authorization may be unsafe: the state returned does"
            " not match the one sent.'});\n    }\n"
        ),
        (
            "    if (params.code) {\n      delete oauth2.state;\n     "
            " oauth2.auth.code = params.code;\n"
        ),
        (
            "      oauth2.callback({auth: oauth2.auth, redirectUrl:"
            " oauth2.redirectUrl});\n"
        ),
        "    } else {\n",
        (
            "      var message = params.error ? '[' + params.error + ']: ' +"
            " (params.error_description || 'no code received')"
        ),
        (
            " + (params.error_uri ? '. More: ' + params.error_uri : '') :"
            " '[Authorization failed]: no code received.';\n"
        ),
        (
            "      oauth2.errCb({authId: oauth2.auth.name, source: 'auth',"
            " level: 'error', message: message});\n    }\n"
        ),
        "  } else {\n",
        (
            "    oauth2.callback({auth: oauth2.auth, token: params, isValid:"
            " stateOk, redirectUrl: oauth2.redirectUrl});\n"
        ),
        "  }\n  window.close();\n})();\n</script>\n</body>\n</html>\n",
    )
