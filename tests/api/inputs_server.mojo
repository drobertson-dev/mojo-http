# tests/api/fastapi_inputs_app.py in mojo_http.api: the inputs suite of
# tests/api/api_check.py (`--suite inputs`). Defaults and constraints on
# query, header, cookie and form inputs and on a model's fields; cookies;
# forms; file uploads; enums; an async route; integer enums; maps.
#
#   pixi run mojo build -I . tests/api/inputs_server.mojo -o build/inputs_server
#   build/inputs_server [PORT] [WORKERS]

from std.sys import argv

from mojo_http.api import (
    Api, AsyncDependency, AsyncRoute, Body, Cookie, Date, DateTime, Dependency, Depends, Enum, Field, File, Form,
    HTTPException, Header, IntEnum, IntOneOf, Map, OneOf, Path, Query, Request, Route, UUID, UploadFile, serve,
)
from mojo_http.runtime import sleep_ms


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


@fieldwise_init
struct FileInfo(Copyable):
    var filename: String
    var content_type: Optional[String]
    var size: Int


@fieldwise_init
struct Titled(Copyable):
    var title: String
    var file: FileInfo


@fieldwise_init
struct RawInfo(Copyable):
    var size: Int
    var note: Optional[String]


comptime Color = Enum["Color", "red", "green", "blue"]


@fieldwise_init
struct Shirt(Copyable):
    var color: Color
    var size: OneOf["s", "m", "l"]
    var fit: Optional[OneOf["slim", "loose"]]


@fieldwise_init
struct ColorOut(Copyable):
    var color: Color
    var size: OneOf["s", "m"]


struct ReadColor(Route):
    comptime Out = ColorOut
    var color: Path[Color]
    var size: Query[OneOf["s", "m"], default="s"]

    def handle(self) raises -> ColorOut:
        return ColorOut(self.color.value.copy(), self.size.value.copy())


struct CreateShirt(Route):
    comptime Out = Shirt
    var shirt: Body[Shirt]

    def handle(self) raises -> Shirt:
        return self.shirt.value.copy()


comptime Priority = IntEnum["Priority", 1, 2, 3]


@fieldwise_init
struct Task(Copyable):
    var priority: Priority
    var level: IntOneOf[1, 2, 3]
    var scores: Map[Int]
    var tags: Field[Map[List[String]], default="{}"]


@fieldwise_init
struct Picked(Copyable):
    var priority: Priority
    var level: IntOneOf[1, 2]


struct Pick(Route):
    comptime Out = Picked
    var priority: Path[Priority]
    var level: Query[IntOneOf[1, 2], default="1"]

    def handle(self) raises -> Picked:
        return Picked(self.priority.value.copy(), self.level.value.copy())


struct CreateTask(Route):
    comptime Out = Task
    var task: Body[Task]

    def handle(self) raises -> Task:
        return self.task.value.copy()


@fieldwise_init
struct Doubled(Copyable):
    var n: Int
    var doubled: Int


struct Later(AsyncRoute):
    comptime Out = Doubled
    var n: Path[Int]
    var wait_ms: Query[Int, default="5", ge=0, le=100]

    __async def handle(self) raises -> Doubled:
        _ = __await sleep_ms(self.wait_ms.value)
        if self.n.value < 0:
            raise HTTPException(400, "n must not be negative")
        return Doubled(self.n.value, 2 * self.n.value)


@fieldwise_init
struct Event(Copyable):
    var id: UUID
    var on: Date
    var at: DateTime
    var until: Optional[Date]


@fieldwise_init
struct EventQuery(Copyable):
    var id: UUID
    var on: Date
    var at: Optional[DateTime]
    var since: Date


struct ReadEvent(Route):
    comptime Out = EventQuery
    var event_id: Path[UUID]
    var on: Query[Date]
    var at: Query[Optional[DateTime]]
    var since: Query[Date, default="2024-01-01"]

    def handle(self) raises -> EventQuery:
        return EventQuery(self.event_id.value, self.on.value, self.at.value, self.since.value)


struct CreateEvent(Route):
    comptime Out = Event
    var event: Body[Event]

    def handle(self) raises -> Event:
        return self.event.value.copy()


@fieldwise_init
struct Order(Copyable):
    var n: Int
    var caller: String
    var note: String


@fieldwise_init
struct CallerOut(Copyable):
    var name: String


@fieldwise_init
struct Caller(Copyable, AsyncDependency):
    """The caller, after a wait; 401 without one."""

    var name: String

    @staticmethod
    __async def resolve(req: Request) raises -> Self:
        var name = String(req.header("x-caller"))
        _ = __await sleep_ms(1)
        if name.byte_length() == 0:
            raise HTTPException(401, "Not authenticated")
        return Caller(name)


