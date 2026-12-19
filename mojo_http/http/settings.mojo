"""A `ServerConfig` from a settings file, for what a deployment changes without a rebuild:
`serve(app, host, port, config=ServerConfig.load("mojo-http.toml"))`.

The file is a small part of TOML, with a line for each field of `ServerConfig` to change
and the defaults for the rest:

    # Behind Caddy, which adds its own.
    date_header = false
    max_body = 10_485_760

A name the config doesn't have, or a value of the wrong kind, stops the server starting:
a typo must not leave a setting quietly at its default. `docs/DEPLOYING.md` says what's
worth changing and what it costs.
"""

from std.reflection import reflect

from .server import ServerConfig


def load_settings(path: StringSpan, base: ServerConfig = ServerConfig.default()) raises -> ServerConfig:
    """`base` (the defaults, unless a program has its own to start from) with the file's
    lines on top."""
    with open(String(path), "r") as f:
        return parse_settings(f.read(), base)


def parse_settings(text: StringSpan, base: ServerConfig = ServerConfig.default()) raises -> ServerConfig:
    """`base` (the defaults, unless given), with each `name = value` line of `text` on top."""
    var config = base
    var number = 0
    for raw in text.splitlines():
        number += 1
        var line = _without_comment(raw)
        if line.byte_length() == 0:
            continue
        var at = line.find("=").or_else(-1)
        if at < 0:
            raise _bad(number, "expected `name = value`")
        var name = line[byte=:at].strip()
        var value = line[byte=at + 1:].strip()
        if not _set(config, name, value):
            raise _bad(number, String("no setting `", name, "`, or it can't be `", value, "`"))
    return config


def _without_comment(line: StringSpan) -> StringSpan[line.origin]:
    var at = line.find("#").or_else(-1)
    return (line if at < 0 else line[byte=:at]).strip()


def _bad(number: Int, why: StringSpan) -> Error:
    return Error(String("settings, line ", number, ": ", why))


def _set(mut config: ServerConfig, name: StringSpan, value: StringSpan) -> Bool:
    """The field called `name` set to `value`, if there is one and it can be."""
    comptime names = reflect[ServerConfig].field_names()
    comptime for f in range(reflect[ServerConfig].field_count()):
        if name == materialize[names[f]]():
            if name == "memory_budget" and value == "-1":
                # The one setting with a negative value to write: no budget.
                config.memory_budget = -1
                return True
            return _assign(reflect[ServerConfig].field_ref[f](config), value)
    return False


def _assign[T: AnyType](ref field: T, value: StringSpan) -> Bool:
    var at = Int(Pointer(to=field))
    comptime if reflect[T].name() == "Bool":
        return _read_bool(Pointer[Bool, MutUntrackedOrigin](unsafe_from_address=at)[], value)
    else:
        comptime assert reflect[T].name() == "SIMD[DType.int, 1]", "a setting is an Int or a Bool"
        return _read_int(Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at)[], value)


def _read_bool(mut field: Bool, value: StringSpan) -> Bool:
    if value == "true":
        field = True
    elif value == "false":
        field = False
    else:
        return False
    return True


def _read_int(mut field: Int, value: StringSpan) -> Bool:
    """Digits, which `_` may separate as in TOML."""
    var n = 0
    var digits = 0
    for b in value.as_bytes():
        var c = Int(b)
        if c == ord("_"):
            continue
        if c < ord("0") or c > ord("9") or n > (Int.max - 9) // 10:
            return False
        n = n * 10 + c - ord("0")
        digits += 1
    if digits == 0:
        return False
    field = n
    return True
