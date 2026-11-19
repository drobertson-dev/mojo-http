"""What a route adds to the OpenAPI document: its parameters, body, security and operation, worked out from its struct at compile time."""

from std.collections.string.string_span import get_static_string
from std.ffi import _Global
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort, remove
from std.tempfile import NamedTemporaryFile
from std.sys import stderr
from mojo_http.http import App, Context, Endpoint, ERR_TOO_LARGE, Handler, Request, Response, ResponseInfo, Router
from mojo_http.http.server import (
    app_work_begin,
    app_work_end,
    app_work_track,
    app_work_untrack,
    cleanup_context,
    close_cleanup_context,
    request_ends_after_write,
    worker_drain_deadline,
)
from mojo_http.runtime.executor import JoinHandle, current_executor, spawn, spawn_raising
from mojo_http.runtime.ops import cancel_requested
from mojo_http.runtime.io import ERR_CANCELLED, ERR_CLOSED, ERR_TIMED_OUT
from .json import (
    K_LIST,
    K_MODEL,
    K_NONE,
    K_OPTIONAL,
    K_BOOL,
    K_FLOAT,
    K_INT,
    K_STRING,
    K_CHOICE,
    K_DATE,
    K_DATETIME,
    K_INT_CHOICE,
    K_UUID,
    JsonReader,
    Unfiltered,
    bound_error,
    chars,
    choice_error,
    int_choice_error,
    invalid_error,
    INT_OK,
    INT_SIZE,
    float_text,
    int_text,
    is_integer_text,
    decode,
    detail_json,
    drop,
    encode,
    send_json,
    error_json,
    kind,
    length_error,
    pattern_error,
    parse_bool,
    parse_float,
    parse_int,
    put,
    quote,
    span,
    zero,
)
from .rules import (
    HIGH,
    LOW,
    NO_DEFAULT,
    Checked,
    Choice,
    Enum,
    Field,
    IntChoice,
    IntEnum,
    IntOneOf,
    Map,
    OneOf,
    is_choice,
    is_int_choice,
    matches,
    pattern_refusal,
    NO_PATTERN,
)
from .types import (
    Date,
    DateTime,
    Invalid,
    UUID,
    date_from_text,
    datetime_from_text,
    uuid_from_text,
)
from .schema import (
    HTTP_VALIDATION_ERROR,
    constraint_keys,
    default_json,
    inject,
    with_default,
    VALIDATION_ERROR,
    Schemas,
    schema,
    snake,
    oauth2_redirect_page,
    swagger_page,
    title,
    with_title,
    words,
)
from .multipart import (
    ERR_FORM,
    _close_spool,
    _content,
    _file_error,
    _open_spool,
    _receive,
    _spool_at,
    _upload,
)

from .api import (
    Input,
    SecurityScheme,
    _COOKIE,
    _DEPENDS,
    _Depending,
    _Extra,
    _FILE,
    _FORM,
    _HEADER,
    _PATH,
    _QUERY,
    _RouteMetadata,
    _STATE,
    _json_body,
    _merge_scopes,
    _scope_key_static,
    _split_scopes,
    _with_inputs,
    header_name,
)


def _has_inputs[R: AnyType]() -> Bool:
    """Whether R, or a dependency in its tree, has inputs that can fail
    validation (FastAPI documents a 422 response then)."""
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input):
            comptime if FT.source != _DEPENDS and FT.source != _STATE:
                return True
        comptime if conforms_to(FT, _Depending):
            comptime if _with_inputs[FT.Dep]():
                if _has_inputs[FT.Dep]():
                    return True
    return False

def _required[FT: Input]() -> Bool:
    """Whether an input must be given: not an Optional, and no default."""
    comptime if conforms_to(FT, Checked):
        comptime if FT.fallback != NO_DEFAULT:
            return False
    return kind[FT.Value]() != K_OPTIONAL

