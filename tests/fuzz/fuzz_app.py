"""The reference for tests/fuzz/fuzz.py's JSON target: tests/fuzz/oracle.mojo's
Model, as a FastAPI body."""

from datetime import date
from enum import IntEnum
from typing import Literal, Optional

from fastapi import FastAPI
from pydantic import BaseModel, Field


class Level(IntEnum):
    ONE = 1
    TWO = 2


class Inner(BaseModel):
    x: int
    tags: list[str]


class Model(BaseModel):
    i: int
    f: float
    b: bool
    s: str
    o: Optional[int] = None
    l: list[int]
    inner: Inner
    m: dict[str, float]
    n: int = Field(ge=0, le=100)
    t: str = Field(min_length=1, max_length=5)
    c: Literal["red", "green"]
    e: Level
    d: Optional[date] = None


app = FastAPI()


@app.post("/model", response_model=Model)
def post_model(model: Model):
    return model
