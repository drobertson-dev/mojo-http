"""tests/api/inputs_server.mojo written in FastAPI: the reference for the
inputs suite of tests/api/api_check.py (`--suite inputs`): defaults and
constraints on query, header, cookie and form inputs and on a model's
fields, cookies, forms, file uploads, enums (an Enum class and Literal),
an async route, integer enums (IntEnum and Literal) and dictionaries.

    uv run --with fastapi==0.162.0 --with uvicorn==0.54.0 --with python-multipart==0.0.33 \
        uvicorn --app-dir tests/api fastapi_inputs_app:app --port 8001
"""

import asyncio
from datetime import date, datetime
from uuid import UUID
from enum import Enum, IntEnum
from typing import Annotated, Literal, Optional

from fastapi import Cookie, Depends, FastAPI, File, Form, Header, HTTPException, Query, Request, UploadFile
from pydantic import BaseModel, Field


class Found(BaseModel):
    q: str
    limit: int
    page: int
    ratio: float


class Session(BaseModel):
    session_id: str
    theme: Optional[str] = None


class Login(BaseModel):
    username: str
    remember: bool
    attempts: int


class Agent(BaseModel):
    user_agent: str
    x_count: int


class Product(BaseModel):
    name: str = Field(min_length=1, max_length=20)
    price: float = Field(gt=0, le=1000)
    stock: int = Field(default=0, ge=0)
    tags: list[str] = Field(default=[])
    note: Optional[str] = Field(default=None, max_length=5)


class StoredProduct(BaseModel):
    id: int
    name: str
    price: float
    stock: int
    tags: list[str]
    note: Optional[str] = None


class FileInfo(BaseModel):
    filename: str
    content_type: Optional[str] = None
    size: int


class Titled(BaseModel):
    title: str
    file: FileInfo


class RawInfo(BaseModel):
    size: int
    note: Optional[str] = None


class Color(str, Enum):
    red = "red"
    green = "green"
    blue = "blue"


class Shirt(BaseModel):
    color: Color
    size: Literal["s", "m", "l"]
    fit: Optional[Literal["slim", "loose"]] = None


class ColorOut(BaseModel):
    color: Color
    size: Literal["s", "m"]


class Priority(IntEnum):
    low = 1
    mid = 2
    high = 3


class Task(BaseModel):
    priority: Priority
    level: Literal[1, 2, 3]
    scores: dict[str, int]
    tags: dict[str, list[str]] = {}


class Picked(BaseModel):
    priority: Priority
    level: Literal[1, 2]


class Doubled(BaseModel):
    n: int
    doubled: int


class Event(BaseModel):
    id: UUID
    on: date
    at: datetime
    until: Optional[date] = None


class EventQuery(BaseModel):
    id: UUID
    on: date
    at: Optional[datetime] = None
    since: date


class Order(BaseModel):
    n: int
    caller: str
    note: str


class CallerOut(BaseModel):
    name: str


async def current_caller(request: Request) -> str:
    """An async dependency: the caller, after a wait; 401 without one."""
    name = request.headers.get("x-caller", "")
    await asyncio.sleep(0.001)
    if not name:
        raise HTTPException(status_code=401, detail="Not authenticated")
    return name


def gate(request: Request) -> bool:
    """A sync dependency: 403 for a request with X-Forbid."""
    if "x-forbid" in request.headers:
        raise HTTPException(status_code=403, detail="Forbidden")
    return True


def info(f: UploadFile) -> FileInfo:
    return FileInfo(filename=f.filename, content_type=f.content_type, size=f.size)


app = FastAPI(title="Inputs", version="1.0.0")


@app.get("/search", response_model=Found, summary="Search")
def search(
    q: Annotated[str, Query(min_length=2, max_length=10)] = "pen",
    limit: Annotated[int, Query(ge=1, le=100)] = 10,
    page: Annotated[int, Query(gt=0, lt=1000)] = 1,
    ratio: Annotated[float, Query(ge=0, le=1)] = 0.5,
):
    return Found(q=q, limit=limit, page=page, ratio=ratio)


@app.get("/session", response_model=Session, summary="Session")
def read_session(
    session_id: Annotated[str, Cookie(min_length=4)],
    theme: Annotated[Optional[str], Cookie()] = None,
):
    return Session(session_id=session_id, theme=theme)


