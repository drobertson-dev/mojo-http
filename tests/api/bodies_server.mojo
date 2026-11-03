# tests/api/fastapi_bodies_app.py in mojo_http.api: the bodies suite of
# tests/api/api_check.py (`--suite bodies`). JSON `Body` inputs in
# dependencies: one is the body; several (or one with `embed=True`) make it
# an object with a member per input.
#
#   pixi run mojo build -I . tests/api/bodies_server.mojo -o build/bodies_server
#   build/bodies_server [PORT] [WORKERS]

from std.sys import argv

from mojo_http.api import Api, Body, Depends, Resolver, Route, serve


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
    api.post[ReadCounted]("/counted")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
