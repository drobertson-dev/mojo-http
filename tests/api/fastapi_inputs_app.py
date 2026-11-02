"""tests/api/inputs_server.mojo written in FastAPI: the reference for the
inputs suite of tests/api/api_check.py (`--suite inputs`): defaults and
constraints on query, header, cookie and form inputs and on a model's
fields, cookies, and forms.

    uv run --with fastapi==0.162.0 --with uvicorn==0.54.0 --with python-multipart==0.0.33 \
        uvicorn --app-dir tests/api fastapi_inputs_app:app --port 8001
"""

from typing import Annotated, Optional

from fastapi import Cookie, FastAPI, Form, Header, Query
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
