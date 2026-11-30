# Forms: a form builder's backend (examples/forms/README.md has the whole
# of it: what it serves, how, and the checks it has to pass).
#
#   forms_api PORT [WORKERS=2]
#   FORMS_DATABASE_URL=postgres://user:pass@host:5432/db   (required)
#   FORMS_SUMMARIZER_URL=http://127.0.0.1:8092             (the summarizer)
#   FORMS_IDLE_SECONDS=10                                  (how long the summarizer may say nothing)
#
# The REST side is mojo_http.api's (validation, response models, the
# OpenAPI document at /docs); a submission is an interactive transaction;
# what is submitted goes to every worker's listeners through a Hub: a
# WebSocket (/forms/{id}/live), a gRPC stream (forms.v1.Forms/Watch); a
# form's summary is another service's stream, passed on as it comes.

from std.ffi import _Global
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.os import abort, getenv
from std.sys import argv

from forms_pb import Event, FormRef, FormsService, Stats, add_forms
from mojo_http.api import (
    Api,
    AsyncRoute,
    Body,
    DateTime,
    Field,
    HTTPException,
    OneOf,
    Path,
    Query,
    Request,
    Response,
    State,
    Time,
    TimeDelta,
    from_json,
    serve,
    to_json,
)
from mojo_http.client.client import Client, ClientTlsConfig, ResponseStream, ServerEvents
from mojo_http.client.outcome import TaskOutcome
from mojo_http.client.protocol import Request as OutRequest
from mojo_http.grpc import GRPC_NOT_FOUND, GRPC_OK, GRPC_UNAVAILABLE, GrpcCall, GrpcStream, ProtoWriter
from mojo_http.http import ServerConfig, WebSocket
from mojo_http.http.websocket import WsOp
from mojo_http.pg import Params, Postgres, Rows, Transaction
from mojo_http.runtime import Hub, Mailbox, now_ns, sleep_ms, spawn
from mojo_http.platform.clock import deadline_after, scaled
from mojo_http.tls.crypto import random_bytes


# ----------------------------------------------------------------- models


@fieldwise_init
struct FieldDef(Copyable):
    """One question of a form."""

    var name: Field[String, min_length=1, max_length=40, pattern="^[a-z][a-z0-9_]*$"]
    var kind: OneOf["text", "number", "choice"]
    var required: Field[Bool, default="true"]
    var choices: Field[List[String], default="[]", max_length=20]


@fieldwise_init
struct FormIn(Copyable):
    """What a client sends to make a form."""

    var title: Field[String, min_length=1, max_length=120]
    var fields: Field[List[FieldDef], min_length=1, max_length=50]
    var max_submissions: Field[Int, default="1000", ge=1, le=1000000]
    var opens_at: Optional[Time]
    var retention: Optional[TimeDelta]


@fieldwise_init
struct FormCreated(Copyable):
    """Its maker's answer: the only time the owner's token is told."""

    var id: Int
    var title: String
    var owner_token: String


@fieldwise_init
struct FormRecord(Copyable):
    """A form as the database has it."""

    var id: Int
    var title: String
    var owner_token: String
    var fields: List[FieldDef]
    var max_submissions: Int
    var opens_at: Optional[Time]
    var retention: Optional[TimeDelta]
    var submissions: Int


@fieldwise_init
struct FormOut(Copyable):
    """A form as anyone may read it: `FormRecord` without its token."""

    var id: Int
    var title: String
    var fields: List[FieldDef]
    var max_submissions: Int
    var opens_at: Optional[Time]
    var retention: Optional[TimeDelta]
    var submissions: Int


@fieldwise_init
struct Answer(Copyable):
    var name: Field[String, min_length=1, max_length=40]
    var value: Field[String, max_length=2000]


@fieldwise_init
struct SubmissionIn(Copyable):
    var answers: Field[List[Answer], max_length=50]


