# Shared test data

Test data for the portable application interface
([the contract](../../docs/APP-CONTRACT.md)): cases that the HTTP/1.1,
HTTP/2 and ASGI checkers all send, so that a native application and an
ASGI one are held to the same policy over every transport.

- `h2-cookie-cases.json`: the HTTP/2 Cookie policy (split `cookie` fields
  joined with "; " at the first one's place; other fields untouched).
  `tests/asgi/h2_asgi_check.py` sends each case as explicit HPACK fields
  and compares the ASGI scope's headers.
- `request-targets.json`: the request-target policy (ASCII path and query,
  valid percent triplets, escapes kept; raw UTF-8, malformed escapes and
  other bytes outside RFC 3986 rejected). `tests/http/test_app.mojo`
  (HTTP/1.1) and `tests/h2/h2_check.py` (HTTP/2) send each case to a
  native application; `tests/asgi/asgi_check.py` and `h2_asgi_check.py` to
  an ASGI one.
- `header-values.json`: field values as bytes: obs-text kept, the text
  view empty unless UTF-8, other controls and DEL rejected, outer
  whitespace stripped (HTTP/1.1) or rejected (HTTP/2); response values sent
  as given or refused. `test_header_values` (`tests/http/test_app.mojo`),
  `h2_check.py` (`header_values`), and the ASGI checkers'
  `http.header_bytes.*` and `h2.header_bytes.*` (capability
  `asgi.header_bytes`).
- `request-target-forms.json`: the target forms and the path and query
  views they give (absolute-form's path follows the authority, "/" when
  there is none; "*" for OPTIONS only; no absolute-form over HTTP/2). The
  same four checkers send each case with its method:
  `test_request_target_forms` in `tests/http/test_app.mojo`, `h2_check.py`
  (`x-views`), and the ASGI checkers (`http.target_form.*`,
  `h2.target_form.*`).
