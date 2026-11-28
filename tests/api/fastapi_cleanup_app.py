"""The cleanup suite's reference (tests/api/api_check.py --suite cleanup):
dependencies with yield, at both scopes, sync and async. Their order, the
ending each one sees, errors they translate (at either scope), a commit
failing after success, validation after setup, a setup that fails, an
unhandled error, an error raised after the response, and an error
swallowed (FastAPI's 500, which mojo_http.api doesn't copy).
tests/api/cleanup_server.mojo is the same API written with mojo_http.api;
fastapi_cleanup_expected.json is this one's answers.

GET /log answers with the cleanup log so far, once every cleanup has run,
and forgets it. A line is a dependency's name and what it saw: ok, an
HTTPException's status, 422 for validation, or error.

    uv run --with fastapi==0.162.0 --with uvicorn \\
        uvicorn --app-dir tests/api fastapi_cleanup_app:app --port 8001
"""

import asyncio
import time
from typing import Annotated

from fastapi import Depends, FastAPI, HTTPException
from fastapi.exceptions import RequestValidationError
from pydantic import BaseModel

app = FastAPI(title="Cleanup")


class Store:
    log: list[str] = []
    pending = 0
    """Dependencies set up and not yet cleaned up."""


class Out(BaseModel):
    text: str


class Log(BaseModel):
    log: list[str]


def told(e: BaseException | None) -> str:
    if e is None:
        return "ok"
    if isinstance(e, HTTPException):
        return str(e.status_code)
    if isinstance(e, RequestValidationError):
        return "422"
    return "error"


def b():
    Store.log.append("b:setup")
    Store.pending += 1
    try:
        yield "B"
    except Exception as e:
        Store.log.append(f"b:exit {told(e)}")
        raise
    else:
        Store.log.append("b:exit ok")
    finally:
        Store.pending -= 1


def a(b: Annotated[str, Depends(b)]):
    Store.log.append("a:setup")
    Store.pending += 1
    try:
        yield "A" + b
    except Exception as e:
        Store.log.append(f"a:exit {told(e)}")
        raise
    else:
        Store.log.append("a:exit ok")
    finally:
        Store.pending -= 1


def translate():
    """Turns another error into a 409 (at either scope)."""
    Store.log.append("t:setup")
    Store.pending += 1
    try:
        yield 0
    except Exception as e:
        Store.log.append(f"t:exit {told(e)}")
        if told(e) == "error":
            raise HTTPException(409, "translated") from e
        raise
    else:
        Store.log.append("t:exit ok")
    finally:
        Store.pending -= 1


async def async_translate():
    """Waits, then turns another error into a 409."""
    Store.log.append("at:setup")
    Store.pending += 1
    try:
        yield 0
    except Exception as e:
        await asyncio.sleep(0.01)
        Store.log.append(f"at:exit {told(e)}")
        if told(e) == "error":
            raise HTTPException(409, "translated late") from e
        raise
    else:
        await asyncio.sleep(0.01)
        Store.log.append("at:exit ok")
    finally:
        Store.pending -= 1


def commit():
    """A commit that fails after the handler succeeded (function scope)."""
    Store.pending += 1
    try:
        yield 0
    except Exception as e:
        Store.log.append(f"commit:exit {told(e)}")
        raise
    else:
        Store.log.append("commit:exit ok")
        raise HTTPException(409, "commit failed")
    finally:
        Store.pending -= 1


def refuse(b: Annotated[str, Depends(b)]):
    """Fails after its own dependency set up: never cleaned up itself."""
    raise HTTPException(403, "refused")
    yield 0  # noqa: unreachable, a dependency with yield


async def pool():
    Store.log.append("pool:setup")
    Store.pending += 1
    try:
        yield 7
    except Exception as e:
        await asyncio.sleep(0.02)
        Store.log.append(f"pool:exit {told(e)}")
        raise
    else:
        await asyncio.sleep(0.02)
        Store.log.append("pool:exit ok")
    finally:
        Store.pending -= 1


def swallow():
    """Catches the error and doesn't raise again."""
    Store.pending += 1
    try:
        yield 0
    except Exception as e:
        Store.log.append(f"swallow:exit {told(e)}")
    else:
        Store.log.append("swallow:exit ok")
    finally:
        Store.pending -= 1


def late():
    """Raises after a successful response: too late to change it."""
    Store.pending += 1
    try:
        yield 0
    except Exception as e:
        Store.log.append(f"late:exit {told(e)}")
        raise
    else:
        Store.log.append("late:exit ok")
        raise HTTPException(409, "too late")
    finally:
        Store.pending -= 1


@app.get("/ok")
def read_ok(a: Annotated[str, Depends(a)], b: Annotated[str, Depends(b)]) -> Out:
    Store.log.append("handler")
    return Out(text=a + b)


@app.get("/scopes")
def read_scopes(
    early: Annotated[str, Depends(b, scope="function")], late: Annotated[str, Depends(b)]
) -> Out:
    Store.log.append("handler")
    return Out(text="scopes")


@app.get("/teapot")
def read_teapot(a: Annotated[str, Depends(a)]) -> Out:
    Store.log.append("handler")
    raise HTTPException(418, "teapot")


@app.get("/boom")
def read_boom(b: Annotated[str, Depends(b)], t: Annotated[int, Depends(translate, scope="function")]) -> Out:
    Store.log.append("handler")
    raise RuntimeError("boom")


@app.get("/boom-late")
def read_boom_late(t: Annotated[int, Depends(translate)]) -> Out:
    Store.log.append("handler")
    raise RuntimeError("boom")


@app.get("/boom-async")
def read_boom_async(t: Annotated[int, Depends(async_translate)]) -> Out:
    Store.log.append("handler")
    raise RuntimeError("boom")


@app.get("/crash")
def read_crash(b: Annotated[str, Depends(b)]) -> Out:
    Store.log.append("handler")
    raise RuntimeError("crash")


@app.get("/commit")
def read_commit(c: Annotated[int, Depends(commit, scope="function")], b: Annotated[str, Depends(b)]) -> Out:
    Store.log.append("handler")
    return Out(text="committed")


@app.get("/invalid")
def read_invalid(b: Annotated[str, Depends(b)], n: int) -> Out:
    return Out(text="never")


@app.get("/setup-fails")
def read_setup_fails(r: Annotated[int, Depends(refuse)]) -> Out:
    return Out(text="never")


@app.get("/pooled")
def read_pooled(p: Annotated[int, Depends(pool)]) -> Out:
    Store.log.append("handler")
    return Out(text="pooled")


@app.get("/pooled-early")
def read_pooled_early(p: Annotated[int, Depends(pool, scope="function")]) -> Out:
    Store.log.append("handler")
    return Out(text="early")


@app.get("/late")
def read_late(l: Annotated[int, Depends(late)]) -> Out:  # noqa: E741
    Store.log.append("handler")
    return Out(text="late")


@app.get("/swallowed")
def read_swallowed(s: Annotated[int, Depends(swallow)]) -> Out:
    Store.log.append("handler")
    raise HTTPException(418, "teapot")


@app.get("/log")
async def read_log() -> Log:
    deadline = time.monotonic() + 2
    while Store.pending > 0 and time.monotonic() < deadline:
        await asyncio.sleep(0.005)
    out = Log(log=Store.log)
    Store.log = []
    return out
