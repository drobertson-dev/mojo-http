# Report 07: std.os.listdir reads past the end of readdir's buffer. Built
# with AddressSanitizer, listing a directory of 300 files reports a
# heap-buffer-overflow in `_list_macos` (std/os/os.mojo). Expected: no report,
# and "300 entries". Without ASAN the over-read goes unnoticed. The
# directory is made here and removed afterwards.
from std.os import listdir, remove, rmdir
from std.tempfile import mkdtemp


def main() raises:
    var d = mkdtemp()
    for i in range(300):
        with open(String(d, "/f", i), "w") as f:
            f.write("")
    print(len(listdir(d)), "entries")
    for i in range(300):
        remove(String(d, "/f", i))
    rmdir(d)
