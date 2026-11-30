# Streamed multipart forms (mojo_http/api/api.mojo, `_Spool`): a body fed in
# pieces of many sizes gives the parts it gives whole; a file past 1 MiB
# goes to the body's temporary file, removed when the request is over (one
# file and one descriptor for a body, however many of its parts are on
# disk; a private
# file, new or not made at all, under a random name, written and read
# through the descriptor it was made with whatever becomes of the name, and
# by nothing once the request has closed it: an UploadFile kept past its
# request raises from read(), a request-scope cleanup still reads, and no
# descriptor stays open);
# Starlette's limits, in its words; how much of a body is in memory at
# once (files past it on disk, fields past it refused); and, over HTTP, a
# 3 MiB upload, the upload limit's 413 (an Api's own, and the server's
# settings), and a client that leaves mid-upload (its file removed too).

from std.ffi import _Global
from std.os import getenv, remove, rmdir, setenv, stat, symlink, unsetenv
from std.os.path import exists, islink
from std.tempfile import gettempdir, mkdtemp
from std.testing import assert_equal, assert_false, assert_true, TestSuite

from mojo_http.api import Api, Cleanup, Depends, Ending, File, Form, Resolver, Route, State, UploadFile
from mojo_http.api.multipart import (
    ERR_FORM,
    _MAX_PART,
    _SPOOL_SIZE,
    _Spool,
    _close_spool,
    _feed,
    _spool_end,
    _spool_at,
    _upload_of,
)
from mojo_http.http import ERR_TOO_LARGE, HttpServer, ServerConfig
from mojo_http.http.buffer import ByteBuf

comptime BufPtr = Pointer[ByteBuf, MutUntrackedOrigin]
from mojo_http.net import connect
from mojo_http.platform.fs import close_file, create_new_file, list_dir
from mojo_http.runtime import Runtime, now_ns, sleep_ms


def body_of(parts: List[String]) -> String:
    var out = String()
    for k in range(len(parts)):
        out += "--XyZ\r\n"
        out += parts[k]
        out += "\r\n"
    out += "--XyZ--\r\n"
    return out^


def text_part(name: String, value: String) -> String:
    return String('Content-Disposition: form-data; name="', name, '"\r\n\r\n', value)


def file_part(name: String, filename: String, value: String) -> String:
    return String('Content-Disposition: form-data; name="', name, '"; filename="', filename, '"\r\nContent-Type: text/plain\r\n\r\n', value)


def spool_new(memory: Int = 0) -> Int:
    """`memory` 0: what a server allows a body unless told otherwise."""
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[_Spool](1)
    p.unsafe_write(_Spool("XyZ".as_bytes(), 1 << 30, memory if memory > 0 else ServerConfig.default().max_upload_memory))
    return Int(p)


def fed(body: String, piece: Int, memory: Int = 0) raises -> Int:
    """A spool fed `body` in pieces of `piece` bytes, then its end."""
    var s = spool_new(memory)
    var b = body.as_bytes()
    var i = 0
    while i < len(b):
        var j = min(i + piece, len(b))
        _feed(_spool_at(s)[], b[i:j])
        i = j
    _spool_end(_spool_at(s)[])
    return s


def summary(s: Int) raises -> String:
    """The parts as text: name, file or not, filename, size, content."""
    ref sp = _spool_at(s)[]
    var out = String()
    for k in range(len(sp.parts)):
        ref p = sp.parts[k]
        out += String(p.name, "|", p.file, "|", p.filename, "|")
        if p.file:
            var u = _upload_of(sp, p)  # what a route is given
            out += String(u.size, "|", StringSlice(unsafe_from_utf8=Span(u.read())))
        else:
            out += p.text
        out += ";"
    return out^


def test_any_split_gives_the_same_parts() raises:
    var parts: List[String] = [
        text_part("title", "a report"),
        file_part("file", "r.txt", "line one\r\n--XyZ is not a delimiter here\r\n-\r\n--Xy"),
        text_part("note", ""),
        file_part("empty", "", ""),
        text_part("é", "ünïcode"),
    ]
    var body = String(body_of(parts), "epilogue")
    var whole = fed(body, body.byte_length())
    var expect = summary(whole)
    assert_true(expect.startswith("title|False||a report;file|True|r.txt|"), expect)
    for piece in [1, 2, 3, 4, 5, 7, 11, 16, 64]:
        var s = fed(body, piece)
        assert_equal(summary(s), expect, String("pieces of ", piece))
        _close_spool(s)
    _close_spool(whole)


