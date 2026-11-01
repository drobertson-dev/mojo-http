# Shared test data

Files here are kept byte for byte the same in mojo-http and
mojo-native-http, so that both servers are checked against the same cases.
Change them in both repositories at once.

- `h2-cookie-cases.json`: the HTTP/2 Cookie policy both servers follow
  (split `cookie` fields joined with "; " at the first one's place; other
  fields untouched). Written by mojo-native-http (handoff 33);
  `tests/asgi/h2_asgi_check.py` sends each case as explicit HPACK fields
  and compares the ASGI scope's headers.
