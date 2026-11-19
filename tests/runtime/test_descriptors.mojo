# Room for a process's descriptors made ahead (mojo_http/platform/socket.mojo,
# `reserve_descriptors`): the kernel's table holds what was asked for at once.
# Linux only: /proc/self/status says how large the table is.

from std.sys.info import CompilationTarget
from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.platform.fs import close_file, open_read, pread
from mojo_http.platform.socket import reserve_descriptors


def _fd_size() -> Int:
    """`FDSize` in /proc/self/status: the slots the descriptor table has; -1 if
    it can't be read."""
    var fd = open_read("/proc/self/status")
    if fd < 0:
        return -1
    var text = List[UInt8](length=4096, fill=0)
    var n = pread(fd, Int(text.unsafe_ptr()), 4096, 0)
    close_file(fd)
    var key = "FDSize:"
    var kb = key.as_bytes()
    var i = 0
    while i + len(kb) < n:
        var same = True
        for k in range(len(kb)):
            if text[i + k] != kb[k]:
                same = False
                break
        if same:
            var v = 0
            var j = i + len(kb)
            while j < n and (text[j] == UInt8(32) or text[j] == UInt8(9)):
                j += 1
            while j < n and text[j] >= UInt8(48) and text[j] <= UInt8(57):
                v = v * 10 + Int(text[j]) - 48
                j += 1
            return v
        i += 1
    return -1


def test_room_for_descriptors_is_made_at_once() raises:
    comptime if CompilationTarget.is_linux():
        var before = _fd_size()
        if before < 0:
            return  # no /proc here
        var fd = open_read("/proc/self/status")
        assert_true(fd >= 0)
        var want = 4 * before
        var got = reserve_descriptors(Int32(fd), want)
        close_file(fd)
        if got < want:
            return  # the limit on open files is lower than that
        assert_true(_fd_size() >= want, String("the table holds ", _fd_size(), " for ", want, " asked"))
    else:
        assert_equal(reserve_descriptors(Int32(0), 4096), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
