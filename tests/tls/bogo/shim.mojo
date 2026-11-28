# BoGo shim: mojo_http's TLS 1.3 server under BoringSSL's test runner
# (ssl/test/runner; protocol in its PORTING.md). Run with scripts/bogo.sh.
#
# For each connection (one, plus -resume-count) the shim connects to the
# runner, sends its 64-bit little-endian shim ID, and serves TLS: after the
# handshake it reads (512 bytes at a time by default) and writes everything
# back with each byte XORed with 0xff, until the peer closes, then answers
# with close_notify. Exit 0 on success, 1 on failure, 89 for anything this
# server doesn't do (client mode, unknown flags), which the runner skips.

from std.ffi import c_int, c_uint, external_call
from std.memory import alloc, Layout

from std.os import getenv
from std.sys import argv, stderr
from std.sys.info import CompilationTarget

from mojo_http.http.buffer import ByteBuf
from mojo_http.net.tcp import TcpStream, _adopt_socket
from mojo_http.net.transport import WANT_READ, WANT_WRITE, TcpTransport
from mojo_http.platform.socket import AF_INET, SOCK_STREAM, SockAddrIn, sys_close, sys_connect, sys_socket
from mojo_http.runtime import Runtime
from mojo_http.runtime._coro import suspend_into
from mojo_http.runtime.executor import current_executor
from mojo_http.runtime.io import IO_PENDING
from mojo_http.runtime.io_wait import io_begin_wait, io_slot, io_wake_check
from mojo_http.tls.messages import GroupPrefs, group_bit, sig_bit
from mojo_http.tls.session import (
    TlsConfig,
    TlsTransport,
    tls_alpn,
    tls_export,
    tls_group,
    tls_hello_retried,
    tls_is_open,
    tls_key_update,
    tls_resumed,
    tls_server_name,
    tls_shutdown,
)

comptime UNIMPLEMENTED = 89
comptime TLS13 = 772
comptime _WAIT_NS = 30_000_000_000
"""How long any one wait may take before the shim gives up."""

comptime P_CONNECT = 0
comptime P_SEND_ID = 1
comptime P_HANDSHAKE = 2
comptime P_READ = 4
comptime P_WRITE = 5
comptime P_CLOSE = 6
comptime P_DRAIN = 7
"""After our close_notify: read until the peer's."""


struct Shim(Movable):
    var port: Int
    var shim_id: Int
    var ipv6: Bool
    var resume_count: Int
    var read_size: Int
    var writes_first: Bool
    var shuts_down: Bool
    var expect_version: Int
    var expect_session_miss: Bool
    var expect_alpn: String
    var expect_server_name: String
    var expect_curve: Int
    var expect_hrr: Int
    """1: a HelloRetryRequest must have happened; 2: must not."""
    var export_len: Int
    var export_label: String
    var export_context: String
    var check_close_notify: Bool
    var key_update: Bool
    var after_write: Int
    """Where P_WRITE goes when done."""
    var drained: Bool
    """This connection's peer close_notify was read (-check-close-notify)."""
    var groups: List[Int]
    var sig_prefs: List[Int]
    var no_ticket: Bool
    var max_fragment: Int
    var rekey_after: Int
    var alpn: String
    """ALPN preference in wire format; empty for none."""
    var config: Int
    """A TlsConfig's address."""
    var executor: Int
    var conn: Int
    """Which connection: 0, then resumptions."""
    var phase: Int
    var src: Int
    var gen: Int
    var tls: Int
    var buf: ByteBuf
    var out_len: Int
    var out_done: Int
    var error: String

    def __init__(out self):
        self.port = 0
        self.shim_id = 0
        self.ipv6 = False
        self.resume_count = 0
        self.read_size = 512
        self.writes_first = False
        self.shuts_down = False
        self.expect_version = 0
        self.expect_session_miss = False
        self.expect_alpn = String()
        self.expect_server_name = String()
        self.expect_curve = 0
        self.expect_hrr = 0
        self.export_len = 0
        self.export_label = String()
        self.export_context = String()
        self.check_close_notify = False
        self.key_update = False
        self.after_write = P_READ
        self.drained = False
        self.groups = List[Int]()
        self.sig_prefs = List[Int]()
        self.no_ticket = False
        self.max_fragment = 0
        self.rekey_after = 0
        self.alpn = String()
        self.config = 0
        self.executor = 0
        self.conn = 0
        self.phase = P_CONNECT
        self.src = 0
        self.gen = 0
        self.tls = 0
        self.buf = ByteBuf(16384)
        self.out_len = 0
        self.out_done = 0
        self.error = String()


