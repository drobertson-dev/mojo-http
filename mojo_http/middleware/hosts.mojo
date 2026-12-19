"""`TrustedHost`: refuse requests whose Host is not one of the
application's (a guard against Host-header attacks), as Starlette's
TrustedHostMiddleware does.

    api.add_middleware(TrustedHost(["example.com", "*.example.com"]))

- A pattern is a host name, or `*.` and a domain for its subdomains, or
  `"*"` for any host (which makes this middleware do nothing).
- The Host field's port is not part of the comparison.
- A Host that is not allowed gets a 400, "Invalid host header". If the same
  name with `www.` in front is allowed (and `www_redirect`, the default),
  it gets a 307 to that name instead.
"""

from mojo_http.http import Middleware, Request, Response


def _path_and_query(req: Request) -> String:
    """The target as origin-form has it: an absolute-form target without
    its scheme and authority, which the redirect names itself."""
    var query = req.query()
    if query.byte_length() == 0:
        return String(req.path())  # ("/" where the target stops at its authority)
    return String(req.path(), "?", query)

struct TrustedHost(Copyable, Middleware):
    """See the module docs."""

    var _hosts: List[String]
    var _any: Bool
    var _www: Bool

    def __init__(out self, var allowed_hosts: List[String] = ["*"], *, www_redirect: Bool = True):
        self._any = "*" in allowed_hosts
        self._hosts = allowed_hosts^
        self._www = www_redirect

    def before(mut self, req: Request, res: Response) -> Bool:
        if self._any:
            return True
        var field = req.host()
        var colon = field.find(":").or_else(-1)
        var host = String(field[byte=0:colon]) if colon >= 0 else String(field)
        var www = False
        for pattern in self._hosts:
            if host == pattern or (pattern.startswith("*") and host.endswith(pattern[byte=1:])):
                return True
            if pattern.byte_length() == host.byte_length() + 4 and pattern.startswith("www.") and pattern.endswith(host):
                www = True
        if www and self._www:
            res.status(307)
            res.header("Location", String("https://" if req.is_secure() else "http://", "www.", field, _path_and_query(req)))
        else:
            res.status(400)
            res.header("Content-Type", "text/plain; charset=utf-8")
            res.text("Invalid host header")
        return False
