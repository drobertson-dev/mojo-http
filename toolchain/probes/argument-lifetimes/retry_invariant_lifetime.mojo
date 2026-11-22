"""Retained pre-workaround HRR cursor lifetime shape; prints 6, not 2."""
from net.packet import Packet
from net.tls.messages import _Reader, ClientHello, MAX_CLIENT_HELLO, EXT_KEY_SHARE, EXT_PRE_SHARED_KEY, EXT_EARLY_DATA, EXT_PADDING
@no_inline
def hello_invariant(msg: Int, ch: ClientHello, mut out: Packet):
    """Serialize fields which a retry must preserve (RFC 8446 4.1.2).

    PSKs are ignored because this profile never selects one. The session
    separately requires exactly the requested share and no second early_data.
    """
    out.clear()
    out.append(msg + 4, ch.fixed_end - 4)
    var exts = _Reader(msg, ch.fixed_end, MAX_CLIENT_HELLO)
    var n = exts.u16()
    exts.end = exts.pos + n
    while exts.pos < exts.end:
        var start = exts.pos
        var kind = exts.u16()
        _ = exts.sub(2)
        if kind == EXT_KEY_SHARE:
            # Retry replaces the share contents, not its extension position.
            out.append(msg + start, 2)
        elif kind not in (
            EXT_PRE_SHARED_KEY,
            EXT_EARLY_DATA,
            EXT_PADDING,
        ):
            out.append(msg + start, exts.pos - start)

def main():
    var data: List[UInt8] = [1, 0, 0, 8, 3, 3, 0, 4, 0, 46, 0, 0]
    var ch = ClientHello.empty()
    ch.fixed_end = 6
    var out = Packet()
    hello_invariant(Int(data.unsafe_ptr()), ch, out)
    print(out.readable())
    _ = data^