@fieldwise_init
struct SubmissionOut(Copyable):
    var id: Int
    var form_id: Int
    var seq: Int
    var answers: List[Answer]
    var created_at: DateTime


@fieldwise_init
struct Health(Copyable):
    var database: Bool
    var listeners: Int


# ------------------------------------------------------------------ shared


struct Services(Copyable):
    """What the endpoints work with: handles, each worker's copy its own."""

    var db: Postgres
    var hub: Hub

    def __init__(out self, db: Postgres, hub: Hub):
        self.db = db
        self.hub = hub


struct Shared(Movable):
    """The same, for the handlers that aren't the Api's (a WebSocket, a
    stream, gRPC): one for the process."""

    var db: Postgres
    var hub: Hub
    var trust: ClientTlsConfig
    var summarizer: String
    var idle_seconds: Int

    def __init__(out self) raises:
        var url = getenv("FORMS_DATABASE_URL")
        if url.byte_length() == 0:
            raise Error("FORMS_DATABASE_URL isn't set")
        self.db = Postgres(url, max_conns=8)
        self.hub = Hub()
        self.trust = ClientTlsConfig()
        self.summarizer = getenv("FORMS_SUMMARIZER_URL")
        var idle = getenv("FORMS_IDLE_SECONDS")
        self.idle_seconds = Int(idle) if idle.byte_length() > 0 else 10


def _make_shared() -> Shared:
    try:
        return Shared()
    except e:
        abort(String("forms: ", e))


@no_inline
def shared() -> Pointer[Shared, MutUntrackedOrigin]:
    try:
        return _Global["forms.shared", _make_shared].get_or_create_ptr()
    except:
        abort("forms: no shared state")


@no_inline
def the_db() -> Postgres:
    return shared()[].db


@no_inline
def topic(form_id: Int) -> String:
    return String("form:", form_id)


comptime SCHEMA_FORMS = """CREATE TABLE IF NOT EXISTS forms (
    id BIGSERIAL PRIMARY KEY,
    title TEXT NOT NULL,
    owner_token TEXT NOT NULL,
    fields JSONB NOT NULL,
    max_submissions INT NOT NULL,
    opens_at TEXT,
    retention TEXT,
    submissions INT NOT NULL DEFAULT 0,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now())"""

comptime SCHEMA_SUBMISSIONS = """CREATE TABLE IF NOT EXISTS submissions (
    id BIGSERIAL PRIMARY KEY,
    form_id BIGINT NOT NULL REFERENCES forms(id) ON DELETE CASCADE,
    seq INT NOT NULL,
    answers JSONB NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (form_id, seq))"""

comptime FORM_JSON = """SELECT json_build_object('id', id, 'title', title, 'owner_token', owner_token, 'fields', fields,
    'max_submissions', max_submissions, 'opens_at', opens_at, 'retention', retention, 'submissions', submissions)::text
    FROM forms WHERE id = $1"""

comptime SUBMISSION_JSON = """json_build_object('id', id, 'form_id', form_id, 'seq', seq, 'answers', answers,
    'created_at', to_char(created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))"""


@no_inline
def id_params(id: Int) -> Params:
    var p = Params()
    p.add_int(id)
    return p^


@no_inline
def new_token() -> String:
    """128 random bits, in hex."""
    var raw = List[UInt8](length=16, fill=0)
    _ = random_bytes(Int(raw.unsafe_ptr()), 16)
    var out = String()
    for i in range(16):
        out += hex(Int(raw[i]) + 256)[byte=3:]
    return out^


# -------------------------------------------------------- the REST endpoints


@no_inline
def form_params(form: FormIn, token: String) -> Params:
    var p = Params()
    p.add_text(form.title[])
    p.add_text(token)
    p.add_text(to_json(form.fields[]))
    p.add_int(form.max_submissions[])
    if form.opens_at:
        p.add_text(String(form.opens_at.value()))
    else:
        p.add_null()
    if form.retention:
        p.add_text(String(form.retention.value()))
    else:
        p.add_null()
    return p^