comptime ShimPtr = Pointer[Shim, MutUntrackedOrigin]


def _connect(port: Int, ipv6: Bool, executor: Int) -> TcpStream:
    """A blocking connect to the runner on loopback, then the socket is
    made nonblocking and registered (the runner is already listening)."""
    if not ipv6:
        var fd = sys_socket()
        if fd < 0:
            return TcpStream(0, 0)
        if sys_connect(fd, SockAddrIn.ipv4(0x7F000001, port)) != 0:
            _ = sys_close(fd)
            return TcpStream(0, 0)
        return _adopt_socket(fd, executor)
    # sockaddr_in6 for ::1 (macOS has a length byte before the family).
    var af6 = 30 if CompilationTarget.is_macos() else 10
    var fd = external_call["socket", c_int](c_int(af6), SOCK_STREAM, c_int(0))
    if fd < 0:
        return TcpStream(0, 0)
    var sa = Array[UInt8, 28](fill=0)
    comptime if CompilationTarget.is_macos():
        sa[0] = 28
        sa[1] = UInt8(af6)
    else:
        sa[0] = UInt8(af6)
    sa[2] = UInt8((port >> 8) & 0xFF)
    sa[3] = UInt8(port & 0xFF)
    sa[23] = 1
    var rc = external_call["connect", c_int](fd, Pointer(to=sa), c_uint(28))
    _ = sa^
    if rc != 0:
        _ = sys_close(fd)
        return TcpStream(0, 0)
    return _adopt_socket(fd, executor)


def _fail(s: ShimPtr, message: String) -> Int:
    s[].error = message
    return 1


def _wait(s: ShimPtr, code: Int) -> Int:
    """Wait for the socket as `code` (WANT_READ/WANT_WRITE) asks."""
    from mojo_http.platform.clock import monotonic_ns

    var deadline = monotonic_ns() + _WAIT_NS
    if code == WANT_WRITE:
        return io_begin_wait[True](s[].src, deadline)
    return io_begin_wait[False](s[].src, deadline)


def _after_handshake(s: ShimPtr) -> Int:
    if s[].expect_version != 0 and s[].expect_version != TLS13:
        return _fail(s, String("negotiated TLS 1.3, expected version ", s[].expect_version))
    if s[].conn > 0:
        var resumed = tls_resumed(s[].tls)
        if resumed == s[].expect_session_miss:
            return _fail(s, "session resumed unexpectedly" if resumed else "session not resumed")
    if s[].expect_alpn.byte_length() > 0 and tls_alpn(s[].tls) != s[].expect_alpn:
        return _fail(s, String("ALPN ", tls_alpn(s[].tls), ", expected ", s[].expect_alpn))
    if s[].expect_server_name.byte_length() > 0 and tls_server_name(s[].tls) != s[].expect_server_name:
        return _fail(s, String("server name ", tls_server_name(s[].tls), ", expected ", s[].expect_server_name))
    if s[].expect_curve != 0 and tls_group(s[].tls) != s[].expect_curve:
        return _fail(s, String("group ", tls_group(s[].tls), ", expected ", s[].expect_curve))
    if s[].expect_hrr != 0 and tls_hello_retried(s[].tls) != (s[].expect_hrr == 1):
        return _fail(s, "HelloRetryRequest expectation not met")
    return 0


def _initial_writes(s: ShimPtr) -> Int:
    """Queue what goes out before echoing: exported keying material, then
    "hello" for -shim-writes-first. 0, or 1 on failure."""
    s[].out_done = 0
    if s[].export_len > 0:
        s[].buf.reserve(s[].out_len + s[].export_len)
        var dst = s[].buf.write_ptr()
        var ok = tls_export(
            s[].tls,
            s[].export_label,
            Int(s[].export_context.unsafe_ptr()),
            s[].export_context.byte_length(),
            dst,
            s[].export_len,
        )
        if not ok:
            return _fail(s, "export failed")
        s[].buf.commit(s[].export_len)
        s[].out_len += s[].export_len
    if s[].writes_first:
        s[].buf.append_str("hello")
        s[].out_len += 5
    return 0


