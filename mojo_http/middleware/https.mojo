"""`HttpsRedirect`: a request that came without TLS is answered with a 307
to the same URL over https, as Starlette's HTTPSRedirectMiddleware does.

    api.add_middleware(HttpsRedirect())

- The Host field's port is kept, unless it is 80 or 443.
- Behind a proxy that ends TLS, give the proxies to trust
  (`HttpsRedirect(proxy=ProxyHeaders("10.0.0.0/8"))`): a request they say
  came over https (X-Forwarded-Proto) is not redirected.
"""

from mojo_http.http import Middleware, ProxyHeaders, Request, Response, SCHEME_HTTP, SCHEME_HTTPS


def _path_and_query(req: Request) -> String:
    """The target as origin-form has it: an absolute-form target without
    its scheme and authority, which the redirect names itself."""
    var query = req.query()
    if query.byte_length() == 0:
        return String(req.path())  # ("/" where the target stops at its authority)
    return String(req.path(), "?", query)

struct HttpsRedirect(Copyable, Middleware):
    """See the module docs."""

    var _proxy: ProxyHeaders

    def __init__(out self, *, proxy: ProxyHeaders = ProxyHeaders()):
        self._proxy = proxy.copy()

    def before(mut self, req: Request, res: Response) -> Bool:
        var secure = req.is_secure()
        if self._proxy.active():
            var scheme = self._proxy.resolve(req).scheme
            if scheme == SCHEME_HTTPS:
                secure = True
            elif scheme == SCHEME_HTTP:
                secure = False
        if secure:
            return True
        var host = req.host()
        var colon = host.rfind(":").or_else(-1)
        var name = host
        if colon >= 0 and (host[byte = colon + 1 :] == "80" or host[byte = colon + 1 :] == "443"):
            name = host[byte=0:colon]
        res.status(307)
        res.header("Location", String("https://", name, _path_and_query(req)))
        return False
