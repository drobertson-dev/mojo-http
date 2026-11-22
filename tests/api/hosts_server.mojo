# tests/api/fastapi_hosts_app.py in mojo_http.api: the hosts suite of
# tests/api/api_check.py (`--suite hosts`). `TrustedHost`: names, a wildcard,
# and a name that is only allowed with www. in front.
#
#   pixi run mojo build -I . tests/api/hosts_server.mojo -o build/hosts_server
#   build/hosts_server [PORT] [WORKERS]

from std.sys import argv

from mojo_http.api import Api, HTTPException, Route, serve
from mojo_http.middleware import TrustedHost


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
    var api = Api(title="hosts")
    api.add_middleware(TrustedHost(["127.0.0.1", "example.com", "*.example.com", "www.other.test"]))
    api.get[ReadItems]("/items")
    api.post[AddItem]("/items")
    api.get[Fail]("/fail")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
