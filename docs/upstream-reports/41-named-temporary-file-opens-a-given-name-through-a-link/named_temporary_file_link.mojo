import std.os
from std.tempfile import NamedTemporaryFile, mkdtemp


def main() raises:
    var dir = mkdtemp()
    var target = String(dir, "/target")
    with open(target, "w") as f:
        f.write("as it was")
    var link = String(dir, "/link")
    std.os.symlink(target, link)
    # A name given to NamedTemporaryFile is opened as any file is: through the
    # link at it, and over what is there.
    with NamedTemporaryFile(name=link, delete=False) as t:
        t.write("written through name=")
    with open(target, "r") as f:
        print("the file the link points to now holds:", f.read())
