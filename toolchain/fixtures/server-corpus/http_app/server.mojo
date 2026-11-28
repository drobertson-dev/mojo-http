"""Worker-local application ownership and controller-side server lifetime.

Only POD addresses cross the pthread boundary. App copies are made serially on
the starting thread and moved once into their destination worker. The parent
owns immutable arguments and reports until every worker has joined.
"""
from std.collections import List, Optional
from std.memory import OwnedPointer
from std.time import perf_counter_ns, sleep
from platform.signals import StopSignals
from runtime.executor import Executor, TaskContext, TaskJob, TaskHandle
from runtime.outcome import TaskOutcome
from runtime.workers import WorkerContext, WorkerGroup
from net.shared_listener import SharedListener, WorkerListener
from http.server import (
    Service,
    ServiceConfig,
    ServiceReport,
    Http1Factory,
    ConnectionFactory,
)
from http.h2.server import H2Factory
from .core import App, Handler, FnApp, Options
from .adapter import Local, http1, http2, rejected, H2AppJob


struct ServerConfig(ImplicitlyCopyable, TrivialRegisterPassable):
    var max_body: Int
    var request_timeout_ms: Int
    var body_idle_timeout_ms: Int
    var body_deadline_ms: Int
    var write_timeout_ms: Int
    var idle_timeout_ms: Int
    var max_connections: Int
    var ws_max_message: Int
    var ws_message_timeout_ms: Int
    var http2: Bool
    var http3: Bool
    var cleanup_timeout_ms: Int

    def __init__(
        out self,
        max_body: Int = 1_048_576,
        request_timeout_ms: Int = 5000,
        body_idle_timeout_ms: Int = 30000,
        body_deadline_ms: Int = 0,
        write_timeout_ms: Int = 30000,
        idle_timeout_ms: Int = 5000,
        max_connections: Int = 256,
        http2: Bool = False,
        ws_max_message: Int = 1_048_576,
        ws_message_timeout_ms: Int = 30000,
        cleanup_timeout_ms: Int = 10000,
        http3: Bool = False,
    ):
        self.max_body = max_body
        self.request_timeout_ms = request_timeout_ms
        self.body_idle_timeout_ms = body_idle_timeout_ms
        self.body_deadline_ms = body_deadline_ms
        self.write_timeout_ms = write_timeout_ms
        self.idle_timeout_ms = idle_timeout_ms
        self.max_connections = max_connections
        self.http2 = http2
        self.http3 = http3
        self.ws_max_message = ws_max_message
        self.ws_message_timeout_ms = ws_message_timeout_ms
        self.cleanup_timeout_ms = cleanup_timeout_ms

    @staticmethod
    def default() -> Self:
        return Self()

    def options(self) -> Options:
        return Options(
            self.max_body,
            self.body_idle_timeout_ms * 1_000_000,
            self.body_deadline_ms * 1_000_000,
            self.request_timeout_ms * 1_000_000,
            self.ws_max_message,
            self.ws_message_timeout_ms * 1_000_000,
            self.cleanup_timeout_ms,
        )

    def validate(self) raises:
        if (
            self.ws_max_message < 1
            or self.ws_max_message > 64 * 1024 * 1024
            or self.max_body < 0
            or self.max_body > 64 * 1024 * 1024
            or self.max_connections < 1
            or self.max_connections > 65536
        ):
            raise Error("invalid application body or connection limit")
        if (
            self.ws_message_timeout_ms < 1
            or self.request_timeout_ms < 1
            or self.body_idle_timeout_ms < 1
            or self.body_deadline_ms < 0
            or self.write_timeout_ms < 1
            or self.idle_timeout_ms < 1
            or self.cleanup_timeout_ms < 0
        ):
            raise Error("invalid application timeout")
        if (
            max(
                self.ws_message_timeout_ms,
                self.request_timeout_ms,
                self.body_idle_timeout_ms,
                self.body_deadline_ms,
                self.write_timeout_ms,
                self.idle_timeout_ms,
                self.cleanup_timeout_ms,
            )
            > 3_600_000
        ):
            raise Error("application timeouts must be at most one hour")