@no_inline
def shim_step(addr: Int, resumed: Bool) -> Int:
    """Advance the shim: IO_PENDING to wait, 0 when every connection is
    done, 1 on failure."""
    var s = ShimPtr(unsafe_from_address=addr)
    if resumed:
        var w = io_wake_check(s[].executor)
        if w != 0:
            return _fail(s, String("wait failed: ", w))
    while True:
        var ph = s[].phase
        if ph == P_CONNECT:
            var stream = _connect(s[].port, s[].ipv6, s[].executor)
            if not stream.is_valid():
                return _fail(s, "connect failed")
            s[].src = stream.src
            s[].gen = stream.gen
            s[].tls = TlsTransport.open(s[].src, s[].gen, s[].config)
            s[].buf.clear()
            for i in range(8):
                s[].buf.append_byte(UInt8((s[].shim_id >> (8 * i)) & 0xFF))
            s[].phase = P_SEND_ID
        elif ph == P_SEND_ID:
            var n = TcpTransport.send(s[].src, s[].gen, 0, s[].buf.read_ptr(), s[].buf.readable())
            if n < 0:
                if n == WANT_WRITE:
                    return _wait(s, n)
                return _fail(s, "sending the shim ID failed")
            s[].buf.consume(n)
            if s[].buf.readable() == 0:
                s[].buf.clear()
                s[].out_len = 0
                s[].phase = P_HANDSHAKE
        elif ph == P_HANDSHAKE:
            if tls_is_open(s[].tls):
                if _after_handshake(s) != 0:
                    return 1
                # Echo data that came with the client's Finished after any
                # initial writes: keep it at the end of the buffer.
                var early = s[].out_len
                s[].out_len = 0
                var pending = List[UInt8]()
                var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=s[].buf.read_ptr())
                for i in range(early):
                    pending.append(p[unsafe_offset=i])
                s[].buf.clear()
                if _initial_writes(s) != 0:
                    return 1
                s[].buf.append(Int(pending.unsafe_ptr()), early)
                s[].out_len += early
                _ = pending^
                if early > 0 and s[].key_update and not tls_key_update(s[].tls, False):
                    return _fail(s, "KeyUpdate failed")
                s[].after_write = P_CLOSE if s[].shuts_down else P_READ
                s[].phase = P_WRITE if s[].out_len > 0 else s[].after_write
                continue
            s[].buf.clear()
            s[].buf.reserve(s[].read_size)
            var n = TlsTransport.recv(s[].src, s[].gen, s[].tls, s[].buf.write_ptr(), s[].read_size)
            if n > 0:
                _xor(s, n)  # data right after the client's Finished: echo it
            elif n == WANT_READ or n == WANT_WRITE:
                return _wait(s, n)
            else:
                return _fail(s, String("handshake failed (", n, ")"))
        elif ph == P_READ:
            s[].buf.clear()
            s[].buf.reserve(s[].read_size)
            var n = TlsTransport.recv(s[].src, s[].gen, s[].tls, s[].buf.write_ptr(), s[].read_size)
            if n > 0:
                _xor(s, n)
                if s[].key_update and not tls_key_update(s[].tls, False):
                    return _fail(s, "KeyUpdate failed")
                s[].after_write = P_READ
                s[].phase = P_WRITE
            elif n == 0:
                s[].phase = P_CLOSE  # the peer closed
            elif n == WANT_READ or n == WANT_WRITE:
                return _wait(s, n)
            else:
                return _fail(s, String("read failed (", n, ")"))
        elif ph == P_WRITE:
            var n = TlsTransport.send(
                s[].src, s[].gen, s[].tls, s[].buf.read_ptr() + s[].out_done, s[].out_len - s[].out_done
            )
            if n >= 0:
                s[].out_done += n
                if s[].out_done == s[].out_len:
                    s[].out_len = 0
                    s[].phase = s[].after_write
            elif n == WANT_READ or n == WANT_WRITE:
                return _wait(s, n)
            else:
                return _fail(s, String("write failed (", n, ")"))
        elif ph == P_CLOSE and s[].shuts_down and s[].check_close_notify and not s[].drained:
            var r = tls_shutdown(s[].src, s[].gen, s[].tls)
            if r == WANT_WRITE:
                return _wait(s, r)
            if r != 1:
                return _fail(s, "close_notify failed")
            s[].phase = P_DRAIN
        elif ph == P_DRAIN:
            s[].buf.clear()
            s[].buf.reserve(s[].read_size)
            var n = TlsTransport.recv(s[].src, s[].gen, s[].tls, s[].buf.write_ptr(), s[].read_size)
            if n == WANT_READ or n == WANT_WRITE:
                return _wait(s, n)
            if n != 0:
                return _fail(s, String("no close_notify from the peer (", n, ")"))
            s[].drained = True
            s[].phase = P_CLOSE
        else:  # P_CLOSE: close_notify, then the next connection
            TlsTransport.close(s[].src, s[].gen, s[].tls)
            s[].tls = 0
            s[].drained = False
            s[].conn += 1
            if s[].conn > s[].resume_count:
                return 0
            s[].phase = P_CONNECT


