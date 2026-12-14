"""A raw ASGI application for tests/asgi/asgi_check.py: each path exercises
one part of the bridge (mojo_http/asgi). Bodies are read to their last
message, so a server may deliver them in any number of pieces."""

import asyncio
import hashlib
import json
import os
import sys
import threading

# What requests saw of receive() after their body, by the name they gave.
received = {}
# The send() of each WebSocket that came to /ws/kept, kept past its handler's
# return (as a broadcaster keeps its connections), for /send-kept.
kept = []
# Lifespan startups, one per event loop (several on a free-threaded CPython).
startups = []
_lock = threading.Lock()


async def read_body(receive):
    """The request body, from as many http.request messages as it takes."""
    chunks = []
    while True:
        message = await receive()
        if message["type"] != "http.request":
            return b"".join(chunks)
        chunks.append(message.get("body", b""))
        if not message.get("more_body", False):
            return b"".join(chunks)


async def websocket(scope, receive, send):
    """WebSocket routes: what each did is in `received` under its name (the
    last part of the path), for /seen/NAME."""
    path = scope["path"][len(scope["root_path"]):]
    name = path.rsplit("/", 1)[1]
    params = query(scope)
    assert (await receive())["type"] == "websocket.connect"
    if path.startswith("/ws/echo"):
        # Echoes messages until the client closes; records how it ended.
        await send({"type": "websocket.accept", "subprotocol": params.get("protocol")})
        while True:
            try:
                message = await receive()
            except Exception as error:
                received[name] = type(error).__name__
                raise
            if message["type"] == "websocket.disconnect":
                received[name] = [message["code"], message.get("reason", "")]
                return
            if message.get("text") is not None:
                await send({"type": "websocket.send", "text": message["text"]})
            else:
                await send({"type": "websocket.send", "bytes": message["bytes"]})
    elif path.startswith("/ws/scope"):
        await send({"type": "websocket.accept"})
        seen = {k: scope[k] for k in ("type", "http_version", "scheme", "path", "root_path", "subprotocols")}
        seen.update(raw_path=scope["raw_path"].decode("latin-1"), query_string=scope["query_string"].decode("latin-1"),
                    asgi=scope["asgi"], client=scope["client"], state=scope["state"].get("started"),
                    headers=[[n.decode("latin-1"), v.decode("latin-1")] for n, v in scope["headers"]],
                    extensions=scope.get("extensions"))
        await send({"type": "websocket.send", "text": json.dumps(seen)})
        await send({"type": "websocket.close"})
    elif path.startswith("/ws/deny"):
        await send({"type": "websocket.close"})
    elif path.startswith("/ws/fail-before"):
        raise RuntimeError("before the accept (expected by the test)")
    elif path.startswith("/ws/return-before"):
        return
    elif path.startswith("/ws/fail-after"):
        await send({"type": "websocket.accept"})
        raise RuntimeError("after the accept (expected by the test)")
    elif path.startswith("/ws/raise-at-disconnect"):
        # Accepted, and fails once the client has gone.
        await send({"type": "websocket.accept"})
        while (await receive())["type"] != "websocket.disconnect":
            pass
        received[name] = "raised"
        raise RuntimeError("at the disconnect (expected by the test)")
    elif path.startswith("/ws/return-after"):
        await send({"type": "websocket.accept"})
    elif path.startswith("/ws/headers"):
        await send({"type": "websocket.accept", "headers": [(b"x-ws", b"yes"), (b"set-cookie", b"a=1")]})
        await send({"type": "websocket.close"})
    elif path.startswith("/ws/close"):
        # The application closes, then hears the client's close.
        await send({"type": "websocket.accept"})
        await send({"type": "websocket.send", "text": "bye"})
        await send({"type": "websocket.close", "code": 4001, "reason": "done here"})
        try:
            message = await receive()
        except Exception as error:
            received[name] = type(error).__name__
            raise
        received[name] = [message["type"], message.get("code")]
    elif path.startswith("/ws/errors"):
        # Each misuse raises; then the WebSocket still works.
        outcomes = []
        for message in ({"type": "websocket.accept", "subprotocol": "nope"},
                        {"type": "websocket.accept", "headers": [(b"sec-websocket-protocol", b"x")]}):
            try:
                await send(message)
                outcomes.append("sent")
            except ValueError:
                outcomes.append("ValueError")
        await send({"type": "websocket.accept"})
        for message in ({"type": "websocket.send", "bytes": b"x" * (16 * 1024 * 1024 + 1)},
                        {"type": "websocket.send"},
                        {"type": "websocket.close", "code": 1005},
                        {"type": "websocket.close", "reason": "x" * 124}):
            try:
                await send(message)
                outcomes.append("sent")
            except ValueError:
                outcomes.append("ValueError")
        await send({"type": "websocket.send", "text": json.dumps(outcomes)})
        await send({"type": "websocket.close"})
    elif path.startswith("/ws/after-close"):
        # Sends once the client has gone raise OSError (spec 2.4).
        await send({"type": "websocket.accept"})
        try:
            message = await receive()
        except Exception as error:
            received[name] = type(error).__name__
            raise
        try:
            await send({"type": "websocket.send", "text": "late"})
            received[name] = "sent"
        except OSError as error:
            received[name] = [message["type"], type(error).__name__]
    elif path.startswith("/ws/kept"):
        # Keeps its send() and returns once the client has gone.
        await send({"type": "websocket.accept"})
        kept.append(send)
        while (await receive())["type"] != "websocket.disconnect":
            pass
        received[name] = "returned"
    elif path.startswith("/ws/push"):
        # As many 64 KiB messages as it can, to a client that may not read.
        await send({"type": "websocket.accept"})
        piece = b"p" * 65536
        received[name] = 0
        try:
            for _ in range(int(params.get("n", "1000"))):
                await send({"type": "websocket.send", "bytes": piece})
                received[name] += 1
            await send({"type": "websocket.close"})
        except OSError:
            received[name + ".end"] = "OSError"
    else:
        await send({"type": "websocket.close", "code": 4404})