struct Arguments[A: App]:
    var original: Self.A
    var apps: List[Optional[Self.A]]
    var fd: Int
    var config: ServerConfig
    var reports: List[ServiceReport]

    def __init__(
        out self, var app: Self.A, fd: Int, workers: Int, config: ServerConfig
    ):
        self.apps = List[Optional[Self.A]](capacity=workers)
        for _ in range(workers):
            self.apps.append(Optional(app.copy()))
        self.original = app^
        self.fd = fd
        self.config = config
        self.reports = List[ServiceReport](length=workers, fill=ServiceReport())


struct AppJob[A: App, Factory: ConnectionFactory](TaskJob):
    comptime Result = Int
    var local: OwnedPointer[Local[Self.A]]
    var service: Service[http1[Self.A], Self.Factory]

    def __init__(
        out self,
        var app: Self.A,
        worker: WorkerContext,
        listener: WorkerListener[Int],
        config: ServiceConfig,
        options: Options,
        factory: Self.Factory,
    ):
        app.start(worker.id())
        self.local = OwnedPointer(Local(app^, options))
        self.service = Service[http1[Self.A], Self.Factory](
            worker, listener, config, factory
        )
        self.service.storage[].application = Int(self.local.ptr())
        self.service.storage[].on_rejected = rejected[Self.A]

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var result = __await self.service.run(context)
        self.local[].app.stop()
        self.local[].controls.close()
        return result^


def service_config[
    A: App
](
    args: Pointer[Arguments[A], MutUntrackedOrigin], options: ServerConfig
) -> ServiceConfig:
    return ServiceConfig(
        Int(Pointer(to=args[].fd)),
        Int(args[].reports.unsafe_ptr()),
        False,
        options.max_connections,
        False,
        0x7FFFFFFFFFFFFFFF,
        0x7FFFFFFFFFFFFFFF,
        options.request_timeout_ms * 1_000_000,
        options.body_idle_timeout_ms * 1_000_000,
        options.write_timeout_ms * 1_000_000,
        options.idle_timeout_ms * 1_000_000,
    )


def worker_entry[
    A: App
](
    worker: WorkerContext, executor: Executor[Int], address: Int
) raises -> TaskHandle[Int]:
    var args = Pointer[Arguments[A], MutUntrackedOrigin](
        unsafe_from_address=address
    )
    var options = args[].config
    var config = service_config(args, options)
    executor.worker[].io.value().use_persistent_filters()
    var listener = WorkerListener[Int].attach(executor, args[].fd)
    executor.worker[].io.value().metrics_enabled = False
    var app = args[].apps[worker.id()].take()
    if options.http2:
        return executor.spawn(
            AppJob[A, H2Factory[http2[A], H2AppJob[A]]](
                app^,
                worker,
                listener,
                config,
                options.options(),
                H2Factory[http2[A], H2AppJob[A]](options.max_body + 1),
            )
        )
    return executor.spawn(
        AppJob[A, Http1Factory](
            app^, worker, listener, config, options.options(), Http1Factory()
        )
    )


def free_arguments[A: App](address: Int):
    _ = OwnedPointer[Arguments[A]](
        unsafe_from_raw_pointer=Pointer[Arguments[A], MutUntrackedOrigin](
            unsafe_from_address=address
        )
    )


def ipv4(host: StringSpan) raises -> UInt32:
    var parts = String(host).split(".")
    if len(parts) != 4:
        raise Error("host must be an IPv4 address")
    var result = UInt32(0)
    for part in parts:
        if part.byte_length() == 0 or part.byte_length() > 3:
            raise Error("invalid IPv4 host")
        var n = 0
        for b in part.as_bytes():
            if b < 48 or b > 57:
                raise Error("invalid IPv4 host")
            n = n * 10 + Int(b) - 48
        if n > 255:
            raise Error("invalid IPv4 host")
        result = (result << 8) | UInt32(n)
    return result


