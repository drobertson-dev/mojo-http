"""Byte transports under a connection: plain TCP, and TLS over it.

A transport moves bytes between a connection's buffers and its socket. It
never waits: when it can't make progress it says which way the socket must
become ready (`WANT_READ` or `WANT_WRITE`), and the connection waits for
that with the runtime (`io_begin_wait`). A TLS transport can need either
direction from either call (a handshake flight to send while the caller
wants to read), which is why both answers exist for both calls.

Connections hold a `TransportOps` table of synchronous functions,
instantiated from a `Transport` at compile time (`transport_ops[T]()`), so
the code above the transport stays non-generic and each listener can use a
different transport. The indirect call costs nanoseconds against system
calls of about half a microsecond.
"""

from mojo_http.platform.socket import EAGAIN, EINTR, errno, sys_recv, sys_send
from mojo_http.runtime.executor import exec_at
from mojo_http.http.buffer import ByteBuf
from mojo_http.runtime.io import ERR_CLOSED, URING_NOT_YET, errno_code, src_at

from .tcp import TcpStream

comptime WANT_READ = -(1 << 58)
"""No progress until the socket is readable."""
comptime WANT_WRITE = -(1 << 57)
"""No progress until the socket is writable."""

comptime LINGER_NS = 1_000_000_000
comptime LINGER_BYTES = 1 << 20
"""A lingering close: after its last output a connection ends its sending
side (`Transport.shutdown`), then reads and drops input until the peer
closes, for up to LINGER_NS or LINGER_BYTES. Closing with input unread
makes the kernel reset the connection, and the reset throws away what is
still in our send buffer: the end of a response, a GOAWAY, an alert
(RFC 9112 9.6, runtime finding R13)."""

comptime PROTO_UNKNOWN = 0
"""The transport didn't negotiate an application protocol (plain TCP, or
TLS without ALPN, or a handshake still in progress)."""
comptime PROTO_HTTP11 = 1
comptime PROTO_H2 = 2


trait Transport:
    """Bytes over one connection's socket (`src`, `gen`: the runtime's
    source and its generation), with per-connection `state` from `open`."""

    @staticmethod
    def open(src: Int, gen: Int, config: Int) -> Int:
        """Per-connection state (an address, or 0 if none), given the
        listener's transport `config`; -1 if the connection can't be used."""
        ...

    @staticmethod
    def recv(src: Int, gen: Int, state: Int, dst: Int, room: Int) -> Int:
        """Read up to `room` bytes to `dst`: the count (> 0), 0 at end of
        input, `WANT_READ`/`WANT_WRITE`, or an error code."""
        ...

    @staticmethod
    def queued(src: Int, gen: Int, state: Int) -> Int:
        """A size hint for the next read, or -1 if unknown. A transport
        may count queued bytes that include framing. Always use `recv`
        to determine readiness, the actual count and end of input."""
        ...

    @staticmethod
    def send(src: Int, gen: Int, state: Int, data: Int, n: Int) -> Int:
        """Write up to `n` bytes from `data`: how many were taken (>= 0),
        `WANT_WRITE`/`WANT_READ`, or an error code."""
        ...

    @staticmethod
    def expect(src: Int, gen: Int, state: Int, n: Int):
        """The caller is about to send `n` bytes in several pieces: a
        transport that queues them takes room for them all at once."""
        ...

    @staticmethod
    def record_room(state: Int) -> Int:
        """The most one `send_pieces` carries; 0 if this transport has no
        records."""
        ...

    @staticmethod
    def send_pieces(src: Int, gen: Int, state: Int, pieces: Int, count: Int, n: Int) -> Int:
        """Send `count` pieces, (address, length) Int pairs at `pieces`, `n`
        bytes in all (at most `record_room`), as one record, from where they
        are: `n` once taken, `WANT_WRITE`/`WANT_READ`, or an error code."""
        ...

    @staticmethod
    def shutdown(src: Int, gen: Int, state: Int) -> Int:
        """End our sending side for a lingering close: what the transport
        owes first (TLS: close_notify), then the FIN; `recv` keeps working
        until the peer closes. 1 when done, `WANT_WRITE`/`WANT_READ` (call
        again), or an error."""
        ...

    @staticmethod
    def close(src: Int, gen: Int, state: Int):
        """Close the connection and release `state`."""
        ...

    @staticmethod
    def protocol(state: Int) -> Int:
        """The application protocol negotiated so far (ALPN): PROTO_*."""
        ...


@fieldwise_init
struct TransportOps(ImplicitlyCopyable, TrivialRegisterPassable):
    """A `Transport`'s functions, for calling without its type."""

    var open: def(Int, Int, Int) thin -> Int
    var recv: def(Int, Int, Int, Int, Int) thin -> Int
    var queued: def(Int, Int, Int) thin -> Int
    var send: def(Int, Int, Int, Int, Int) thin -> Int
    var expect: def(Int, Int, Int, Int) thin -> None
    var record_room: def(Int) thin -> Int
    var send_pieces: def(Int, Int, Int, Int, Int, Int) thin -> Int
    var shutdown: def(Int, Int, Int) thin -> Int
    var close: def(Int, Int, Int) thin -> None
    var protocol: def(Int) thin -> Int