def unavailable() -> HTTPException:
    return HTTPException(503, "The database isn't answering")


@no_inline
def created(var o: TaskOutcome[Rows], title: String, token: String) raises -> FormCreated:
    if not o.is_success():
        raise unavailable()
    var rows = o.take_value()
    return FormCreated(rows.int(0, 0), title.copy(), token.copy())


struct CreateForm(AsyncRoute):
    """Make a form. Its fields are checked as they are read: names,
    kinds, at most fifty, a time of day and a duration read as Python's."""

    comptime Out = FormCreated
    comptime status = 201
    var state: State[Services]
    var form: Body[FormIn]

    __async def handle(self) raises -> FormCreated:
        var db = self.state[].db
        var token = new_token()
        var title = self.form.value.title[].copy()
        var params = form_params(self.form.value, token)
        var o = __await db.query(
            "INSERT INTO forms (title, owner_token, fields, max_submissions, opens_at, retention) VALUES ($1, $2, $3::jsonb, $4, $5, $6) RETURNING id",
            params,
        )
        return created(o^, title, token)


@no_inline
def form_of(var o: TaskOutcome[Rows]) raises -> FormRecord:
    if not o.is_success():
        raise unavailable()
    var rows = o.take_value()
    if len(rows) == 0:
        raise HTTPException(404, "Form not found")
    return from_json[FormRecord](rows.text(0, 0))


struct ReadForm(AsyncRoute):
    """A form, without its owner's token: the response model leaves out
    what the record has beyond it."""

    comptime Out = FormRecord
    comptime ResponseModel = FormOut
    var state: State[Services]
    var form_id: Path[Int]

    __async def handle(self) raises -> FormRecord:
        var db = self.state[].db
        var params = id_params(self.form_id.value)
        var o = __await db.query(FORM_JSON, params)
        return form_of(o^)


@no_inline
def list_params(form_id: Int, limit: Int) -> Params:
    var p = Params()
    p.add_int(form_id)
    p.add_int(limit)
    return p^


@no_inline
def submissions_of(var o: TaskOutcome[Rows]) raises -> List[SubmissionOut]:
    if not o.is_success():
        raise unavailable()
    var rows = o.take_value()
    return from_json[List[SubmissionOut]](rows.text(0, 0))


struct ListSubmissions(AsyncRoute):
    comptime Out = List[SubmissionOut]
    var state: State[Services]
    var form_id: Path[Int]
    var limit: Query[Int, default="100", ge=1, le=1000]

    __async def handle(self) raises -> List[SubmissionOut]:
        var db = self.state[].db
        var params = list_params(self.form_id.value, self.limit.value)
        var o = __await db.query(
            String(
                "SELECT coalesce(json_agg(j ORDER BY seq), '[]')::text FROM (SELECT seq, ",
                SUBMISSION_JSON,
                " AS j FROM submissions WHERE form_id = $1 ORDER BY seq LIMIT $2) s",
            ),
            params,
        )
        return submissions_of(o^)


# A submission: one interactive transaction. The form's row is locked,
# read, and what it says decides what happens next: whether there is room,
# whether the answers fit its fields, and which number this one takes.


struct Submitting(Movable):
    """A submission on its way in (on the heap: the handler's frame holds
    its address)."""

    var form_id: Int
    var answers: List[Answer]
    var seq: Int
    var detail: String
    """Why it was refused."""
    var json: String
    """The stored submission, as it is answered and published."""

    def __init__(out self, form_id: Int, var answers: List[Answer]):
        self.form_id = form_id
        self.answers = answers^
        self.seq = 0
        self.detail = String()
        self.json = String()


comptime SubmittingPtr = Pointer[Submitting, MutUntrackedOrigin]


@no_inline
def submitting(form_id: Int, body: SubmissionIn) -> Int:
    var p = unsafe_alloc[Submitting](1)
    p.unsafe_write(Submitting(form_id, body.answers[].copy()))
    return Int(p)