def test_a_boundarys_prefix_is_content() raises:
    # Only `--` or a CRLF after it makes a delimiter (python-multipart's
    # rule): a review found this file cut to "prefix".
    var content = String("prefix\r\n--XyZ-not-a-boundary\r\nsuffix")
    var body = String(body_of([file_part("f", "p.txt", content)]))
    for piece in [1, 2, 5, 7, 122, body.byte_length()]:
        var s = fed(body, piece)
        assert_equal(summary(s), String("f|True|p.txt|36|", content, ";"), String("pieces of ", piece))
        _close_spool(s)
    # A body that ends at a delimiter without its CRLF or "--" leaves its
    # last part unfinished, and dropped, as python-multipart does.
    var cut = String("--XyZ\r\n", text_part("a", "1"), "\r\n--XyZ\r\n", text_part("b", "2"), "\r\n--XyZ")
    var s = fed(cut, 3)
    assert_equal(summary(s), "a|False||1;")
    _close_spool(s)


def test_what_python_multipart_refuses() raises:
    # Starlette answers 400, "Invalid multipart data.", for these.
    var refused: List[String] = [
        String("preamble\r\n", body_of([text_part("a", "1")])),  # no preamble
        String("--XyZx\r\n", text_part("a", "1"), "\r\n--XyZ--\r\n"),  # not the delimiter
        String("--XyZ\r\nContent Disposition: x\r\n\r\nv\r\n--XyZ--\r\n"),  # not a token
        String("--XyZ\r\n: x\r\n\r\nv\r\n--XyZ--\r\n"),  # an empty header name
        String("--XyZ\r\nContent-Disposition: form-data; name=a\rx\r\n\r\nv\r\n--XyZ--\r\n"),  # CR without LF
        String("--XyZ-x"),
    ]
    for k in range(len(refused)):
        var s = fed(refused[k], 4)
        assert_equal(_spool_at(s)[].problem, "Invalid multipart data.", String(k))
        _close_spool(s)
    var nameless = fed(body_of([String("Content-Disposition: form-data; filename=a\r\n\r\nv")]), 4)
    assert_equal(_spool_at(nameless)[].problem, 'The Content-Disposition header field "name" must be provided.')
    _close_spool(nameless)
    var nine = String("--XyZ\r\nContent-Disposition: form-data; name=a\r\n")
    for _ in range(8):
        nine += "X-A: b\r\n"
    var many = fed(String(nine, "\r\nv\r\n--XyZ--\r\n"), 64)
    assert_equal(_spool_at(many)[].problem, "Invalid multipart data.")  # 9 headers
    _close_spool(many)
    # Accepted: a leading CRLF and anything before the first "-", an empty
    # name, a quoted ";", escapes, and a Windows path.
    var ok = fed(String("\r\njunk\r\n", body_of([
        text_part("", ""),
        String('Content-Disposition: form-data; name="a;b"; filename="C:\\\\dir\\\\f.txt"\r\n\r\nx'),
        String('Content-Disposition: form-data; name="q\\"t"\r\n\r\ny'),
    ])), 5)
    assert_equal(_spool_at(ok)[].problem, "")


def test_an_unfinished_part_is_dropped() raises:
    var body = String("--XyZ\r\n", text_part("a", "1"), "\r\n--XyZ\r\n", file_part("f", "f.bin", "no end"))
    var s = fed(body, 5)
    assert_equal(summary(s), "a|False||1;")
    _close_spool(s)


def test_past_a_mebibyte_to_disk() raises:
    var big = String()
    for k in range(3 * 1024 * 64):
        big += String(k % 10) * 16  # 3 MiB of digits
    var body = body_of([file_part("file", "big.txt", big), file_part("small", "s.txt", "tiny")])
    var s = fed(body, 65536)
    ref sp = _spool_at(s)[]
    assert_equal(len(sp.files), 2)
    var path = sp.path.copy()
    assert_true(path.byte_length() > 0 and exists(path), path)
    assert_equal(sp.files[0].size, big.byte_length())
    assert_equal(len(sp.files[0].data), 0)
    assert_true(sp.files[0].on_disk)
    assert_false(sp.files[1].on_disk)  # small: in memory
    assert_true(Bool(sp.disk))  # open for as long as the body is kept
    assert_equal(sp.written, big.byte_length())
    var u = _upload_of(sp, sp.parts[0])
    assert_false(u.in_memory())
    assert_equal(u.path, path)
    assert_true(_upload_of(sp, sp.parts[1]).in_memory())
    assert_false(u.closed())
    var back = u.read()
    assert_equal(len(back), big.byte_length())
    assert_true(StringSlice(unsafe_from_utf8=Span(back)) == big)
    # One made without the descriptor reads the file by its name.
    var named = UploadFile("big.txt", None, sp.files[0].size, List[UInt8](), path)
    assert_equal(len(named.read()), big.byte_length())
    _close_spool(s)
    assert_false(exists(path))  # removed with the spool
    assert_true(u.closed())


def open_descriptors() raises -> Int:
    """How many descriptors the process has open (the listing's own is one
    of them each time)."""
    return len(list_dir("/dev/fd"))


def ones(b: List[UInt8], c: Int) -> Int:
    var n = 0
    for x in b:
        if Int(x) == c:
            n += 1
    return n


