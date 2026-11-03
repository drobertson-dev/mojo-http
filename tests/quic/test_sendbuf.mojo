# A QUIC send stream's bytes (`mojo_http/quic/sendbuf.mojo`): chunks in
# order, lost bytes first, out-of-order acknowledgments, FIN.

from std.testing import assert_equal, assert_false, assert_true, TestSuite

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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