@no_inline
def form_id_params(job: Int) -> Params:
    return id_params(SubmittingPtr(unsafe_from_address=job)[].form_id)


def answer_for(answers: List[Answer], name: String) -> Int:
    for i in range(len(answers)):
        if answers[i].name[] == name:
            return i
    return -1


def is_number(text: String) -> Bool:
    try:
        _ = Float64(text)
        return text.byte_length() > 0
    except:
        return False


def fits(fields: List[FieldDef], answers: List[Answer]) -> String:
    """Why the answers don't fit the form's fields ("" if they do)."""
    for i in range(len(answers)):
        var known = False
        for k in range(len(fields)):
            if fields[k].name[] == answers[i].name[]:
                known = True
        if not known:
            return String("The form has no field '", answers[i].name[], "'")
        if answer_for(answers, answers[i].name[]) != i:
            return String("Field '", answers[i].name[], "' is answered twice")
    for k in range(len(fields)):
        ref f = fields[k]
        var at = answer_for(answers, f.name[])
        if at < 0:
            if f.required[]:
                return String("Field '", f.name[], "' is required")
            continue
        ref value = answers[at].value[]
        if f.kind == "number" and not is_number(value):
            return String("Field '", f.name[], "' takes a number")
        if f.kind == "choice" and value not in f.choices[]:
            return String("Field '", f.name[], "' takes one of its choices")
    return String()


@no_inline
def judge(job: Int, var o: TaskOutcome[Rows]) -> Int:
    """What the form's row says of this submission: 0 to go on (its number
    taken), or the status that refuses it."""
    var s = SubmittingPtr(unsafe_from_address=job)
    if not o.is_success():
        return 503
    var rows = o.take_value()
    if len(rows) == 0:
        s[].detail = "Form not found"
        return 404
    if rows.int(0, 2) >= rows.int(0, 1):
        s[].detail = "The form takes no more submissions"
        return 409
    try:
        var fields = from_json[List[FieldDef]](rows.text(0, 0))
        s[].detail = fits(fields, s[].answers)
    except:
        return 500
    if s[].detail.byte_length() > 0:
        return 422
    s[].seq = rows.int(0, 2) + 1
    return 0


@no_inline
def insert_params(job: Int) -> Params:
    var s = SubmittingPtr(unsafe_from_address=job)
    var p = Params()
    p.add_int(s[].form_id)
    p.add_int(s[].seq)
    p.add_text(to_json(s[].answers))
    return p^


@no_inline
def inserted(job: Int, var o: TaskOutcome[Rows]) -> Int:
    if not o.is_success():
        return 503
    var rows = o.take_value()
    SubmittingPtr(unsafe_from_address=job)[].json = String(rows.text(0, 0))
    return 0


@no_inline
def done(var o: TaskOutcome[Rows]) -> Int:
    return 0 if o.is_success() else 503


@no_inline
def hold_ms(hold: Int, verdict: Int) -> Int:
    return hold if verdict == 0 else 0


@no_inline
def submitted(job: Int, verdict: Int, hub: Hub) raises -> SubmissionOut:
    """The answer: the submission, told to whoever listens for the form's;
    or the refusal. The record is freed."""
    var s = SubmittingPtr(unsafe_from_address=job)
    var detail = s[].detail.copy()
    var json = s[].json.copy()
    var form_id = s[].form_id
    s.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=s).unsafe_with_layout(Layout[Submitting].single()))
    if verdict == 503 or verdict == 500:
        raise unavailable()
    if verdict != 0:
        raise HTTPException(verdict, detail)
    _ = hub.publish(topic(form_id), json)
    return from_json[SubmissionOut](json)


