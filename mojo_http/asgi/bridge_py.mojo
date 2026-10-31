"""The Python half of the ASGI bridge (`bridge.mojo`), run by the embedded
interpreter: the main event loop on the main thread (lifespan, signals,
the drain), and any further loops on threads of their own. It calls back
into Mojo through the `_mojo_http_asgi` module: `take`, `respond`,
`shutdown`, `connections`.

Kept free of backslashes, so the Mojo string literal holds it unchanged.
"""

comptime BRIDGE_SOURCE = """
import asyncio
import importlib
import os
import signal
import sys
import threading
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
    # One event loop's side: its queue in Mojo, the pipe that wakes it.

    def __init__(self, app, queue, fd, server, state):
        self.app = app
        self.queue = queue
        self.fd = fd
        self.server = server
        self.state = state
        self.tasks = set()
        self.loop = None
        self.closing = None

    def start(self):
        self.loop = asyncio.get_running_loop()
        self.closing = self.loop.create_future()
        self.loop.add_reader(self.fd, self.wake)
        self.wake()

    def finish(self):
        self.loop.remove_reader(self.fd)
        if not self.closing.done():
            self.closing.set_result(None)
        for task in list(self.tasks):
            task.cancel()

    def wake(self):
        try:
            os.read(self.fd, 4096)
        except (BlockingIOError, InterruptedError):
            pass
        for call in _m.take(self.queue):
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



def new_loop():
    try:
        import uvloop
        return uvloop.new_event_loop()
    except ImportError:
        return asyncio.new_event_loop()


def run_extra(bridge, started, stops):
    # A further event loop, on its own thread (free-threaded CPython).
    loop = new_loop()
    asyncio.set_event_loop(loop)

    async def main():
        bridge.start()
        stop = loop.create_future()
        stops.append((loop, stop))
        started.set()
        await stop
        bridge.finish()

    try:
        loop.run_until_complete(main())
    finally:
        loop.close()


async def run_main(app, handles, server_addr, server, grace_ms):
    state = {}
    lifespan = Lifespan(app, state)
    await lifespan.startup()
    bridges = [Bridge(app, queue, fd, server, state) for queue, fd in handles]
    threads = []
    stops = []
    for bridge in bridges[1:]:
        started = threading.Event()
        thread = threading.Thread(target=run_extra, args=(bridge, started, stops), daemon=True)
        thread.start()
        started.wait()
        threads.append(thread)
    main = bridges[0]
    main.start()
    loop = asyncio.get_running_loop()
    stop = asyncio.Event()
    signals = []

    def on_signal(number):
        signals.append(number)
        if len(signals) > 1:
            os._exit(1)
        stop.set()

    for number in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(number, on_signal, number)
    await stop.wait()
    print("mojo_http: signal %d - finishing requests in progress (%d s at most)" % (signals[0], grace_ms // 1000), flush=True)
    _m.shutdown(server_addr, grace_ms)
    deadline = loop.time() + grace_ms / 1000 + 1
    while _m.connections(server_addr) > 0 and loop.time() < deadline:
        await asyncio.sleep(0.02)
    main.finish()
    for other, done in stops:
        other.call_soon_threadsafe(done.set_result, None)
    for thread in threads:
        thread.join(5)
    await lifespan.shutdown()


def serve(app, handles, server_addr, host, port, grace_ms):
    loop = new_loop()
    asyncio.set_event_loop(loop)
    try:
        loop.run_until_complete(run_main(app, handles, server_addr, (host, port), grace_ms))
    finally:
        loop.close()
        sys.stdout.flush()
        sys.stderr.flush()
"""
