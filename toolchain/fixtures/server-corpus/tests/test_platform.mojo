"""Bounded native ABI/socket/readiness tests with explicit FFI owner lifetimes."""

from std.ffi import external_call
from std.memory import OwnedPointer
from std.os import abort
from std.sys import CompilationTarget, align_of, size_of
from platform.epoll import EPollEvent, Poller as LinuxPoller
from std.testing import assert_equal, assert_true
from std.time import sleep
from platform.socket import (
    EBADF,
    ECONNREFUSED,
    ECONNRESET,
    EAGAIN,
    EINPROGRESS,
    EINVAL,
    ENOENT,
    ENOTCONN,
    EPIPE,
    FD_CLOEXEC,
    O_NONBLOCK,
    SO_ERROR,
    SO_NOSIGPIPE,
    SO_RCVBUF,
    SO_SNDBUF,
    SOL_SOCKET,
    SockAddrIn,
    accept,
    bind_loopback,
    close,
    connect_loopback,
    descriptor_flags,
    get_option_int,
    listen,
    local_port,
    open_stream,
    peer_port,
    peek,
    recv,
    send,
    set_option_int,
    shutdown,
    socket_pair,
    status_flags,
)
from platform.poller import (
    EV_EOF,
    EV_ERROR,
    EVFILT_READ,
    EVFILT_USER,
    EVFILT_WRITE,
    KEvent,
    Poller,
    TimeSpec,
    wake_descriptor,
)


struct Fd(Movable):
    var value: Int

    def __init__(out self, fd: Int) raises:
        if fd < 0:
            raise Error(String("socket creation: errno ", -fd))
        self.value = fd

    def __deinit__(deinit self):
        if self.value >= 0:
            _ = close(self.value)


struct Pair(Movable):
    var first: Int
    var second: Int

    def __init__(out self) raises:
        var first = -1
        var second = -1
        var error = socket_pair(first, second)
        if error != 0:
            raise Error(String("socketpair: errno ", error))
        self.first = first
        self.second = second

    def __deinit__(deinit self):
        if self.first >= 0:
            _ = close(self.first)
        if self.second >= 0:
            _ = close(self.second)


def configured(fd: Int) raises:
    assert_true((descriptor_flags(fd) & FD_CLOEXEC) != 0)
    assert_true((status_flags(fd) & O_NONBLOCK) != 0)
    comptime if CompilationTarget.is_macos():
        var option = 0
        assert_equal(get_option_int(fd, SOL_SOCKET, SO_NOSIGPIPE, option), 0)
        assert_equal(option, 1)


def test_abi() raises:
    # Independently checked against SDK C sizeof/offsetof static assertions.
    assert_equal(size_of[KEvent](), 32)
    assert_equal(size_of[TimeSpec](), 16)
    assert_equal(size_of[SockAddrIn](), 16)
    assert_equal(align_of[SockAddrIn](), 4)
    assert_equal(align_of[KEvent](), 8)  # stronger than Darwin's packed align4
    comptime if CompilationTarget.is_linux():
        var native = EPollEvent(0, 0, UInt64(0xFEDCBA9876543210))
        comptime if CompilationTarget.is_x86():
            assert_equal(size_of[EPollEvent](), 12)
            assert_equal(align_of[EPollEvent](), 4)
            var words = Pointer(to=native).unsafe_bitcast[UInt32]()
            assert_equal(words[unsafe_offset=1], UInt32(0x76543210))
            assert_equal(words[unsafe_offset=2], UInt32(0xFEDCBA98))
        else:
            assert_equal(size_of[EPollEvent](), 16)
            assert_equal(align_of[EPollEvent](), 8)
            var words = Pointer(to=native).unsafe_bitcast[UInt32]()
            assert_equal(words[unsafe_offset=2], UInt32(0x76543210))
            assert_equal(words[unsafe_offset=3], UInt32(0xFEDCBA98))
        assert_equal(native.cookie(), UInt64(0xFEDCBA9876543210))
        _ = native
        # Exercise the kernel cookie's high bits as well as the user ticket
        # retained in the table; a truncated packed event must fail here.
        var pair = Pair()
        var poller = LinuxPoller(2)
        poller._next_cookie = UInt64(0xFEDCBA9800000001)
        var token = UInt64(0xFEDCBA9876543210)
        assert_equal(poller.add(pair.first, token), 0)
        var byte = UInt8(65)
        assert_equal(send(pair.second, Int(Pointer(to=byte)), 1), 1)
        assert_equal(poller.wait(100_000_000), 1)
        assert_equal(poller.event(0).udata, token)
        _ = byte
        _ = poller^
        _ = pair^
    var event = KEvent(0, 0, 0, 0, 0, 0)
    var base = Int(Pointer(to=event))
    assert_equal(Int(Pointer(to=event.ident)) - base, 0)
    assert_equal(Int(Pointer(to=event.filter)) - base, 8)
    assert_equal(Int(Pointer(to=event.flags)) - base, 10)
    assert_equal(Int(Pointer(to=event.fflags)) - base, 12)
    assert_equal(Int(Pointer(to=event.data)) - base, 16)
    assert_equal(Int(Pointer(to=event.udata)) - base, 24)
    var address = SockAddrIn.loopback(12345)
    assert_equal(address.port(), 12345)
    var address_base = Int(Pointer(to=address))
    assert_equal(Int(Pointer(to=address.port_be)) - address_base, 2)
    assert_equal(Int(Pointer(to=address.address_be)) - address_base, 4)
    _ = event
    _ = address


