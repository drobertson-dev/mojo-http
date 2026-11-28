"""Single-task duplex byte driver, after ByteStream.open completes.

The pump retains its socket, context and driver, and exclusively leases custom
transport state until close. Callbacks borrow leased buffers only during poll.
PUMP_WRITE commits copied plaintext; flush drains the driver's bounded output.
PUMP_READ must make progress independently of queued output. After each bounded
batch callers checkpoint, then wait for requested readiness or their own signal.
The pump closes the connection on destruction. Explicit release is allowed only
after output is flushed, returning the transport to ordinary Transfer. Plain
TCP still requires a single I/O owner.
"""
from runtime.executor import TaskContext, RUNNING
from runtime.storage import ErasedOwned
from net.stream import ByteStream
from net.buffer import ByteBuffer
from net.tcp import (
    ERR_CANCELLED,
    ERR_CLOSED,
    ERR_WRONG_WORKER,
    ERR_ARGUMENT,
    ERR_BUFFER_BUSY,
    ERR_TRANSPORT_RESULT,
)
from net.transport import (
    TransportStep,
    WANT_NONE,
    WANT_READ,
    WANT_WRITE,
    WANT_AGAIN,
    PUMP_READ,
    PUMP_WRITE,
    PUMP_FLUSH,
    PUMP_SHUTDOWN,
)
from platform.socket import EINTR


struct _PumpState[T: Movable & Deinitable]:
    var stream: ByteStream[Self.T]
    var context: TaskContext[Self.T]
    var error: Int
    var active: Bool
    var flushed: Bool

    def __init__(
        out self, stream: ByteStream[Self.T], context: TaskContext[Self.T]
    ):
        self.stream = stream
        self.context = context
        self.active = False
        self.flushed = False
        self.error = 0
        self.error = self._validate()
        if not self.error:
            if not stream.transport.pump_capable():
                self.error = ERR_ARGUMENT
            else:
                self.error = stream.transport._acquire()
                self.active = not self.error

    def __deinit__(deinit self):
        if self.active:
            _ = self.stream.close()
            self.stream.transport._release(True)

    @no_inline
    def _validate(self) -> Int:
        var worker = self.context.worker
        if worker != self.stream.socket.worker:
            return ERR_WRONG_WORKER
        if (
            worker[].closed
            or worker[].closing
            or not worker[].valid(self.context.task)
        ):
            return ERR_CLOSED
        if self.context.is_cancelled():
            return ERR_CANCELLED
        if (
            worker[].record(self.context.task)[].state != RUNNING
            or self.stream.fd() < 0
        ):
            return ERR_CLOSED
        return 0

    def close(mut self):
        if self.active:
            _ = self.stream.close()
            self.stream.transport._release(True)
            self.active = False

    def release(mut self) -> Bool:
        # No pending output may be handed to an ordinary transfer. Driver
        # input buffers are retained by ByteStream and remain valid on reuse.
        if not self.active or self.error or self._validate() or not self.flushed:
            return False
        # Flush completion was observed by the owner. Release itself performs
        # no I/O and must not fail just because that flush used the last budget
        # unit. Any subsequent protocol callback clears this observation.
        self.stream.transport._release(False)
        self.active = False
        return True

    @no_inline
    def _call(
        mut self, mode: Int, address: Int = 0, count: Int = 0
    ) -> TransportStep:
        if self.error:
            return TransportStep(0, self.error)
        if not self.active:
            return TransportStep(0, ERR_CLOSED)
        var error = self._validate()
        if error:
            return TransportStep(0, error)
        var rec = self.context.worker[].record(self.context.task)
        if rec[].budget <= 0:
            return TransportStep(0, 0, WANT_AGAIN)
        rec[].budget -= 1
        if self.context.worker[].io.value().metrics_enabled:
            if mode == PUMP_READ:
                self.context.worker[].io.value().read_attempts += 1
            elif mode == PUMP_WRITE:
                self.context.worker[].io.value().write_attempts += 1
        # No mutable worker borrow spans the callback. The retained stream
        # and its state own all raw addresses for this synchronous call.
        self.flushed = False
        var step = self.stream.transport.poll(
            self.stream.fd(), mode, address, count
        )
        if (
            step.n < 0
            or step.n > count
            or step.err < 0
            or step.want < WANT_NONE
            or step.want > WANT_AGAIN
            or (step.want != WANT_NONE and (step.n != 0 or step.err != 0))
            or (step.err != 0 and step.n != 0)
            or (
                mode == PUMP_WRITE
                and step.want == WANT_NONE
                and step.err == 0
                and step.n == 0
            )
        ):
            self.error = ERR_TRANSPORT_RESULT
            return TransportStep(0, ERR_TRANSPORT_RESULT)
        if step.err == EINTR:
            return TransportStep(0, 0, WANT_AGAIN)
        if step.err:
            self.error = step.err
        elif mode == PUMP_FLUSH and step.want == WANT_NONE:
            self.flushed = True
        return step

    def poll(
        mut self, writing: Bool, buffer: ByteBuffer, count: Int, offset: Int = 0
    ) -> TransportStep:
        if (
            offset < 0
            or count <= 0
            or offset > buffer.size()
            or count > buffer.size() - offset
        ):
            return TransportStep(0, ERR_ARGUMENT)
        if not buffer._acquire():
            return TransportStep(0, ERR_BUFFER_BUSY)
        var step = self._call(
            PUMP_WRITE if writing else PUMP_READ, buffer._address(offset), count
        )
        buffer._release()
        return step

    def flush(mut self) -> TransportStep:
        return self._call(PUMP_FLUSH)

    def shutdown(mut self) -> TransportStep:
        """Queue authenticated protocol close; subsequently flush to completion.
        """
        return self._call(PUMP_SHUTDOWN)


struct BytePump[T: Movable & Deinitable](Movable):
    # Keep the driver lease and retained handles in fixed-address owned storage,
    # following Transfer. No field address from a temporary crosses suspension.
    var _owner: ErasedOwned

    def __init__(
        out self, stream: ByteStream[Self.T], context: TaskContext[Self.T]
    ):
        self._owner = ErasedOwned(_PumpState(stream, context))

    @no_inline
    def _state(self) -> Pointer[_PumpState[Self.T], MutUntrackedOrigin]:
        return self._owner.pointer.unsafe_bitcast[_PumpState[Self.T]]()

    def error(self) -> Int:
        return self._state()[].error

    @no_inline
    def close(self):
        self._state()[].close()

    def release(self) -> Bool:
        return self._state()[].release()

    @no_inline
    def poll(
        self, writing: Bool, buffer: ByteBuffer, count: Int, offset: Int = 0
    ) -> TransportStep:
        return self._state()[].poll(writing, buffer, count, offset)

    @no_inline
    def flush(self) -> TransportStep:
        return self._state()[].flush()

    @no_inline
    def shutdown(self) -> TransportStep:
        return self._state()[].shutdown()
