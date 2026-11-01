"""WebSocket echo for the WebSocket benchmark (bench/tools/wsload): the
same application on every server.

- `app:app`, raw ASGI: echoes text and binary messages on any path.
- `app:fastapi_app`, FastAPI: `/ws` echoes text (`receive_text`,
  `send_text`), `/wsb` bytes.
"""

from fastapi import FastAPI, WebSocket, WebSocketDisconnect


async def app(scope, receive, send):
    kind = scope["type"]
    if kind == "websocket":
        await receive()  # websocket.connect
        await send({"type": "websocket.accept"})
        while True:
            message = await receive()
            if message["type"] != "websocket.receive":
                return
            text = message.get("text")
            if text is not None:
                await send({"type": "websocket.send", "text": text})
            else:
                await send({"type": "websocket.send", "bytes": message["bytes"]})
    elif kind == "lifespan":
        while True:
            message = await receive()
            if message["type"] == "lifespan.startup":
                await send({"type": "lifespan.startup.complete"})
            else:
                await send({"type": "lifespan.shutdown.complete"})
                return
    else:
        await send({"type": "http.response.start", "status": 200, "headers": [(b"content-length", b"2")]})
        await send({"type": "http.response.body", "body": b"ok"})


fastapi_app = FastAPI()


@fastapi_app.websocket("/ws")
async def echo_text(websocket: WebSocket):
    await websocket.accept()
    try:
        while True:
            await websocket.send_text(await websocket.receive_text())
    except WebSocketDisconnect:
        pass


@fastapi_app.websocket("/wsb")
async def echo_bytes(websocket: WebSocket):
    await websocket.accept()
    try:
        while True:
            await websocket.send_bytes(await websocket.receive_bytes())
    except WebSocketDisconnect:
        pass