def test_setup_and_errors() raises:
    var pair = Pair()
    configured(pair.first)
    configured(pair.second)
    assert_equal(set_option_int(pair.first, SOL_SOCKET, SO_SNDBUF, 4096), 0)
    var option = -1
    assert_equal(get_option_int(pair.first, SOL_SOCKET, SO_SNDBUF, option), 0)
    assert_true(option > 0)
    assert_equal(get_option_int(-1, SOL_SOCKET, SO_ERROR, option), EBADF)
    assert_equal(peek(-1), -EBADF)
    assert_equal(peek(pair.first), -EAGAIN)
    assert_equal(close(-1), EBADF)
    assert_equal(close(1 << 32), EBADF)
    assert_equal(accept(-1), -EBADF)
    assert_equal(local_port(-1), -EBADF)
    assert_equal(peer_port(-1), -EBADF)
    assert_equal(bind_loopback(pair.first, 65536), EINVAL)
    assert_equal(recv(pair.first, 0, -1), -EINVAL)
    assert_equal(send(pair.first, 0, -1), -EINVAL)
    # Linux still checks an empty nonblocking receive queue for a zero-length
    # recv. TCP completes empty reads without calling this raw binding.
    assert_equal(
        recv(pair.first, 0, 0), -EAGAIN if CompilationTarget.is_linux() else 0
    )
    assert_equal(send(pair.first, 0, 0), 0)
    var bytes = Array[UInt8, 8](fill=0)
    assert_equal(recv(pair.first, Int(bytes.unsafe_ptr()), 8), -EAGAIN)
    _ = bytes^
    _ = pair^


def test_level_readiness_and_tokens() raises:
    var pair = Pair()
    var poller = Poller(4)
    assert_true((descriptor_flags(poller.get_descriptor()) & FD_CLOEXEC) != 0)
    var first_token = UInt64(0xFEDCBA9876543210)
    var second_token = UInt64(0x8000000100000001)
    assert_equal(poller.add(pair.first, first_token), 0)
    assert_equal(poller.wait(0), 0)
    var sent = Array[UInt8, 4](fill=UInt8(65))
    assert_equal(send(pair.second, Int(sent.unsafe_ptr()), 4), 4)
    assert_equal(poller.wait(100_000_000), 1)
    var old_event = poller.event(0)
    assert_equal(old_event.filter, EVFILT_READ)
    assert_equal(old_event.udata, first_token)
    assert_equal(Int(old_event.ident), pair.first)
    assert_true((old_event.flags & EV_ERROR) == 0)
    # A second poll repeats unread readiness in the default level-triggered mode.
    assert_equal(poller.wait(0), 1)
    var received = Array[UInt8, 4](fill=0)
    assert_equal(peek(pair.first), 1)
    assert_equal(peek(pair.first), 1)
    assert_equal(recv(pair.first, Int(received.unsafe_ptr()), 2), 2)
    assert_equal(poller.wait(0), 1)
    assert_equal(peek(pair.first), 1)
    assert_equal(peek(pair.first), 1)
    assert_equal(recv(pair.first, Int(received.unsafe_ptr()), 2), 2)
    assert_equal(poller.wait(0), 0)
    assert_equal(poller.remove(pair.first), 0)
    assert_equal(poller.remove(pair.first), ENOENT)
    # Data arrives after EAGAIN but before registration: level readiness must
    # still report it, closing the syscall/registration readiness race.
    assert_equal(recv(pair.first, Int(received.unsafe_ptr()), 4), -EAGAIN)
    assert_equal(send(pair.second, Int(sent.unsafe_ptr()), 1), 1)
    assert_equal(poller.add(pair.first, second_token), 0)
    assert_equal(poller.wait(100_000_000), 1)
    assert_equal(poller.event(0).udata, second_token)
    assert_equal(old_event.udata, first_token)
    assert_equal(poller.add(pair.first, first_token), 0)
    assert_equal(poller.wait(0), 1)
    assert_equal(poller.event(0).udata, first_token)
    assert_equal(recv(pair.first, Int(received.unsafe_ptr()), 4), 1)
    assert_equal(poller.add(pair.second, second_token, write=True), 0)
    assert_equal(poller.wait(100_000_000), 1)
    assert_equal(poller.event(0).filter, EVFILT_WRITE)
    assert_equal(poller.remove(pair.second, write=True), 0)
    assert_equal(poller.wait(0), 0)
    _ = sent^
    _ = received^
    _ = poller^
    _ = pair^


