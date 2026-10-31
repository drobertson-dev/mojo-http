"""The Python half of the ASGI bridge (`bridge.mojo`), run by the embedded
interpreter on the main thread. It calls back into Mojo through the
`_mojo_http_asgi` module: `take`, `respond`, `shutdown`, `connections`.

Kept free of backslashes, so the Mojo string literal holds it unchanged.
"""

comptime BRIDGE_SOURCE = """
import asyncio
import importlib
import os
import signal
import sys
import traceback
from urllib.parse import unquote

import _mojo_http_asgi as _m

ASGI = {"version": "3.0", "spec_version": "2.3"}


def load(spec, app_dir):
    sys.argv = sys.argv or ["mojo_http"]
    if app_dir:
        sys.path.insert(0, app_dir)
    if "" not in sys.path:
        sys.path.insert(0, "")
    module_name, _, attrs = spec.partition(":")
    obj = importlib.import_module(module_name)
    for name in (attrs or "app").split("."):
        obj = getattr(obj, name)
    return obj


class Lifespan:
    # ASGI lifespan in uvicorn's 'auto' mode: an application that fails
    # before completing startup doesn't support it, and is served anyway.

    def __init__(self, app, state):
        self.app = app
        self.state = state
        self.events = asyncio.Queue()
        self.started = asyncio.Event()
        self.stopped = asyncio.Event()
        self.failed = None
        self.supported = True
        self.task = None

    async def startup(self):
        self.task = asyncio.get_running_loop().create_task(self.run())
        await self.events.put({"type": "lifespan.startup"})
        await self.started.wait()
        if self.failed is not None:
            raise RuntimeError("lifespan startup failed: " + str(self.failed))

    async def shutdown(self):
        if not self.supported or self.task is None or self.task.done():
            return
        await self.events.put({"type": "lifespan.shutdown"})
        await self.stopped.wait()

    async def run(self):
        scope = {"type": "lifespan", "asgi": ASGI, "state": self.state}
        try:
            await self.app(scope, self.events.get, self.send)
        except BaseException:
            if not self.started.is_set():
                self.supported = False
            else:
                traceback.print_exc()
        finally:
            self.started.set()
            self.stopped.set()

    async def send(self, message):
        kind = message["type"]
        if kind == "lifespan.startup.complete":
            self.started.set()
        elif kind == "lifespan.startup.failed":
            self.failed = message.get("message", "")
            self.started.set()
        elif kind in ("lifespan.shutdown.complete", "lifespan.shutdown.failed"):
            self.stopped.set()


class Bridge:
    def __init__(self, app, bridge, fd, server):
        self.app = app
        self.bridge = bridge
        self.fd = fd
        self.server = server
        self.state = {}
        self.tasks = set()
        self.loop = None
        self.closing = None

    def wake(self):
        try:
            os.read(self.fd, 4096)
        except (BlockingIOError, InterruptedError):
            pass
        for call in _m.take(self.bridge):
            task = self.loop.create_task(self.handle(call))
            self.tasks.add(task)
            task.add_done_callback(self.tasks.discard)

    async def handle(self, call):
        cid, method, raw_path, query, headers, body, version = call
        try:
            path = unquote(raw_path.decode("ascii"))
        except UnicodeDecodeError:
            path = unquote(raw_path.decode("latin-1"))
        scope = {
            "type": "http",
            "asgi": ASGI,
            "http_version": version,
            "method": method,
            "scheme": "http",
            "path": path,
            "raw_path": raw_path,
            "query_string": query,
            "root_path": "",
            "headers": headers,
            "client": None,
            "server": self.server,
            "state": self.state.copy(),
        }
        status = 500
        fields = []
        chunks = []
        started = False
        done = False
        delivered = False

        async def receive():
            nonlocal delivered
            if not delivered:
                delivered = True
                return {"type": "http.request", "body": body, "more_body": False}
            await self.closing
            return {"type": "http.disconnect"}

        async def send(message):
            nonlocal status, fields, started, done
            kind = message["type"]
            if kind == "http.response.start" and not started:
                started = True
                status = int(message["status"])
                fields = [(bytes(n), bytes(v)) for n, v in message.get("headers", [])]
            elif kind == "http.response.body" and started and not done:
                chunks.append(bytes(message.get("body", b"")))
                if not message.get("more_body", False):
                    done = True
                    _m.respond(cid, status, fields, b"".join(chunks))

        try:
            await self.app(scope, receive, send)
        except BaseException:
            traceback.print_exc()
            if not done:
                done = True
                if started:
                    _m.respond(cid, 0, [], b"")
                else:
                    plain = [(b"content-type", b"text/plain; charset=utf-8")]
                    _m.respond(cid, 500, plain, b"Internal Server Error")
            return
        if not done:
            _m.respond(cid, status if started else 500, fields, b"".join(chunks))

    async def main(self, grace_ms):
        self.loop = asyncio.get_running_loop()
        self.closing = self.loop.create_future()
        lifespan = Lifespan(self.app, self.state)
        await lifespan.startup()
        self.loop.add_reader(self.fd, self.wake)
        self.wake()
        stop = asyncio.Event()
        signals = []

        def on_signal(number):
            signals.append(number)
            if len(signals) > 1:
                os._exit(1)
            stop.set()

        for number in (signal.SIGINT, signal.SIGTERM):
            self.loop.add_signal_handler(number, on_signal, number)
        await stop.wait()
        print("mojo_http: signal %d - finishing requests in progress (%d s at most)" % (signals[0], grace_ms // 1000), flush=True)
        _m.shutdown(self.bridge, grace_ms)
        deadline = self.loop.time() + grace_ms / 1000 + 1
        while _m.connections(self.bridge) > 0 and self.loop.time() < deadline:
            await asyncio.sleep(0.02)
        self.loop.remove_reader(self.fd)
        self.closing.set_result(None)
        for task in list(self.tasks):
            task.cancel()
        await lifespan.shutdown()


def serve(app, bridge, fd, host, port, grace_ms):
    try:
        import uvloop
        loop = uvloop.new_event_loop()
    except ImportError:
        loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)
    try:
        loop.run_until_complete(Bridge(app, bridge, fd, (host, port)).main(grace_ms))
    finally:
        loop.close()
        sys.stdout.flush()
        sys.stderr.flush()
"""