def _xor(s: ShimPtr, n: Int):
    s[].buf.commit(n)
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=s[].buf.read_ptr())
    for i in range(n):
        p[unsafe_offset=i] ^= 0xFF
    s[].out_len = n
    s[].out_done = 0


__async def run(addr: Int) -> Int:
    var code = shim_step(addr, False)
    while code == IO_PENDING:
        suspend_into(io_slot(ShimPtr(unsafe_from_address=addr)[].executor))
        code = shim_step(addr, True)
    return code


@no_inline
def _set_executor(addr: Int):
    ShimPtr(unsafe_from_address=addr)[].executor = Int(current_executor())


__async def main_task(addr: Int) -> Int:
    _set_executor(addr)
    return __await run(addr)


def read_file(path: StringSpan) raises -> String:
    with open(path, "r") as f:
        return f.read()


def parse_args(mut s: Shim, mut cert: String, mut key: String) raises -> Int:
    """Read the flags: 0, or the exit code to stop with (89 for anything
    not implemented, after naming it on stderr)."""
    var args = argv()
    var server = False
    var unknown = List[String]()
    var i = 1
    while i < len(args):
        var a = String(args[i])
        var value = String(args[i + 1]) if i + 1 < len(args) else String()
        if a == "-is-handshaker-supported":
            print("No")
            return -1  # handled: exit 0
        elif a == "-server":
            server = True
        elif a == "-async":
            pass  # every wait here is asynchronous anyway
        elif a == "-ipv6":
            s.ipv6 = True
        elif a == "-shim-writes-first":
            s.writes_first = True
        elif a == "-shim-shuts-down":
            s.shuts_down = True
        elif a == "-expect-session-miss":
            s.expect_session_miss = True
        elif a == "-port":
            s.port = Int(value)
            i += 1
        elif a == "-shim-id":
            s.shim_id = Int(value)
            i += 1
        elif a == "-resume-count":
            s.resume_count = Int(value)
            i += 1
        elif a == "-read-size":
            s.read_size = min(Int(value), 16384)
            i += 1
        elif a == "-expect-version":
            s.expect_version = Int(value)
            i += 1
        elif a == "-min-version":
            if Int(value) > TLS13:
                return _unimplemented(a + " " + value)
            i += 1
        elif a == "-max-version":
            if Int(value) < TLS13:
                return _unimplemented(a + " " + value)  # TLS 1.3 only
            i += 1
        elif a == "-cert-file":
            cert = read_file(value)
            i += 1
        elif a == "-key-file":
            key = read_file(value)
            i += 1
        elif a == "-expect-alpn":
            s.expect_alpn = value
            i += 1
        elif a == "-implicit-handshake":
            pass  # the handshake always runs on the first read
        elif a == "-no-tls12" or a == "-no-tls11" or a == "-no-tls1":
            pass  # never supported
        elif a == "-no-tls13":
            return _unimplemented(a)
        elif a == "-select-alpn":
            s.alpn = String(chr(value.byte_length()), value)
            i += 1
        elif a == "-decline-alpn":
            s.alpn = String()
        elif a == "-reject-alpn":
            s.alpn = String("\x01", chr(0))  # a protocol no client offers: no_application_protocol
        elif a == "-expect-server-name":
            s.expect_server_name = value
            i += 1
        elif a == "-curves":
            s.groups.append(Int(value))
            i += 1
        elif a == "-expect-curve-id":
            s.expect_curve = Int(value)
            i += 1
        elif a == "-expect-hrr":
            s.expect_hrr = 1
        elif a == "-expect-no-hrr":
            s.expect_hrr = 2
        elif a == "-signing-prefs":
            s.sig_prefs.append(Int(value))
            i += 1
        elif a == "-no-ticket":
            s.no_ticket = True
        elif a == "-max-send-fragment":
            s.max_fragment = Int(value)
            i += 1
        elif a == "-export-keying-material":
            s.export_len = Int(value)
            i += 1
        elif a == "-export-label":
            s.export_label = value
            i += 1
        elif a == "-export-context":
            s.export_context = value
            i += 1
        elif a == "-use-export-context":
            pass  # no context and an empty one are the same in TLS 1.3
        elif a == "-check-close-notify":
            s.check_close_notify = True
        elif a == "-key-update":
            s.key_update = True
        elif a == "-rekey-after":
            s.rekey_after = Int(value)  # not a BoGo flag: for the local rekey check
            i += 1
        else:
            unknown.append(a)  # (a value after it is taken for a flag too: harmless)
        i += 1
    if not server:
        return _unimplemented("client mode")
    if len(unknown) > 0:
        for u in unknown:
            _ = _unimplemented(u)
        return UNIMPLEMENTED
    return 0