def test_buffered_eof_and_sigpipe() raises:
    var pair = Pair()
    var poller = Poller(4)
    var data = Array[UInt8, 3](fill=UInt8(7))
    assert_equal(poller.add(pair.first, UInt64(71)), 0)
    assert_equal(send(pair.second, Int(data.unsafe_ptr()), 3), 3)
    assert_equal(shutdown(pair.second), 0)
    assert_equal(poller.wait(100_000_000), 1)
    var event = poller.event(0)
    assert_true((event.flags & EV_EOF) != 0)
    comptime if CompilationTarget.is_macos():
        assert_true(event.data >= 3)
    var received = Array[UInt8, 8](fill=0)
    assert_equal(recv(pair.first, Int(received.unsafe_ptr()), 8), 3)
    assert_equal(received[0], UInt8(7))
    assert_equal(peek(pair.first), 0)
    assert_equal(recv(pair.first, Int(received.unsafe_ptr()), 8), 0)
    var peer = pair.second
    pair.second = -1
    assert_equal(close(peer), 0)
    var result = send(pair.first, Int(data.unsafe_ptr()), 3)
    assert_true(result == -EPIPE or result == -ECONNRESET)
    _ = data^
    _ = received^
    _ = poller^
    _ = pair^


def test_partial_write_backpressure() raises:
    var pair = Pair()
    assert_equal(set_option_int(pair.first, SOL_SOCKET, SO_SNDBUF, 4096), 0)
    assert_equal(set_option_int(pair.second, SOL_SOCKET, SO_RCVBUF, 4096), 0)
    var block = Array[UInt8, 65536](fill=UInt8(0xAC))
    var saw_partial = False
    var blocked = False
    var total = 0
    var attempts = 0
    while attempts < 128:
        var result = send(pair.first, Int(block.unsafe_ptr()), 65536)
        if result == -EAGAIN:
            blocked = True
            break
        assert_true(result > 0)
        saw_partial = saw_partial or result < 65536
        total += result
        attempts += 1
    assert_true(blocked)
    assert_true(saw_partial)
    var poller = Poller(4)
    assert_equal(poller.add(pair.first, UInt64(81), write=True), 0)
    assert_equal(poller.wait(0), 0)
    var drained = 0
    while drained < total:
        var result = recv(pair.second, Int(block.unsafe_ptr()), 65536)
        assert_true(result > 0)
        drained += result
    assert_equal(poller.wait(100_000_000), 1)
    assert_equal(poller.event(0).filter, EVFILT_WRITE)
    assert_equal(poller.remove(pair.first, write=True), 0)
    assert_equal(poller.wait(0), 0)
    _ = block^
    _ = poller^
    _ = pair^


def test_tcp_loopback() raises:
    var listener = Fd(open_stream())
    configured(listener.value)
    assert_equal(bind_loopback(listener.value, 0), 0)
    assert_equal(listen(listener.value), 0)
    var port = local_port(listener.value)
    assert_true(port > 0 and port <= 65535)
    assert_equal(accept(listener.value), -EAGAIN)
    var poller = Poller(4)
    # Darwin versions differ on write-filter registration for listeners. The
    # binding propagates the result; the runtime never needs this interest.
    var listener_write = poller.add(listener.value, UInt64(90), write=True)
    if listener_write == 0:
        assert_equal(poller.remove(listener.value, write=True), 0)
    else:
        assert_equal(listener_write, EINVAL)
    var client = Fd(open_stream())
    assert_equal(peer_port(client.value), -ENOTCONN)
    var started = connect_loopback(client.value, port)
    assert_true(started == 0 or started == EINPROGRESS)
    assert_equal(poller.add(listener.value, UInt64(91)), 0)
    assert_equal(poller.add(client.value, UInt64(92), write=True), 0)
    var read_ready = False
    var write_ready = False
    var attempt = 0
    while attempt < 10 and not (read_ready and write_ready):
        var count = poller.wait(100_000_000)
        assert_true(count >= 0)
        for i in range(count):
            var event = poller.event(i)
            if event.udata == 91:
                read_ready = True
                assert_equal(poller.remove(listener.value), 0)
            elif event.udata == 92:
                write_ready = True
                assert_equal(poller.remove(client.value, write=True), 0)
        attempt += 1
    assert_true(read_ready and write_ready)
    var option = -1
    assert_equal(get_option_int(client.value, SOL_SOCKET, SO_ERROR, option), 0)
    assert_equal(option, 0)
    assert_equal(peer_port(client.value), port)
    var server = Fd(accept(listener.value))
    configured(server.value)
    assert_equal(local_port(server.value), port)
    assert_equal(peer_port(server.value), local_port(client.value))
    assert_equal(poller.add(server.value, UInt64(93)), 0)
    var bytes = Array[UInt8, 4](fill=UInt8(42))
    assert_equal(send(client.value, Int(bytes.unsafe_ptr()), 4), 4)
    assert_equal(poller.wait(100_000_000), 1)
    var received = Array[UInt8, 4](fill=0)
    assert_equal(recv(server.value, Int(received.unsafe_ptr()), 4), 4)
    for i in range(4):
        assert_equal(received[i], UInt8(42))
    _ = received^
    _ = bytes^
    _ = server^
    _ = poller^
    _ = client^
    _ = listener^


