"""tests/asgi/asgi_app.py, importing gil_ext (tests/asgi/gil_ext.c) in its
lifespan startup: the GIL turns on after the application is imported."""

from asgi_app import app as inner


async def app(scope, receive, send):
    if scope["type"] != "lifespan":
        return await inner(scope, receive, send)

    async def startup_receive():
        message = await receive()
        if message["type"] == "lifespan.startup":
            import gil_ext  # noqa: F401
        return message

    return await inner(scope, startup_receive, send)