def transport_ops[T: Transport]() -> TransportOps:
    return TransportOps(
        T.open, T.recv, T.queued, T.send, T.expect, T.record_room, T.send_pieces, T.shutdown, T.close, T.protocol
    )


struct TcpTransport(Transport):
    """Plain TCP over the runtime's edge-triggered readiness flags."""

    @staticmethod
    def open(src: Int, gen: Int, config: Int) -> Int:
        return 0

    @staticmethod
    def recv(src: Int, gen: Int, state: Int, dst: Int, room: Int) -> Int:
        var s = src_at(src)
        if s[].gen != gen or not s[].open:
            return ERR_CLOSED
        if s[].uring:
            var r = exec_at(s[].executor)[].io.uring_recv(src, dst, room)
            return WANT_READ if r == URING_NOT_YET else r
        while True:
            if not s[].readable:
                return WANT_READ
            var n = sys_recv(Int32(s[].fd), dst, room)
            if n > 0:
                if n < room and not s[].hup and not s[].err:
                    s[].readable = False  # drained (edge-triggered; see tcp.mojo)
                return n
            if n == 0:
                return 0
            var e = errno()
            if e == EAGAIN:
                s[].readable = False
            elif e != EINTR:
                return errno_code(e)

    @staticmethod
    def queued(src: Int, gen: Int, state: Int) -> Int:
        var s = src_at(src)
        if s[].gen != gen or not s[].open or not s[].uring:
            return -1
        return exec_at(s[].executor)[].io.uring_queued(src)

    @staticmethod
    def send_room(src: Int, gen: Int, n: Int) -> Int:
        """Room for `n` bytes to be written in place at the end of the
        connection's send queue (io_uring's write-behind): their address
        (> 0), `WANT_WRITE`, or an error code; 0 if the connection has no
        such queue (then write with `send`). `send_commit` sends them."""
        var s = src_at(src)
        if s[].gen != gen or not s[].open:
            return ERR_CLOSED
        if not s[].uring:
            return 0
        var r = exec_at(s[].executor)[].io.uring_tx_room(src, n)
        return WANT_WRITE if r == URING_NOT_YET else r

    @staticmethod
    def send_commit(src: Int, gen: Int, used: Int):
        """After `send_room`: the first `used` bytes are written; send
        them."""
        var s = src_at(src)
        exec_at(s[].executor)[].io.uring_tx_commit(src, used)

    @staticmethod
    def expect(src: Int, gen: Int, state: Int, n: Int):
        var s = src_at(src)
        if s[].gen == gen and s[].open and s[].uring:
            exec_at(s[].executor)[].io.uring_tx_expect(src, n)

    @staticmethod
    def send_buf(src: Int, gen: Int, mut buf: ByteBuf) -> Int:
        """Send a buffer's unread bytes, taking what's taken out of it: on
        io_uring by swapping it for the empty send queue when nothing is
        queued (no copy: `buf` comes back empty, with the queue's old
        storage), else by copying as `send` does. How many bytes,
        `WANT_WRITE`, or an error code."""
        var s = src_at(src)
        if s[].gen != gen or not s[].open:
            return ERR_CLOSED
        if s[].uring:
            var r = exec_at(s[].executor)[].io.uring_send_buf(src, buf)
            return WANT_WRITE if r == URING_NOT_YET else r
        var k = TcpTransport.send(src, gen, 0, buf.read_ptr(), buf.readable())
        if k > 0:
            buf.consume(k)
        return k

    @staticmethod
    def send(src: Int, gen: Int, state: Int, data: Int, n: Int) -> Int:
        var s = src_at(src)
        if s[].gen != gen or not s[].open:
            return ERR_CLOSED
        if s[].uring:
            var r = exec_at(s[].executor)[].io.uring_send(src, data, n)
            return WANT_WRITE if r == URING_NOT_YET else r
        while True:
            if not s[].writable:
                return WANT_WRITE
            var k = sys_send(Int32(s[].fd), data, n)
            if k >= 0:
                if k < n and not s[].hup and not s[].err:
                    s[].writable = False
                return k
            var e = errno()
            if e == EAGAIN:
                s[].writable = False
            elif e != EINTR:
                return errno_code(e)

    @staticmethod
    def record_room(state: Int) -> Int:
        return 0

    @staticmethod
    def send_pieces(src: Int, gen: Int, state: Int, pieces: Int, count: Int, n: Int) -> Int:
        return ERR_CLOSED  # no records: `record_room` said so

    @staticmethod
    def shutdown(src: Int, gen: Int, state: Int) -> Int:
        TcpStream(src, gen).shutdown_write()
        return 1

    @staticmethod
    def close(src: Int, gen: Int, state: Int):
        TcpStream(src, gen).close()

    @staticmethod
    def protocol(state: Int) -> Int:
        return PROTO_UNKNOWN
