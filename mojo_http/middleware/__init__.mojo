"""Middleware that comes with mojo-http (the mechanism is
`mojo_http.http.middleware`): add them to an `Api` (`add_middleware`) or to
any application (`WithMiddleware`).

- `Cors`: cross-origin requests, as Starlette's CORSMiddleware answers them.
- `TrustedHost`: a 400 for a Host that is not one of the application's.
- `HttpsRedirect`: a 307 to https for a request that came without TLS.
- `Sessions`: a few values kept for a browser between its requests, in a
  signed cookie (`session(req)`).
- `RateLimit`: so many requests a client, so often; a 429 beyond that.
- `RequestId`: an X-Request-Id on every response, the request's own if it
  brought one.
- `SecurityHeaders`: the response fields browsers act on.
"""

from .cors import Cors
from .headers import SecurityHeaders
from .hosts import TrustedHost
from .https import HttpsRedirect
from .rate_limit import RateLimit
from .request_id import RequestId, request_id
from .sessions import Session, Sessions, session
