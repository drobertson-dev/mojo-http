"""The hosts suite's reference (tests/api/api_check.py --suite hosts):
Starlette's TrustedHostMiddleware: names, a wildcard, and a name that
is only allowed with www. in front.
tests/api/hosts_server.mojo is the same application written with
mojo_http.api and mojo_http.middleware; fastapi_hosts_expected.json is this
one's answers.

    uv run --with fastapi==0.162.0 --with uvicorn \\
        uvicorn --app-dir tests/api fastapi_hosts_app:app --port 8001
"""

from fastapi import FastAPI, HTTPException
from fastapi.middleware.trustedhost import TrustedHostMiddleware
from pydantic import BaseModel

app = FastAPI(title="hosts")
app.add_middleware(TrustedHostMiddleware, allowed_hosts=["127.0.0.1", "example.com", "*.example.com", "www.other.test"])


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