struct Submit(AsyncRoute):
    """Answer a form. `hold_ms` keeps the transaction open that long before
    it writes (for the checks: a client that leaves meanwhile)."""

    comptime Out = SubmissionOut
    comptime status = 201
    var state: State[Services]
    var req: Request
    var form_id: Path[Int]
    var body: Body[SubmissionIn]
    var hold_ms: Query[Int, default="0", ge=0, le=10000]

    __async def handle(self) raises -> SubmissionOut:
        var db = self.state[].db
        var hub = self.state[].hub
        var context = self.req.context()
        var hold = self.hold_ms.value
        var job = submitting(self.form_id.value, self.body.value)
        var b = __await db.begin()
        if not b.is_success():
            return submitted(job, 503, hub)
        var tx = b.take_value()
        var p1 = form_id_params(job)
        var r1 = __await tx.query("SELECT fields::text, max_submissions, submissions FROM forms WHERE id = $1 FOR UPDATE", p1)
        var verdict = judge(job, r1^)
        _ = __await context.sleep_ms(hold_ms(hold, verdict))
        if verdict == 0:
            var p2 = insert_params(job)
            var r2 = __await tx.query(
                String("INSERT INTO submissions (form_id, seq, answers) VALUES ($1, $2, $3::jsonb) RETURNING ", SUBMISSION_JSON, "::text"), p2
            )
            verdict = inserted(job, r2^)
        if verdict == 0:
            var p3 = form_id_params(job)
            var r3 = __await tx.query("UPDATE forms SET submissions = submissions + 1 WHERE id = $1", p3)
            verdict = done(r3^)
        if verdict == 0:
            var c = __await tx.commit()
            verdict = done(c^)
        else:
            var back = __await tx.rollback()
            _ = back^
        return submitted(job, verdict, hub)


@no_inline
def health_of(var o: TaskOutcome[Rows], hub: Hub) -> Health:
    return Health(o.is_success(), hub.subscribers("health"))


struct ReadHealth(AsyncRoute):
    comptime Out = Health
    var state: State[Services]

    __async def handle(self) raises -> Health:
        var db = self.state[].db
        var hub = self.state[].hub
        var o = __await db.query("SELECT 1", now_ns() + 2_000_000_000)
        return health_of(o^, hub)


# -------------------------------------------------------------- live feed


@no_inline
def feed_op(h: Int, g: Int, box: Mailbox) -> WsOp:
    return WebSocket(h, g).send_text(box.text())


@no_inline
def subscribe(form_id: Int) -> Mailbox:
    return shared()[].hub.subscribe(topic(form_id))


__async def feed(h: Int, g: Int, form_id: Int) -> Int:
    """What is submitted to the form, to the WebSocket, until it is told
    to stop (the socket's handler cancels it)."""
    var box = subscribe(form_id)
    # (The status is read where it is made: Mojo 1.2's compiler doesn't
    # come back from a loop whose condition reads an awaited struct's field.)
    var more = True
    while more:
        var st = __await box.next()
        more = st.code == 0
        if more:
            _ = __await feed_op(h, g, box)
    return 0


@no_inline
def listeners(req: Request, res: Response):
    """How many listen for the form's submissions, on every worker."""
    res.text(String(shared()[].hub.subscribers(topic(req.param_int("id")))))


__async def live(req: Request, res: Response) -> Int:
    """GET /forms/:id/live, a WebSocket: each submission to the form as it
    is made, whichever worker took it."""
    var ws = res.websocket()
    if __await ws.accept() != 0:
        return 0
    var pump = spawn(feed(res._h, res._g, req.param_int("id")))
    var kind = __await ws.receive()
    while kind >= 0:
        kind = __await ws.receive()
    pump.cancel()
    _ = __await pump^.join()
    return 0


# ---------------------------------------------------------------- summary


