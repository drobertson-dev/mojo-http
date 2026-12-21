"""The Python half of the ASGI bridge (`bridge.mojo`), run by the embedded
interpreter: the main event loop on the main thread (lifespan, signals,
the drain), and any further loops on threads of their own. It calls back
into Mojo through the `_mojo_http_asgi` module: `take`, `respond`,
`stream`, `read`, `ws_accept`, `ws_send`, `ws_close`, `ws_done`,
`shutdown`, `connections`, `drive`, `poll_fd`.

Before the application is imported, `take_launch` takes on the identity
and paths of the interpreter the launcher (python/mojo_http_asgi) ran
from, and `Gil` starts noting which imports turn the GIL on.

Kept free of backslashes, so the Mojo string literal holds it unchanged.
"""

comptime BRIDGE_SOURCE = """
import asyncio
import importlib
import json
import os
import signal
import site
import sys
import sysconfig
import threading
import traceback
import warnings
from urllib.parse import unquote

import _mojo_http_asgi as _m

ASGI = {"version": "3.0", "spec_version": "2.5"}
LIFESPAN_ASGI = {"version": "3.0", "spec_version": "2.0"}
PLAIN = [(b"content-type", b"text/plain; charset=utf-8")]
# A response field the core refuses (Response.header's rule, in Mojo).
BAD_FIELD = "a response field's name must be a token, and its value can't have control bytes but tab: "
OUT_HIGH = 64 * 1024  # bridge.mojo's _OUT_HIGH and _OUT_LOW
OUT_LOW = 16 * 1024


class ClientDisconnected(OSError):
    # send() once the client has gone (ASGI spec 2.4).
    pass


class Stream:
    # A request whose body or response streams, or a WebSocket: what the
    # worker said of it.
    __slots__ = ("pieces", "asked", "in_failed", "unsent", "out_failed", "in_waiter", "out_waiter", "end")

    def __init__(self):
        self.pieces = []  # (bytes, more_body); a WebSocket's messages
        self.end = None  # a WebSocket's (code, reason), once it's over
        self.asked = False
        self.in_failed = 0
        self.unsent = 0
        self.out_failed = False
        self.in_waiter = None
        self.out_waiter = None

    def wake(self, input=True, output=True):
        for waiter in ((self.in_waiter,) if input else ()) + ((self.out_waiter,) if output else ()):
            if waiter is not None and not waiter.done():
                waiter.set_result(None)
LAUNCH_ENV = "MOJO_HTTP_LAUNCH"
GIL_SETTING = os.environ.get("PYTHON_GIL")
GIL_WARNING = "has been enabled to load module '"
gil = None


def take_launch():
    # The launcher (python/mojo_http_asgi) started this program from a Python
    # environment: become that interpreter, as far as the application can
    # tell. Its paths, so the environment's packages import; its executable
    # and prefixes, for subprocesses and tools; the environment variables it
    # set, back as they were.
    raw = os.environ.pop(LAUNCH_ENV, None)
    if not raw:
        return
    launch = json.loads(raw)
    for name, value in launch["environ"].items():
        if value is None:
            os.environ.pop(name, None)
        else:
            os.environ[name] = value
    sys.executable = launch["executable"]
    sys._base_executable = launch["base_executable"]
    sys.prefix = launch["prefix"]
    sys.exec_prefix = launch["exec_prefix"]
    initial = set(sys.path)
    sys.path[:] = launch["path"]
    # Site directories this interpreter didn't start with (a venv's) may
    # have .pth files with lines to run: editable installs' import hooks.
    for directory in launch["site"]:
        if directory not in initial and os.path.isdir(directory):
            site.addsitedir(directory)


class Gil:
    # A free-threaded CPython turns the GIL on when it imports an extension
    # module that doesn't declare it can run without one, and says which in
    # a RuntimeWarning. This notes those modules, passing every warning on,
    # and checks the GIL once the application is imported and once it has
    # started. The application's own warning filters are left alone.

    def __init__(self, require):
        self.require = require
        self.modules = []
        self.reported = False
        self.shown = warnings.showwarning
        warnings.showwarning = self.show

    def show(self, message, category, filename, lineno, file=None, line=None):
        text = str(message)
        if GIL_WARNING in text:
            self.modules.append(text.partition(GIL_WARNING)[2].partition("'")[0])
        self.shown(message, category, filename, lineno, file, line)

    def check(self, when):
        if not getattr(sys, "_is_gil_enabled", lambda: True)():
            return
        if not sysconfig.get_config_var("Py_GIL_DISABLED"):
            if self.require:
                raise RuntimeError("free threading is required, but this CPython (" + sys.version.split()[0]
                                   + ") has a GIL: use a free-threaded build, such as python3.14t")
            return
        if self.modules:
            cause = ("importing " + ", ".join(self.modules) + " turned it on, as "
                     + ("it doesn't" if len(self.modules) == 1 else "they don't")
                     + " declare support for running without the GIL")
        elif GIL_SETTING == "1":
            cause = "PYTHON_GIL=1 turns it on"
        else:
            cause = "an import turned it on, with its RuntimeWarning (which names the module) filtered out"
        message = "the GIL is on (" + when + "): " + cause + ". PYTHON_GIL=0 keeps it off, at your own risk"
        if self.require:
            raise RuntimeError("free threading is required, but " + message)
        if not self.reported:
            self.reported = True
            print("mojo_http: " + message, file=sys.stderr, flush=True)

    def done(self):
        if warnings.showwarning == self.show:
            warnings.showwarning = self.shown


def load(spec, app_dir, require=False):
    global gil
    gil = Gil(require)
    take_launch()
    sys.argv = sys.argv or ["mojo_http"]
    if app_dir:
        sys.path.insert(0, app_dir)
    if "" not in sys.path:
        sys.path.insert(0, "")
    module_name, _, attrs = spec.partition(":")
    obj = importlib.import_module(module_name)
    for name in (attrs or "app").split("."):
        obj = getattr(obj, name)
    gil.check("after importing " + spec)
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
        scope = {"type": "lifespan", "asgi": LIFESPAN_ASGI, "state": self.state}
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
    # One event loop's side: its queue in Mojo, the pipe that wakes it, and
    # its lifespan's state.

    def __init__(self, app, queue, fd, server, options):
        self.app = app
        self.queue = queue
        self.fd = fd
        self.server = server
        self.state = {}
        self.scheme = options["scheme"]
        self.root_path = options["root_path"]
        self.root_raw = self.root_path.encode("utf-8")
        # Peers seen lately (address << 16 | port) and their scope["client"].
        self.clients = {}
        self.tasks = set()
        self.loop = None
        # A request's own waiter, for a receive() after its body; and the
        # requests the server let go of (the client left, a timeout, the
        # stop). Per request, so cancelling one receive touches no other.
        self.waiting = {}
        self.gone = set()
        self.streams = {}
        self.closed = False
        self.after_respond = None

    def respond(self, cid, status, fields, body):
        _m.respond(cid, status, fields, body)
        if self.gone:
            self.gone.discard(cid)
        self.kick()

    def let_go(self, cid):
        # Python let go of request cid some other way than respond() (a
        # WebSocket's end, a streamed response's last piece): its id is
        # the next record's at that address, which hasn't left.
        if self.gone:
            self.gone.discard(cid)

    def kick(self):
        # Inline: the worker runs when this loop drives it, now.
        if self.after_respond is not None:
            self.after_respond()

    def take_calls(self, calls=None):
        if calls is None:
            calls = _m.take(self.queue)
        for call in calls:
            if call.__class__ is int:
                self.disconnect(call)
                continue
            if len(call) == 6:
                self.event(*call)
                continue
            if len(call) == 7:
                self.ws_event(*call)
                continue
            task = self.loop.create_task(self.handle(call))
            self.tasks.add(task)
            task.add_done_callback(self.tasks.discard)

    def disconnect(self, cid):
        # The server let go of request cid before its response: from now
        # on its receive() returns http.disconnect, and send() raises.
        self.gone.add(cid)
        self.wake_receive(cid)
        st = self.streams.get(cid)
        if st is not None:
            st.wake()

    def event(self, cid, piece, more, in_failed, unsent, out_failed):
        # A stream moved: a piece of the body is in, the response drained
        # or failed.
        st = self.streams.get(cid)
        if st is None:
            return
        if piece is not None:
            st.asked = False
            if in_failed:
                st.in_failed = in_failed  # past max_body (413), or a read error
            else:
                st.pieces.append((piece, more))
            st.wake(output=False)
        st.unsent = unsent
        if out_failed:
            st.out_failed = True
            st.wake()
        elif unsent <= OUT_LOW:
            st.wake(input=False)

    def ws_event(self, cid, message, ended, code, reason, unsent, out_failed):
        # A WebSocket moved: a message is in (read ahead), it ended, or its
        # sends drained or failed.
        st = self.streams.get(cid)
        if st is None:
            return
        if message is not None:
            st.pieces.append(message)
            st.wake(output=False)
        if ended:
            st.end = (code, reason)
            st.wake()
        st.unsent = unsent
        if out_failed:
            st.out_failed = True
            st.wake()
        elif unsent <= OUT_LOW:
            st.wake(input=False)

    def wake_receive(self, cid):
        waiter = self.waiting.pop(cid, None)
        if waiter is not None and not waiter.done():
            waiter.set_result(None)

    def start(self):
        self.loop = asyncio.get_running_loop()
        self.loop.add_reader(self.fd, self.wake)
        self.wake()

    def finish(self, reader=True):
        if reader:
            self.loop.remove_reader(self.fd)
        self.closed = True
        for cid in list(self.waiting):
            self.wake_receive(cid)
        for st in list(self.streams.values()):
            st.wake()
        for task in list(self.tasks):
            task.cancel()

    async def finished(self):
        # After finish: the cancelled requests' own cleanup runs to its end
        # before the lifespan shutdown and the loop's close.
        if self.tasks:
            await asyncio.gather(*list(self.tasks), return_exceptions=True)

    def wake(self):
        try:
            os.read(self.fd, 4096)
        except (BlockingIOError, InterruptedError):
            pass
        self.take_calls()

    def client(self, peer):
        # A tuple per peer, made once while it keeps sending requests.
        if len(self.clients) >= 4096:
            self.clients.clear()
        a = peer >> 16
        host = "%d.%d.%d.%d" % (a >> 24, (a >> 16) & 255, (a >> 8) & 255, a & 255)
        client = self.clients[peer] = (host, peer & 65535)
        return client

    async def handle(self, call):
        cid, method, raw_path, query, headers, body, version, peer, proto, streams, subprotocols = call
        # Targets are ASCII (escapes for the rest): decoded once, as UTF-8.
        path = unquote(raw_path.decode("utf-8", "replace"))
        if peer.__class__ is int:
            client = self.clients.get(peer) or (self.client(peer) if peer else None)
        else:
            client = peer  # (host, 0) from a trusted proxy, or an IPv6 (host, port)
        if subprotocols is not None:
            scheme = ("http" if proto == 1 else "https") if proto else self.scheme
            await self.websocket(cid, {
                "type": "websocket",
                "asgi": ASGI,
                "http_version": version,
                "scheme": "wss" if scheme == "https" else "ws",
                "path": self.root_path + path,
                "raw_path": self.root_raw + raw_path,
                "query_string": query,
                "root_path": self.root_path,
                "headers": headers,
                "client": client,
                "server": self.server,
                "subprotocols": subprotocols,
                "state": self.state.copy(),
            })
            return
        scope = {
            "type": "http",
            "asgi": ASGI,
            "http_version": version,
            "method": method,
            "scheme": ("http" if proto == 1 else "https") if proto else self.scheme,
            "path": self.root_path + path,
            "raw_path": self.root_raw + raw_path,
            "query_string": query,
            "root_path": self.root_path,
            "headers": headers,
            "client": client,
            "server": self.server,
            "state": self.state.copy(),
        }
        # A body that streams (large, or of unknown length) comes a piece
        # per receive(); a response streams when its first body message has
        # more_body. Either way the worker's news arrives through `st`.
        # A call's id is its record's address: once the response is done,
        # the record can be freed and the id handed to the next call while
        # this application still runs (FastAPI closes uploads after the
        # response). So what this call leaves behind it removes only if it
        # is still its own: its Stream, its receive waiter.
        st = None
        if streams:
            st = self.streams[cid] = Stream()
        mine = None  # the waiter receive() is waiting on
        status = 500
        fields = []
        started = False
        done = False
        delivered = False
        streamed = False
        input_done = not streams

        def left():
            return cid in self.gone or self.closed or (st is not None and st.out_failed)

        async def receive():
            nonlocal delivered, input_done, done, mine
            if not streams and not delivered:
                delivered = True
                return {"type": "http.request", "body": body, "more_body": False}
            if not input_done:
                # The next piece: asked of the reader once, then waited for
                # (shielded, so a cancelled receive leaves it to the next).
                # Not once the response is complete: Python has let go of the
                # record then, and its id may be freed memory or another
                # request's record (ASGI: http.disconnect from then on).
                while not st.pieces and not st.in_failed and not left() and not done:
                    if not st.asked:
                        st.asked = True
                        _m.read(cid)
                        self.kick()
                    if st.in_waiter is None or st.in_waiter.done():
                        st.in_waiter = self.loop.create_future()
                    await asyncio.shield(st.in_waiter)
                if st.pieces:
                    piece, more = st.pieces.pop(0)
                    input_done = not more
                    return {"type": "http.request", "body": piece, "more_body": more}
                input_done = True
                if st.in_failed == 413 and not started and not done:
                    done = True
                    self.respond(cid, 413, PLAIN, b"Content Too Large")
                return {"type": "http.disconnect"}
            if not done and not left():
                # Until the response is complete, the client leaves or the
                # server stops. Shielded: a cancelled receive (a timeout, or
                # a disconnect listener) leaves the waiter alone.
                waiter = self.waiting.get(cid)
                if waiter is None:
                    waiter = self.waiting[cid] = self.loop.create_future()
                mine = waiter
                await asyncio.shield(waiter)
            return {"type": "http.disconnect"}

        async def send(message):
            nonlocal status, fields, started, done, streamed, st
            if (self.gone or self.closed or st is not None) and left() and not done:
                raise ClientDisconnected("the client is gone")
            kind = message["type"]
            if kind == "http.response.start" and not started and not done:
                # (Done already, with the server's 413: the call is let go.)
                status = int(message["status"])
                fields = [(bytes(n), bytes(v)) for n, v in message.get("headers", [])]
                bad = _m.fields_ok(cid, fields) if fields else -1
                if bad >= 0:
                    raise ValueError(BAD_FIELD + repr(fields[bad][0]))
                started = True
            elif kind == "http.response.body" and started and not done:
                piece = bytes(message.get("body", b""))
                more = message.get("more_body", False)
                if not streamed and not more:
                    # The whole response in one message: the fast path.
                    done = True
                    self.respond(cid, status, fields, piece)
                    if self.waiting:
                        self.wake_receive(cid)
                    if st is not None:
                        st.wake(output=False)  # a receive() waiting for the body
                    return
                if not streamed:
                    streamed = True
                    if st is None:
                        st = self.streams[cid] = Stream()
                    unsent = _m.stream(cid, status, fields, piece, not more)
                else:
                    unsent = _m.stream(cid, 0, None, piece, not more)
                self.kick()
                if not more:
                    done = True
                    self.let_go(cid)
                    if self.waiting:
                        self.wake_receive(cid)
                    st.wake(output=False)  # a receive() waiting for the body
                if unsent < 0:
                    raise ClientDisconnected("the client is gone")
                st.unsent = unsent
                # Past the high-water mark, wait for the worker to write it
                # down (the send buffer is bounded; ASGI's send returns once
                # the data is in it).
                while more and st.unsent > OUT_LOW and unsent > OUT_HIGH and not left():
                    if st.out_waiter is None or st.out_waiter.done():
                        st.out_waiter = self.loop.create_future()
                    await asyncio.shield(st.out_waiter)
                if more and left():
                    raise ClientDisconnected("the client is gone")

        try:
            await self.app(scope, receive, send)
        except BaseException as error:
            # ASGI: an application may let the send exception out, as is or
            # as its own (Starlette's ClientDisconnect): once the client has
            # left, it isn't the server's error to log.
            if not isinstance(error, ClientDisconnected) and not left():
                traceback.print_exc()
            if not done:
                done = True
                # After the start the response is abandoned: a truncated
                # body must not pass for a whole one.
                if started:
                    self.respond(cid, 0, [], b"")
                else:
                    self.respond(cid, 500, PLAIN, b"Internal Server Error")
                if st is not None:
                    st.wake(output=False)
        else:
            if not done:
                done = True
                print("mojo_http: the application returned without completing its response "
                      + "(its last http.response.body must have more_body false)", file=sys.stderr, flush=True)
                if started:
                    self.respond(cid, 0, [], b"")
                else:
                    self.respond(cid, 500, PLAIN, b"Internal Server Error")
        finally:
            if st is not None and self.streams.get(cid) is st:
                self.streams.pop(cid, None)
            if mine is not None and self.waiting.get(cid) is mine:
                self.wake_receive(cid)


    async def websocket(self, cid, scope):
        # A WebSocket request: mojo-http checked the handshake, and frames,
        # answers pings and closes. The application accepts (or closes: a
        # 403), then messages go both ways: one is read ahead of receive()
        # (taking it asks for the next), and send() waits once OUT_HIGH
        # bytes are unsent. The protocol's rules (subprotocols offered,
        # close codes, the message limit) are checked natively; their
        # verdicts become exceptions here.
        st = self.streams[cid] = Stream()
        connected = False
        accepted = False
        closed = False
        released = False

        def left():
            return cid in self.gone or self.closed or st.end is not None or st.out_failed

        async def receive():
            nonlocal connected
            if not connected:
                connected = True
                return {"type": "websocket.connect"}
            while not st.pieces and st.end is None and not released and cid not in self.gone and not self.closed:
                if st.in_waiter is None or st.in_waiter.done():
                    st.in_waiter = self.loop.create_future()
                await asyncio.shield(st.in_waiter)
            if st.pieces:
                message = st.pieces.pop(0)
                if not released:
                    # (Released: the record is no longer this WebSocket's.)
                    _m.read(cid)
                    self.kick()
                if message.__class__ is str:
                    return {"type": "websocket.receive", "text": message}
                return {"type": "websocket.receive", "bytes": message}
            code, reason = st.end if st.end is not None else (1006, "")
            return {"type": "websocket.disconnect", "code": code, "reason": reason}

        async def send(message):
            nonlocal accepted, closed, released
            if released:
                # The application returned, or answered instead of accepting:
                # Python has let go of the record, and its id may be freed
                # memory or another connection's record by now.
                raise ClientDisconnected("the WebSocket is over")
            if cid in self.gone or self.closed:
                raise ClientDisconnected("the client is gone")
            kind = message["type"]
            if closed:
                raise ClientDisconnected("the WebSocket is closed")
            if kind == "websocket.send" and accepted:
                text = message.get("text")
                data = message.get("bytes")
                if (text is None) == (data is None):
                    raise ValueError("websocket.send needs one of text and bytes")
                if text is not None:
                    if text.__class__ is not str:
                        raise TypeError("websocket.send's text must be a str")
                    unsent = _m.ws_send(cid, True, text)
                else:
                    unsent = _m.ws_send(cid, False, bytes(data))
                if unsent == -2:
                    raise ValueError("the WebSocket message is larger than the server's limit")
                if unsent < 0:
                    raise ClientDisconnected("the client is gone")
                self.kick()
                st.unsent = unsent
                while st.unsent > OUT_LOW and unsent > OUT_HIGH and not released and not left():
                    if st.out_waiter is None or st.out_waiter.done():
                        st.out_waiter = self.loop.create_future()
                    await asyncio.shield(st.out_waiter)
                if st.out_failed or released or cid in self.gone:
                    raise ClientDisconnected("the client is gone")
            elif kind == "websocket.accept" and not accepted:
                subprotocol = message.get("subprotocol")
                if subprotocol is not None and subprotocol.__class__ is not str:
                    raise TypeError("websocket.accept's subprotocol must be a str")
                fields = [(bytes(n), bytes(v)) for n, v in message.get("headers", [])]
                why = _m.ws_accept(cid, subprotocol or "", fields)
                if why == 1:
                    raise ValueError("the client didn't offer the subprotocol " + repr(subprotocol))
                if why == 2:
                    raise ValueError("give the subprotocol as websocket.accept's subprotocol, not a header")
                if why == 4:
                    raise ValueError(BAD_FIELD + repr(fields[_m.fields_ok(cid, fields)][0]))
                if why:
                    raise ClientDisconnected("the client is gone")
                accepted = True
                self.kick()
            elif kind == "websocket.close":
                if not accepted:
                    # Before the accept: a 403, and no WebSocket (the spec).
                    closed = released = True
                    self.respond(cid, 403, [], b"")
                    return
                result = _m.ws_close(cid, message.get("code", 1000), message.get("reason") or "")
                if result == -2:
                    raise ValueError("a WebSocket close takes codes 1000-1003, 1007-1014 or 3000-4999, "
                                     + "and a reason of at most 123 bytes")
                closed = True
                if result < 0:
                    raise ClientDisconnected("the client is gone")
                self.kick()
            elif left():
                raise ClientDisconnected("the client is gone")
            else:
                raise RuntimeError("unexpected ASGI message " + repr(kind)
                                   + (" (the WebSocket isn't accepted)" if not accepted else ""))

        try:
            await self.app(scope, receive, send)
        except BaseException as error:
            if not isinstance(error, ClientDisconnected) and not left():
                traceback.print_exc()
            if not released:
                released = True
                if accepted:
                    _m.ws_done(cid, True)  # closed with 1011, unless the application closed
                    self.let_go(cid)
                else:
                    self.respond(cid, 500, PLAIN, b"Internal Server Error")
        else:
            if not released:
                released = True
                if accepted:
                    _m.ws_done(cid, False)  # closed with 1000, unless the application closed
                    self.let_go(cid)
                else:
                    print("mojo_http: the application returned without accepting or closing the WebSocket",
                          file=sys.stderr, flush=True)
                    self.respond(cid, 500, PLAIN, b"Internal Server Error")
        finally:
            if self.streams.get(cid) is st:
                self.streams.pop(cid, None)
            st.wake()  # a task the application left in receive() or send()
            self.kick()


class Driver:
    # Inline mode: mojo-http's worker runs on this thread, driven from the
    # event loop. drive() runs it until nothing is ready, then the loop
    # waits for its poller's fd, for its next timer, or for a response
    # (which made a task ready) to drive it again.

    def __init__(self, bridge, server):
        self.bridge = bridge
        self.server = server
        self.loop = None
        self.timer = None
        self.timer_at = None
        self.scheduled = False
        self.done = None
        self.fd = -1

    def start(self):
        self.loop = asyncio.get_running_loop()
        self.done = self.loop.create_future()
        self.bridge.loop = self.loop
        self.bridge.after_respond = self.soon
        self.fd = _m.poll_fd(self.server)
        self.loop.add_reader(self.fd, self.drive)
        self.drive()

    def soon(self):
        # After a response made a task ready. This turn polls for I/O too:
        # under load, requests that arrived while the responses were being
        # written then join the next batch, instead of waiting a whole
        # batch for the event loop's next look at the poller.
        if not self.scheduled:
            self.scheduled = True
            self.loop.call_soon(self.drive)

    def drive(self):
        self.scheduled = False
        delay, calls = _m.drive(self.server, self.bridge.queue)
        if calls is not None:
            self.bridge.take_calls(calls)
        if delay == -2:
            self.stop()
            if not self.done.done():
                self.done.set_result(None)
            return
        if delay == 0:
            self.soon()
        elif delay > 0:
            at = self.loop.time() + delay / 1e9
            # Keep an earlier timer: a late wake-up only drives once more.
            if self.timer is None or at < self.timer_at:
                if self.timer is not None:
                    self.timer.cancel()
                self.timer_at = at
                self.timer = self.loop.call_at(at, self.timed)

    def timed(self):
        self.timer = None
        self.drive()

    def stop(self):
        if self.fd >= 0:
            self.loop.remove_reader(self.fd)
            self.fd = -1
        if self.timer is not None:
            self.timer.cancel()
            self.timer = None


LOOP = ["auto"]  # serve() sets it: auto (uvloop if installed), asyncio or uvloop


def new_loop():
    if LOOP[0] != "asyncio":
        try:
            import uvloop
            return uvloop.new_event_loop()
        except ImportError:
            if LOOP[0] == "uvloop":
                raise RuntimeError("--loop uvloop: uvloop isn't installed for " + sys.executable)
    return asyncio.new_event_loop()


def run_extra(bridge, started, controls, errors):
    # A further event loop, on its own thread (free-threaded CPython), with
    # its own lifespan: what the startup makes (a connection pool, say) is
    # this loop's, and its requests get this loop's state. It takes requests
    # once every loop has started and the GIL check has passed (admit), and
    # its shutdown runs here too, after its requests' cleanup.
    loop = new_loop()
    asyncio.set_event_loop(loop)

    async def main():
        lifespan = Lifespan(bridge.app, bridge.state)
        try:
            await lifespan.startup()
        except BaseException as error:
            errors.append(error)
            started.set()
            return
        admit = loop.create_future()
        stop = loop.create_future()
        controls.append((loop, admit, stop))
        started.set()
        if await admit:
            bridge.start()
            await stop
            bridge.finish()
            await bridge.finished()
        await lifespan.shutdown()

    try:
        loop.run_until_complete(main())
    finally:
        loop.close()


def admit_extra(controls, serve):
    for other, admit, _ in controls:
        other.call_soon_threadsafe(admit.set_result, serve)


def stop_extra(controls, threads):
    for other, _, stop in controls:
        other.call_soon_threadsafe(stop.set_result, None)
    for thread in threads:
        thread.join(5)


async def run_main(app, handles, server_addr, server, grace_ms, inline, options):
    bridges = [Bridge(app, queue, fd, server, options) for queue, fd in handles]
    main = bridges[0]
    lifespan = Lifespan(app, main.state)
    await lifespan.startup()
    threads = []
    controls = []
    errors = []
    for bridge in bridges[1:]:
        started = threading.Event()
        thread = threading.Thread(target=run_extra, args=(bridge, started, controls, errors), daemon=True)
        thread.start()
        await asyncio.to_thread(started.wait)  # lint: ok (Python, not Mojo)
        threads.append(thread)
        if errors:
            break
    try:
        if errors:
            raise errors[0]
        gil.check("after the application's startup")
    except BaseException:
        admit_extra(controls, False)
        for thread in threads:
            thread.join(5)
        await lifespan.shutdown()
        raise
    gil.done()
    admit_extra(controls, True)
    driver = None
    if inline:
        driver = Driver(main, server_addr)
        driver.start()
    else:
        main.start()
    _m.ready()  # started: a supervised process that exits now is replaced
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
    if driver is not None:
        # The worker finishes once its connections have; drive() says so.
        try:
            await asyncio.wait_for(asyncio.shield(driver.done), deadline - loop.time())
        except asyncio.TimeoutError:
            pass
        driver.stop()
        main.finish(reader=False)
    else:
        while _m.connections(server_addr) > 0 and loop.time() < deadline:
            await asyncio.sleep(0.02)
        main.finish()
    await main.finished()
    stop_extra(controls, threads)
    await lifespan.shutdown()


def serve(app, handles, server_addr, host, port, grace_ms, inline, options):
    LOOP[0] = options["loop"]
    loop = new_loop()
    print("mojo_http: event loop " + type(loop).__module__.split(".")[0] + "." + type(loop).__name__, flush=True)
    asyncio.set_event_loop(loop)
    try:
        # A Unix-domain socket's server is (path, None), as uvicorn's.
        server = (host[5:], None) if host.startswith("unix:") else (host, port)
        loop.run_until_complete(run_main(app, handles, server_addr, server, grace_ms, inline, options))
    finally:
        loop.close()
        sys.stdout.flush()
        sys.stderr.flush()
"""
