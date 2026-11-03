"""The overrides suite's reference (tests/api/api_check.py --suite overrides):
`app.dependency_overrides`. Every use of an original resolves its
replacement, once per request; the replacement's own inputs are read and
checked; a use is looked up once (a replacement isn't replaced again, but
its own dependencies are looked up); an async original replaced; a
replacement with yield; scopes through a replaced scope-blind dependency;
and the document, which describes the originals.
tests/api/overrides_server.mojo is the same API written with mojo_http.api;
fastapi_overrides_expected.json is this one's answers. GET /log answers with
the log so far, once every cleanup has run, and forgets it.

    uv run --with fastapi==0.162.0 --with uvicorn \\
        uvicorn --app-dir tests/api fastapi_overrides_app:app --port 8001
"""

import asyncio
import time
from typing import Annotated

from fastapi import Depends, FastAPI, Header, Security
from fastapi.security import SecurityScopes
from pydantic import BaseModel

app = FastAPI(title="Overrides")


class Store:
    log: list[str] = []
    pending = 0


class Out(BaseModel):
    text: str


class Log(BaseModel):
    log: list[str]


def needs_header(x_token: Annotated[str, Header()]) -> str:
    Store.log.append("needs:setup")
    return x_token


def from_query(user: str) -> str:
    Store.log.append("query:setup")
    return "q:" + user


def constant() -> str:
    Store.log.append("constant:setup")
    return "constant"


def wrapper(inner: Annotated[str, Depends(needs_header)]) -> str:
    return f"w({inner})"


def wrap_again(inner: Annotated[str, Depends(needs_header)]) -> str:
    return f"w2({inner})"


async def slowly() -> str:
    await asyncio.sleep(0.005)
    return "slow"


def plain() -> str:
    return "plain"


def fake():
    """A replacement with yield."""
    Store.log.append("fake:setup")
    Store.pending += 1
    try:
        yield "fake"
    except Exception:
        Store.log.append("fake:exit failed")
        raise
    else:
        Store.log.append("fake:exit ok")
    finally:
        Store.pending -= 1


def blind() -> str:
    return "blind"


def reads_scopes(security_scopes: SecurityScopes) -> str:
    Store.log.append("reads:" + security_scopes.scope_str)
    return security_scopes.scope_str


def reader(n: Annotated[str, Depends(blind)]) -> str:
    return n


def writer(n: Annotated[str, Depends(blind)]) -> str:
    return n


@app.get("/who")
def read_who(a: Annotated[str, Depends(needs_header)], b: Annotated[str, Depends(wrapper)]) -> Out:
    Store.log.append("handler")
    return Out(text=f"{a}|{b}")


@app.get("/me")
def read_me(a: Annotated[str, Depends(needs_header)]) -> Out:
    return Out(text=a)


@app.get("/slow")
def read_slow(s: Annotated[str, Depends(slowly)]) -> Out:
    return Out(text=s)


@app.get("/faked")
def read_faked(a: Annotated[str, Depends(plain)], b: Annotated[str, Depends(plain, scope="request")]) -> Out:
    Store.log.append("handler")
    return Out(text=f"{a},{b}")


@app.get("/scoped")
def read_scoped(
    r: Annotated[str, Security(reader, scopes=["read"])], w: Annotated[str, Security(writer, scopes=["write"])]
) -> Out:
    return Out(text=f"{r},{w}")


class Named(BaseModel):
    name: str


def plain_value() -> str:
    return "plain"


def with_body(item: Named) -> str:
    return "body:" + item.name


@app.post("/posted")
def read_posted(p: Annotated[str, Depends(plain_value)]) -> Out:
    return Out(text=p)


@app.get("/log")
async def read_log() -> Log:
    deadline = time.monotonic() + 2
    while Store.pending > 0 and time.monotonic() < deadline:
        await asyncio.sleep(0.005)
    out = Log(log=Store.log)
    Store.log = []
    return out


app.dependency_overrides[needs_header] = from_query
app.dependency_overrides[from_query] = constant
app.dependency_overrides[wrapper] = wrap_again
app.dependency_overrides[slowly] = constant
app.dependency_overrides[plain] = fake
app.dependency_overrides[blind] = reads_scopes
app.dependency_overrides[plain_value] = with_body
