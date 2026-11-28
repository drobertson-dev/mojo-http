"""HTTP/2 prior-knowledge adapter for the shared connection service."""
from runtime.executor import Executor, TaskContext
from runtime.executor import TaskHandle
from runtime.workers import WorkerContext
from net.shared_listener import WorkerListener
from net.tcp import TcpStream
from net.stream import ByteStream
from http.connection import Handler as Http1Handler, WorkerState, Settings
from http.server import Service, ServiceConfig, ConnectionFactory
from .stream import Handler
from .driver import Connection, StreamJob, HandlerJob
from .codec import STREAM_WINDOW


struct H2Factory[handler: Handler, J: StreamJob = HandlerJob[handler]](
    ConnectionFactory
):
    var initial_window: Int

    def __init__(out self, initial_window: Int = STREAM_WINDOW):
        self.initial_window = initial_window

    def spawn[
        http1: Http1Handler
    ](
        self,
        socket: TcpStream[Int],
        worker: Pointer[WorkerState, MutUntrackedOrigin],
        settings: Settings,
        context: TaskContext[Int],
    ) -> TaskHandle[Int]:
        return context.spawn(
            Connection[Self.handler, Self.J](
                ByteStream(socket),
                worker,
                settings,
                initial_window=self.initial_window,
            )
        )


def service_entry[
    http1: Http1Handler, handler: Handler
](
    worker: WorkerContext, executor: Executor[Int], argument: Int
) raises -> TaskHandle[Int]:
    var config = Pointer[ServiceConfig, MutUntrackedOrigin](
        unsafe_from_address=argument
    )[]
    var fds = Pointer[Int, MutUntrackedOrigin](
        unsafe_from_address=config.listener_fds
    )
    executor.worker[].io.value().use_persistent_filters()
    var listener = WorkerListener[Int].attach(
        executor, fds[unsafe_offset=worker.id() if config.per_worker else 0]
    )
    executor.worker[].io.value().metrics_enabled = config.metrics
    return executor.spawn(
        Service[http1, H2Factory[handler]](
            worker, listener, config, H2Factory[handler]()
        )
    )
