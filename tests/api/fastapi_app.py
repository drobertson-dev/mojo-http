"""examples/api_server.mojo written in FastAPI: the reference that
tests/api/api_check.py compares the Mojo server against.

    uv run --with fastapi==0.120.4 --with uvicorn==0.38.0 \
        uvicorn --app-dir tests/api fastapi_app:app --port 8001
"""

from typing import Optional

from fastapi import Depends, FastAPI, Header, HTTPException, Request, Response
from pydantic import BaseModel


class Item(BaseModel):
    name: str
    price: float
    tags: list[str]
    description: Optional[str] = None


class StoredItem(BaseModel):
    id: int
    name: str
    price: float
    tags: list[str]
    description: Optional[str] = None


class Message(BaseModel):
    message: str


class Client(BaseModel):
    user_agent: Optional[str] = None
    items: int


app = FastAPI(title="Items", version="1.0.0")
store: dict = {"items": [], "next_id": 1}


def token(request: Request) -> str:
    value = request.headers.get("x-token", "")
    if value != "secret":
        raise HTTPException(status_code=401, detail="Invalid X-Token header")
    return value


def find(item_id: int) -> int:
    for i, it in enumerate(store["items"]):
        if it.id == item_id:
            return i
    return -1


@app.get("/", response_model=Message)
def root():
    return Message(message="Hello World")


@app.get("/items", response_model=list[StoredItem], tags=["items"])
def list_items(skip: Optional[int] = None, limit: Optional[int] = None, tag: Optional[str] = None):
    out = []
    seen = 0
    for it in store["items"]:
        if tag is not None and tag not in it.tags:
            continue
        seen += 1
        if seen > (skip or 0) and len(out) < (100 if limit is None else limit):
            out.append(it)
    return out


@app.post("/items", response_model=StoredItem, status_code=201, tags=["items"])
def create_item(item: Item, response: Response):
    it = StoredItem(id=store["next_id"], **item.model_dump())
    store["next_id"] += 1
    store["items"].append(it)
    response.headers["Location"] = f"/items/{it.id}"
    return it


@app.get("/items/{item_id}", response_model=StoredItem, tags=["items"])
def read_item(item_id: int):
    i = find(item_id)
    if i < 0:
        raise HTTPException(status_code=404, detail="Item not found")
    return store["items"][i]


@app.put("/items/{item_id}", response_model=StoredItem, tags=["items"])
def update_item(item_id: int, item: Item):
    i = find(item_id)
    if i < 0:
        raise HTTPException(status_code=404, detail="Item not found")
    store["items"][i] = StoredItem(id=item_id, **item.model_dump())
    return store["items"][i]


@app.delete("/items/{item_id}", status_code=204, tags=["items"])
def delete_item(item_id: int, _token: str = Depends(token)):
    i = find(item_id)
    if i < 0:
        raise HTTPException(status_code=404, detail="Item not found")
    store["items"].pop(i)


@app.get("/whoami", response_model=Client)
def who_am_i(user_agent: Optional[str] = Header(default=None)):
    return Client(user_agent=user_agent, items=len(store["items"]))