async def app(scope, receive, send):
    if scope["type"] == "lifespan":
        while True:
            message = await receive()
            if message["type"] == "lifespan.startup":
                scope["state"]["started"] = "yes"
                # Each event loop runs its own lifespan, so this is the
                # loop its requests run on.
                scope["state"]["loop"] = id(asyncio.get_running_loop())
                scope["state"]["lifespan_spec"] = scope["asgi"].get("spec_version")
                with _lock:
                    startups.append(id(asyncio.get_running_loop()))
                await send({"type": "lifespan.startup.complete"})
            elif message["type"] == "lifespan.shutdown":
                await send({"type": "lifespan.shutdown.complete"})
                return
    if scope["type"] == "websocket":
        return await websocket(scope, receive, send)
    # Routed on the path under the root path, as Starlette does.
    path = scope["path"][len(scope["root_path"]):]
    if path.startswith("/scope") or path.startswith("/target/") or (b"x-scope", b"1") in scope["headers"]:
        body = await read_body(receive)
        seen = {
            "method": scope["method"],
            "path": scope["path"],
            "raw_path": scope["raw_path"].decode("latin-1"),
            "query_string": scope["query_string"].decode("latin-1"),
            "http_version": scope["http_version"],
            "scheme": scope["scheme"],
            "root_path": scope["root_path"],
            "client": scope["client"],
            "server": scope.get("server"),
            "headers": [[n.decode("latin-1"), v.decode("latin-1")] for n, v in scope["headers"]],
            "body_length": len(body),
            "state": scope["state"].get("started"),
            "state_loop_ok": scope["state"].get("loop") == id(asyncio.get_running_loop()),
            "loop": id(asyncio.get_running_loop()),
            "loop_type": type(asyncio.get_running_loop()).__module__.split(".")[0],
            "lifespan_spec": scope["state"].get("lifespan_spec"),
            "asgi": scope["asgi"]["version"],
            "spec_version": scope["asgi"].get("spec_version"),
        }
        await send_json(send, seen)
    elif path == "/echo":
        body = await read_body(receive)
        await send({"type": "http.response.start", "status": 200, "headers": [(b"content-type", b"application/octet-stream")]})
        await send({"type": "http.response.body", "body": body})
    elif path == "/lifespans":
        with _lock:
            loops = list(startups)
        await send_json(send, {"startups": len(loops), "loops": len(set(loops))})
    elif path == "/chunks":
        await send({"type": "http.response.start", "status": 201, "headers": [(b"x-parts", b"3")]})
        for part in (b"one,", b"two,", b"three"):
            await send({"type": "http.response.body", "body": part, "more_body": part != b"three"})
    elif path == "/hv":
        # X-V's bytes as the scope has them (header-values.json).
        value = dict(scope["headers"]).get(b"x-v")
        await send_json(send, {"bytes": None if value is None else value.hex()})
    elif path == "/rv":
        # A response field X-V with the query's hex as its value: sent, or
        # refused with ValueError (a 500).
        value = bytes.fromhex(scope["query_string"].decode())
        await send({"type": "http.response.start", "status": 200, "headers": [(b"x-v", value)]})
        await send({"type": "http.response.body", "body": b"rv"})
    elif path == "/pid":
        await send_json(send, {"pid": os.getpid()})
    elif path == "/field":
        # One response field as given: obs-text is sent as is; one the
        # server refuses makes send() raise ValueError (recorded).
        fields = {"latin1": (b"x-v", b"caf\xe9"), "ctl": (b"x-v", b"a\x01b"), "del": (b"x-v", b"a\x7fb"),
                  "crlf": (b"x-v", b"a\r\nx-evil: 1"), "name": (b"x v", b"1")}
        kind = query(scope).get("kind", "latin1")
        received["field." + kind] = None
        try:
            await send({"type": "http.response.start", "status": 200, "headers": [fields[kind]]})
        except ValueError:
            received["field." + kind] = "ValueError"
            raise
        await send({"type": "http.response.body", "body": b"sent"})
    elif path == "/server-fields":
        await send({"type": "http.response.start", "status": 200, "headers": [
            (b"content-length", b"6"),  # checked against the body, sent once
            (b"transfer-encoding", b"chunked"),
            (b"connection", b"close"),
            (b"x-kept", b"kept"),
            (b"set-cookie", b"a=1"),
            (b"set-cookie", b"b=2"),
        ]})
        await send({"type": "http.response.body", "body": b"fields"})
    elif path == "/fail-before":
        raise RuntimeError("before the response (expected by the test)")
    elif path == "/fail-after":
        await send({"type": "http.response.start", "status": 200, "headers": []})
        raise RuntimeError("after the response started (expected by the test)")
    elif path == "/receive-timeout":
        # A receive() after the body, given up after a moment.
        await read_body(receive)
        try:
            message = await asyncio.wait_for(receive(), 0.05)
            outcome = "returned " + message["type"]
        except asyncio.TimeoutError:
            outcome = "timed out"
        except asyncio.CancelledError:
            outcome = "cancelled"
        await send_json(send, {"outcome": outcome})
    elif path == "/receive-cancelled":
        # As Starlette's StreamingResponse does with its disconnect listener.
        await read_body(receive)
        listener = asyncio.ensure_future(receive())
        await asyncio.sleep(0)
        listener.cancel()
        await send_json(send, {"outcome": "listener cancelled"})
    elif path.startswith("/after-response/"):
        # receive() once the response is complete: http.disconnect at once.
        await read_body(receive)
        await send({"type": "http.response.start", "status": 200, "headers": []})
        await send({"type": "http.response.body", "body": b"ok"})
        try:
            message = await asyncio.wait_for(receive(), 2)
            received[path.rsplit("/", 1)[1]] = message["type"]
        except asyncio.TimeoutError:
            received[path.rsplit("/", 1)[1]] = "timed out"
    elif path.startswith("/hold/"):
        # Waits in receive() until the client leaves. "NAME.entered" says
        # it got there, so a checker never closes before the handler runs.
        await read_body(receive)
        received[path.rsplit("/", 1)[1] + ".entered"] = True
        try:
            message = await asyncio.wait_for(receive(), 2)
            received[path.rsplit("/", 1)[1]] = message["type"]
        except asyncio.TimeoutError:
            received[path.rsplit("/", 1)[1]] = "timed out"
        await send_json(send, {"outcome": received[path.rsplit("/", 1)[1]]})
    elif path.startswith("/delay/"):
        # Answers NAME after ?ms=N milliseconds (pipelining cases).
        await read_body(receive)
        name = path.rsplit("/", 1)[1]
        received[name + ".entered"] = True
        ms = int(dict(p.split("=", 1) for p in scope["query_string"].decode().split("&") if "=" in p).get("ms", "0"))
        await asyncio.sleep(ms / 1000)
        await send({"type": "http.response.start", "status": 200, "headers": [(b"content-type", b"text/plain")]})
        await send({"type": "http.response.body", "body": name.encode()})
    elif path == "/stream-out":
        # N pieces of SIZE bytes, DELAY ms apart, then the end.
        q = query(scope)
        n, size, delay = int(q.get("n", "3")), int(q.get("size", "10")), int(q.get("delay_ms", "0"))
        await read_body(receive)
        await send({"type": "http.response.start", "status": 200, "headers": [(b"content-type", b"text/plain")]})
        for i in range(n):
            await send({"type": "http.response.body", "body": bytes([97 + i % 26]) * size, "more_body": True})
            if delay:
                await asyncio.sleep(delay / 1000)
        await send({"type": "http.response.body", "body": b""})
    elif path == "/stream-in":
        # The body as the application gets it: its messages and bytes.
        messages, total, digest = 0, 0, hashlib.sha256()
        while True:
            message = await receive()
            if message["type"] != "http.request":
                break
            messages += 1
            total += len(message.get("body", b""))
            digest.update(message.get("body", b""))
            if not message.get("more_body", False):
                break
        await send_json(send, {"messages": messages, "bytes": total, "sha256": digest.hexdigest()})
    elif path == "/stream-echo":
        # The body back, a piece for each piece, as it comes.
        await send({"type": "http.response.start", "status": 200, "headers": [(b"content-type", b"application/octet-stream")]})
        while True:
            message = await receive()
            if message["type"] != "http.request":
                break
            more = message.get("more_body", False)
            await send({"type": "http.response.body", "body": message.get("body", b""), "more_body": more})
            if not more:
                break
    elif path == "/after":
        # Reads its (streamed) body and goes on after its response, as
        # FastAPI does closing its uploads: the next call can get this
        # one's id meanwhile.
        await read_body(receive)
        await send({"type": "http.response.start", "status": 200, "headers": []})
        await send({"type": "http.response.body", "body": b"answered"})
        await asyncio.sleep(0.05)
    elif path == "/early":
        # Answers after the first piece of the body, the rest unread.
        message = await receive()
        received["early"] = len(message.get("body", b""))
        await send_json(send, {"read": received["early"], "more_body": message.get("more_body", False)})
    elif path.startswith("/early-then-receive/"):
        # Answers with its (streamed) body unread and calls receive() once
        # the server is done with the request: http.disconnect.
        await send({"type": "http.response.start", "status": 200, "headers": []})
        await send({"type": "http.response.body", "body": b"answered"})
        await asyncio.sleep(0.05)
        try:
            message = await asyncio.wait_for(receive(), 2)
            received[path.rsplit("/", 1)[1]] = message["type"]
        except asyncio.TimeoutError:
            received[path.rsplit("/", 1)[1]] = "timed out"
    elif path == "/send-kept":
        # A message through each send() /ws/kept kept: what each call did.
        # And how often the server's native half was asked to send
        # meanwhile (the bridge looks `ws_send` up in its module at each
        # call): a WebSocket that is over has no record there to ask, and
        # whether asking shows depends on what that memory has become.
        outcomes = []
        native = sys.modules.get("_mojo_http_asgi")
        asked = []
        ws_send = getattr(native, "ws_send", None)
        if ws_send is not None:
            native.ws_send = lambda *args: asked.append(args[0]) or ws_send(*args)
        try:
            for stale in kept:
                try:
                    await stale({"type": "websocket.send", "text": "for the one who left"})
                    outcomes.append("sent")
                except OSError:
                    outcomes.append("OSError")
        finally:
            if ws_send is not None:
                native.ws_send = ws_send
        del kept[:]
        await send_json(send, {"outcomes": outcomes, "native_sends": len(asked) if ws_send is not None else None})
    elif path == "/flood":
        # 1 MiB pieces as fast as send() lets them go; how many went, and
        # whether send() raised once the client left.
        received["flood"] = 0
        received["flood.end"] = None
        await send({"type": "http.response.start", "status": 200, "headers": [(b"content-type", b"application/octet-stream")]})
        piece = b"f" * (1024 * 1024)
        try:
            for _ in range(int(query(scope).get("mib", "1000"))):
                await send({"type": "http.response.body", "body": piece, "more_body": True})
                received["flood"] += 1
            await send({"type": "http.response.body", "body": b""})
            received["flood.end"] = "complete"
        except OSError as error:
            received["flood.end"] = type(error).__name__
            raise
    elif path == "/bridge-gone":
        # mojo-http's bridge keeps the id of a request the server let go of
        # until Python has let go of it too (`Bridge.gone`, a set for each
        # event loop). Nothing names a Bridge, so they are found through
        # the collector, by the class's name: `bridges` is how many there
        # were (`native` False: another server, which has none), `gone`
        # the ids they hold between them.
        import gc
        bridges = [o for o in gc.get_objects()
                   if type(o).__name__ == "Bridge" and isinstance(getattr(o, "gone", None), set)]
        await send_json(send, {"native": "_mojo_http_asgi" in sys.modules, "bridges": len(bridges),
                               "gone": sum(len(b.gone) for b in bridges)})
    elif path.startswith("/seen/"):
        await send_json(send, {"seen": received.get(path.rsplit("/", 1)[1])})
    elif path == "/sized":
        # 123 bytes for GET; for HEAD the same Content-Length and no body.
        body = b"x" * 123
        await send({"type": "http.response.start", "status": 200, "headers": [(b"content-length", b"123")]})
        await send({"type": "http.response.body", "body": b"" if scope["method"] == "HEAD" else body})
    elif path == "/wrong-length":
        await send({"type": "http.response.start", "status": 200, "headers": [(b"content-length", b"5")]})
        await send({"type": "http.response.body", "body": b"abc"})
    elif path == "/unfinished":
        # Returns before the body's end (more_body never false).
        await send({"type": "http.response.start", "status": 200, "headers": []})
        await send({"type": "http.response.body", "body": b"prefix", "more_body": True})
    elif path == "/no-body":
        await send({"type": "http.response.start", "status": 204, "headers": []})
        await send({"type": "http.response.body", "body": b""})
    elif path == "/interpreter":
        # What the application sees of its interpreter (tests/asgi/launch_check.py).
        import importlib.util
        await send_json(send, {
            "executable": sys.executable,
            "prefix": sys.prefix,
            "base_prefix": sys.base_prefix,
            "path": sys.path,
            "gil": getattr(sys, "_is_gil_enabled", lambda: True)(),
            "environ": {name: os.environ.get(name) for name in ("MOJO_PYTHON_LIBRARY", "MOJO_HTTP_LAUNCH", "PYTHONHOME", "PYTHON_GIL")},
            "launcher_importable": importlib.util.find_spec("mojo_http_asgi") is not None,
        })
    else:
        await send_json(send, {"detail": "Not Found"}, 404)


def query(scope):
    return dict(p.split("=", 1) for p in scope["query_string"].decode().split("&") if "=" in p)


async def send_json(send, value, status=200):
    body = json.dumps(value).encode()
    await send({"type": "http.response.start", "status": status, "headers": [(b"content-type", b"application/json")]})
    await send({"type": "http.response.body", "body": body})
