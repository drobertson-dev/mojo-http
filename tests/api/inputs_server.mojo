# tests/api/fastapi_inputs_app.py in mojo_http.api: the inputs suite of
# tests/api/api_check.py (`--suite inputs`). Defaults and constraints on
# query, header, cookie and form inputs and on a model's fields; cookies;
# forms.
#
#   pixi run mojo build -I . tests/api/inputs_server.mojo -o build/inputs_server
#   build/inputs_server [PORT] [WORKERS]

from std.sys import argv

from mojo_http.api import Api, Body, Cookie, Field, Form, Header, Query, Route, serve


@fieldwise_init
struct Found(Copyable):
    var q: String
    var limit: Int
    var page: Int
    var ratio: Float64


@fieldwise_init
struct Session(Copyable):
    var session_id: String
    var theme: Optional[String]


@fieldwise_init
struct Login(Copyable):
    var username: String
    var remember: Bool
    var attempts: Int


@fieldwise_init
struct Agent(Copyable):
    var user_agent: String
    var x_count: Int


@fieldwise_init
struct Product(Copyable):
    var name: Field[String, min_length=1, max_length=20]
    var price: Field[Float64, gt=0, le=1000]
    var stock: Field[Int, default="0", ge=0]
    var tags: Field[List[String], default="[]"]
    var note: Field[Optional[String], max_length=5]


@fieldwise_init
struct StoredProduct(Copyable):
    var id: Int
    var name: String
    var price: Float64
    var stock: Int
    var tags: List[String]
    var note: Optional[String]


struct CreateProduct(Route):
    comptime Out = StoredProduct
    comptime status = 201
    var product: Body[Product]

    def handle(self) raises -> StoredProduct:
        ref p = self.product.value
        return StoredProduct(1, p.name[].copy(), p.price[], p.stock[], p.tags[].copy(), p.note[].copy())


struct Search(Route):
    comptime Out = Found
    var q: Query[String, default="pen", min_length=2, max_length=10]
    var limit: Query[Int, default="10", ge=1, le=100]
    var page: Query[Int, default="1", gt=0, lt=1000]
    var ratio: Query[Float64, default="0.5", ge=0, le=1]

    def handle(self) raises -> Found:
        return Found(self.q.value.copy(), self.limit.value, self.page.value, self.ratio.value)


struct ReadSession(Route):
    comptime Out = Session
    var session_id: Cookie[String, min_length=4]
    var theme: Cookie[Optional[String]]

    def handle(self) raises -> Session:
        return Session(self.session_id.value.copy(), self.theme.value.copy())


struct DoLogin(Route):
    comptime Out = Login
    var username: Form[String, min_length=1, max_length=20]
    var password: Form[String]
    var remember: Form[Bool, default="false"]
    var attempts: Form[Int, default="0", ge=0]

    def handle(self) raises -> Login:
        return Login(self.username.value.copy(), self.remember.value, self.attempts.value)


struct ReadAgent(Route):
    comptime Out = Agent
    var user_agent: Header[String, default="unknown"]
    var x_count: Header[Int, default="0", le=10]

    def handle(self) raises -> Agent:
        return Agent(self.user_agent.value.copy(), self.x_count.value)


def arg_int(i: Int, default: Int) -> Int:
    var args = argv()
    if len(args) > i:
        try:
            return Int(String(args[i]))
        except:
            pass
    return default


def main() raises:
    var api = Api(title="Inputs", version="1.0.0")
    api.get[Search]("/search", summary="Search")
    api.get[ReadSession]("/session", summary="Session")
    api.post[DoLogin]("/login", summary="Login")
    api.get[ReadAgent]("/agent", summary="Agent")
    api.post[CreateProduct]("/products", summary="Create Product")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
