# A portable application (docs/APP-CONTRACT.md): it imports only the
# `http_app` facade, so the same file is meant to run on mojo-http (release
# Mojo) and on mojo-native-http (its patched compiler), each with
# its own `http_app`. Routing, a buffered endpoint, an async streamed
# response that sleeps through the request's Context, and an upload of any
# size read as it arrives.
#
# Build with the command in the current repository README, then run the
# portable_app executable with an optional port argument (default 8080).
#
#   curl http://127.0.0.1:8080/users/7
#   curl -N http://127.0.0.1:8080/ticks
#   curl --data-binary @file http://127.0.0.1:8080/upload
#   curl --data 'hi' http://127.0.0.1:8080/echo

from std.sys import argv

from http_app import Request, Response, Router, serve


def index(req: Request, res: Response):
    res.header("Content-Type", "text/plain")
    res.text("a portable http_app application\n")


def user(req: Request, res: Response):
    res.text(String("user ", req.param("id"), "\n"))


def echo(req: Request, res: Response):
    """Buffered: the body arrives whole, as bytes."""
    res.write_bytes(req.body_bytes())


__async def ticks(req: Request, res: Response) -> Int:
    """Streamed: three lines, 100 ms apart, sleeping through the request's
    own Context (no core-specific runtime import)."""
    var cx = req.context()
    var i = 0
    while i < 3:
        if __await res.send(String("tick ", i, "\n")) != 0:
            return 1  # the client went away
        var st = __await cx.sleep_ms(100)
        if not st.ok():
            return 1  # cancelled, or the request is over
        i += 1
    return 0


@no_inline
def report(res: Response, total: Int, code: Int):
    if code < 0:
        res.status(400)
        res.text(String("upload failed (", code, ")\n"))
    else:
        res.text(String(total, " bytes\n"))


__async def upload(req: Request, res: Response) -> Int:
    """Read as it arrives: any size, constant memory."""
    var total = 0
    while True:
        var n = __await req.read()
        if n <= 0:
            report(res, total, n)
            return 0
        total += n  # req.chunk_bytes() holds the n bytes


def main() raises:
    var args = argv()
    var port = Int(String(args[1])) if len(args) > 1 else 8080
    var app = Router()
    app.get("/", index)
    app.get("/users/:id", user)
    app.post("/echo", echo)
    app.get[ticks]("/ticks")
    app.post[upload]("/upload")
    serve(app^, "127.0.0.1", port, 1)
