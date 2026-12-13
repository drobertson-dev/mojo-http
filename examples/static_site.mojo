"""Preview a generated site locally. Set PREVIEW_HOST to change the bind address.

    pixi run mojo build -I . examples/static_site.mojo -o build/static_site
    ./build/static_site path/to/public 8080
"""

from std.os import getenv
from std.os.path import isfile
from std.sys import argv

from mojo_http.http import Router, Static, serve


def main() raises:
    var args = argv()
    if len(args) < 2 or len(args) > 3:
        raise Error("usage: static_site PUBLIC_DIR [PORT]")
    var root = String(args[1])
    if not isfile(root + "/index.html"):
        raise Error(String("Expected a generated site with an index.html in ", root))
    var port = Int(args[2]) if len(args) == 3 else 8080
    var host = getenv("PREVIEW_HOST")
    var routes = Router()
    serve(Static(routes^, root), host if host else "127.0.0.1", port, workers=1)
