"""The dependencies suite's reference (tests/api/api_check.py --suite deps):
dependencies that take inputs, nest, run once per request, set response
headers and raise. tests/api/deps_server.mojo is the same API written with
mojo_http.api; fastapi_deps_expected.json is this one's answers.

    uv run --with fastapi==0.162.0 --with python-multipart==0.0.33 --with uvicorn \\
        uvicorn --app-dir tests/api fastapi_deps_app:app --port 8001
"""

import asyncio
from typing import Annotated

from fastapi import Cookie, Depends, FastAPI, Form, Header, HTTPException, Path, Query, Response
from pydantic import BaseModel

app = FastAPI(title="Dependencies")


class Store:
    stamps = 0


class Listed(BaseModel):
    limit: int
    offset: int
    q: int | None = None


class Thing(BaseModel):
    thing_id: int
    q: int


class User(BaseModel):
    name: str
    admin: bool


class Paged(BaseModel):
    name: str
    limit: int


class Same(BaseModel):
    same: bool


class Flag(BaseModel):
    ok: bool


class Welcome(BaseModel):
    username: str
    remember: bool


class Owned(BaseModel):
    user_id: int
    limit: int
    offset: int


class Pair(BaseModel):
    name: str
    token: str


class Page:
    """A class dependency: its parameters are inputs (`Inputs` there)."""

    def __init__(self, limit: Annotated[int, Query(le=100)] = 10, offset: int = 0):
        self.limit = limit
        self.offset = offset


def token(x_token: Annotated[str, Header()]) -> str:
    if x_token == "bad":
        raise HTTPException(401, "Invalid token", headers={"WWW-Authenticate": "Bearer"})
    return x_token


def current_user(tok: Annotated[str, Depends(token)], lang: Annotated[str, Cookie()] = "en") -> User:
    return User(name=f"{tok}:{lang}", admin=tok == "root")


async def slow_user(user: Annotated[User, Depends(current_user)]) -> User:
    await asyncio.sleep(0.001)
    return user


def admin(user: Annotated[User, Depends(slow_user)]) -> User:
    if not user.admin:
        raise HTTPException(403, "Not an admin")
    return user


def stamp() -> int:
    Store.stamps += 1
    return Store.stamps


def stamp_again(s: Annotated[int, Depends(stamp)]) -> int:
    return s


def mark(response: Response) -> bool:
    response.headers["X-Dep"] = "seen"
    return True


class Login:
    def __init__(
        self,
        username: Annotated[str, Form()],
        password: Annotated[str, Form(min_length=3)],
        remember: Annotated[bool, Form()] = False,
    ):
        self.username = username
        self.password = password
        self.remember = remember


def owner(user_id: Annotated[int, Path(ge=1)]) -> int:
    return user_id


@app.get("/items")
def list_items(*, q: int | None = None, page: Annotated[Page, Depends()]) -> Listed:
    return Listed(limit=page.limit, offset=page.offset, q=q)


@app.get("/things/{thing_id}")
def read_thing(q: int, thing_id: int) -> Thing:
    return Thing(thing_id=thing_id, q=q)


@app.get("/me")
def read_me(user: Annotated[User, Depends(current_user)]) -> User:
    return user


@app.get("/me/slow")
def read_me_slowly(user: Annotated[User, Depends(slow_user)]) -> User:
    return user


@app.get("/admin")
def read_admin(page: Annotated[Page, Depends()], user: Annotated[User, Depends(admin)]) -> Paged:
    return Paged(name=user.name, limit=page.limit)


@app.get("/stamps")
def read_stamps(a: Annotated[int, Depends(stamp)], b: Annotated[int, Depends(stamp_again)]) -> Same:
    return Same(same=a == b)


@app.get("/marked")
def read_marked(ok: Annotated[bool, Depends(mark)]) -> Flag:
    return Flag(ok=ok)


@app.post("/login")
def log_in(form: Annotated[Login, Depends()]) -> Welcome:
    return Welcome(username=form.username, remember=form.remember)


@app.get("/users/{user_id}/items")
def user_items(user_id: Annotated[int, Depends(owner)], page: Annotated[Page, Depends()]) -> Owned:
    return Owned(user_id=user_id, limit=page.limit, offset=page.offset)


@app.get("/twice")
def read_twice(user: Annotated[User, Depends(current_user)], tok: Annotated[str, Depends(token)]) -> Pair:
    return Pair(name=user.name, token=tok)


@app.get("/teapot")
def read_teapot() -> Flag:
    raise HTTPException(418, "I'm a teapot", headers={"X-Reason": "tea"})
