"""OpenAPI 3.1 for the API layer: JSON Schemas of the supported types by
reflection, named components for models, and the Swagger UI page. The
output follows FastAPI's (Pydantic v2's schemas), so tools that read a
FastAPI document read this one."""

from .json import (
    K_BOOL,
    K_FLOAT,
    K_INT,
    K_LIST,
    K_MODEL,
    K_NONE,
    K_OPTIONAL,
    K_STRING,
    kind,
    quote,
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
            var next_lower = i + 1 < len(b) and Int(b[i + 1]) >= 0x61 and Int(b[i + 1]) <= 0x7A
            var prev_upper = prev >= 0x41 and prev <= 0x5A
            if prev_lower or (prev_upper and next_lower):
                out += " "
        out += chr(c)
    return out^


def snake(name: StringSpan) -> String:
    """`GetItem` -> `get_item`, for an operation id."""
    return words(name).lower().replace(" ", "_")


def with_title(schema: String, title: StringSpan) -> String:
    """Add a title to a schema, as Pydantic does for a field (not to a bare
    reference)."""
    if schema.startswith('{"$ref"') or schema.byte_length() < 2:
        return schema
    var out = String(schema[byte = 0 : schema.byte_length() - 1])
    if schema.byte_length() > 2:
        out += ","
    out += '"title":'
    out += quote(title)
    out += "}"
    return out^


def schema[T: AnyType](mut s: Schemas) -> String:
    """The JSON Schema of `T`; a model becomes a reference, with its own
    schema added to `s`."""
    comptime K = kind[T]()
    comptime if K == K_STRING:
        return '{"type":"string"}'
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
    elif K == K_MODEL:
        return String('{"$ref":"#/components/schemas/', component[T](s), '"}')
    else:
        comptime assert False, "mojo_http.api: unsupported type (String, Int, Float64, Bool, List, Optional or a model)"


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
                var word = (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A)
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
        comptime if kind[types[f]]() != K_OPTIONAL:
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
    return String(s).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;").replace("'", "&#x27;")


comptime SWAGGER_UI = "https://cdn.jsdelivr.net/npm/swagger-ui-dist@5.17.14"


def swagger_page(title: StringSpan, openapi_url: StringSpan) -> String:
    """FastAPI's `/docs`: Swagger UI from a CDN, reading the document."""
    var t = html_escape(title)
    return String(
        "<!DOCTYPE html>\n<html>\n<head>\n",
        '<link type="text/css" rel="stylesheet" href="', SWAGGER_UI, '/swagger-ui.css">\n',
        "<title>", t, " - Swagger UI</title>\n</head>\n<body>\n",
        '<div id="swagger-ui"></div>\n',
        '<script src="', SWAGGER_UI, '/swagger-ui-bundle.js"></script>\n',
        "<script>\nconst ui = SwaggerUIBundle({url: ", quote(openapi_url),
        ", dom_id: '#swagger-ui', layout: 'BaseLayout', deepLinking: true,",
        " showExtensions: true, showCommonExtensions: true,",
        " presets: [SwaggerUIBundle.presets.apis, SwaggerUIBundle.SwaggerUIStandalonePreset]})\n",
        "</script>\n</body>\n</html>\n",
    )