@no_inline
def summarize_request(req: Request, var o: TaskOutcome[Rows]) -> OutRequest:
    """The form's answers, for the summarizer (the request's own query
    goes on to it: the checks' way of asking it to fail)."""
    var body = String("[]")
    if o.is_success():
        var rows = o.take_value()
        if len(rows) > 0:
            body = String(rows.text(0, 0))
    var url = String(shared()[].summarizer, "/v1/summarize")
    if req.query().byte_length() > 0:
        url = String(url, "?", req.query())
    try:
        var r = OutRequest(url, "POST", body)
        r.header("Content-Type", "application/json")
        r.header("Accept", "text/event-stream")
        return r^
    except e:
        abort(String("forms: FORMS_SUMMARIZER_URL: ", e))


@no_inline
def summarizer() -> Client:
    """An outbound client for this request (its trust is the process's)."""
    try:
        return Client(shared()[].trust, capacity=4, per_origin=0)
    except e:
        abort(String(e))


@no_inline
def upstream_events(var o: TaskOutcome[ResponseStream], res: Response) -> ServerEvents:
    """The summarizer's events, the client's stream begun; or, if it
    didn't answer with any, a 502 and events that never opened."""
    if o.is_success():
        var stream = o.take_value()
        if stream.status() == 200:
            res.header("Content-Type", "text/event-stream")
            res.header("Cache-Control", "no-cache")
            return ServerEvents(stream^)
    res.status(502)
    res.header("Content-Type", "application/json")
    res.text('{"detail":"The summarizer isn\'t answering"}')
    return ServerEvents(ResponseStream(0))


@no_inline
def event_text(events: ServerEvents) -> String:
    return String("event: ", events.event(), "\ndata: ", events.data(), "\n\n")


@no_inline
def last_event(events: ServerEvents, code: Int) -> String:
    """How the stream ended, for a client that was getting one."""
    if events.status() != 200:
        return String()
    if code == 0:
        return String("event: end\ndata: complete\n\n")
    return String("event: error\ndata: the summarizer stopped (", code, ")\n\n")


@no_inline
def soon(seconds: Int) -> Int:
    return deadline_after(now_ns(), scaled(seconds, 1_000_000_000))


@no_inline
def idle() -> Int:
    """When the summarizer's next event is due."""
    return soon(shared()[].idle_seconds)


__async def summary(req: Request, res: Response) -> Int:
    """GET /forms/:id/summary, server-sent events: the summarizer's words
    for the form's answers, each passed on as it comes. A client that
    leaves ends the summarizer's stream; a summarizer that stops ends the
    client's with an `error` event."""
    var db = the_db()
    var params = id_params(req.param_int("id"))
    var rows = __await db.query("SELECT coalesce(json_agg(answers ORDER BY seq), '[]')::text FROM submissions WHERE form_id = $1", params)
    var request = summarize_request(req, rows^)
    var client = summarizer()
    var o = __await client.open(request, soon(5))
    var events = upstream_events(o^, res)
    var code = __await events.next(idle())
    while code == 1:
        _ = __await res.send(event_text(events))
        code = __await events.next(idle())
    _ = __await res.send(last_event(events, code))
    return 0


# ------------------------------------------------------------ attachments


@no_inline
def taken(req: Request, at: Int):
    var b = req.chunk_bytes()
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at)
    for i in range(len(b)):
        p[1] = (p[1] * 31 + Int(b[i])) % 1000000007
    p[] += len(b)


@no_inline
def tally_new() -> Int:
    var p = unsafe_alloc[Int](2)
    p[] = 0
    p[1] = 0
    return Int(p)


@no_inline
def tallied(at: Int, n: Int, res: Response):
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at)
    if n == 0:
        res.header("Content-Type", "application/json")
        res.text(String('{"bytes":', p[], ',"checksum":', p[1], "}"))
    dealloc(ThinAllocation(unsafe_owned_ptr=p).unsafe_with_layout(Layout[Int](count=2)))


__async def attach(req: Request, res: Response) -> Int:
    """POST /forms/:id/attachments: a file of any size, read as it comes
    and never held: its length and a checksum back."""
    var at = tally_new()
    var n = __await req.read()
    while n > 0:
        taken(req, at)
        n = __await req.read()
    tallied(at, n, res)
    return 0 if n == 0 else 1