def late_read(u: UploadFile, mut leaked: Int, mut refused: Int, mut words: String):
    try:
        leaked += ones(u.read(), 0x42)
    except e:
        refused += 1
        words = String(e)


def test_a_bodys_parts_on_disk_share_one_file() raises:
    # Four hundred small files where 64 kB of files may be in memory: all
    # but the first few are on disk, in one file, each where the one before
    # it ends, and the body holds one descriptor for them, not one each.
    # Every one reads back as it was sent, whatever the pieces.
    var parts = List[String]()
    var expect = String()
    for k in range(400):
        var content = String(k % 10) * (1000 + k)
        parts.append(file_part("f", String("f", k), content))
        expect += String("f|True|f", k, "|", 1000 + k, "|", content, ";")
    var files_before = spooled_files()
    var open_before = open_descriptors()
    for piece in [1000, 65536]:
        var s = fed(body_of(parts), piece, memory=65536)
        var open_held = open_descriptors()
        var files_held = spooled_files()
        ref sp = _spool_at(s)[]
        var on_disk = 0
        var next = 0
        var in_order = True
        for k in range(len(sp.files)):
            if sp.files[k].on_disk:
                on_disk += 1
                in_order = in_order and sp.files[k].offset == next
                next += sp.files[k].size
        var read = summary(s)
        var written = sp.written
        var count = len(sp.files)
        _close_spool(s)
        assert_equal(count, 400)
        assert_true(on_disk > 300, String(on_disk))
        assert_true(in_order, "each part on disk starts where the one before it ends")
        assert_equal(written, next)
        assert_equal(open_held, open_before + 1, String("descriptors held for ", on_disk, " parts on disk"))
        assert_equal(files_held, files_before + 1)
        assert_true(read == expect, String("pieces of ", piece))
        assert_equal(open_descriptors(), open_before)
        assert_equal(spooled_files(), files_before)


def test_an_upload_kept_past_its_request_reads_nothing() raises:
    # An UploadFile outlives its request as a copy (in the application's
    # state, say) or moved somewhere. The request's file is closed by then
    # and its descriptor's number free: the next file opened gets it, here
    # another body's upload. The kept ones must raise, not read that.
    var first = fed(body_of([file_part("file", "a.bin", String("A") * (2 * _SPOOL_SIZE))]), 65536)
    var given = _upload_of(_spool_at(first)[], _spool_at(first)[].parts[0])
    var number = given.file.value()[].fd
    var kept = given.copy()
    var moved_from = given.copy()
    var moved = moved_from^
    assert_equal(ones(kept.read(), 0x41), 2 * _SPOOL_SIZE)  # while the request lasts
    var open_before = open_descriptors()
    _close_spool(first)
    assert_equal(open_descriptors(), open_before - 1)
    var second = fed(body_of([file_part("file", "b.bin", String("B") * (2 * _SPOOL_SIZE))]), 65536)
    var others = _upload_of(_spool_at(second)[], _spool_at(second)[].parts[0])
    var reused = others.file.value()[].fd
    var leaked = 0
    var refused = 0
    var words = String()
    late_read(kept, leaked, refused, words)
    late_read(moved, leaked, refused, words)
    late_read(given, leaked, refused, words)
    var theirs = ones(others.read(), 0x42)
    _close_spool(second)
    var open_after = open_descriptors()
    assert_true(number >= 0)
    assert_equal(reused, number, "the second upload's file has the first one's number")
    assert_equal(leaked, 0, "bytes of the second upload read through the first one's UploadFile")
    assert_equal(refused, 3)
    assert_true("closed" in words, words)
    assert_true(kept.closed() and moved.closed() and given.closed())
    assert_equal(theirs, 2 * _SPOOL_SIZE)  # the second upload is its own reader's
    assert_equal(open_after, open_before - 1)