@fieldwise_init
struct Gate(Copyable, Dependency):
    """403 for a request with X-Forbid."""

    var ok: Bool

    @staticmethod
    def resolve(req: Request) raises -> Self:
        if req.has_header("x-forbid"):
            raise HTTPException(403, "Forbidden")
        return Gate(True)


struct ReadOrder(AsyncRoute):
    comptime Out = Order
    var n: Path[Int]
    var caller: Depends[Caller]
    var ok: Depends[Gate]
    var note: Query[String, default="none"]

    __async def handle(self) raises -> Order:
        _ = __await sleep_ms(1)
        return Order(self.n.value, self.caller.value.name.copy(), self.note.value.copy())


struct Whoami(Route):
    comptime Out = CallerOut
    var ok: Depends[Gate]
    var caller: Depends[Caller]

    def handle(self) raises -> CallerOut:
        return CallerOut(self.caller.value.name.copy())


def info(f: UploadFile) -> FileInfo:
    return FileInfo(f.filename.copy(), f.content_type.copy(), f.size)


struct DoUpload(Route):
    comptime Out = Titled
    var title: Form[String]
    var file: File[UploadFile]

    def handle(self) raises -> Titled:
        return Titled(self.title.value.copy(), info(self.file.value))


struct DoUploads(Route):
    comptime Out = List[FileInfo]
    var files: File[List[UploadFile]]

    def handle(self) raises -> List[FileInfo]:
        var out = List[FileInfo]()
        for f in self.files.value:
            out.append(info(f))
        return out^


struct ReadRaw(Route):
    comptime Out = RawInfo
    var data: File[List[UInt8]]
    var note: File[Optional[UploadFile]]

    def handle(self) raises -> RawInfo:
        var note = Optional[String](None)
        if self.note.value:
            note = self.note.value.value().filename.copy()
        return RawInfo(len(self.data.value), note^)


@fieldwise_init
struct Codes(Copyable):
    var code: String
    var slug: Optional[String]
    var word: String
    var anything: String
    var tag: String


struct ReadCodes(Route):
    """`pattern=` on inputs: Pydantic's regular expressions (Rust's)."""

    comptime Out = Codes
    var code: Query[String, min_length=5, pattern="^[A-Z]{2}\\d{3}$"]
    var slug: Query[Optional[String], pattern="^[a-z0-9-]+$"]
    var word: Query[String, default="ok", pattern="(?i)^\\p{Greek}+$|^ok$"]
    var anything: Query[String, default="", pattern=""]
    var x_tag: Header[String, default="none", pattern="^\\w+$"]

    def handle(self) raises -> Codes:
        return Codes(self.code.value.copy(), self.slug.value.copy(), self.word.value.copy(), self.anything.value.copy(), self.x_tag.value.copy())


@fieldwise_init
struct Inner(Copyable):
    var slug: Field[Optional[String], pattern="^[a-z]+$"]


@fieldwise_init
struct Tagged(Copyable):
    var code: Field[String, min_length=2, pattern="^[A-Z]+$"]
    var inner: Inner
    var items: Field[List[Inner], default="[]"]


struct CreateTagged(Route):
    """`pattern=` on a model's fields, nested ones and in a list."""

    comptime Out = Tagged
    var tagged: Body[Tagged]

    def handle(self) raises -> Tagged:
        return self.tagged.value.copy()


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
    api.post[DoUpload]("/upload", summary="Upload")
    api.post[DoUploads]("/uploads", summary="Uploads")
    api.post[ReadRaw]("/raw", summary="Raw")
    api.get[ReadColor]("/colors/{color}", summary="Read Color")
    api.post[CreateShirt]("/shirts", summary="Create Shirt")
    api.get[Later]("/later/{n}", summary="Later")
    api.get[ReadOrder]("/orders/{n}", summary="Order")
    api.get[Whoami]("/whoami", summary="Whoami")
    api.get[ReadEvent]("/events/{event_id}", summary="Read Event")
    api.post[CreateEvent]("/events", summary="Create Event")
    api.get[Pick]("/pick/{priority}", summary="Pick")
    api.post[CreateTask]("/tasks", summary="Create Task")
    api.get[ReadCodes]("/codes", summary="Read Codes")
    api.post[CreateTagged]("/tagged", summary="Create Tagged")
    serve(api^, "0.0.0.0", arg_int(1, 8000), workers=arg_int(2, 1))
