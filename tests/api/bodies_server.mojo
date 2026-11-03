# tests/api/fastapi_bodies_app.py in mojo_http.api: the bodies suite of
# tests/api/api_check.py (`--suite bodies`). JSON `Body` inputs in
# dependencies: one is the body; several (or one with `embed=True`) make it
# an object with a member per input.
#
#   pixi run mojo build -I . tests/api/bodies_server.mojo -o build/bodies_server
#   build/bodies_server [PORT] [WORKERS]

from std.sys import argv

from mojo_http.api import Api, Body, Depends, HTTPException, Query, Resolver, Route, serve


@fieldwise_init
struct Item(Copyable):
    var name: String
    var price: Float64


@fieldwise_init
struct User(Copyable):
    var username: String


@fieldwise_init
struct Pair(Copyable):
    var item: Item
    var user: User


@fieldwise_init
struct MaybePair(Copyable):
    var item: Item
    var user: Optional[User]


@fieldwise_init
struct Count(Copyable):
    var c: Int


@fieldwise_init
struct Counted(Copyable):
    var c: Int
    var item: Item


struct ItemDep(Resolver):
    comptime Out = Item
    var item: Body[Item]

    def resolve(self) raises -> Item:
        return self.item.value.copy()


struct UserDep(Resolver):
    comptime Out = User
    var user: Body[User]

    def resolve(self) raises -> User:
        return self.user.value.copy()


struct CountDep(Resolver):
    comptime Out = Int
    var count: Body[Int]

    def resolve(self) raises -> Int:
        return self.count.value


struct One(Route):
    comptime Out = Item
    var item: Depends[ItemDep]

    def handle(self) raises -> Item:
        return self.item.value.copy()


struct Two(Route):
    comptime Out = Pair
    var item: Depends[ItemDep]
    var user: Body[User]

    def handle(self) raises -> Pair:
        return Pair(self.item.value.copy(), self.user.value.copy())


struct Embed(Route):
    comptime Out = Pair
    var item: Depends[ItemDep]
    var user: Depends[UserDep]

    def handle(self) raises -> Pair:
        return Pair(self.item.value.copy(), self.user.value.copy())


struct Scalar(Route):
    comptime Out = Count
    var c: Depends[CountDep]

    def handle(self) raises -> Count:
        return Count(self.c.value)


struct Opt(Route):
    comptime Out = MaybePair
    var item: Depends[ItemDep]
    var user: Body[Optional[User]]

    def handle(self) raises -> MaybePair:
        return MaybePair(self.item.value.copy(), self.user.value.copy())


struct EmbedOne(Route):
    comptime Out = Item
    var item: Body[Item, embed=True]

    def handle(self) raises -> Item:
        return self.item.value.copy()


struct Maybe(Route):
    """An optional body alone: documented titled, and not required."""

    comptime Out = Count
    var item: Body[Optional[Item]]

    def handle(self) raises -> Count:
        return Count(1 if self.item.value else 0)


@fieldwise_init
struct Named(Copyable):
    var name: String


@fieldwise_init
struct Sized(Copyable):
    var size: Int


@fieldwise_init
struct XY(Copyable):
    var x: String
    var y: String


@fieldwise_init
struct N(Copyable):
    var n: Int


struct DepA(Resolver):
    comptime Out = String
    var item: Body[Named]

    def resolve(self) raises -> String:
        return String("a:", self.item.value.name)


struct DepB(Resolver):
    comptime Out = String
    var item: Body[Named]

    def resolve(self) raises -> String:
        return String("b:", self.item.value.name)


struct DepC(Resolver):
    comptime Out = String
    var item: Body[Sized]

    def resolve(self) raises -> String:
        return String("c:", self.item.value.size)


struct Dup(Route):
    """Two dependencies' bodies of one name: one body, read by both."""

    comptime Out = XY
    var x: Depends[DepA]
    var y: Depends[DepB]

    def handle(self) raises -> XY:
        return XY(self.x.value.copy(), self.y.value.copy())


struct DupTypes(Route):
    """The same, of two types: each reads the body as its own."""

    comptime Out = XY
    var x: Depends[DepA]
    var y: Depends[DepC]

    def handle(self) raises -> XY:
        return XY(self.x.value.copy(), self.y.value.copy())


struct ScalarDep(Resolver):
    comptime Out = Int
    var n: Body[Int, embed=True]

    def resolve(self) raises -> Int:
        return self.n.value


struct ScalarEmbed(Route):
    comptime Out = N
    var n: Depends[ScalarDep]

    def handle(self) raises -> N:
        return N(self.n.value)


struct TwiceInner(Resolver):
    comptime Out = String
    var item: Body[Named]

    def resolve(self) raises -> String:
        return self.item.value.name.copy()


struct TwiceOuter(Resolver):
    comptime Out = String
    var i: Depends[TwiceInner]

    def resolve(self) raises -> String:
        return String("o:", self.i.value)


struct Twice(Route):
    """A body dependency used twice (cached): one body."""

    comptime Out = XY
    var i: Depends[TwiceInner]
    var o: Depends[TwiceOuter]

    def handle(self) raises -> XY:
        return XY(self.i.value.copy(), self.o.value.copy())


struct Refuser(Resolver):
    comptime Out = String

    def resolve(self) raises -> String:
        raise HTTPException(401, "refused")


struct Guarded(Route):
    """Malformed JSON is the only error, before its dependency runs."""

    comptime Out = N
    var r: Depends[Refuser]
    var q: Query[Int]
    var item: Body[Named]

    def handle(self) raises -> N:
        return N(self.q.value)


struct ReadCounted(Route):
    comptime Out = Counted
    var c: Depends[CountDep]
    var item: Body[Item]

    def handle(self) raises -> Counted:
        return Counted(self.c.value, self.item.value.copy())


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def main() raises:
    var api = Api(title="Bodies")
    api.post[One]("/one")
    api.post[Two]("/two")
    api.post[Embed]("/embed")
    api.post[Scalar]("/scalar")
    api.post[Opt]("/opt")
    api.post[EmbedOne]("/embed-one")
    api.post[Maybe]("/maybe")
    api.post[Dup]("/dup")
    api.post[DupTypes]("/dup-types")
    api.post[ScalarEmbed]("/scalar-embed")
    api.post[Twice]("/twice")
    api.post[Guarded]("/guarded")
    api.post[ReadCounted]("/counted")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
