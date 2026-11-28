"""The models suite's reference (tests/api/api_check.py --suite models):
what a model can say beyond its fields' types. A list's length
(`min_length`, `max_length`) in a body and in a query; `time` and
`timedelta`, read and written; and a response model narrower than what the
endpoint returns, which FastAPI filters by, nested models and lists of
them included. tests/api/models_server.mojo is the same API written with
mojo_http.api; fastapi_models_expected.json is this one's answers.

    uv run --with fastapi==0.162.0 --with uvicorn \\
        uvicorn --app-dir tests/api fastapi_models_app:app --port 8001
"""

from datetime import time, timedelta
from typing import Annotated

from fastapi import FastAPI, Query
from pydantic import BaseModel, Field

app = FastAPI(title="Models")


class Basket(BaseModel):
    tags: list[str] = Field(min_length=1, max_length=3)
    counts: list[int] = Field(default=[], max_length=2)
    notes: list[str] | None = Field(default=None, min_length=2)


class Slot(BaseModel):
    opens: time
    closes: time | None = None
    wait: timedelta
    grace: timedelta | None = None


class Address(BaseModel):
    city: str
    street: str


class AddressOut(BaseModel):
    city: str


class Account(BaseModel):
    id: int
    name: str
    email: str
    password_hash: str
    address: Address
    previous: list[Address]
    backup: Address | None = None


class AccountOut(BaseModel):
    id: int
    name: str
    address: AddressOut
    previous: list[AddressOut]
    backup: AddressOut | None = None


def account(i: int) -> Account:
    return Account(
        id=i,
        name="ada",
        email="ada@example.test",
        password_hash="s3cret",
        address=Address(city="London", street="12 St James's Square"),
        previous=[Address(city="Paris", street="rue A"), Address(city="Turin", street="via B")],
        backup=None if i % 2 else Address(city="Oslo", street="gate C"),
    )


@app.post("/basket")
def post_basket(b: Basket) -> Basket:
    return b


@app.get("/pick")
def pick(n: Annotated[list[int], Query(min_length=2, max_length=4)]) -> list[int]:
    return n


@app.get("/pick-optional")
def pick_optional(s: Annotated[list[str] | None, Query(max_length=2)] = None) -> list[str]:
    return s or []


@app.post("/slot")
def post_slot(s: Slot) -> Slot:
    return s


@app.get("/at")
def at(t: time, d: timedelta = timedelta(minutes=5)) -> Slot:
    return Slot(opens=t, wait=d)


@app.get("/accounts/{account_id}", response_model=AccountOut)
def read_account(account_id: int):
    return account(account_id)


@app.get("/accounts", response_model=list[AccountOut])
def list_accounts():
    return [account(1), account(2)]
