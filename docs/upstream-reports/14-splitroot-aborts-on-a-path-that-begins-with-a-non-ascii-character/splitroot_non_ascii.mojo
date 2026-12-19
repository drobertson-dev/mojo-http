# `os.path.splitroot` of a path that begins with a character longer than one
# byte. Mojo 1.2.0 ends the process:
#   Assert Error: String span ends on, 1 which is not a codepoint boundary.
# Expected: three lines, the path unchanged as the tail.
from std.os.path import splitroot


def show(path: String):
    var drive, root, tail = splitroot(path)
    print("splitroot(", path, ") -> root [", root, "] tail [", tail, "]")


def main():
    show("a/b")
    show("éa/b")  # relative, begins with a two-byte character
    show("/éa/b")  # absolute, the same
