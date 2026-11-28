"""Name lookups for the outbound client: the platform's `getaddrinfo`, on a
thread of its own, so a slow resolver blocks no executor. The waiting task
waits on a `Notice` with the request's deadline; a lookup it stops waiting
for (the deadline, cancellation) runs on and frees itself.

    var lookup = start_lookup("example.com")       # 0 for an IP literal
    var st = __await wait_notice_until(lookup, deadline)
    ... lookup_addresses(lookup), then release_lookup(lookup)

Each lookup is one thread. The pool's capacity bounds how many a client
starts at once; a lookup past its deadline still holds its thread until
the resolver returns, as with any blocking `getaddrinfo`."""

from std.atomic import Atomic, Ordering
from std.ffi import c_int, external_call
from std.memory import dealloc, Layout, ThinAllocation
from std.memory.alloc import unsafe_alloc
from std.sys.info import CompilationTarget

from mojo_http.platform.socket import AF_INET, AF_INET6, Ipv6
from mojo_http.platform.thread import spawn_thread
from mojo_http.runtime.notice import Notice, post_notice

comptime _SOCK_STREAM = c_int(1)
comptime _AI_ADDR = 32 if CompilationTarget.is_macos() else 24
"""`struct addrinfo`'s `ai_addr` offset (macOS puts `ai_canonname` first)."""
comptime _AI_NEXT = 40
comptime _AI_FAMILY = 4


struct Lookup(Movable):
    """A lookup's state, shared by the waiting task and the lookup's thread
    until both let go (`refs`)."""

    var notice: Notice
    var refs: Atomic[Int]
    var name: List[UInt8]
    """The name, NUL-terminated."""
    var ips: List[Int]
    """Each address: IPv4 (host order), or IPV6 (-2) for `v6s`' entry."""
    var v6s: List[Ipv6]
    var code: Int
    """0, or `getaddrinfo`'s error."""

    def __init__(out self, name: StringSpan):
        self.notice = Notice()
        self.refs = Atomic[Int](2)
        self.name = List[UInt8](name.as_bytes())
        self.name.append(0)
        self.ips = List[Int]()
        self.v6s = List[Ipv6]()
        self.code = 0


comptime _LookupPtr = Pointer[Lookup, MutUntrackedOrigin]


def _load_u16(p: Int) -> Int:
    return Int(Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)[]) | (
        Int(Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p + 1)[]) << 8
    )


def _byte(p: Int) -> Int:
    return Int(Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)[])


def _load_ptr(p: Int) -> Int:
    return Pointer[Int, MutUntrackedOrigin](unsafe_from_address=p)[]


def _resolve(addr: Int):
    """On the lookup's thread: `getaddrinfo`, its stream addresses kept in
    its order; then the notice posted, and the thread's reference let go."""
    var lk = _LookupPtr(unsafe_from_address=addr)
    var hints = List[UInt8](length=64, fill=0)
    Pointer[c_int, MutUntrackedOrigin](unsafe_from_address=Int(hints.unsafe_ptr()) + 8)[] = _SOCK_STREAM
    var res = 0
    var rc = external_call["getaddrinfo", c_int](lk[].name.unsafe_ptr(), Int(0), hints.unsafe_ptr(), Pointer(to=res))
    _ = hints^
    if rc != 0:
        lk[].code = Int(rc)
    else:
        var ai = res
        while ai != 0:
            var family = Int(Pointer[c_int, MutUntrackedOrigin](unsafe_from_address=ai + _AI_FAMILY)[])
            var sa = _load_ptr(ai + _AI_ADDR)
            if sa != 0 and family == Int(AF_INET):
                var ip = (_byte(sa + 4) << 24) | (_byte(sa + 5) << 16) | (_byte(sa + 6) << 8) | _byte(sa + 7)
                lk[].ips.append(ip)
                lk[].v6s.append(Ipv6(0, 0))
            elif sa != 0 and family == Int(AF_INET6):
                var hi = UInt64(0)
                var lo = UInt64(0)
                for k in range(8):
                    hi = (hi << 8) | UInt64(_byte(sa + 8 + k))
                    lo = (lo << 8) | UInt64(_byte(sa + 16 + k))
                lk[].ips.append(-2)
                lk[].v6s.append(Ipv6(hi, lo))
            ai = _load_ptr(ai + _AI_NEXT)
        external_call["freeaddrinfo", NoneType](res)
        if len(lk[].ips) == 0:
            lk[].code = -1
    post_notice(Int(Pointer(to=lk[].notice)))
    release_lookup(addr)


def start_lookup(name: StringSpan) -> Int:
    """Start looking `name` up; the `Lookup`'s address, whose notice
    (`lookup_notice`) is posted when it is done. Release it after."""
    var p = unsafe_alloc[Lookup](1)
    p.unsafe_write(Lookup(name))
    var addr = Int(p)
    spawn_thread(_resolve, addr).detach()
    return addr


def lookup_notice(addr: Int) -> Int:
    return Int(Pointer(to=_LookupPtr(unsafe_from_address=addr)[].notice))


def lookup_failed(addr: Int) -> Int:
    """0, or why the lookup failed (`getaddrinfo`'s code; -1: no stream
    address). Read only after its notice is posted."""
    return _LookupPtr(unsafe_from_address=addr)[].code


def lookup_count(addr: Int) -> Int:
    return len(_LookupPtr(unsafe_from_address=addr)[].ips)


def lookup_ip(addr: Int, i: Int) -> Int:
    return _LookupPtr(unsafe_from_address=addr)[].ips[i]


def lookup_v6(addr: Int, i: Int) -> Ipv6:
    return _LookupPtr(unsafe_from_address=addr)[].v6s[i]


def release_lookup(addr: Int):
    """Let go of a lookup: its memory is freed once both sides have."""
    var lk = _LookupPtr(unsafe_from_address=addr)
    if lk[].refs.fetch_sub[ordering=Ordering.ACQUIRE_RELEASE](1) == 1:
        lk.unsafe_deinit_pointee()
        dealloc(ThinAllocation(unsafe_owned_ptr=lk).unsafe_with_layout(Layout[Lookup].single()))