def _configure(s: ShimPtr, config: Int) -> Int:
    """Apply the flags that are server settings to the TlsConfig at
    `config`. 89 when a list names nothing this server can use."""
    var c = Pointer[TlsConfig, MutUntrackedOrigin](unsafe_from_address=config)
    c[].alpn = s[].alpn
    c[].issue_tickets = not s[].no_ticket
    if s[].max_fragment > 0:
        c[].max_fragment = min(s[].max_fragment, 16384)
    if s[].rekey_after > 0:
        c[].rekey_after = s[].rekey_after
    if len(s[].groups) > 0:
        var g = List[Int]()
        for id in s[].groups:
            if group_bit(id) != 0 and len(g) < 3:
                g.append(id)
        if len(g) == 0:
            return _unimplemented("-curves without a group this server has")
        while len(g) < 3:
            g.append(0)
        c[].groups = GroupPrefs(g[0], g[1], g[2])
    if len(s[].sig_prefs) > 0:
        var mask = 0
        for id in s[].sig_prefs:
            mask |= sig_bit(id)
        c[].sig_mask = mask
    return 0


def _unimplemented(what: String) -> Int:
    print("unimplemented:", what, file=stderr)
    # BOGO_SHIM_LOG: a file collecting what was asked for (scripts/bogo.sh
    # counts it).
    var log = getenv("BOGO_SHIM_LOG")
    if log.byte_length() > 0:
        try:
            with open(log, "a") as f:
                f.write(what, "\n")
        except:
            pass
    return UNIMPLEMENTED


def main() raises:
    var mem = alloc(Layout[Shim].single())
    mem.unsafe_ptr().unsafe_write(Shim())
    var addr = Int(mem^.unsafe_leak())
    var s = ShimPtr(unsafe_from_address=addr)
    var cert = String()
    var key = String()
    var code = parse_args(s[], cert, key)
    if code == -1:
        return
    if code != 0:
        _exit(code)
    var cfg = alloc(Layout[TlsConfig].single())
    try:
        cfg.unsafe_ptr().unsafe_write(TlsConfig(cert, key, ""))
    except e:
        _ = _unimplemented(String("certificate: ", e))
        _exit(UNIMPLEMENTED)
    if _configure(s, Int(cfg.unsafe_ptr())) != 0:
        _exit(UNIMPLEMENTED)
    s[].config = Int(cfg^.unsafe_leak())
    var rt = Runtime()
    code = rt.block_on(main_task(addr))
    if code != 0:
        print("shim:", s[].error, file=stderr)
        _exit(1)


def _exit(code: Int):
    external_call["exit", NoneType](c_int(code))
