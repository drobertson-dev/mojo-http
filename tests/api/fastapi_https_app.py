"""The https suite's reference (tests/api/api_check.py --suite https):
Starlette's HTTPSRedirectMiddleware: every request, which comes without
TLS here, is sent to https.
tests/api/https_server.mojo is the same application written with
mojo_http.api and mojo_http.middleware; fastapi_https_expected.json is this
one's answers.

    uv run --with fastapi==0.162.0 --with uvicorn \\
        uvicorn --app-dir tests/api fastapi_https_app:app --port 8001
"""

from fastapi import FastAPI, HTTPException
from fastapi.middleware.httpsredirect import HTTPSRedirectMiddleware
from pydantic import BaseModel

app = FastAPI(title="https")
app.add_middleware(HTTPSRedirectMiddleware)


class Items(BaseModel):
    items: list[int]


class Ok(BaseModel):
    ok: bool


@app.get("/items")
def read_items() -> Items:
    return Items(items=[1, 2])


@app.post("/items")
def add_item() -> Ok:
    return Ok(ok=True)


@app.get("/fail")
def fail() -> Ok:
    raise HTTPException(418, "no coffee")
