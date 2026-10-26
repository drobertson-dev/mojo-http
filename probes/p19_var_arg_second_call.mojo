# Probe 19: a second method call on a mutated `var` argument reads a stale copy.
#
# `parse` takes a small register-passable reader as a `var` argument. Its
# last branch calls `body.sub(2)`, loops over the result, then calls
# `body.sub(2)` again: with optimization on (the default) the second call
# works on a copy with stale fields, so `body` doesn't advance and the
# result is garbage. `-O0` is right. Every part is needed: dropping any of
# the other five branches, or the checks in the last one, hides it.
#
# Found 2026-10-26 in mojo_http/tls/messages.mojo (a resumption ClientHello
# from OpenSSL lost its PSK binders); reduced from that by delta debugging
# and by hand. Present on Mojo 1.2.0 and on the lab's indirect19e candidate.
# Workaround: take the argument borrowed and copy it into a local.
struct Reader(ImplicitlyCopyable, TrivialRegisterPassable):
    var base: Int
    var pos: Int
    var end: Int
    var ok: Bool

    def __init__(out self, base: Int, pos: Int, end: Int):
        self.base = base
        self.pos = pos
        self.end = end
        self.ok = True

    def byte(self, i: Int) -> Int:
        return Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=self.base + i)[])

    def take(mut self, n: Int) -> Int:
        var at = self.pos
        self.pos += n
        return at

    def u8(mut self) -> Int:
        var at = self.take(1)
        return self.byte(at) if at >= 0 else 0

    def u16(mut self) -> Int:
        var at = self.take(2)
        return (self.byte(at) << 8 | self.byte(at + 1)) if at >= 0 else 0

    def sub(mut self, len_bytes: Int) -> Reader:
        var n = self.u8() if len_bytes == 1 else self.u16()
        var at = self.take(n)
        return Reader(self.base, at if at >= 0 else self.pos, at + n if at >= 0 else self.pos)


@fieldwise_init
struct Out(ImplicitlyCopyable, TrivialRegisterPassable):
    var a: Bool
    var b: Bool
    var binders_end: Int


def parse(kind: Int, var body: Reader, mut out: Out) -> Int:
    if kind == 43:
        var v = body.sub(1)
    elif kind == 10:
        out.a = True
    elif kind == 13:
        out.b = True
    elif kind == 16:
        var list = body.sub(2)
    elif kind == 0:
        var names = body.sub(2)
    elif kind == 41:
        var ids = body.sub(2)
        if not ids.ok or ids.end == ids.pos:
            return 50
        while ids.ok and ids.pos < ids.end:
            var identity = ids.sub(2)
            if not identity.ok or identity.end == identity.pos:
                return 50
        if not ids.ok:
            return 50
        var binders = body.sub(2)
        out.binders_end = binders.end
    return 0


def main():
    # identities: [len 9: [len 3: "abc"] then 4 bytes]; binders: [len 33: ...]
    var data: List[UInt8] = [0, 9, 0, 3, 97, 98, 99, 1, 2, 3, 4, 0, 33, 32]
    var out = Out(False, False, 0)
    _ = parse(41, Reader(Int(data.unsafe_ptr()), 0, len(data)), out)
    var ok = out.binders_end == 46
    print("binders end", out.binders_end, "(expect 46) ->", "OK" if ok else "BROKEN")
    _ = data^
