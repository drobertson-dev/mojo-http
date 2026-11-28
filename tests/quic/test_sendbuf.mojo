# A QUIC send stream's bytes (`mojo_http/quic/sendbuf.mojo`): chunks in
# order, lost bytes first, out-of-order acknowledgments, FIN; and bytes
# from shared blocks, by reference.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.http.shared import shared_bytes, shared_new, shared_release
from mojo_http.quic.sendbuf import SendBuffer


def write(mut s: SendBuffer, text: StringSpan):
    s.write(Int(text.unsafe_ptr()), text.byte_length())


def chunk(mut s: SendBuffer, room: Int) -> String:
    """The next chunk as "offset+len:bytes", marked sent; "" if none."""
    var off = 0
    var n = 0
    if not s.next_chunk(room, off, n):
        return ""
    var text = String(off, "+", n, ":")
    for i in range(n):
        text += chr(Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=s.at(off) + i)[]))
    if s.fin_with(off, n):
        text += "|fin"
    s.sent(off, n)
    return text^


def test_chunks_loss_and_acks() raises:
    var s = SendBuffer()
    write(s, "abcdefghij")
    assert_equal(chunk(s, 4), "0+4:abcd")
    assert_equal(chunk(s, 4), "4+4:efgh")
    write(s, "klmn")
    s.finish()
    assert_equal(chunk(s, 100), "8+6:ijklmn|fin")
    assert_equal(chunk(s, 100), "")
    s.on_acked(4, 4, False)  # out of order: 0-3 still kept
    assert_equal(s.base, 0)
    s.on_lost(0, 4, False)
    s.on_lost(8, 6, True)
    assert_equal(chunk(s, 3), "0+3:abc")  # lost bytes first, in pieces
    assert_equal(chunk(s, 3), "3+1:d")
    assert_equal(chunk(s, 100), "8+6:ijklmn|fin")
    s.on_acked(0, 4, False)
    assert_equal(s.base, 8)  # 0-7 acknowledged: dropped
    assert_false(s.all_acked())
    s.on_acked(8, 6, True)
    assert_true(s.all_acked())
    assert_false(s.has_data())


def test_lost_after_partly_acked() raises:
    var s = SendBuffer()
    write(s, "0123456789")
    assert_equal(chunk(s, 10), "0+10:0123456789")
    s.on_acked(2, 3, False)  # 2-4 arrived by another packet
    s.on_lost(0, 10, False)
    assert_equal(chunk(s, 100), "0+2:01")
    assert_equal(chunk(s, 100), "5+5:56789")
    assert_equal(chunk(s, 100), "")


def test_fin_alone() raises:
    var s = SendBuffer()
    write(s, "xy")
    assert_equal(chunk(s, 10), "0+2:xy")
    s.finish()
    assert_equal(chunk(s, 10), "2+0:|fin")  # an empty frame carries it
    s.on_lost(2, 0, True)
    assert_equal(chunk(s, 10), "2+0:|fin")


def block_of(text: StringSpan) -> Int:
    var b = shared_new(text.byte_length())
    for i in range(text.byte_length()):
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=shared_bytes(b) + i)[] = text.as_bytes()[i]
    return b


def refs(b: Int) -> Int:
    return Pointer[Int, MutUntrackedOrigin](unsafe_from_address=b)[]


def test_shared_blocks() raises:
    """A header in the buffer, a block's bytes by reference, then more of
    the buffer's: chunks stop at each piece's edge and read the right
    bytes, loss and out-of-order acks work across pieces, and the block is
    let go once its bytes are acknowledged (or the buffer is reset)."""
    var b = block_of("0123456789")
    var s = SendBuffer()
    write(s, "HDR")
    s.write_shared(b, 2, 6)  # "234567"
    write(s, "tail")
    s.finish()
    assert_equal(refs(b), 2)
    assert_equal(s.end, 13)
    assert_equal(chunk(s, 100), "0+3:HDR")  # one piece at a time
    assert_equal(chunk(s, 4), "3+4:2345")
    assert_equal(chunk(s, 100), "7+2:67")
    assert_equal(chunk(s, 100), "9+4:tail|fin")
    s.on_lost(3, 4, False)
    s.on_acked(7, 6, True)  # out of order: the block is still needed
    assert_equal(refs(b), 2)
    assert_equal(chunk(s, 100), "3+4:2345")  # sent again from the block
    s.on_acked(0, 3, False)
    assert_equal(s.base, 3)
    assert_equal(refs(b), 2)
    s.on_acked(3, 4, False)
    assert_equal(s.base, 13)
    assert_equal(refs(b), 1)  # all acknowledged: the block let go
    assert_true(s.all_acked())
    assert_equal(len(s.pieces), 0)  # nothing kept
    assert_equal(s.buf.readable(), 0)
    # A buffer reset while it holds a block lets it go too.
    var t = SendBuffer()
    t.write_shared(b, 0, 10)
    write(t, "x")
    assert_equal(refs(b), 2)
    assert_equal(chunk(t, 5), "0+5:01234")
    t.on_acked(0, 5, False)
    assert_equal(t.base, 5)
    assert_equal(chunk(t, 100), "5+5:56789")
    assert_equal(chunk(t, 100), "10+1:x")
    t.reset()
    assert_equal(refs(b), 1)
    _ = t^
    _ = s^
    shared_release(b)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
