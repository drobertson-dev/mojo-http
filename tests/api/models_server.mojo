# tests/api/fastapi_models_app.py in mojo_http.api: the models suite of
# tests/api/api_check.py (`--suite models`). A list's length in a body and
# in a query, `Time` and `TimeDelta` read and written, and a response model
# narrower than what the endpoint returns.
#
#   pixi run mojo build -I . tests/api/models_server.mojo -o build/models_server
#   build/models_server [PORT] [WORKERS]

from std.sys import argv

from mojo_http.api import Api, Body, Field, Path, Query, Route, Time, TimeDelta, serve


@fieldwise_init
struct Basket(Copyable):
    var tags: Field[List[String], min_length=1, max_length=3]
    var counts: Field[List[Int], default="[]", max_length=2]
    var notes: Field[Optional[List[String]], min_length=2]


@fieldwise_init
struct Slot(Copyable):
    var opens: Time
    var closes: Optional[Time]
    var wait: TimeDelta
    var grace: Optional[TimeDelta]


@fieldwise_init
struct Address(Copyable):
    var city: String
    var street: String


@fieldwise_init
struct AddressOut(Copyable):
    var city: String


@fieldwise_init
struct Account(Copyable):
    var id: Int
    var name: String
    var email: String
    var password_hash: String
    var address: Address
    var previous: List[Address]
    var backup: Optional[Address]


@fieldwise_init
struct AccountOut(Copyable):
    var id: Int
    var name: String
    var address: AddressOut
    var previous: List[AddressOut]
    var backup: Optional[AddressOut]


def account(i: Int) -> Account:
    var previous = List[Address]()
    previous.append(Address("Paris", "rue A"))
    previous.append(Address("Turin", "via B"))
    var backup = Optional[Address](None) if i % 2 == 1 else Optional[Address](Address("Oslo", "gate C"))
    return Account(i, "ada", "ada@example.test", "s3cret", Address("London", "12 St James's Square"), previous^, backup^)


struct PostBasket(Route):
    comptime Out = Basket
    var b: Body[Basket]

    def handle(self) raises -> Basket:
        return self.b.value.copy()


struct Pick(Route):
    comptime Out = List[Int]
    var n: Query[List[Int], min_length=2, max_length=4]

    def handle(self) raises -> List[Int]:
        return self.n.value.copy()


struct PickOptional(Route):
    comptime Out = List[String]
    var s: Query[Optional[List[String]], max_length=2]

    def handle(self) raises -> List[String]:
        if self.s.value:
            return self.s.value.value().copy()
        return List[String]()


struct PostSlot(Route):
    comptime Out = Slot
    var s: Body[Slot]

    def handle(self) raises -> Slot:
        return self.s.value.copy()


struct At(Route):
    comptime Out = Slot
    var t: Query[Time]
    var d: Query[TimeDelta, default="PT5M"]

    def handle(self) raises -> Slot:
        return Slot(self.t.value, Optional[Time](None), self.d.value, Optional[TimeDelta](None))


struct ReadAccount(Route):
    """What it returns has more than the response model: the rest stays
    here."""

    comptime Out = Account
    comptime ResponseModel = AccountOut
    var account_id: Path[Int]

    def handle(self) raises -> Account:
        return account(self.account_id.value)


struct ListAccounts(Route):
    comptime Out = List[Account]
    comptime ResponseModel = List[AccountOut]

    def handle(self) raises -> List[Account]:
        var all = List[Account]()
        all.append(account(1))
        all.append(account(2))
        return all^


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(args[i])
        except:
            pass
    return default


def main() raises:
    var api = Api(title="Models")
    api.post[PostBasket]("/basket")
    api.get[Pick]("/pick")
    api.get[PickOptional]("/pick-optional")
    api.post[PostSlot]("/slot")
    api.get[At]("/at")
    api.get[ReadAccount]("/accounts/{account_id}")
    api.get[ListAccounts]("/accounts")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