def _parameters[R: AnyType](source: Int, mut s: Schemas, mut keys: List[String], mut jsons: List[String], own: Bool = True, deps: Bool = True):
    """The document's parameters of one source (path, query, header or
    cookie): R's own, then its dependencies', depth-first, each once
    (FastAPI's order); `keys` (`where:name`) are those seen so far, and
    `jsons` the parameter objects, in order. `own` and `deps` choose the
    parts (a route's app and router dependencies go between them)."""
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
            comptime if FT.source == _PATH or FT.source == _QUERY or FT.source == _HEADER or FT.source == _COOKIE:
                if own and FT.source == source:
                    var name = materialize[names[i]]()
                    var shown = header_name(name) if source == _HEADER else String(name)
                    var where = "path" if source == _PATH else (
                        "query" if source == _QUERY else ("header" if source == _HEADER else "cookie")
                    )
                    var key = String(where, ":", shown)
                    if key not in keys:
                        keys.append(key^)
                        var required = source == _PATH or _required[FT]()
                        var sch = inject(schema[FT.Value](s), constraint_keys[FT, FT.Value]())
                        sch = with_default(sch, default_json[FT, FT.Value]())
                        jsons.append(String(
                            '{"name":', quote(shown), ',"in":"', where, '","required":',
                            "true" if required else "false",
                            ',"schema":', with_title(sch, title(shown)), "}",
                        ))
    if deps:
        comptime for i in range(reflect[R].field_count()):
            comptime FT = types[i]
            comptime if conforms_to(FT, _Depending):
                comptime if _with_inputs[FT.Dep]():
                    _parameters[FT.Dep](source, s, keys, jsons)

comptime _BINARY = '{"type":"string","contentMediaType":"application/octet-stream"}'

def _file_schema[V: AnyType]() -> String:
    """A File input's schema: binary, a list of it, or an optional one."""
    comptime K = kind[V]()
    comptime if K == K_OPTIONAL and conforms_to(V, Iterable):
        return String('{"anyOf":[', _file_schema[V.IteratorType[ImmutAnyOrigin].Element](), ',{"type":"null"}]}')
    elif K == K_LIST and conforms_to(V, Iterable) and reflect[V].name() != reflect[List[UInt8]].name():
        return String('{"items":', _BINARY, ',"type":"array"}')
    return _BINARY

def _form_body[R: AnyType](op_id: StringSpan, mut s: Schemas, extras: List[_Extra]) -> String:
    """The requestBody of a route with Form or File inputs: its own, its
    app and router dependencies', its dependencies' (empty if none has
    any). FastAPI's `Body_<operation id>` component, urlencoded, or
    multipart when there are files."""
    var names = List[String]()
    var schemas = List[String]()
    var needed = List[Bool]()
    var files = False
    _form_fields[R](s, names, schemas, needed, files, deps=False)
    for e in extras:
        files = files or e.form_files
        for k in range(len(e.form_doc_names)):
            if e.form_doc_names[k] not in names:
                names.append(e.form_doc_names[k].copy())
                schemas.append(e.form_doc_schemas[k].copy())
                needed.append(e.form_doc_required[k])
    _form_fields[R](s, names, schemas, needed, files, own=False)
    if len(names) == 0:
        return String()
    var props = String()
    var required = String()
    for k in range(len(names)):
        props += String("," if k > 0 else "", quote(names[k]), ":", schemas[k])
        if needed[k]:
            required += String("," if required.byte_length() > 0 else "", quote(names[k]))
    var name = String("Body_", op_id)
    var body = String('{"properties":{', props, '},"type":"object"')
    if required.byte_length() > 0:
        body += String(',"required":[', required, "]")
    body += String(',"title":', quote(name), "}")
    s.add(name, name.copy(), body^)
    return String(
        ',"requestBody":{"content":{"', "multipart/form-data" if files else "application/x-www-form-urlencoded",
        '":{"schema":{"$ref":"#/components/schemas/', name, '"}}}',
        ',"required":true' if required.byte_length() > 0 else "", "}",
    )

