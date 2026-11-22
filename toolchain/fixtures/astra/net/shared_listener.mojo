"""A parent-owned listening socket attached independently on worker threads.

Only the integer borrowed descriptor crosses the worker boundary. The parent
must keep SharedListener alive until every worker has attached and closed its
attachment (or joined). A worker admission acknowledgement establishes that
boundary; the controller may then close the parent descriptor. Each
attachment duplicates it with CLOEXEC and transfers that duplicate into the
destination executor. No coroutine, TcpStream or buffer crosses threads.
"""

from std.collections import Optional
from platform.socket import (
    open_stream,
    bind_ipv4,
    listen,
    local_port,
    close,
    duplicate_cloexec,
    set_option_int,
    SOL_SOCKET,
    SO_REUSEADDR,
)
from runtime.executor import Executor, TaskContext
from net.tcp import TcpStream, Establish, _ACCEPT


struct SharedListener(Movable):
    var _fd: Int

    def __init__(
        out self,
        port: Int = 0,
        backlog: Int = 128,
        address: UInt32 = 0x7F000001,
    ) raises:
        if port < 0 or port > 65535 or backlog < 1:
            raise Error("invalid listener endpoint")
        var descriptor = open_stream()
        if descriptor < 0:
            raise Error(String("socket: errno ", -descriptor))
        # Permit a listener restart while its completed connections remain in
        # TIME_WAIT. This does not permit a second live listener on the port.
        var error = set_option_int(descriptor, SOL_SOCKET, SO_REUSEADDR, 1)
        if error == 0:
            error = bind_ipv4(descriptor, port, address)
        if error == 0:
            error = listen(descriptor, backlog)
        if error:
            _ = close(descriptor)
            raise Error(String("shared bind/listen: errno ", error))
        self._fd = descriptor

    def __deinit__(deinit self):
        if self._fd >= 0:
            _ = close(self._fd)

    def close(mut self) -> Int:
        """Controller-only: close after every borrowing worker acknowledges."""
        if self._fd < 0:
            return 0
        var fd = self._fd
        self._fd = -1
        return close(fd)

    def borrowed_fd(self) -> Int:
        """Borrow until admission acknowledgement or join; never close on a worker.
        """
        return self._fd

    def local_port(self) -> Int:
        return local_port(self._fd)

    def attach[
        T: Movable & Deinitable
    ](self, executor: Executor[T]) raises -> WorkerListener[T]:
        return WorkerListener[T].attach(executor, self._fd)


struct WorkerListener[T: Movable & Deinitable](ImplicitlyCopyable):
    var stream: TcpStream[Self.T]

    def __init__(out self, stream: TcpStream[Self.T]):
        self.stream = stream

    @staticmethod
    def attach(executor: Executor[Self.T], borrowed_fd: Int) raises -> Self:
        executor.enable_io()
        var descriptor = duplicate_cloexec(borrowed_fd)
        if descriptor < 0:
            raise Error(String("duplicate listener: errno ", -descriptor))
        var source = executor.worker[].io.value().adopt(descriptor)
        return Self(TcpStream(executor.worker, source))

    def local_port(self) -> Int:
        return self.stream.local_port()

    def close(self) -> Int:
        return self.stream.close()

    @no_inline
    def accept(
        self, context: TaskContext[Self.T], deadline: Optional[Int] = None
    ) -> Establish[Self.T]:
        return Establish(
            self.stream.worker,
            self.stream.source,
            context,
            deadline,
            _ACCEPT,
            0,
        )
