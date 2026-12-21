# UDP sockets (`mojo_http/net/udp.mojo`): datagrams both ways on IPv4 and
# IPv6 loopback, the sender's address, `wait` waking for a datagram and
# timing out without one.
#
# Shaped as a QUIC server loop is: the work is a synchronous step over
# state in memory, and the coroutine only waits, in one loop it leaves by
# returning (docs/ASYNC-ENVELOPE.md, rules 3, 6 and 7).

from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.testing import assert_equal, TestSuite

from mojo_http.net.udp import NO_DATAGRAM, PEER_SIZE, UdpSocket, udp_bound_fd
from mojo_http.platform.socket import Ipv6, SockAddrIn6, parse_ipv4, parse_ipv6
from mojo_http.runtime import Runtime, now_ns
from mojo_http.runtime.io import ERR_TIMED_OUT

comptime BUF = 2048
comptime WAIT_A = -1
comptime WAIT_B = -2


struct State(Movable):
    var a: UdpSocket
    var b: UdpSocket
    var phase: Int
    var deadline: Int
    var waited: Int
    """The last wait's result."""
    var sent: Int
    var buf: List[UInt8]
    var peer: List[UInt8]
    var to_b: List[UInt8]

    def __init__(out self, a: UdpSocket, b: UdpSocket):
        self.a = a
        self.b = b
        self.phase = 0
        self.deadline = 0
        self.waited = 0
        self.sent = 0
        self.buf = List[UInt8](length=BUF, fill=0)
        self.peer = List[UInt8](length=PEER_SIZE, fill=0)
        self.to_b = List[UInt8](length=PEER_SIZE, fill=0)


comptime StatePtr = Pointer[State, MutUntrackedOrigin]


def bind(host: StringSpan) -> UdpSocket:
    try:
        return UdpSocket.bind(host, 0)
    except:
        return UdpSocket(0, 0)


def put_text(dst: Int, text: StringSpan) -> Int:
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst)
    var b = text.as_bytes()
    for i in range(len(b)):
        p[unsafe_offset=i] = b[i]
    return len(b)


def port_at(addr: Int) -> Int:
    return Pointer[SockAddrIn6, ImmUntrackedOrigin](unsafe_from_address=addr)[].port()


@no_inline
def step(addr: Int) -> Int:
    """Move the exchange on as far as it goes without waiting: WAIT_A or
    WAIT_B to wait on that socket (until `deadline`), or the result (0, or
    the step that failed)."""
    var s = StatePtr(unsafe_from_address=addr)
    var buf = Int(s[].buf.unsafe_ptr())
    var peer = Int(s[].peer.unsafe_ptr())
    if s[].phase == 0:  # nothing waiting for b yet; send it a datagram
        if s[].b.recv_from(buf, BUF, peer) != NO_DATAGRAM:
            return 2
        s[].sent = put_text(buf, "ping over udp")
        if s[].a.send_to(buf, s[].sent, Int(s[].to_b.unsafe_ptr())) != s[].sent:
            return 3
        s[].deadline = now_ns() + 2_000_000_000
        s[].phase = 1
    if s[].phase == 1:  # b receives it and answers
        var got = s[].b.recv_from(buf, BUF, peer)
        if got == NO_DATAGRAM:
            return 4 if s[].waited != 0 else WAIT_B
        if got != s[].sent or port_at(peer) != s[].a.local_port():
            return 5
        if s[].b.send_to(buf, put_text(buf, "pong"), peer) != 4:
            return 6
        s[].waited = 0
        s[].phase = 2
    if s[].phase == 2:  # a receives the answer
        var got = s[].a.recv_from(buf, BUF, peer)
        if got == NO_DATAGRAM:
            return 7 if s[].waited != 0 else WAIT_A
        if got != 4 or Int(s[].buf[0]) != ord("p") or port_at(peer) != s[].b.local_port():
            return 8
        s[].deadline = now_ns() + 50_000_000
        s[].waited = 0
        s[].phase = 3
    # Nothing more: a's wait must time out.
    if s[].a.recv_from(buf, BUF, peer) != NO_DATAGRAM:
        return 9
    if s[].phase == 4:
        return 0 if s[].waited == ERR_TIMED_OUT else 10
    s[].phase = 4
    return WAIT_A


@no_inline
def socket_src(addr: Int, which: Int) -> Int:
    var s = StatePtr(unsafe_from_address=addr)
    return s[].a.src if which == WAIT_A else s[].b.src


@no_inline
def socket_gen(addr: Int, which: Int) -> Int:
    var s = StatePtr(unsafe_from_address=addr)
    return s[].a.gen if which == WAIT_A else s[].b.gen


@no_inline
def deadline_of(addr: Int) -> Int:
    return StatePtr(unsafe_from_address=addr)[].deadline


@no_inline
def note_wait(addr: Int, result: Int):
    StatePtr(unsafe_from_address=addr)[].waited = result


@always_inline
__async def drive(addr: Int) -> Int:
    while True:
        var r = step(addr)
        if r >= 0:
            return r
        var w = __await UdpSocket(socket_src(addr, r), socket_gen(addr, r)).wait(deadline_of(addr))
        note_wait(addr, w)


@no_inline
def setup(host: StringSpan) -> Int:
    """The state, on the heap (0 if a socket couldn't be bound)."""
    var a = bind(host)
    var b = bind(host)
    if a.src == 0 or b.src == 0:
        return 0
    var mem = alloc(Layout[State].single())
    mem.unsafe_ptr().unsafe_write(State(a, b))
    var addr = Int(mem^.unsafe_leak())
    var s = StatePtr(unsafe_from_address=addr)
    var v6 = Ipv6(0, 0)
    var target: SockAddrIn6
    if parse_ipv6(host, v6):
        target = SockAddrIn6.ipv6(v6, b.local_port())
    else:
        target = SockAddrIn6.ipv4(UInt32(parse_ipv4(host)), b.local_port())
    Pointer[SockAddrIn6, MutUntrackedOrigin](unsafe_from_address=Int(s[].to_b.unsafe_ptr()))[] = target
    return addr


@no_inline
def teardown(addr: Int):
    var s = StatePtr(unsafe_from_address=addr)
    s[].a.close()
    s[].b.close()
    s.unsafe_deinit_pointee()
    dealloc(ThinAllocation(unsafe_owned_ptr=s).unsafe_with_layout(Layout[State].single()))


__async def run(host: String) -> Int:
    var addr = setup(host)
    if addr == 0:
        return 1
    var code = __await drive(addr)
    teardown(addr)
    return code


def test_ipv4() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(run("127.0.0.1")), 0)


def test_ipv6() raises:
    var rt = Runtime()
    assert_equal(rt.block_on(run("::1")), 0)


def test_borrowed_socket() raises:
    var rt = Runtime()
    var fd = udp_bound_fd("127.0.0.1", 0)
    var first = UdpSocket._register(rt.executor(), fd, borrowed=True)
    var port = first.local_port()
    first.close()
    var second = UdpSocket.adopt(rt.executor(), fd)
    first.close()  # a stale handle must leave the new registration alone
    assert_equal(second.local_port(), port)
    second.close()
    _ = rt.executor()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
