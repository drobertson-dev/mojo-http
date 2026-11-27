"""The cors suite's reference (tests/api/api_check.py --suite cors):
Starlette's CORSMiddleware with a list of origins, credentials, and
lists of methods, request fields and exposed fields.
tests/api/cors_server.mojo is the same application written with
mojo_http.api and mojo_http.middleware; fastapi_cors_expected.json is this
one's answers.

    uv run --with fastapi==0.162.0 --with uvicorn \\
        uvicorn --app-dir tests/api fastapi_cors_app:app --port 8001
"""

from fastapi import FastAPI, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel

app = FastAPI(title="cors")
app.add_middleware(
    CORSMiddleware,
    allow_origins=["https://app.example", "https://other.example"],
    allow_origin_regex=r"https://(.+\.)?example\.org(:\d+)?",
    allow_methods=["GET", "POST"],
    allow_headers=["X-Token"],
    allow_credentials=True,
    expose_headers=["X-Total", "X-Page"],
    max_age=120,
)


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
