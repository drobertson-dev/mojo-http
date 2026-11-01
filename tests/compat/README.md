# Shared test data

Files here are kept byte for byte the same in mojo-http and
mojo-native-http, so that both servers are checked against the same cases.
Change them in both repositories at once.

- `h2-cookie-cases.json`: the HTTP/2 Cookie policy both servers follow
  (split `cookie` fields joined with "; " at the first one's place; other
  fields untouched). Written by mojo-native-http (handoff 33);
  `tests/asgi/h2_asgi_check.py` sends each case as explicit HPACK fields
  and compares the ASGI scope's headers.
- `request-targets.json`: the request-target policy both servers follow
  (ASCII path and query, valid percent triplets, escapes kept; raw UTF-8,
  malformed escapes and other bytes outside RFC 3986 rejected). Written by
  mojo-native-http (1 November 2026). `tests/http/test_app.mojo`
  (HTTP/1.1) and `tests/h2/h2_check.py` (HTTP/2) send each case to a
  native application; `tests/asgi/asgi_check.py` and `h2_asgi_check.py` to
  an ASGI one.
- `header-values.json`: field values as bytes: obs-text kept, the text
  view empty unless UTF-8, other controls and DEL rejected, outer
  whitespace stripped (HTTP/1.1) or rejected (HTTP/2); response values sent
  as given or refused. Written by mojo-http from handoff 41, with
  mojo-native-http's additions (outer HTAB, response whitespace).
  `test_header_values` (`tests/http/test_app.mojo`), `h2_check.py`
  (`header_values`), and the ASGI checkers' `http.header_bytes.*` and
  `h2.header_bytes.*` (capability `asgi.header_bytes`).
- `request-target-forms.json`: the target forms and the path and query
  views they give (absolute-form's path follows the authority, "/" when
  there is none; "*" for OPTIONS only; no absolute-form over HTTP/2).
  Written by mojo-native-http (handoff 39's reply, 1 November 2026). The
  same four checkers send each case with its method:
  `test_request_target_forms` in `tests/http/test_app.mojo`, `h2_check.py`
  (`x-views`), and the ASGI checkers (`http.target_form.*`,
  `h2.target_form.*`).
