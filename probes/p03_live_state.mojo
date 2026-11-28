# Probe 03: which kinds of state survive a direct suspension point?
# Each case suspends 3 times via an inline awaitable and checks the result.

from std.builtin._coroutine import AnyCoroutine, Coroutine, _suspend_async, _coro_resume_fn


struct Handle(TrivialRegisterPassable):
    var raw: AnyCoroutine

    def __init__(out self, raw: AnyCoroutine):
        self.raw = raw

    def to_int(self) -> Int:
        var cell = self
        return Pointer(to=cell).unsafe_bitcast[Int]()[]

    @staticmethod
    def from_int(addr: Int) -> Handle:
        var cell = addr
        return Pointer(to=cell).unsafe_bitcast[Handle]()[]


struct Park:
    var slot: Pointer[Int, MutUntrackedOrigin]

    def __init__(out self, slot: Pointer[Int, MutUntrackedOrigin]):
        self.slot = slot

    @always_inline
    def __await__(self):
        var slot = self.slot

        @always_inline
        def body(hdl: AnyCoroutine) {var}:
            slot[] = Handle(hdl).to_int()

        _suspend_async(body)


comptime Slot = Pointer[Int, MutUntrackedOrigin]


__async def for_range(s: Slot) -> Int:
    var acc = 0
    for i in range(3):
        __await Park(s)
        acc += i + 1
    return acc  # 6


__async def for_range_start_stop(s: Slot) -> Int:
    var acc = 0
    for i in range(1, 4):
        __await Park(s)
        acc += i
    return acc  # 6


__async def for_list(s: Slot) -> Int:
    var xs: List[Int] = [1, 2, 3]
    var acc = 0
    for x in xs:
        __await Park(s)
        acc += x
    return acc  # 6


__async def for_list_index(s: Slot) -> Int:
    var xs: List[Int] = [1, 2, 3]
    var acc = 0
    var i = 0
    while i < len(xs):
        __await Park(s)
        acc += xs[i]
        i += 1
    return acc  # 6


__async def string_live(s: Slot) -> Int:
    var text = String("abc")
    __await Park(s)
    text += "def"
    __await Park(s)
    text += "g"
    __await Park(s)
    return text.byte_length() - 1  # 6


@fieldwise_init
struct Pair(Copyable):
    var a: Int
    var b: Int


__async def struct_live(s: Slot) -> Int:
    var p = Pair(1, 2)
    __await Park(s)
    p.a += 1
    __await Park(s)
    p.b += 1
    __await Park(s)
    return p.a + p.b + 1  # 6


__async def branchy(s: Slot) -> Int:
    var acc = 0
    var i = 0
    while i < 3:
        if i % 2 == 0:
            __await Park(s)
            acc += 1
        else:
            acc += 2
            __await Park(s)
        i += 1
    return acc + 2  # 1+2+1+2 = 6


__async def nested_while(s: Slot) -> Int:
    var acc = 0
    var i = 0
    while i < 3:
        var j = 0
        while j < 1:
            __await Park(s)
            acc += 2
            j += 1
        i += 1
    return acc  # 6


def drive(var coro: Coroutine[Int, ...], name: StaticString, parked: Slot):
    var result = -1
    coro._set_result_slot(Pointer(to=result))
    coro._set_noop_callback()
    _coro_resume_fn(coro._handle)
    var resumes = 0
    while parked[] != 0 and resumes < 50:
        var h = parked[]
        parked[] = 0
        _coro_resume_fn(Handle.from_int(h).raw)
        resumes += 1
    coro^._unsafe_force_deinit()
    var ok = result == 6 and resumes == 3
    print(name, ": result", result, "resumes", resumes, "->", "OK" if ok else "BROKEN")


def main():
    var parked = 0
    var s = Pointer(to=parked).unsafe_origin_cast[MutUntrackedOrigin]()
    drive(for_range(s), "for i in range(3)       ", s)
    drive(for_range_start_stop(s), "for i in range(1, 4)    ", s)
    drive(for_list(s), "for x in List           ", s)
    drive(for_list_index(s), "while i < len(list)     ", s)
    drive(string_live(s), "String live across     ", s)
    drive(struct_live(s), "struct live across     ", s)
    drive(branchy(s), "suspend in if/else      ", s)
    drive(nested_while(s), "nested while           ", s)
