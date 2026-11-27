# tests/api/fastapi_cors_app.py in mojo_http.api: the cors suite of
# tests/api/api_check.py (`--suite cors`). `Cors` with a list of origins,
# credentials, and lists of methods, request fields and exposed fields.
#
#   pixi run mojo build -I . tests/api/cors_server.mojo -o build/cors_server
#   build/cors_server [PORT] [WORKERS]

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
    var api = Api(title="cors")
    api.add_middleware(
        Cors(
            allow_origins=["https://app.example", "https://other.example"],
            allow_origin_regex="https://(.+\\.)?example\\.org(:\\d+)?",
            allow_methods=["GET", "POST"],
            allow_headers=["X-Token"],
            allow_credentials=True,
            expose_headers=["X-Total", "X-Page"],
            max_age=120,
        )
    )
    api.get[ReadItems]("/items")
    api.post[AddItem]("/items")
    api.get[Fail]("/fail")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
