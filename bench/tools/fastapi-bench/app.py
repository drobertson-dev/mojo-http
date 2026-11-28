"""The API benchmark's FastAPI server: bench/api_server.mojo's two
endpoints. `async def`, FastAPI's fast path for handlers that don't block.

    uvicorn --app-dir bench/tools/fastapi-bench app:app --port 8050 --workers 4
"""

from typing import Optional

from fastapi import FastAPI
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


app = FastAPI(title="Bench")


@app.get("/items/{item_id}", response_model=StoredItem)
async def read_item(item_id: int, q: Optional[str] = None):
    return StoredItem(id=item_id, name="pen", price=1.5, tags=["office", "blue"], description=q)


@app.post("/items", response_model=StoredItem)
async def create_item(item: Item):
    return StoredItem(id=1, name=item.name, price=item.price, tags=item.tags, description=item.description)