def _form_fields[R: AnyType](
    mut s: Schemas, mut seen: List[String], mut schemas: List[String], mut needed: List[Bool], mut files: Bool,
    own: Bool = True, deps: Bool = True,
):
    """The form fields of R, then of its dependencies, depth-first, each
    name once: names (`seen`), schemas (titled), and whether required."""
    comptime names = reflect[R].field_names()
    comptime types = reflect[R].field_types()
    comptime for i in range(reflect[R].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, Input) and conforms_to(FT, Checked):
            comptime if FT.source == _FORM or FT.source == _FILE:
                var name = materialize[names[i]]()
                if own and name not in seen:
                    seen.append(name)
                    var sch: String
                    comptime if FT.source == _FILE:
                        sch = with_title(_file_schema[FT.Value](), title(name))
                        files = True
                    else:
                        sch = inject(schema[FT.Value](s), constraint_keys[FT, FT.Value]())
                        sch = with_default(sch, default_json[FT, FT.Value]())
                        comptime if FT.schema_format.byte_length() > 0:
                            var open = String(sch[byte = 0 : sch.byte_length() - 1])
                            sch = String(open, ',"format":', quote(FT.schema_format), "}")
                        sch = with_title(sch, title(name))
                    schemas.append(sch^)
                    needed.append(_required[FT]())
    if deps:
        comptime for i in range(reflect[R].field_count()):
            comptime FT = types[i]
            comptime if conforms_to(FT, _Depending):
                comptime if _with_inputs[FT.Dep]():
                    _form_fields[FT.Dep](s, seen, schemas, needed, files)

struct _SecurityDoc(Movable):
    """A route's security schemes, for the document: each scheme's name,
    its scopes (merged, in order), whether it is required, and its
    `securitySchemes` entry."""

    var names: List[String]
    var scopes: List[List[String]]
    var required: List[Bool]
    var entries: List[String]
    var visited: List[String]

    def __init__(out self):
        self.names = List[String]()
        self.scopes = List[List[String]]()
        self.required = List[Bool]()
        self.entries = List[String]()
        self.visited = List[String]()

    def add(mut self, name: String, var scopes: List[String], required: Bool, var entry: String):
        for k in range(len(self.names)):
            if self.names[k] == name:
                for sc in scopes:
                    if sc not in self.scopes[k]:
                        self.scopes[k].append(sc.copy())
                return
        self.names.append(name)
        self.scopes.append(scopes^)
        self.required.append(required)
        self.entries.append(entry^)

    def count(self, required: Bool) -> Int:
        var n = 0
        for r in self.required:
            if r == required:
                n += 1
        return n

    def _requirement(self, k: Int) -> String:
        var out = String(quote(self.names[k]), ":[")
        for j in range(len(self.scopes[k])):
            if j > 0:
                out += ","
            out += quote(self.scopes[k][j])
        return out + "]"

    def json(self, anonymous: Bool) -> String:
        """The operation's `security`: the required schemes ANDed in one
        requirement; each optional one an alternative, beside the required
        ones; `{}` too for a route that takes anonymous callers. Empty
        without schemes."""
        var all = String()
        for k in range(len(self.names)):
            if self.required[k]:
                all += String("," if all.byte_length() > 0 else "", self._requirement(k))
        var out = String()
        if all.byte_length() > 0:
            out = String("{", all, "}")
        for k in range(len(self.names)):
            if not self.required[k]:
                var one = String("{", all, "," if all.byte_length() > 0 else "", self._requirement(k), "}")
                out += String("," if out.byte_length() > 0 else "", one)
        if anonymous and out.byte_length() > 0:
            out += ",{}"
        return out^

