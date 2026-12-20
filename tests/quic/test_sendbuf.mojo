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


def test_a_frame_needs_credit_only_for_new_bytes() raises:
    var s = SendBuffer()
    write(s, "abcdefghij")
    var off = 0
    var lost = False
    # Stream credit, then connection credit, limits the new data.
    assert_equal(s._frame_range(4, 10, off, lost), 4)
    assert_equal(off, 0)
    assert_false(lost)
    s._sent_frame(off, 4, False, lost)
    assert_equal(s._frame_range(10, 2, off, lost), 2)
    assert_equal(off, 4)
    s._sent_frame(off, 2, False, lost)
    assert_equal(s._frame_range(6, 4, off, lost), -1)
    assert_equal(s._frame_range(10, 0, off, lost), -1)

    # With both limits exhausted, retry a lost range over two frames.
    s.on_lost(1, 5, False)
    assert_equal(s._frame_range(6, 0, off, lost), 5)
    assert_equal(off, 1)
    assert_true(lost)
    s._sent_frame(off, 3, False, lost)
    assert_equal(s._frame_range(6, 0, off, lost), 2)
    assert_equal(off, 4)
    assert_true(lost)
    s._sent_frame(off, 2, False, lost)
    assert_equal(s._frame_range(6, 0, off, lost), -1)
    assert_equal(s._frame_range(10, 4, off, lost), 4)
    assert_equal(off, 6)
    assert_false(lost)
    s._sent_frame(off, 4, False, lost)

    # An empty FIN and a lost FIN both go through at zero credit.
    s.finish()
    for attempt in range(2):
        if attempt > 0:
            s.on_lost(10, 0, True)
        assert_equal(s._frame_range(10, 0, off, lost), 0)
        assert_equal(off, 10)
        assert_false(lost)
        s._sent_frame(off, 0, True, lost)
        assert_equal(s._frame_range(10, 0, off, lost), -1)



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


def _range(mut s: SendBuffer, room: Int) -> String:
    var off = 0
    var n = 0
    if not s.next_range(room, off, n):
        return ""
    var data = List[UInt8](length=n + 2, fill=33)
    s.copy_range(Int(data.unsafe_ptr()) + 1, off, n)
    var text = String(off, "+", n, ":")
    for i in range(len(data)):
        text += chr(Int(data[i]))
    if s.fin_with(off, n):
        text += "|fin"
    s.sent(off, n)
    return text^


def test_frame_across_a_shared_piece() raises:
    var b = block_of("0123456789")
    var s = SendBuffer()
    write(s, "HDR")
    s.write_shared(b, 2, 6)
    write(s, "tail")
    s.finish()
    assert_equal(_range(s, 13), "0+13:!HDR234567tail!|fin")
    s.on_lost(0, 13, True)
    assert_equal(_range(s, 6), "0+6:!HDR234!")
    assert_equal(_range(s, 20), "6+7:!567tail!|fin")
    s.on_acked(6, 7, True)
    s.on_acked(0, 1, False)
    assert_equal(refs(b), 2)
    s.on_lost(0, 13, True)
    assert_equal(_range(s, 20), "1+5:!DR234!")
    s.on_acked(1, 5, False)
    assert_true(s.all_acked())
    assert_equal(refs(b), 1)
    assert_equal(s.buf.readable(), 0)
    assert_equal(len(s.pieces), 0)
    shared_release(b)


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


def test_acks_in_any_order_against_the_bytes() raises:
    _acks_in_any_order(False)


def test_ranges_across_pieces_under_loss() raises:
    _acks_in_any_order(True)


def _acks_in_any_order(pieces: Bool) raises:
    """800 bytes written in pieces, sent in chunks, the chunks acknowledged
    in order and out of it, some lost and sent again: every byte still kept
    is the message's own, and once every chunk is acknowledged none is."""
    var x: UInt64 = 4242
    for round in range(100):
        var msg = List[UInt8]()
        for i in range(800):
            msg.append(UInt8((i * 13 + round) % 251))
        var p = Int(msg.unsafe_ptr())
        var block = shared_new(len(msg))
        var copy = List[UInt8](length=122, fill=255)
        for i in range(len(msg)):
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=shared_bytes(block) + i)[] = msg[i]
        var s = SendBuffer()
        var written = 0
        var out = List[Int]()  # (offset, length) of chunks sent, not yet acknowledged or lost
        var steps = 0
        while s.base < 800:
            steps += 1
            assert_true(steps < 100000, String("round ", round, ": stuck at ", s.base))
            x = x * 6364136223846793005 + 1442695040888963407
            var op = Int((x >> 60) % 4)
            var r = Int((x >> 33) % 1000)
            if op == 0 and written < 800:
                var n = min(1 + r % 100, 800 - written)
                if pieces and (r & 1) == 1:
                    s.write_shared(block, written, n)
                else:
                    s.write(p + written, n)
                written += n
            elif op == 1:
                var off = 0
                var n = 0
                var room = 1 + r % 120
                var take = s.next_range(room, off, n) if pieces else s.next_chunk(room, off, n)
                if take:
                    assert_true(0 < n <= room)
                    var src = s.at(off)
                    if pieces:
                        src = Int(copy.unsafe_ptr()) + 1
                        copy[n + 1] = 255
                        s.copy_range(src, off, n)
                        assert_equal(Int(copy[0]), 255)
                        assert_equal(Int(copy[n + 1]), 255)
                    for i in range(n):
                        assert_equal(
                            Int(Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=src + i)[]),
                            Int(msg[off + i]),
                            String("round ", round, " byte ", off + i),
                        )
                    s.sent(off, n)
                    out.append(off)
                    out.append(n)
            elif len(out) > 0:
                # The oldest chunk half the time (acknowledgements mostly in
                # order), else any.
                var k = 0 if r % 2 == 0 else 2 * (r % (len(out) // 2))
                var off = out[k]
                var n = out[k + 1]
                if op == 2 or r % 7 != 0:
                    s.on_acked(off, n, False)
                else:
                    s.on_lost(off, n, False)
                out[k] = out[len(out) - 2]
                out[k + 1] = out[len(out) - 1]
                _ = out.pop()
                _ = out.pop()
        assert_equal(s.end, 800)
        assert_true(s.all_acked())
        assert_equal(refs(block), 1)
        shared_release(block)
        _ = copy^
        _ = msg^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
