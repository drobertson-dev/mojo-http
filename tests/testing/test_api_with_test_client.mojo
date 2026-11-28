# Testing a FastAPI-shaped application with the in-process client
# (mojo_http/testing.mojo), the way FastAPI's TestClient is used: the routes
# of examples/api_server.mojo, called from ordinary synchronous tests.

from std.testing import assert_equal, assert_true, TestSuite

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
)
from mojo_http.client.protocol import Header as Field
from mojo_http.testing import TestClient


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


def make_api() -> Api[Store]:
    var api = Api[Store](Store(), title="Items", version="1.0.0")
    api.get[Root]("/")
    api.get[ListItems]("/items", tags="items")
    api.post[CreateItem]("/items", tags="items")
    api.get[ReadItem]("/items/{item_id}", tags="items")
    api.put[UpdateItem]("/items/{item_id}", tags="items")
    api.delete[DeleteItem]("/items/{item_id}", tags="items")
    api.get[WhoAmI]("/whoami")
    return api^


def test_root() raises:
    var client = TestClient(make_api())
    var r = client.get("/")
    assert_equal(r.status, 200)
    assert_equal(r.header("content-type"), "application/json")
    assert_equal(r.text(), '{"message":"Hello World"}')


def test_create_read_and_delete() raises:
    var client = TestClient(make_api())
    var made = client.post("/items", '{"name":"pen","price":1.5,"tags":["office"]}', content_type="application/json")
    assert_equal(made.status, 201)
    assert_equal(made.header("location"), "/items/1")
    var got = client.get("/items/1")
    assert_equal(got.status, 200)
    assert_true(got.text().find('"name":"pen"') >= 0, got.text())
    assert_equal(client.get("/items/2").status, 404)
    # Deleting needs the token: without it, 401.
    assert_equal(client.delete("/items/1").status, 401)
    var token = List[Field]()
    token.append(Field("X-Token", "secret"))
    assert_equal(client.delete("/items/1", headers=token).status, 204)
    assert_equal(client.get("/items/1").status, 404)


def test_validation() raises:
    var client = TestClient(make_api())
    # What FastAPI answers: 422 with the reasons.
    var bad_query = client.get("/items?limit=x")
    assert_equal(bad_query.status, 422)
    var bad_body = client.post("/items", '{"name":"pen"}', content_type="application/json")
    assert_equal(bad_body.status, 422)
    assert_true(bad_body.text().find("price") >= 0, bad_body.text())
    assert_equal(client.get("/items/abc").status, 422)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