def test_connect_refused() raises:
    var reserved = Fd(open_stream())
    assert_equal(bind_loopback(reserved.value, 0), 0)
    var port = local_port(reserved.value)
    var client = Fd(open_stream())
    # Bind the client before releasing the destination port so it cannot
    # accidentally choose that same ephemeral source port and self-connect.
    assert_equal(bind_loopback(client.value, 0), 0)
    assert_true(local_port(client.value) != port)
    var reserved_fd = reserved.value
    reserved.value = -1
    assert_equal(close(reserved_fd), 0)
    var result = connect_loopback(client.value, port)
    if result == EINPROGRESS:
        var poller = Poller()
        assert_equal(poller.add(client.value, UInt64(101), write=True), 0)
        assert_true(poller.wait(100_000_000) > 0)
        var socket_error = 0
        assert_equal(
            get_option_int(client.value, SOL_SOCKET, SO_ERROR, socket_error), 0
        )
        assert_equal(socket_error, ECONNREFUSED)
        _ = poller^
    else:
        assert_equal(result, ECONNREFUSED)
    _ = client^
    _ = reserved^


def test_poller_errors_and_coalesced_wake() raises:
    var poller = Poller(2)
    assert_equal(poller.wait(-2), -EINVAL)
    assert_equal(poller.add(-1, UInt64(0)), EBADF)
    assert_equal(poller.add(0x7FFFFFFF, UInt64(0)), EBADF)
    assert_equal(poller.wake(), 0)
    assert_equal(poller.wake(), 0)
    assert_equal(poller.wait(100_000_000), 1)
    assert_equal(poller.event(0).filter, EVFILT_USER)
    assert_equal(poller.wait(0), 0)
    var descriptor = poller.release_descriptor()
    assert_equal(close(descriptor), 0)
    assert_equal(poller.wait(0), -EBADF)
    _ = poller^


comptime VoidPtr = Optional[Pointer[NoneType, MutUntrackedOrigin]]


struct WakeData:
    var descriptor: Int
    var error: Int

    def __init__(out self, descriptor: Int):
        self.descriptor = descriptor
        self.error = -1


def delayed_wake(argument: VoidPtr) abi("C") -> VoidPtr:
    var data = argument.value().unsafe_bitcast[WakeData]()
    sleep(0.002)
    data[].error = wake_descriptor(data[].descriptor)
    return VoidPtr()


def test_thread_wakeup() raises:
    var poller = Poller()
    var owner = OwnedPointer(WakeData(poller.wake_fd()))
    var data = owner.ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var thread = UInt(0)
    var started = external_call["pthread_create", Int32](
        Pointer(to=thread),
        VoidPtr(),
        delayed_wake,
        data.unsafe_bitcast[NoneType](),
    )
    assert_equal(started, Int32(0))
    # A distant application deadline must remain interruptible. Darwin used
    # to reject this relative timeout with EINVAL before receiving the wake.
    var count = poller.wait(0x7FFFFFFFFFFFFFFF)
    # Never unwind captured storage unless the native thread has been joined.
    var joined = external_call["pthread_join", Int32](thread, VoidPtr())
    if joined != 0:
        abort("pthread_join failed in bounded wake test")
    assert_equal(data[].error, 0)
    assert_equal(count, 1)
    assert_equal(poller.event(0).filter, EVFILT_USER)
    assert_equal(poller.wait(0), 0)
    _ = owner^
    _ = poller^


def main() raises:
    test_abi()
    test_setup_and_errors()
    test_level_readiness_and_tokens()
    test_buffered_eof_and_sigpipe()
    test_partial_write_backpressure()
    test_tcp_loopback()
    test_connect_refused()
    test_poller_errors_and_coalesced_wake()
    test_thread_wakeup()
    print(
        "PASS 9 native platform groups; level readiness, backpressure,"
        " loopback, user wake"
    )
