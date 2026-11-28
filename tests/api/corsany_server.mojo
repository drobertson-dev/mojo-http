# tests/api/fastapi_corsany_app.py in mojo_http.api: the corsany suite of
# tests/api/api_check.py (`--suite corsany`). `Cors` allowing every origin,
# method and request field.
#
#   pixi run mojo build -I . tests/api/corsany_server.mojo -o build/corsany_server
#   build/corsany_server [PORT] [WORKERS]

from std.sys import argv

from mojo_http.api import Api, HTTPException, Route, serve
from mojo_http.middleware import Cors


@fieldwise_init
struct Items(Copyable):
    var items: List[Int]


@fieldwise_init
struct Ok(Copyable):
    var ok: Bool


struct ReadItems(Route):
    comptime Out = Items

    def handle(self) raises -> Items:
        return Items([1, 2])


struct AddItem(Route):
    comptime Out = Ok

    def handle(self) raises -> Ok:
        return Ok(True)


struct Fail(Route):
    comptime Out = Ok

    def handle(self) raises -> Ok:
        raise HTTPException(418, "no coffee")


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def main() raises:
    var api = Api(title="corsany")
    api.add_middleware(Cors(allow_origins=["*"], allow_methods=["*"], allow_headers=["*"]))
    api.get[ReadItems]("/items")
    api.post[AddItem]("/items")
    api.get[Fail]("/fail")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