def _security[T: AnyType](mut doc: _SecurityDoc, scopes: String):
    """The security schemes in T's tree, depth-first, each dependency (with
    its scopes) once: FastAPI's order."""
    comptime types = reflect[T].field_types()
    comptime for i in range(reflect[T].field_count()):
        comptime FT = types[i]
        comptime if conforms_to(FT, _Depending):
            comptime D = FT.Dep
            var child = _merge_scopes(scopes, FT.own_scopes()) if FT.scoped else scopes.copy()
            var key = String(reflect[D].name(), "|", _scope_key_static[FT](child))
            if key not in doc.visited:
                doc.visited.append(key^)
                comptime if conforms_to(D, SecurityScheme):
                    doc.add(String(D.security_name), _split_scopes(child), D.security_required, D.scheme_json())
                comptime if _with_inputs[D]():
                    _security[D](doc, child)

def _operation[R: _RouteMetadata](
    method: StringSpan, path: StringSpan, summary: StringSpan, tags: StringSpan, security: StringSpan, mut s: Schemas, extras: List[_Extra]
) -> String:
    """The document's operation object for route R, with its app and router
    dependencies (`extras`)."""
    var name = String(reflect[R].base_name())
    var out = String("{")
    if tags.byte_length() > 0:
        out += '"tags":['
        var parts = String(tags).split(",")
        for k in range(len(parts)):
            if k > 0:
                out += ","
            out += quote(String(parts[k].strip()))
        out += "],"
    out += String('"summary":', quote(String(summary) if summary.byte_length() > 0 else words(name)))
    var op_id = snake(name)
    for b in path.as_bytes():
        var c = Int(b)
        var word = (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A) or c == 0x5F
        op_id += chr(c) if word else "_"
    op_id += "_"
    op_id += String(method).lower()
    out += String(',"operationId":', quote(op_id))
    if security.byte_length() > 0:
        out += String(',"security":[', security, "]")
    var keys = List[String]()
    var jsons = List[String]()
    for source in [_PATH, _QUERY, _HEADER, _COOKIE]:
        # The route's own, its app and router dependencies' (in their
        # order), then its own dependencies': FastAPI's.
        _parameters[R](source, s, keys, jsons, deps=False)
        for e in extras:
            for j in range(len(e.param_keys)):
                if e.param_sources[j] == source and e.param_keys[j] not in keys:
                    keys.append(e.param_keys[j].copy())
                    jsons.append(e.param_jsons[j].copy())
        _parameters[R](source, s, keys, jsons, own=False)
    if len(jsons) > 0:
        var params = String()
        for k in range(len(jsons)):
            params += String("," if k > 0 else "", jsons[k])
        out += String(',"parameters":[', params, "]")
    out += _form_body[R](op_id, s, extras)
    out += _json_body[R](op_id, s, extras)
    out += String(',"responses":{"', R.status, '":{"description":"Successful Response"')
    comptime if R.status != 204 and R.status != 304:
        comptime if kind[R.Out]() == K_NONE:
            out += ',"content":{"application/json":{"schema":{}}}'
        else:
            # FastAPI titles a response schema that isn't a model's.
            comptime if reflect[R.ResponseModel].name() != reflect[Unfiltered].name():
                var response = with_title(schema[R.ResponseModel](s), title(String("Response_", op_id)))
                out += String(',"content":{"application/json":{"schema":', response, "}}")
            else:
                var response = with_title(schema[R.Out](s), title(String("Response_", op_id)))
                out += String(',"content":{"application/json":{"schema":', response, "}}")
    out += "}"
    var inputs = _has_inputs[R]()
    for e in extras:
        inputs = inputs or e.has_inputs
    if inputs:
        out += ',"422":{"description":"Validation Error","content":{"application/json":{"schema":{"$ref":"#/components/schemas/HTTPValidationError"}}}}'
    out += "}}"
    return out^

def _joined_tags(a: StringSpan, b: StringSpan) -> String:
    """Two comma-separated tag lists, `a`'s first."""
    if a.byte_length() == 0:
        return String(b)
    if b.byte_length() == 0:
        return String(a)
    return String(a, ",", b)
