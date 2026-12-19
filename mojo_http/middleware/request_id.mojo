"""`RequestId`: every response says which request it answers.

    api.add_middleware(RequestId())
    ...
    log(request_id(req))            # in a handler, or a middleware after it

- The response gets `X-Request-Id` (or the field named by `header`).
- A request that brings one keeps it (`trust_incoming`, the default: a
  proxy in front has usually set it), if it is 1 to 128 visible ASCII
  characters; otherwise it gets a new one, 32 hexadecimal digits.
- New ids are for telling requests apart, in logs and across services.
  They are not secrets: each worker makes its own from a generator seeded
  from the system's entropy when it starts.
- Add it first, so that what the other middleware answer has it too.
"""

from std.ffi import c_int, external_call
from std.memory import alloc, dealloc, Layout, ThinAllocation
from std.time import perf_counter_ns

from mojo_http.http import Middleware, Request, Response, ResponseInfo

comptime _ID = "*request_id"
"""The request's id, kept beside its path parameters."""
comptime _SLOT = "*request_id_slot"
"""Where a new id was written, to use again after the request."""
comptime _LEN = 32
comptime _Bytes = Pointer[UInt8, MutUntrackedOrigin]


def request_id(req: Request) -> StringSpan[ImmUntrackedOrigin]:
    """The request's id, if `RequestId` is among the middleware in front of
    the caller; else empty. Valid until the request is over."""
    return req.param(_ID)


@always_inline
def _mix(mut state: UInt64) -> UInt64:
    """splitmix64."""
    state += 0x9E3779B97F4A7C15
    var z = state
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) * 0x94D049BB133111EB
    return z ^ (z >> 31)


struct RequestId(Copyable, Middleware):
    """See the module docs."""

    var _header: String
    var _trust: Bool
    var _slots: List[Int]
    """This worker's buffers for new ids, `_LEN` bytes each (its own)."""
    var _free: List[Int]
    var _state: UInt64

    def __init__(out self, *, header: String = "X-Request-Id", trust_incoming: Bool = True):
        self._header = header
        self._trust = trust_incoming
        self._slots = List[Int]()
        self._free = List[Int]()
        self._state = 0

    def __init__(out self, *, copy: Self):
        self._header = copy._header.copy()
        self._trust = copy._trust
        self._slots = List[Int]()
        self._free = List[Int]()
        self._state = copy._state

    def __deinit__(deinit self):
        for slot in self._slots:
            dealloc(
                ThinAllocation(unsafe_owned_ptr=_Bytes(unsafe_from_address=slot)).unsafe_with_layout(Layout[UInt8](length=_LEN))
            )

    def start(mut self, worker: Int):
        # Sixteen bytes of the system's entropy, or failing that the clock
        # and the worker: ids tell requests apart, they keep no secret.
        var seed = List[UInt64](length=2, fill=0)
        if Int(external_call["getentropy", c_int](seed.unsafe_ptr(), 16)) == 0:
            self._state = seed[0] ^ (seed[1] << 1)
        else:
            self._state = UInt64(perf_counter_ns()) ^ (UInt64(worker + 1) << 48)
        _ = seed^

    def before(mut self, req: Request, res: Response) -> Bool:
        if self._trust:
            var given = req.header(self._header)
            var n = given.byte_length()
            if n >= 1 and n <= 128:
                var visible = True
                for b in given.as_bytes():
                    if b < 33 or b > 126:
                        visible = False
                        break
                if visible:
                    req.add_param(_ID, given)
                    return True
        var slot: Int
        if len(self._free) > 0:
            slot = self._free.pop()
        else:
            var mem = alloc(Layout[UInt8](length=_LEN))
            slot = Int(mem^.unsafe_leak())
            self._slots.append(slot)
        var p = _Bytes(unsafe_from_address=slot)
        var at = 0
        for _ in range(2):
            var word = _mix(self._state)
            for _ in range(16):
                var digit = UInt8(word & 15)
                p[unsafe_offset=at] = digit + UInt8(48 if digit < 10 else 87)
                word >>= 4
                at += 1
        req._note(_SLOT, slot, 0)
        req.add_param(
            _ID,
            StringSpan[ImmUntrackedOrigin](
                unsafe_from_utf8=Span[UInt8, ImmUntrackedOrigin](
                    unsafe_ptr=Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=slot), length=_LEN
                )
            ),
        )
        return True

    def on_head(mut self, req: Request, res: Response):
        if not res.has_header(self._header):
            res.header(self._header, req.param(_ID))

    def after(mut self, req: Request, info: ResponseInfo):
        var slot = 0
        var unused = 0
        if req._noted(_SLOT, 0, slot, unused):
            self._free.append(slot)