def test_spooled_parts_leave_no_descriptor_open() raises:
    # Twenty bodies with two parts on disk each, ended each way a body
    # ends: complete, cut inside a part, and dropped without its end. The
    # process has as many descriptors open afterwards as before, and the
    # directory as many files.
    var big = String("0123456789abcdef") * (_SPOOL_SIZE // 16 + 1)
    var body = body_of([file_part("a", "a.bin", big), file_part("b", "b.bin", big)])
    var files_before = spooled_files()
    var open_before = open_descriptors()
    var most = 0
    for round in range(20):
        var s = spool_new()
        var cut = body.byte_length() if round % 3 == 0 else body.byte_length() - 100_000
        feed_range(s, body.as_bytes(), 0, cut, 65536)
        most = max(most, open_descriptors() - open_before)
        if round % 3 != 2:
            _spool_end(_spool_at(s)[])
        _close_spool(s)
    assert_equal(most, 1)  # (while a body is held, its one file is open)
    assert_equal(open_descriptors(), open_before)
    assert_equal(spooled_files(), files_before)


def spooled_path(big: String) raises -> Tuple[String, Int]:
    """The path and mode of the file a part of `big` is spooled to; the
    spool is closed again, and the file gone with it."""
    var s = fed(body_of([file_part("file", "big.txt", big)]), 65536)
    var path = _spool_at(s)[].path.copy()
    var mode = -1
    if path.byte_length() > 0 and exists(path):
        mode = stat(path).st_mode & 0o7777
    _close_spool(s)
    return (path^, mode)


def tmpdir_back(before: String):
    if before.byte_length() > 0:
        _ = setenv("TMPDIR", before)
    else:
        _ = unsetenv("TMPDIR")


def test_a_spool_file_is_private_and_newly_named() raises:
    # In a directory of this test's own: a spool file is its owner's only,
    # under a name of 32 random hexadecimal digits that no two spools share.
    var big = String("0123456789abcdef") * (65536 + 1)  # just past 1 MiB
    var before = getenv("TMPDIR")
    var dir = mkdtemp(prefix="mojo-http-test-")
    _ = setenv("TMPDIR", dir)
    var first = spooled_path(big)
    var second = spooled_path(big)
    var left = len(list_dir(dir))
    tmpdir_back(before)
    if left == 0:
        rmdir(dir)
    assert_true(first[0].startswith(String(dir, "/mojo-http-upload-")), first[0])
    assert_true(second[0].startswith(String(dir, "/mojo-http-upload-")), second[0])
    assert_true(first[0] != second[0], first[0])
    assert_equal(first[0].byte_length(), dir.byte_length() + 18 + 32)
    assert_equal(first[1], 0o600)
    assert_equal(second[1], 0o600)
    assert_equal(left, 0)  # both files went with their spools


def test_a_new_file_is_made_or_nothing_is() raises:
    # What makes a spool file. With anything at the name already (a link to
    # nowhere, a link to a file, a file) it fails, and what was there is as
    # it was; with nothing there the file is made, for its owner only.
    var dir = mkdtemp(prefix="mojo-http-test-")
    var target = String(dir, "/target")
    var name = String(dir, "/name")
    symlink(target, name)
    var through_nowhere = create_new_file(name)
    var made_target = exists(target)
    with open(target, "w") as f:
        f.write("kept")
    var through_link = create_new_file(name)
    var over_file = create_new_file(target)
    var kept = String()
    with open(target, "r") as f:
        kept = f.read()
    remove(name)
    var fd = create_new_file(name)
    var mode = stat(name).st_mode & 0o7777 if fd >= 0 else -1
    var again = create_new_file(name)
    for got in [through_nowhere, through_link, over_file, fd, again]:
        if got >= 0:
            close_file(got)
    if exists(name):
        remove(name)
    remove(target)
    rmdir(dir)
    assert_equal(through_nowhere, -1)
    assert_false(made_target, "the link's target was created")
    assert_equal(through_link, -1)
    assert_equal(over_file, -1)
    assert_equal(kept, "kept")
    assert_true(fd >= 0)
    assert_equal(mode, 0o600)
    assert_equal(again, -1)


def feed_range(s: Int, b: Span[UInt8, _], start: Int, end: Int, piece: Int) raises:
    var i = start
    while i < end:
        var j = min(i + piece, end)
        _feed(_spool_at(s)[], b[i:j])
        i = j


def test_a_spool_file_whose_name_becomes_a_link_takes_the_rest() raises:
    # The file is written through the descriptor it was made with. With
    # most of a part in, its name is given to a link (whoever may write the
    # directory can do that): the rest of the part still goes to the file,
    # nothing goes through the link, and the part read back is whole.
    # (Opened again by name for each piece, the rest went to the link's
    # target.)
    var big = String("0123456789abcdef") * (2 * 65536)  # 2 MiB
    var body = body_of([file_part("file", "big.txt", big)])
    var before = getenv("TMPDIR")
    var dir = mkdtemp(prefix="mojo-http-test-")
    var aside = mkdtemp(prefix="mojo-http-test-")
    _ = setenv("TMPDIR", dir)
    var target = String(aside, "/planted")
    var s = spool_new()
    var b = body.as_bytes()
    var most = len(b) * 3 // 4
    feed_range(s, b, 0, most, 65536)
    var path = _spool_at(s)[].path.copy()
    var made = path.byte_length() > 0 and exists(path)
    if made:
        remove(path)
        symlink(target, path)
    feed_range(s, b, most, len(b), 65536)
    _spool_end(_spool_at(s)[])
    var written = exists(target)
    var size = -1
    var whole = False
    if len(_spool_at(s)[].files) == 1:
        # What a route is given: read by the name instead, it would be the
        # link's target (nothing), not the file.
        var u = _upload_of(_spool_at(s)[], _spool_at(s)[].parts[0])
        size = u.size
        var back = List[UInt8]()
        try:
            back = u.read()
        except:
            pass
        whole = StringSlice(unsafe_from_utf8=Span(back)) == big
    _close_spool(s)
    var left = len(list_dir(dir))  # the name went with the spool, link or not
    if exists(target):
        remove(target)
    tmpdir_back(before)
    rmdir(aside)
    if left == 0:
        rmdir(dir)
    assert_true(made, "the part was spooled to a file")
    assert_false(written, "the rest of the part went through the link")
    assert_equal(size, big.byte_length())
    assert_true(whole, "the part read back is what was sent")
    assert_equal(left, 0)


def test_starlettes_limits() raises:
    var long = String("x") * (_MAX_PART + 1)
    var s = fed(body_of([text_part("t", long)]), 65536)
    assert_equal(_spool_at(s)[].error, ERR_FORM)
    assert_equal(_spool_at(s)[].problem, "Part exceeded maximum size of 1024KB.")
    _close_spool(s)
    var many = List[String]()
    for k in range(1001):
        many.append(text_part(String("f", k), "v"))
    s = fed(body_of(many), 4096)
    assert_equal(_spool_at(s)[].problem, "Too many fields. Maximum number of fields is 1000.")
    _close_spool(s)
    var files = List[String]()
    for k in range(1001):
        files.append(file_part("f", String(k), "v"))
    s = fed(body_of(files), 4096)
    assert_equal(_spool_at(s)[].problem, "Too many files. Maximum number of files is 1000.")
    _close_spool(s)
    var ok = fed(body_of([text_part("t", String("x") * _MAX_PART)]), 65536)
    assert_equal(_spool_at(ok)[].error, 0)  # exactly the limit
    _close_spool(ok)


def test_a_bodys_files_share_what_is_in_memory() raises:
    # Five files of 100 kB where 300 kB of files may be in memory: the first
    # three are, the others are on disk from their first byte, and every one
    # reads back whole.
    var before = spooled_files()
    var parts = List[String]()
    var expect = String()
    for k in range(5):
        var content = String(k) * 100_000
        parts.append(file_part("f", String("f", k), content))
        expect += String("f|True|f", k, "|100000|", content, ";")
    for piece in [4096, 65536, 1 << 20]:
        var s = fed(body_of(parts), piece, memory=300_000)
        ref sp = _spool_at(s)[]
        assert_equal(sp.error, 0)
        assert_equal(len(sp.files), 5)
        for k in range(5):
            assert_equal(sp.files[k].on_disk, k >= 3, String("file ", k, ", pieces of ", piece))
            assert_equal(len(sp.files[k].data), 100_000 if k < 3 else 0)
        assert_equal(sp.file_memory, 300_000)
        assert_equal(summary(s), expect)
        assert_equal(spooled_files(), before + 1)  # one file for the two on disk
        _close_spool(s)
        assert_equal(spooled_files(), before)


def test_a_file_gone_to_disk_gives_its_memory_back() raises:
    # A file past the spool size leaves memory when it goes to its file, so
    # the small one after it still fits.
    var before = spooled_files()
    var big = String("0123456789abcdef") * (_SPOOL_SIZE // 16 + 1)
    var s = fed(body_of([file_part("a", "big", big), file_part("b", "small", "tiny")]), 65536, memory=_SPOOL_SIZE)
    ref sp = _spool_at(s)[]
    assert_equal(sp.error, 0)
    assert_true(sp.files[0].on_disk)
    assert_false(sp.files[1].on_disk)
    assert_equal(sp.file_memory, 4)
    assert_equal(spooled_files(), before + 1)
    _close_spool(s)
    assert_equal(spooled_files(), before)


def test_a_bodys_fields_have_only_memory() raises:
    # Fields have nowhere else to go: three of 100 kB fit in 300 kB, a
    # fourth is more than the server takes (a 413, not a form FastAPI
    # refuses), and files beside them are counted apart.
    var fields = List[String]()
    for k in range(3):
        fields.append(text_part(String("t", k), String("x") * 100_000))
    fields.append(file_part("f", "beside", String("y") * 300_000))
    var ok = fed(body_of(fields), 65536, memory=300_000)
    assert_equal(_spool_at(ok)[].error, 0)
    assert_equal(_spool_at(ok)[].text_memory, 300_000)
    assert_false(_spool_at(ok)[].files[0].on_disk)
    _close_spool(ok)
    fields.append(text_part("t3", "z"))
    var past = fed(body_of(fields), 65536, memory=300_000)
    assert_equal(_spool_at(past)[].error, ERR_TOO_LARGE)
    _close_spool(past)


# ------------------------------------------------------------ over HTTP


@fieldwise_init
struct Seen(Copyable, Defaultable):
    var path: String

    def __init__(out self):
        self.path = String()


@fieldwise_init
struct Received(Copyable):
    var title: String
    var size: Int
    var in_memory: Bool
    var sum: Int


struct Upload(Route):
    comptime Out = Received
    var title: Form[String]
    var file: File[UploadFile]
    var seen: State[Seen]

    def handle(self) raises -> Received:
        ref f = self.file.value
        self.seen[].path = f.path.copy()
        var total = 0
        for b in f.read():
            total = (total + Int(b)) % 1_000_003
        return Received(self.title.value.copy(), f.size, f.in_memory(), total)


struct ReadSeen(Route):
    comptime Out = Seen
    var seen: State[Seen]

    def handle(self) raises -> Seen:
        return self.seen[].copy()


def start(max_upload: Int = 0, config: ServerConfig = ServerConfig.default()) raises -> HttpServer:
    """`max_upload` 0: the Api sets none, and the server's settings decide."""
    var api = Api[Seen](Seen(), title="Uploads")
    if max_upload > 0:
        api.max_upload = max_upload
    api.post[Upload]("/up")
    api.get[ReadSeen]("/seen")
    return HttpServer.start(api^, "127.0.0.1", 0, workers=1, config=config)


@no_inline
def alloc_buf() -> Int:
    from std.memory.alloc import unsafe_alloc

    var p = unsafe_alloc[ByteBuf](1)
    p.unsafe_write(ByteBuf(8192))
    return Int(p)


@no_inline
def buf_room(addr: Int, n: Int) -> Int:
    var b = BufPtr(unsafe_from_address=addr)
    b[].reserve(n)
    return b[].write_ptr()


@no_inline
def buf_writable(addr: Int) -> Int:
    return BufPtr(unsafe_from_address=addr)[].writable()


@no_inline
def buf_commit(addr: Int, n: Int):
    BufPtr(unsafe_from_address=addr)[].commit(n)


@no_inline
def take_buf(addr: Int) -> String:
    var p = BufPtr(unsafe_from_address=addr)
    var s = p[].to_string()
    p.unsafe_deinit_pointee()
    p.unsafe_free()
    return s


__async def exchange(port: Int, p: Int, n: Int, piece: Int, stop: Int) -> String:
    """Send the `n` request bytes at `p` in pieces (only the first `stop`,
    then close, if `stop` < n); read until the server closes."""
    var c = __await connect("127.0.0.1", port, attempts=5)
    if not c.ok():
        return "CONNECT-FAILED"
    var i = 0
    while i < stop:
        var m = min(piece, stop - i)
        _ = __await c.stream.write_all(p + i, m)
        i += m
    if stop < n:
        _ = __await sleep_ms(100)
        c.stream.close()
        return "LEFT"
    var buf = alloc_buf()
    var deadline = now_ns() + 10_000_000_000
    while True:
        var w = buf_room(buf, 4096)
        var r = __await c.stream.read_until(w, buf_writable(buf), deadline)
        if not r.ok() or r.n == 0:
            c.stream.close()
            return take_buf(buf)
        buf_commit(buf, r.n)


def run(port: Int, req: String, piece: Int = 1 << 30, stop: Int = -1) -> String:
    var rt = Runtime()
    var n = req.byte_length()
    var s = rt.block_on(exchange(port, Int(req.unsafe_ptr()), n, piece, n if stop < 0 else stop))
    _ = req
    return s


def body(resp: String) -> String:
    var at = resp.find("\r\n\r\n")
    return String(resp[byte = at + 4 :]) if at >= 0 else resp


def upload_request(content: String) -> String:
    var b = body_of([text_part("title", "big"), file_part("file", "big.bin", content)])
    return String(
        "POST /up HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Type: multipart/form-data; boundary=XyZ\r\nContent-Length: ",
        b.byte_length(),
        "\r\n\r\n",
        b,
    )


def spooled_files() raises -> Int:
    # list_dir, not std.os.listdir, which reads past readdir's buffer
    # (finding R15).
    var n = 0
    for name in list_dir(gettempdir().value()):
        if name.startswith("mojo-http-upload-"):
            n += 1
    return n


def test_a_large_upload_over_http() raises:
    var before = spooled_files()
    var server = start(1 << 30)
    var p = server.port()
    var content = String("0123456789abcdef") * (3 * 65536)  # 3 MiB
    var total = 0
    for b in content.as_bytes():
        total = (total + Int(b)) % 1_000_003
    var r = run(p, upload_request(content), piece=100_000)
    var seen = body(run(p, "GET /seen HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n"))
    server.stop()
    _ = server.join()
    assert_true(r.startswith("HTTP/1.1 200 "), String(r[byte = 0 : min(200, r.byte_length())]))
    assert_equal(body(r), String('{"title":"big","size":', content.byte_length(), ',"in_memory":false,"sum":', total, "}"))
    assert_true(seen.find("mojo-http-upload-") >= 0, seen)  # it was spooled...
    assert_equal(spooled_files(), before)  # ...and removed after


struct Noted(Movable):
    var lines: List[String]
    var kept: Optional[UploadFile]

    def __init__(out self):
        self.lines = List[String]()
        self.kept = None


def _make_noted() -> Noted:
    return Noted()


comptime NOTED = _Global["mojo_http.test_uploads.noted", _make_noted]


def note(var line: String):
    try:
        NOTED.get_or_create_ptr()[].lines.append(line^)
    except:
        pass


def counted(u: UploadFile) -> String:
    """What reading `u` gives: how many bytes, or that it raised."""
    try:
        return String("read ", len(u.read()))
    except e:
        return String("raised")


struct Audit(Cleanup, Resolver):
    """A dependency with the upload as its input, and a request-scope
    cleanup (after the response) that reads it."""

    comptime Out = Int
    var file: File[UploadFile]

    def resolve(self) raises -> Int:
        return 0

    def cleanup(self, value: Int, ending: Ending) raises:
        note(String("cleanup ", counted(self.file.value)))


struct Audited(Route):
    comptime Out = Received
    var file: File[UploadFile]
    var audit: Depends[Audit]

    def handle(self) raises -> Received:
        ref f = self.file.value
        NOTED.get_or_create_ptr()[].kept = f.copy()
        note(String("handler ", counted(f)))
        return Received("", f.size, f.in_memory(), 0)


struct Later(Route):
    comptime Out = Received

    def handle(self) raises -> Received:
        ref n = NOTED.get_or_create_ptr()[]
        if n.kept:
            note(String("later ", counted(n.kept.value())))
        return Received("", 0, True, 0)


def test_an_upload_is_open_for_its_requests_cleanups_and_no_longer() raises:
    # A dependency that had the upload as an input reads it in its cleanup,
    # after the response: the file is still open then, as FastAPI's is.
    # After that it is closed, and a copy the handler kept raises.
    var files_before = spooled_files()
    var open_before = open_descriptors()
    var api = Api[Seen](Seen(), title="Uploads")
    api.post[Audited]("/audited")
    api.get[Later]("/later")
    var server = HttpServer.start(api^, "127.0.0.1", 0, workers=1)
    var p = server.port()
    var b = body_of([file_part("file", "big.bin", String("0123456789abcdef") * (2 * 65536))])  # 2 MiB
    var r = run(
        p,
        String(
            "POST /audited HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Type: multipart/form-data; boundary=XyZ\r\nContent-Length: ",
            b.byte_length(),
            "\r\n\r\n",
            b,
        ),
        piece=100_000,
    )
    var rt = Runtime()
    var waited = 0
    while waited < 2000 and len(NOTED.get_or_create_ptr()[].lines) < 2:
        _ = rt.block_on(pause())
        waited += 50
    var later = run(p, "GET /later HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
    server.stop()
    _ = server.join()
    ref n = NOTED.get_or_create_ptr()[]
    var lines = String()
    for k in range(len(n.lines)):
        lines += String(n.lines[k], ";")
    n.kept = None
    assert_true(r.startswith("HTTP/1.1 200 "), String(r[byte = 0 : min(200, r.byte_length())]))
    assert_true(later.startswith("HTTP/1.1 200 "), later)
    assert_equal(lines, "handler read 2097152;cleanup read 2097152;later raised;")
    assert_equal(spooled_files(), files_before)
    assert_equal(open_descriptors(), open_before)


def test_past_the_upload_limit() raises:
    var server = start(1024 * 1024)
    var p = server.port()
    var r = run(p, upload_request(String("x") * (2 * 1024 * 1024)), piece=65536)
    var small = run(p, upload_request("fits"))
    server.stop()
    _ = server.join()
    assert_true(r.startswith("HTTP/1.1 413 "), String(r[byte = 0 : min(200, r.byte_length())]))
    assert_true(small.startswith("HTTP/1.1 200 ") and '"size":4,"in_memory":true' in small, small)


def declared(length: Int, expect: Bool, sent: String = "") -> String:
    """An upload's head that declares `length` bytes of body, and `sent`,
    the part of the body that goes with it."""
    return String(
        "POST /up HTTP/1.1\r\nHost: t\r\nConnection: close\r\nContent-Type: multipart/form-data; boundary=XyZ\r\n",
        "Expect: 100-continue\r\n" if expect else "",
        "Content-Length: ",
        length,
        "\r\n\r\n",
        sent,
    )


def test_a_declared_length_past_the_limit_is_refused_unread() raises:
    # A body that says it is longer than the upload limit is answered 413
    # on its head: with none of it sent, so none of it read, and a client
    # that asked first (Expect: 100-continue) isn't told to send it. One
    # byte less is a body to wait for: that client is told to continue.
    var before = spooled_files()
    var config = ServerConfig.default()
    config.max_upload = 1024 * 1024
    config.body_idle_timeout_ms = 300
    var server = start(config=config)
    var p = server.port()
    var asked = run(p, declared(1024 * 1024 + 1, True))
    var unasked = run(p, declared(3 * 1024 * 1024, False))
    var huge = run(p, declared(999_999_999_999_999, False))
    var longer = run(p, String(declared(0, False).replace("Content-Length: 0", String("Content-Length: 1", "0" * 30))))
    var at_the_limit = run(p, declared(1024 * 1024, True))
    var own = start(max_upload=64 * 1024)  # an Api's own limit, the server's 256 MiB
    var past_own = run(own.port(), declared(64 * 1024 + 1, True))
    var whole = body_of([text_part("title", "t"), file_part("file", "f.bin", String("x") * 60_000)])
    var within_own = run(own.port(), declared(whole.byte_length(), False, whole))
    own.stop()
    _ = own.join()
    server.stop()
    _ = server.join()
    for r in [asked, unasked, huge, past_own]:
        assert_true(r.startswith("HTTP/1.1 413 "), String(r[byte = 0 : min(200, r.byte_length())]))
        assert_false("100 Continue" in r, "told to send a body that is refused")
    assert_false(longer.startswith("HTTP/1.1 2"), longer)  # (a length no Int holds: refused, by the server or here)
    assert_true(at_the_limit.startswith("HTTP/1.1 100 Continue\r\n\r\n"), at_the_limit)
    assert_true(within_own.startswith("HTTP/1.1 200 "), within_own)
    assert_equal(spooled_files(), before)


def test_the_upload_limit_is_the_servers_setting() raises:
    # An Api that sets no limit of its own takes the server's: 256 MiB
    # unless the settings say otherwise.
    assert_equal(ServerConfig.default().max_upload, 256 * 1024 * 1024)
    assert_equal(ServerConfig.default().max_upload_memory, 8 * 1024 * 1024)
    assert_equal(Api[Seen](Seen(), title="Uploads").max_upload, 0)
    var before = spooled_files()
    var config = ServerConfig.default()
    config.max_upload = 2 * 1024 * 1024
    var server = start(config=config)
    var p = server.port()
    var within = run(p, upload_request(String("0123456789abcdef") * (3 * 32768)), piece=1 << 20)  # 1.5 MiB
    var past = run(p, upload_request(String("0123456789abcdef") * (4 * 32768)), piece=1 << 20)  # 2 MiB and the form around it
    server.stop()
    _ = server.join()
    assert_true(within.startswith("HTTP/1.1 200 "), String(within[byte = 0 : min(200, within.byte_length())]))
    assert_true(past.startswith("HTTP/1.1 413 "), String(past[byte = 0 : min(200, past.byte_length())]))
    assert_equal(spooled_files(), before)  # the refused body's file is gone too


def test_an_apis_own_limit_comes_before_the_servers() raises:
    var config = ServerConfig.default()
    config.max_upload = 64 * 1024
    var server = start(max_upload=1024 * 1024, config=config)
    var r = run(server.port(), upload_request(String("x") * (512 * 1024)), piece=65536)
    server.stop()
    _ = server.join()
    assert_true(r.startswith("HTTP/1.1 200 "), String(r[byte = 0 : min(200, r.byte_length())]))


def test_the_memory_a_body_may_take_is_a_setting() raises:
    # With 64 KiB of memory for a body's files, one of 100 kB is on disk
    # when the handler sees it; with the server's 8 MiB it is in memory.
    var before = spooled_files()
    var config = ServerConfig.default()
    config.max_upload_memory = 64 * 1024
    var small = start(config=config)
    var on_disk = run(small.port(), upload_request(String("x") * 100_000), piece=65536)
    small.stop()
    _ = small.join()
    var usual = start()
    var in_memory = run(usual.port(), upload_request(String("x") * 100_000), piece=65536)
    usual.stop()
    _ = usual.join()
    assert_true(on_disk.startswith("HTTP/1.1 200 ") and '"size":100000,"in_memory":false' in on_disk, on_disk)
    assert_true(in_memory.startswith("HTTP/1.1 200 ") and '"size":100000,"in_memory":true' in in_memory, in_memory)
    assert_equal(spooled_files(), before)


def test_a_client_that_leaves_mid_upload() raises:
    var before = spooled_files()
    var server = start(1 << 30)
    var p = server.port()
    var req = upload_request(String("y") * (3 * 1024 * 1024))
    var left = run(p, req, piece=65536, stop=2 * 1024 * 1024)
    var rt = Runtime()
    var waited = 0
    while waited < 2000 and spooled_files() != before:
        _ = rt.block_on(pause())
        waited += 50
    var after = spooled_files()
    var ok = run(p, upload_request("again"))
    server.stop()
    _ = server.join()
    assert_equal(left, "LEFT")
    assert_equal(after, before)  # its temporary file is gone
    assert_true(ok.startswith("HTTP/1.1 200 "), ok)


__async def pause() -> Int:
    _ = __await sleep_ms(50)
    return 0


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
