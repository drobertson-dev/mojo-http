"""The routers suite's reference (tests/api/api_check.py --suite routers):
dependencies on the app, a router and an inclusion (`dependencies=`), and
`include_router`'s prefixes and tags. They run before a route's own: app's,
the inclusion's, the router's, then the route's; a value shared with the
route resolves once; an app dependency that refuses stops the request; their
errors come first. tests/api/routers_server.mojo is the same API written
with mojo_http.api; fastapi_routers_expected.json is this one's answers.
GET /log answers with the log so far (its own app dependencies' lines
last), and forgets it.

    uv run --with fastapi==0.162.0 --with uvicorn \\
        uvicorn --app-dir tests/api fastapi_routers_app:app --port 8001
"""

from typing import Annotated

from fastapi import APIRouter, Depends, FastAPI, Header, HTTPException
from pydantic import BaseModel


class Store:
    log: list[str] = []


class Out(BaseModel):
    text: str


class Log(BaseModel):
    log: list[str]


def verify_app(x_app: Annotated[str, Header()]) -> int:
    Store.log.append("app")
    if x_app == "bad":
        raise HTTPException(401, "app refused")
    return 0


def shared() -> str:
    Store.log.append("shared")
    return "s"


def include_dep() -> int:
    Store.log.append("include")
    return 0


def router_dep(x_router: Annotated[str | None, Header()] = None) -> int:
    Store.log.append("router")
    return 0


def route_dep() -> int:
    Store.log.append("route")
    return 0


app = FastAPI(title="Routers", dependencies=[Depends(verify_app), Depends(shared)])
router = APIRouter(prefix="/r", tags=["r"], dependencies=[Depends(router_dep)])


@router.get("/x", dependencies=[Depends(route_dep)], tags=["x"])
def read_x(s: Annotated[str, Depends(shared)], q: int = 0) -> Out:
    Store.log.append("handler")
    return Out(text=f"{s}{q}")


app.include_router(router, prefix="/inc", tags=["inc"], dependencies=[Depends(include_dep)])


class Note(BaseModel):
    text: str


def audit(note: Note) -> int:
    Store.log.append("audit:" + note.text)
    return 0


notes = APIRouter(prefix="/notes", dependencies=[Depends(audit)])


@notes.post("/item")
def post_item(item: Note) -> Out:
    return Out(text=item.text)


app.include_router(notes)


@app.get("/log")
def read_log() -> Log:
    out = Log(log=list(Store.log))
    Store.log.clear()
    return out