# ------------------------------------------------------------------- gRPC


@no_inline
def stats_into(mut reply: Stats, var o: TaskOutcome[Rows], form_id: Int) -> Int:
    if not o.is_success():
        return GRPC_UNAVAILABLE
    var rows = o.take_value()
    if len(rows) == 0:
        return GRPC_NOT_FOUND
    reply.form_id = form_id
    reply.title = String(rows.text(0, 0))
    reply.submissions = rows.int(0, 1)
    reply.max_submissions = rows.int(0, 2)
    return GRPC_OK


@no_inline
def by(call: GrpcCall) -> Int:
    """The call's deadline, for a query (-1: the query's own)."""
    return call.deadline_ns() if call.deadline_ns() != 0 else -1


@no_inline
def event_of(box: Mailbox, form_id: Int) -> ProtoWriter:
    var e = Event()
    e.form_id = form_id
    e.json = String(box.text())
    try:
        e.seq = from_json[SubmissionOut](e.json).seq
    except:
        pass
    return e.encode()


struct Forms(FormsService):
    @staticmethod
    @always_inline
    __async def get_stats(request: FormRef, mut reply: Stats, mut call: GrpcCall) -> Int:
        var db = the_db()
        var form_id = request.form_id
        var params = id_params(form_id)
        _ = __await sleep_ms(request.slow_ms)
        var o = __await db.query("SELECT title, submissions, max_submissions FROM forms WHERE id = $1", params, by(call))
        return stats_into(reply, o^, form_id)

    @staticmethod
    @always_inline
    __async def watch(request: FormRef, call: GrpcStream) -> Int:
        var form_id = request.form_id
        var box = subscribe(form_id)
        var more = True
        while more:
            var st = __await box.next()
            more = st.code == 0
            if more:
                _ = __await call.send(event_of(box, form_id))
        return GRPC_OK


# ------------------------------------------------------------------- main


__async def migrate(done_at: Int) -> Int:
    """Make the tables, if they aren't there."""
    var db = the_db()
    var a = __await db.query(SCHEMA_FORMS)
    var b = __await db.query(SCHEMA_SUBMISSIONS)
    noted(done_at, a.is_success() and b.is_success())
    db.close()  # (this thread's connections: the workers make their own)
    return 0


@no_inline
def noted(at: Int, ok: Bool):
    Pointer[Int, MutUntrackedOrigin](unsafe_from_address=at)[] = 1 if ok else 2


def main() raises:
    var args = argv()
    if len(args) < 2:
        raise Error("usage: forms_api PORT [WORKERS]")
    from mojo_http.runtime import Runtime

    var ok = 0
    var rt = Runtime()
    _ = rt.block_on(migrate(Int(Pointer(to=ok))))
    _ = rt^
    if ok != 1:
        raise Error("forms: the database isn't there, or refused the tables")
    var api = Api[Services](Services(shared()[].db, shared()[].hub), title="Forms", version="1.0.0")
    api.post[CreateForm]("/forms", tags="forms")
    api.get[ReadForm]("/forms/{form_id}", tags="forms")
    api.post[Submit]("/forms/{form_id}/submissions", tags="submissions")
    api.get[ListSubmissions]("/forms/{form_id}/submissions", tags="submissions")
    api.get[ReadHealth]("/health")
    api.router.get[live]("/forms/:id/live")
    api.router.get("/forms/:id/listeners", listeners)
    api.router.get[summary]("/forms/:id/summary")
    api.router.post[attach]("/forms/:id/attachments")
    add_forms[Forms](api.router)
    var config = ServerConfig.default()
    config.h2 = True
    serve(api^, "127.0.0.1", Int(String(args[1])), Int(String(args[2])) if len(args) > 2 else 2, config)
