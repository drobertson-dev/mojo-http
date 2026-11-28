"""`SecurityHeaders`: the response fields browsers act on, added to every
response that does not set them itself.

    api.add_middleware(SecurityHeaders(hsts_seconds=31536000))

| Field | Default | Argument |
|---|---|---|
| X-Content-Type-Options | `nosniff` | `content_type_options=False` leaves it out |
| X-Frame-Options | `DENY` | `frame_options` ("" leaves it out) |
| Referrer-Policy | `strict-origin-when-cross-origin` | `referrer_policy` |
| Strict-Transport-Security | none | `hsts_seconds`, `hsts_include_subdomains`, `hsts_preload`; only on a request that came over TLS |
| Content-Security-Policy | none | `content_security_policy` |
| Permissions-Policy | none | `permissions_policy` |
| Cross-Origin-Opener-Policy | none | `cross_origin_opener_policy` |

A handler that sets one of them keeps its own value.
"""

from mojo_http.http import Middleware, Request, Response


struct SecurityHeaders(Copyable, Middleware):
    """See the module docs."""

    var _nosniff: Bool
    var _frame: String
    var _referrer: String
    var _hsts: String
    var _csp: String
    var _permissions: String
    var _opener: String

    def __init__(
        out self,
        *,
        content_type_options: Bool = True,
        frame_options: String = "DENY",
        referrer_policy: String = "strict-origin-when-cross-origin",
        hsts_seconds: Int = 0,
        hsts_include_subdomains: Bool = False,
        hsts_preload: Bool = False,
        content_security_policy: String = "",
        permissions_policy: String = "",
        cross_origin_opener_policy: String = "",
    ):
        self._nosniff = content_type_options
        self._frame = frame_options
        self._referrer = referrer_policy
        self._hsts = String()
        if hsts_seconds > 0:
            self._hsts = String("max-age=", hsts_seconds)
            if hsts_include_subdomains:
                self._hsts += "; includeSubDomains"
            if hsts_preload:
                self._hsts += "; preload"
        self._csp = content_security_policy
        self._permissions = permissions_policy
        self._opener = cross_origin_opener_policy

    def on_head(mut self, req: Request, res: Response):
        if self._nosniff and not res.has_header("x-content-type-options"):
            res.header("X-Content-Type-Options", "nosniff")
        if self._frame.byte_length() > 0 and not res.has_header("x-frame-options"):
            res.header("X-Frame-Options", self._frame)
        if self._referrer.byte_length() > 0 and not res.has_header("referrer-policy"):
            res.header("Referrer-Policy", self._referrer)
        if self._hsts.byte_length() > 0 and req.is_secure() and not res.has_header("strict-transport-security"):
            res.header("Strict-Transport-Security", self._hsts)
        if self._csp.byte_length() > 0 and not res.has_header("content-security-policy"):
            res.header("Content-Security-Policy", self._csp)
        if self._permissions.byte_length() > 0 and not res.has_header("permissions-policy"):
            res.header("Permissions-Policy", self._permissions)
        if self._opener.byte_length() > 0 and not res.has_header("cross-origin-opener-policy"):
            res.header("Cross-Origin-Opener-Policy", self._opener)
