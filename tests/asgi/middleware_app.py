"""A FastAPI application with Starlette's own middleware, as people have
them: sessions, CORS by pattern, gzip, trusted hosts and a function
middleware; routes that use the session, and two that stream. Served
through the ASGI bridge and checked by tests/asgi/middleware_check.py: the
middleware is the application's, in Python, and the server only carries
what it says.

    uv run --with fastapi==0.162.0 --with itsdangerous==2.2.0 --with uvicorn \\
        uvicorn --app-dir tests/asgi middleware_app:app --port 8001
"""

import asyncio

from fastapi import FastAPI, HTTPException, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.middleware.gzip import GZipMiddleware
from fastapi.middleware.trustedhost import TrustedHostMiddleware
from fastapi.responses import JSONResponse, StreamingResponse
from starlette.middleware.sessions import SessionMiddleware

app = FastAPI()
app.add_middleware(GZipMiddleware, minimum_size=200)
app.add_middleware(SessionMiddleware, secret_key="a secret for the check", max_age=3600)
app.add_middleware(
    CORSMiddleware, allow_origin_regex=r"https://.*\.example\.org", allow_credentials=True, allow_methods=["*"]
)
app.add_middleware(TrustedHostMiddleware, allowed_hosts=["127.0.0.1", "localhost"])


@app.middleware("http")
async def stamp(request: Request, call_next):
    if request.url.path == "/blocked":
        return JSONResponse({"detail": "blocked by a middleware"}, status_code=403)
    if request.url.path == "/raises":
        raise HTTPException(401, "raised in a middleware")  # FastAPI: a 500
    response = await call_next(request)
    response.headers["X-Stamp"] = "through the middleware"
    return response


@app.get("/login")
def login(request: Request, name: str = "ada"):
    request.session["user"] = name
    request.session["visits"] = 0
    return {"logged_in": name}


@app.get("/me")
def me(request: Request):
    request.session["visits"] = request.session.get("visits", 0) + 1
    return {"user": request.session.get("user"), "visits": request.session["visits"]}


@app.get("/logout")
def logout(request: Request):
    request.session.clear()
    return {"ok": True}


@app.get("/big")
def big():
    return {"items": list(range(400))}


@app.get("/stream")
def stream():
    def pieces():  # a synchronous generator, under the function middleware
        for k in range(5):
            yield f"piece {k};"

    return StreamingResponse(pieces(), media_type="text/plain")


@app.get("/stream-async")
async def stream_async():
    async def pieces():
        for k in range(5):
            await asyncio.sleep(0.01)
            yield f"piece {k};"

    return StreamingResponse(pieces(), media_type="text/plain")
