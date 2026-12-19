from std.sys import argv
from std.tempfile import NamedTemporaryFile


def main() raises:
    with NamedTemporaryFile(dir=String(argv()[1])) as f:
        print(f.name)
