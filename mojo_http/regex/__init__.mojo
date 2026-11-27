"""Regular expressions (mojo_http/regex/engine.mojo): Rust's `regex` crate's
syntax and semantics, as Pydantic uses them, matched in linear time.

    from mojo_http.regex import Regex, compile_regex

For `pattern=` in mojo_http.api (mojo_http/api/rules.mojo) and
`allow_origin_regex` in mojo_http.middleware's `Cors`."""

from .engine import Regex, compile_regex