struct HttpServer(Movable):
    var _listener: SharedListener
    var _group: WorkerGroup
    var _args: Int
    var _free: def(Int) thin -> None
    var _port: Int

    def __init__(
        out self,
        var listener: SharedListener,
        var group: WorkerGroup,
        args: Int,
        free: def(Int) thin -> None,
    ):
        self._port = listener.local_port()
        self._listener = listener^
        self._group = group^
        self._args = args
        self._free = free

    @staticmethod
    def start[
        A: App
    ](
        var app: A,
        host: StringSpan,
        port: Int,
        workers: Int = 1,
        config: ServerConfig = ServerConfig(),
    ) raises -> Self:
        config.validate()
        if config.http3:
            raise Error("HTTP/3 requires start_tls or InlineTlsServer")
        if workers < 1 or workers > 64:
            raise Error("workers must be in 1..64")
        var listener = SharedListener(port, 1024, ipv4(host))
        var args = OwnedPointer(
            Arguments(app^, listener.borrowed_fd(), workers, config)
        )
        var group = WorkerGroup.start[worker_entry[A]](workers, Int(args.ptr()))
        var address = Int(args^.unsafe_take_allocation().unsafe_leak())
        return Self(listener^, group^, address, free_arguments[A])

    @staticmethod
    def start(
        handler: Handler,
        host: StringSpan,
        port: Int,
        workers: Int = 1,
        config: ServerConfig = ServerConfig(),
    ) raises -> Self:
        return Self.start(FnApp(handler), host, port, workers, config)

    def port(self) -> Int:
        return self._port

    def shutdown(mut self, grace_ms: Int = 10000):
        var now = perf_counter_ns()
        var delay = min(
            max(0, grace_ms), (0x7FFFFFFFFFFFFFFF - now) // 1_000_000
        )
        self._group.drain(now + delay * 1_000_000)
        self._group.wait_admission_closed()
        _ = self._listener.close()

    def stop(mut self):
        self._group.stop()
        self._group.wait_admission_closed()
        _ = self._listener.close()

    def join(mut self) -> Int:
        return self._group.join()

    def _wait_for_stop(mut self, signals: StopSignals, grace_ms: Int) -> Int:
        while not signals.requested() and not self._group.has_closed_worker():
            sleep(0.01)
        if signals.requested():
            self.shutdown(grace_ms)
        else:
            self.stop()
        return self.join()

    def wait_for_stop(mut self, grace_ms: Int = 10000) raises -> Int:
        """Own SIGINT/SIGTERM on this controller until drain and join finish.

        The first signal drains; a second forces process exit. Installation is
        process-wide and must not overlap another signal controller. start()
        and join() alone leave the embedding application's dispositions alone.
        """
        var signals = StopSignals()
        var result = self._wait_for_stop(signals, grace_ms)
        _ = signals^
        return result

    def __deinit__(deinit self):
        self._group.stop()
        _ = self._group.join()
        _ = self._listener.close()
        self._free(self._args)


def serve[
    A: App
](
    var app: A,
    host: StringSpan,
    port: Int,
    workers: Int = 1,
    config: ServerConfig = ServerConfig(),
) raises:
    var signals = StopSignals()
    var server = HttpServer.start(app^, host, port, workers, config)
    print("http_app listening on", host, "port", server.port(), flush=True)
    var failed = server._wait_for_stop(signals, 10000)
    _ = signals^
    if failed:
        raise Error("application worker failed")


def serve(
    handler: Handler,
    host: StringSpan,
    port: Int,
    workers: Int = 1,
    config: ServerConfig = ServerConfig(),
) raises:
    serve(FnApp(handler), host, port, workers, config)