@app.post("/login", response_model=Login, summary="Login")
def do_login(
    username: Annotated[str, Form(min_length=1, max_length=20)],
    password: Annotated[str, Form()],
    remember: Annotated[bool, Form()] = False,
    attempts: Annotated[int, Form(ge=0)] = 0,
):
    return Login(username=username, remember=remember, attempts=attempts)


@app.get("/agent", response_model=Agent, summary="Agent")
def read_agent(
    user_agent: Annotated[str, Header()] = "unknown",
    x_count: Annotated[int, Header(le=10)] = 0,
):
    return Agent(user_agent=user_agent, x_count=x_count)


@app.post("/products", response_model=StoredProduct, status_code=201, summary="Create Product")
def create_product(product: Product):
    return StoredProduct(id=1, **product.model_dump())


@app.post("/upload", response_model=Titled, summary="Upload")
async def do_upload(title: Annotated[str, Form()], file: UploadFile):
    return Titled(title=title, file=info(file))


@app.post("/uploads", response_model=list[FileInfo], summary="Uploads")
async def do_uploads(files: list[UploadFile]):
    return [info(f) for f in files]


@app.post("/raw", response_model=RawInfo, summary="Raw")
async def read_raw(data: Annotated[bytes, File()], note: Annotated[Optional[UploadFile], File()] = None):
    return RawInfo(size=len(data), note=note.filename if note else None)


@app.get("/colors/{color}", response_model=ColorOut, summary="Read Color")
def read_color(color: Color, size: Annotated[Literal["s", "m"], Query()] = "s"):
    return ColorOut(color=color, size=size)


@app.post("/shirts", response_model=Shirt, summary="Create Shirt")
def create_shirt(shirt: Shirt):
    return shirt


@app.get("/later/{n}", response_model=Doubled, summary="Later")
async def later(n: int, wait_ms: Annotated[int, Query(ge=0, le=100)] = 5):
    await asyncio.sleep(wait_ms / 1000)
    if n < 0:
        raise HTTPException(status_code=400, detail="n must not be negative")
    return Doubled(n=n, doubled=2 * n)


@app.get("/orders/{n}", response_model=Order, summary="Order")
async def read_order(
    n: int,
    caller: Annotated[str, Depends(current_caller)],
    ok: Annotated[bool, Depends(gate)],
    note: Annotated[str, Query()] = "none",
):
    await asyncio.sleep(0.001)
    return Order(n=n, caller=caller, note=note)


@app.get("/whoami", response_model=CallerOut, summary="Whoami")
def whoami(ok: Annotated[bool, Depends(gate)], caller: Annotated[str, Depends(current_caller)]):
    return CallerOut(name=caller)


@app.get("/events/{event_id}", response_model=EventQuery, summary="Read Event")
def read_event(
    event_id: UUID,
    on: date,
    at: Annotated[Optional[datetime], Query()] = None,
    since: Annotated[date, Query()] = date(2024, 1, 1),
):
    return EventQuery(id=event_id, on=on, at=at, since=since)


@app.post("/events", response_model=Event, summary="Create Event")
def create_event(event: Event):
    return event


@app.get("/pick/{priority}", response_model=Picked, summary="Pick")
def pick(priority: Priority, level: Annotated[Literal[1, 2], Query()] = 1):
    return Picked(priority=priority, level=level)


@app.post("/tasks", response_model=Task, summary="Create Task")
def create_task(task: Task):
    return task


class Codes(BaseModel):
    code: str
    slug: Optional[str] = None
    word: str
    anything: str
    tag: str


@app.get("/codes", response_model=Codes, summary="Read Codes")
def read_codes(
    code: Annotated[str, Query(min_length=5, pattern=r"^[A-Z]{2}\d{3}$")],
    slug: Annotated[Optional[str], Query(pattern=r"^[a-z0-9-]+$")] = None,
    word: Annotated[str, Query(pattern=r"(?i)^\p{Greek}+$|^ok$")] = "ok",
    anything: Annotated[str, Query(pattern="")] = "",
    x_tag: Annotated[str, Header(pattern=r"^\w+$")] = "none",
):
    return Codes(code=code, slug=slug, word=word, anything=anything, tag=x_tag)


class Inner(BaseModel):
    slug: Optional[str] = Field(default=None, pattern=r"^[a-z]+$")


class Tagged(BaseModel):
    code: str = Field(min_length=2, pattern=r"^[A-Z]+$")
    inner: Inner
    items: list[Inner] = Field(default=[])


@app.post("/tagged", response_model=Tagged, summary="Create Tagged")
def create_tagged(tagged: Tagged):
    return tagged
