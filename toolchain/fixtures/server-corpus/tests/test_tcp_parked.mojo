"""Native buffer/awaitable cohorts: bounded slots and no parked-task scanning."""

from std.collections import List
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from platform.socket import socket_pair
from runtime.executor import Executor, TaskContext, TaskJob
from runtime.outcome import TaskOutcome
from runtime.executor import TaskHandle
from net.buffer import ByteBuffer
from net.tcp import TcpStream, ERR_CANCELLED


struct Parked(TaskJob):
    comptime Result = Int
    var stream: TcpStream[Int]
    var buffer: ByteBuffer

    def __init__(out self, stream: TcpStream[Int], buffer: ByteBuffer):
        self.stream = stream
        self.buffer = buffer

    __async def run(mut self, context: TaskContext[Int]) -> TaskOutcome[Int]:
        var result = __await self.stream.read(context, self.buffer)
        return TaskOutcome[Int].success(result.err)


def wave(ex: Executor[Int], count: Int) raises -> Int:
    var streams = List[TcpStream[Int]]()
    var buffers = List[ByteBuffer]()
    var tasks = List[TaskHandle[Int]]()
    for _ in range(count):
        var a = -1
        var b = -1
        assert_equal(socket_pair(a, b), 0)
        streams.append(TcpStream(ex.worker, ex.worker[].io.value().adopt(a)))
        streams.append(TcpStream(ex.worker, ex.worker[].io.value().adopt(b)))
        buffers.append(ByteBuffer(4096))
        tasks.append(
            ex.spawn(
                Parked(streams[len(streams) - 2], buffers[len(buffers) - 1])
            )
        )
    assert_equal(ex.turn(perf_counter_ns(), count), count)
    assert_equal(ex.worker[].io.value().active_waits, count)
    assert_equal(ex.worker[].io.value().open_count, count * 2)
    for buffer in buffers:
        assert_true(buffer.busy())
    var before = ex.worker[].task_lookups
    assert_equal(ex.turn(perf_counter_ns(), 4), 0)
    assert_equal(ex.worker[].task_lookups - before, 0)

    # One active task among many parked tasks: no traversal of the other tasks.
    before = ex.worker[].task_lookups
    assert_true(ex.cancel(tasks[0]))
    assert_equal(ex.turn(perf_counter_ns(), 1), 1)
    var lookups = ex.worker[].task_lookups - before
    var cancelled = ex.take_result(tasks[0])
    assert_equal(cancelled.take_value(), ERR_CANCELLED)
    assert_true(not buffers[0].busy())
    assert_equal(ex.worker[].io.value().active_waits, count - 1)
    for i in range(1, count):
        assert_true(ex.cancel(tasks[i]))
    assert_equal(ex.turn(perf_counter_ns(), count), count - 1)
    for i in range(1, count):
        var outcome = ex.take_result(tasks[i])
        assert_equal(outcome.take_value(), ERR_CANCELLED)
    assert_equal(ex.worker[].io.value().active_waits, 0)
    for stream in streams:
        assert_equal(stream.close(), 0)
        assert_equal(stream.fd(), -1)
    for buffer in buffers:
        assert_true(not buffer.busy())
    assert_equal(ex.worker[].io.value().open_count, 0)
    return lookups


def test_waves() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var small = wave(ex, 16)
    var large = wave(ex, 64)
    assert_equal(small, large)
    assert_equal(len(ex.worker[].io.value().sources), 128)
    assert_equal(wave(ex, 16), small)
    assert_equal(len(ex.worker[].io.value().sources), 128)
    assert_equal(len(ex.worker[].slots), 64)
    ex.close()


def test_scope_closes_busy_buffers() raises:
    var ex = Executor[Int](real_time=True)
    ex.enable_io()
    var streams = List[TcpStream[Int]]()
    var buffers = List[ByteBuffer]()
    for _ in range(16):
        var a = -1
        var b = -1
        assert_equal(socket_pair(a, b), 0)
        streams.append(TcpStream(ex.worker, ex.worker[].io.value().adopt(a)))
        streams.append(TcpStream(ex.worker, ex.worker[].io.value().adopt(b)))
        buffers.append(ByteBuffer(4096))
        _ = ex.spawn(
            Parked(streams[len(streams) - 2], buffers[len(buffers) - 1])
        )
    assert_equal(ex.turn(perf_counter_ns(), 16), 16)
    ex.close()
    for buffer in buffers:
        assert_true(not buffer.busy())
        assert_true(buffer.fill(3))
    for stream in streams:
        assert_equal(stream.fd(), -1)


def main() raises:
    test_waves()
    test_scope_closes_busy_buffers()
    print("PASS parked cohorts 16/64/16, bounded slots and scope cleanup")
