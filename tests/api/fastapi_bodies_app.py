"""The bodies suite's reference (tests/api/api_check.py --suite bodies):
JSON `Body` inputs in dependencies. One body input in a route's tree is the
body; several (or one with `embed=True`) make it an object with a member
per input, the route's own first in the document. Members missing, a body
that isn't an object, malformed JSON, a repeated key, an optional member.
tests/api/bodies_server.mojo is the same API written with mojo_http.api;
fastapi_bodies_expected.json is this one's answers.

    uv run --with fastapi==0.162.0 --with uvicorn \\
        uvicorn --app-dir tests/api fastapi_bodies_app:app --port 8001
"""

from typing import Annotated

from fastapi import Body, Depends, FastAPI, HTTPException
from pydantic import BaseModel

app = FastAPI(title="Bodies")


class Item(BaseModel):
    name: str
    price: float


class User(BaseModel):
    username: str


class Pair(BaseModel):
    item: Item
    user: User


class MaybePair(BaseModel):
    item: Item
    user: User | None = None


class Count(BaseModel):
    c: int


class Counted(BaseModel):
    c: int
    item: Item


def item_dep(item: Item) -> Item:
    return item


def user_dep(user: User) -> User:
    return user


def count_dep(count: Annotated[int, Body()]) -> int:
    return count


@app.post("/one")
def one(item: Annotated[Item, Depends(item_dep)]) -> Item:
    return item


@app.post("/two")
def two(item: Annotated[Item, Depends(item_dep)], user: User) -> Pair:
    return Pair(item=item, user=user)


@app.post("/embed")
def embed(item: Annotated[Item, Depends(item_dep)], user: Annotated[User, Depends(user_dep)]) -> Pair:
    return Pair(item=item, user=user)


@app.post("/scalar")
def scalar(c: Annotated[int, Depends(count_dep)]) -> Count:
    return Count(c=c)


@app.post("/opt")
def opt(item: Annotated[Item, Depends(item_dep)], user: User | None = None) -> MaybePair:
    return MaybePair(item=item, user=user)


@app.post("/embed-one")
def embed_one(item: Annotated[Item, Body(embed=True)]) -> Item:
    return item


@app.post("/maybe")
def maybe(item: Item | None = None) -> Count:
    return Count(c=0 if item is None else 1)


class Named(BaseModel):
    name: str


class Sized(BaseModel):
    size: int


class XY(BaseModel):
    x: str
    y: str


class N(BaseModel):
    n: int


def dep_a(item: Named) -> str:
    return "a:" + item.name


def dep_b(item: Named) -> str:
    return "b:" + item.name


def dep_c(item: Sized) -> str:
    return f"c:{item.size}"


@app.post("/dup")
def dup(x: Annotated[str, Depends(dep_a)], y: Annotated[str, Depends(dep_b)]) -> XY:
    return XY(x=x, y=y)


@app.post("/dup-types")
def dup_types(x: Annotated[str, Depends(dep_a)], y: Annotated[str, Depends(dep_c)]) -> XY:
    return XY(x=x, y=y)


def scalar_dep(n: Annotated[int, Body(embed=True)]) -> int:
    return n


@app.post("/scalar-embed")
def scalar_embed(n: Annotated[int, Depends(scalar_dep)]) -> N:
    return N(n=n)


def twice_inner(item: Named) -> str:
    return item.name


def twice_outer(i: Annotated[str, Depends(twice_inner)]) -> str:
    return "o:" + i


@app.post("/twice")
def twice(i: Annotated[str, Depends(twice_inner)], o: Annotated[str, Depends(twice_outer)]) -> XY:
    return XY(x=i, y=o)


def refuse() -> str:
    raise HTTPException(401, "refused")


@app.post("/guarded")
def guarded(r: Annotated[str, Depends(refuse)], q: int, item: Named) -> N:
    return N(n=q)


@app.post("/counted")
def read_counted(c: Annotated[int, Depends(count_dep)], item: Item) -> Counted:
    return Counted(c=c, item=item)
