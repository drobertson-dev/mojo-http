# A FastAPI-shaped API in pure Mojo (mojo_http.api): an item store in
# memory, with validation, a dependency, and generated OpenAPI docs.
#
#   pixi run mojo build -I . examples/api_server.mojo -o build/api_server
#   ./build/api_server 8000 1          # port, workers
#   open http://127.0.0.1:8000/docs    # Swagger UI
#   curl -i localhost:8000/items -H 'Content-Type: application/json' \
#        -d '{"name":"pen","price":1.5,"tags":["office"]}'
#   curl -i localhost:8000/items/1
#   curl -i 'localhost:8000/items?limit=x'          # 422, as FastAPI says it
#   curl -i -X DELETE localhost:8000/items/1 -H 'X-Token: secret'
#
# Each worker keeps its own store (like each uvicorn worker process with
# its own app.state), so run one worker to see one store.

from std.sys import argv

from mojo_http.api import (
    Api,
    Body,
    Dependency,
    Depends,
    HTTPException,
    Header,
    Path,
    Query,
    Request,
    Response,
    Route,
    State,
    serve,
)


# ----------------------------------------------------------------- models


@fieldwise_init
struct Item(Copyable):
    """What a client sends."""

    var name: String
    var price: Float64
    var tags: List[String]
    var description: Optional[String]


@fieldwise_init
struct StoredItem(Copyable):
    """What the API returns: an item with its id."""

    var id: Int
    var name: String
    var price: Float64
    var tags: List[String]
    var description: Optional[String]

    @staticmethod
    def of(id: Int, item: Item) -> Self:
        return Self(id, item.name, item.price, item.tags.copy(), item.description.copy())


@fieldwise_init
struct Message(Copyable):
    var message: String


@fieldwise_init
struct Client(Copyable):
    var user_agent: Optional[String]
    var items: Int


@fieldwise_init
struct Store(Copyable, Defaultable):
    """The application state; each worker has a copy."""

    var items: List[StoredItem]
    var next_id: Int

    def __init__(out self):
        self.items = List[StoredItem]()
        self.next_id = 1

    def find(self, id: Int) -> Int:
        for i in range(len(self.items)):
            if self.items[i].id == id:
                return i
        return -1


@fieldwise_init
struct Token(Dependency):
    """`X-Token: secret`, or 401."""

    var value: String

    @staticmethod
    def resolve(req: Request) raises -> Self:
        var token = String(req.header("x-token"))
        if token != "secret":
            raise HTTPException(401, "Invalid X-Token header")
        return Self(token^)


# ----------------------------------------------------------------- routes


struct Root(Route):
    comptime Out = Message

    def handle(self) raises -> Message:
        return Message("Hello World")


struct ListItems(Route):
    comptime Out = List[StoredItem]
    var store: State[Store]
    var skip: Query[Optional[Int]]
    var limit: Query[Optional[Int]]
    var tag: Query[Optional[String]]

    def handle(self) raises -> List[StoredItem]:
        var out = List[StoredItem]()
        var skip = self.skip.value.or_else(0)
        var limit = self.limit.value.or_else(100)
        var seen = 0
        for ref it in self.store[].items:
            if self.tag.value and self.tag.value.value() not in it.tags:
                continue
            seen += 1
            if seen > skip and len(out) < limit:
                out.append(it.copy())
        return out^


struct ReadItem(Route):
    comptime Out = StoredItem
    var store: State[Store]
    var item_id: Path[Int]

    def handle(self) raises -> StoredItem:
        var i = self.store[].find(self.item_id.value)
        if i < 0:
            raise HTTPException(404, "Item not found")
        return self.store[].items[i].copy()


struct CreateItem(Route):
    comptime Out = StoredItem
    comptime status = 201
    var store: State[Store]
    var item: Body[Item]
    var res: Response

    def handle(self) raises -> StoredItem:
        var s = self.store
        var it = StoredItem.of(s[].next_id, self.item.value)
        s[].next_id += 1
        s[].items.append(it.copy())
        self.res.header("Location", String("/items/", it.id))
        return it^


struct UpdateItem(Route):
    comptime Out = StoredItem
    var store: State[Store]
    var item_id: Path[Int]
    var item: Body[Item]

    def handle(self) raises -> StoredItem:
        var i = self.store[].find(self.item_id.value)
        if i < 0:
            raise HTTPException(404, "Item not found")
        self.store[].items[i] = StoredItem.of(self.item_id.value, self.item.value)
        return self.store[].items[i].copy()


struct DeleteItem(Route):
    comptime Out = NoneType
    comptime status = 204
    var store: State[Store]
    var token: Depends[Token]
    var item_id: Path[Int]

    def handle(self) raises -> NoneType:
        var i = self.store[].find(self.item_id.value)
        if i < 0:
            raise HTTPException(404, "Item not found")
        _ = self.store[].items.pop(i)
        return None


struct WhoAmI(Route):
    comptime Out = Client
    var store: State[Store]
    var user_agent: Header[Optional[String]]

    def handle(self) raises -> Client:
        return Client(self.user_agent.value.copy(), len(self.store[].items))


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def main() raises:
    var api = Api[Store](Store(), title="Items", version="1.0.0")
    api.get[Root]("/")
    api.get[ListItems]("/items", tags="items")
    api.post[CreateItem]("/items", tags="items")
    api.get[ReadItem]("/items/{item_id}", tags="items")
    api.put[UpdateItem]("/items/{item_id}", tags="items")
    api.delete[DeleteItem]("/items/{item_id}", tags="items")
    api.get[WhoAmI]("/whoami")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
