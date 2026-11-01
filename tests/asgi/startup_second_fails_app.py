"""An ASGI application whose lifespan startup fails on the second event
loop only (scripts/asgi-check.sh, free-threaded): each loop runs its own
lifespan, and one failing stops the server."""

import threading

_lock = threading.Lock()
_startups = [0]


async def app(scope, receive, send):
    if scope["type"] != "lifespan":
        return
    message = await receive()
    if message["type"] == "lifespan.startup":
        with _lock:
            _startups[0] += 1
            n = _startups[0]
        if n == 2:
            await send({"type": "lifespan.startup.failed", "message": "the second loop has no database (expected by the test)"})
            return
        await send({"type": "lifespan.startup.complete"})
        message = await receive()
    if message["type"] == "lifespan.shutdown":
        print("startup_second_fails_app: shutdown on a loop that started", flush=True)
        await send({"type": "lifespan.shutdown.complete"})
