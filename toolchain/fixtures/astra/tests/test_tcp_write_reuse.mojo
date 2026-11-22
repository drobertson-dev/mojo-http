"""Repeated writes retain changing buffers and release each lease before reset."""
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from platform.socket import socket_pair
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from net.buffer import ByteBuffer
from net.tcp import TcpStream, ERR_TIMED_OUT, ERR_BUFFER_BUSY

comptime TOTAL = 349525  # sum(4**i for i in range(10))


@fieldwise_init
struct Writer(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var empty = ByteBuffer(0)
        var operation = self.stream.write_all(context, empty)
        var initial = __await operation
        if initial.err or initial.n:
            return TaskOutcome[Int].failed(1, "empty write failed")
        var address = Int(operation._state())
        var total = 0
        for i in range(10):
            var count = 1 << (2 * i)
            var bytes = ByteBuffer(count + 2)
            _ = bytes.fill(37)
            _ = bytes.set(0, 99)
            _ = bytes.set(count + 1, 99)
            if operation.read_again(context):
                return TaskOutcome[Int].failed(2, "write reset as read")
            if operation.write_again(context, bytes, count + 3):
                return TaskOutcome[Int].failed(3, "invalid range accepted")
            if not operation.write_again(
                context, bytes, count, 1, perf_counter_ns() + 5_000_000_000
            ) or operation.write_again(context, bytes, count, 1):
                return TaskOutcome[Int].failed(4, "write reset lifecycle")
            var got = __await operation
            if got.err or got.n != count or bytes.busy():
                return TaskOutcome[Int].failed(5, "write progress or lease")
            if Int(operation._state()) != address:
                return TaskOutcome[Int].failed(6, "write allocation changed")
            total += count
        var last = ByteBuffer(1)
        if not operation.write_again(context, last, deadline=0):
            return TaskOutcome[Int].failed(7, "expired deadline reset rejected")
        var expired = __await operation
        if expired.err != ERR_TIMED_OUT or expired.n or last.busy():
            return TaskOutcome[Int].failed(8, "expired deadline changed")
        if not last._acquire() or not operation.write_again(context, last):
            return TaskOutcome[Int].failed(9, "lease setup failed")
        var busy = __await operation
        if busy.err != ERR_BUFFER_BUSY or not last.busy():
            return TaskOutcome[Int].failed(10, "foreign lease was released")
        last._release()
        if not operation.write_again(context, empty):
            return TaskOutcome[Int].failed(
                11, "completed failure reset rejected"
            )
        var done = __await operation
        if done.err or done.n:
            return TaskOutcome[Int].failed(12, "empty reset result")
        _ = self.stream.close()
        if operation.write_again(context, empty):
            return TaskOutcome[Int].failed(13, "closed source revived")
        return TaskOutcome[Int].success(total)


@fieldwise_init
struct Reader(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var bytes = ByteBuffer(8192)
        var operation = self.stream.read(
            context, bytes, deadline=perf_counter_ns() + 5_000_000_000
        )
        var total = 0
        while total < TOTAL:
            var got = __await operation
            if got.err or got.n == 0:
                return TaskOutcome[Int].failed(1, "reader did not finish")
            for i in range(got.n):
                if bytes.get(i) != 37:
                    return TaskOutcome[Int].failed(2, "wrong reused payload")
            total += got.n
            if total < TOTAL and not operation.read_again(
                context, perf_counter_ns() + 5_000_000_000
            ):
                return TaskOutcome[Int].failed(3, "reader reset failed")
        return TaskOutcome[Int].success(total)


def main() raises:
    for persistent in range(2):
        var ex = Executor[Int](real_time=True, operation_budget=2)
        ex.enable_io()
        ex.worker[].io.value().metrics_enabled = True
        if persistent:
            ex.worker[].io.value().use_persistent_filters()
        var a = -1
        var b = -1
        assert_equal(socket_pair(a, b), 0)
        var write = TcpStream(ex.worker, ex.worker[].io.value().adopt(a))
        var read = TcpStream(ex.worker, ex.worker[].io.value().adopt(b))
        var sender = ex.spawn(Writer(write))
        var receiver = ex.spawn(Reader(read))
        assert_true(ex.run())
        var sent = sender.take_result()
        var got = receiver.take_result()
        assert_true(sent.is_success())
        assert_true(got.is_success())
        assert_equal(sent.take_value(), TOTAL)
        assert_equal(got.take_value(), TOTAL)
        assert_equal(ex.worker[].io.value().operation_records, 2)
        _ = write^
        _ = read^
        ex.close()
    print(
        "PASS write reuse: changing buffers, partial progress, ranges,"
        " deadlines, leases and closed sources"
    )
