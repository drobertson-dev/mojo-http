"""Native access logs and live metrics, with no Python dependency.

Run with an optional port (8080 by default). /metrics snapshots this example's
single worker before its own response completes. /hello streams a declared
length. The hook also accounts for routing errors and rejected H1 heads.
"""
from std.sys import argv
from http_app import (
    App,
    Endpoint,
    Request,
    Response,
    ResponseInfo,
    Router,
    serve,
)
from http_app.observe import ResponseMetrics, log_response


__async def hello(req: Request, res: Response) -> Int:
    res.content_length(17)
    res.header("Content-Type", "text/plain")
    var code = __await res.send("Hello from ")
    if code:
        return code
    return __await res.send("Mojo.\n")


def metrics(req: Request, res: Response):
    res.header("Content-Type", "text/plain; version=0.0.4")
    res.text(req.param("_metrics"))


struct ObservedApp(App):
    var routes: Router
    var totals: ResponseMetrics

    def __init__(out self):
        self.routes = Router()
        self.routes.get[hello]("/hello")
        self.totals = ResponseMetrics()

    def __init__(out self, *, copy: Self):
        self.routes = copy.routes.copy()
        self.totals = ResponseMetrics()

    def endpoint(mut self, req: Request) -> Endpoint:
        if req.method() == "GET" and req.path() == "/metrics":
            req.add_param("_metrics", self.totals.text())
            return Endpoint.call(metrics)
        return self.routes.endpoint(req)

    def on_response(mut self, req: Request, info: ResponseInfo):
        self.totals.record(info)
        log_response(req, info)


def main() raises:
    var args = argv()
    var port = Int(args[1]) if len(args) > 1 else 8080
    serve(ObservedApp(), "127.0.0.1", port, 1)
