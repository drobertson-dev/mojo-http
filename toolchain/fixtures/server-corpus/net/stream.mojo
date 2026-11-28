"""Retained byte stream; TCP ownership with a replaceable nonblocking driver."""

from std.collections import Optional
from runtime.executor import TaskContext, RUNNING
from net.buffer import ByteBuffer
from net.transport import (
    ByteTransport,
    TransportPoll,
    TRANSPORT_OPEN,
    TRANSPORT_SHUTDOWN,
    TRANSPORT_PEEK,
    TransportStep,
    WANT_AGAIN,
)
from net.tcp import (
    TcpStream, Transfer, IoResult, ERR_ARGUMENT, ERR_CANCELLED, ERR_CLOSED,
    ERR_WRONG_WORKER, ERR_TRANSPORT_RESULT,
)


struct ByteStream[T: Movable & Deinitable](ImplicitlyCopyable):
    var socket: TcpStream[Self.T]
    var transport: ByteTransport

    def __init__(out self, socket: TcpStream[Self.T]):
        self.socket = socket
        self.transport = ByteTransport()

    def __init__[
        State: Movable & Deinitable
    ](
        out self,
        socket: TcpStream[Self.T],
        var state: State,
        poll: TransportPoll,
        pump_capable: Bool = False,
        peek_capable: Bool = False,
    ):
        """Bind fresh owned driver state to this generational socket."""
        self.socket = socket
        self.transport = ByteTransport(state^, poll, pump_capable, peek_capable)

    def fd(self) -> Int:
        return self.socket.fd()

    def close(self) -> Int:
        return self.socket.close()

    @no_inline
    def peek(self, context: TaskContext[Self.T]) -> TransportStep:
        """Bounded non-consuming input observation without a suspended lease.

        A busy driver is left alone. The retained stream owns every callback
        address; no worker borrow or caller-buffer pointer spans the callback.
        This never registers readiness, so it cannot displace a transfer wait.
        """
        var worker = context.worker
        if worker != self.socket.worker:
            return TransportStep(0, ERR_WRONG_WORKER)
        if worker[].closed or not worker[].valid(context.task) or self.fd() < 0:
            return TransportStep(0, ERR_CLOSED)
        if context.is_cancelled():
            return TransportStep(0, ERR_CANCELLED)
        var record = worker[].record(context.task)
        if record[].state != RUNNING:
            return TransportStep(0, ERR_CLOSED)
        if not self.transport.peek_capable():
            return TransportStep(0, ERR_ARGUMENT)
        if record[].budget <= 0:
            return TransportStep(0, 0, WANT_AGAIN)
        var error = self.transport._acquire()
        if error:
            return TransportStep(0, error)
        record[].budget -= 1
        var step = self.transport.poll(self.fd(), TRANSPORT_PEEK, 0, 0)
        if (step.n < 0 or step.n > 1 or step.want < 0 or step.want > WANT_AGAIN
            or (step.want and (step.n or step.err)) or (step.n and step.err)):
            step = TransportStep(0, ERR_TRANSPORT_RESULT)
        if step.err:
            _ = self.close()
        self.transport._release(Bool(step.err))
        return step

    @no_inline
    def open(
        self, context: TaskContext[Self.T], deadline: Optional[Int] = None
    ) -> Transfer[Self.T]:
        """Finish protocol negotiation before choosing the application codec."""
        return Transfer(
            self.socket, context, deadline, TRANSPORT_OPEN, self.transport
        )

    @no_inline
    def shutdown(
        self, context: TaskContext[Self.T], deadline: Optional[Int] = None
    ) -> Transfer[Self.T]:
        """Flush a protocol close notification; the caller still owns TCP close.
        """
        return Transfer(
            self.socket, context, deadline, TRANSPORT_SHUTDOWN, self.transport
        )

    @no_inline
    def read(
        self,
        context: TaskContext[Self.T],
        buffer: ByteBuffer,
        count: Int = -1,
        offset: Int = 0,
        deadline: Optional[Int] = None,
    ) -> Transfer[Self.T]:
        return Transfer(
            self.socket,
            context,
            buffer,
            count,
            offset,
            deadline,
            0,
            self.transport,
        )

    @no_inline
    def write_all(
        self,
        context: TaskContext[Self.T],
        buffer: ByteBuffer,
        count: Int = -1,
        offset: Int = 0,
        deadline: Optional[Int] = None,
    ) -> Transfer[Self.T]:
        return Transfer(
            self.socket,
            context,
            buffer,
            count,
            offset,
            deadline,
            1,
            self.transport,
        )

    @no_inline
    def try_write_empty(
        self,
        context: TaskContext[Self.T],
        buffer: ByteBuffer,
        deadline: Optional[Int] = None,
    ) -> Optional[IoResult]:
        if self.transport.custom():
            return None
        return self.socket.try_write_empty(context, buffer, deadline)
