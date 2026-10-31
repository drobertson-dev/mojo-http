# The API benchmark's server (scripts/aws-bench.sh, MODE=api): two
# endpoints of mojo_http.api, also written with axum (bench/tools/rust-axum)
# and FastAPI (bench/tools/fastapi-bench) for comparison.
#
#   GET  /items/{item_id}?q=...   a path and an optional query input, a model out
#   POST /items                   a JSON body validated into a model, a model out
#
#   pixi run mojo build -I . bench/api_server.mojo -o build/api_bench
#   ./build/api_bench 8060 4      # port, workers

from std.sys import argv

from mojo_http.api import Api, Body, Path, Query, Route, serve


@fieldwise_init
struct Item(Copyable):
    var name: String
    var price: Float64
    var tags: List[String]
    var description: Optional[String]


@fieldwise_init
struct StoredItem(Copyable):
    var id: Int
    var name: String
    var price: Float64
    var tags: List[String]
    var description: Optional[String]


struct ReadItem(Route):
    comptime Out = StoredItem
    var item_id: Path[Int]
    var q: Query[Optional[String]]

    def handle(self) raises -> StoredItem:
        var tags = List[String]()
        tags.append("office")
        tags.append("blue")
        return StoredItem(self.item_id.value, "pen", 1.5, tags^, self.q.value.copy())


struct CreateItem(Route):
    comptime Out = StoredItem
    var item: Body[Item]

    def handle(self) raises -> StoredItem:
        ref it = self.item.value
        return StoredItem(1, it.name, it.price, it.tags.copy(), it.description.copy())


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def main() raises:
    var api = Api(title="Bench")
    api.get[ReadItem]("/items/{item_id}")
    api.post[CreateItem]("/items")
    serve(api^, "0.0.0.0", arg_int(1, 8060), workers=arg_int(2, 1))
