# std.tempfile.gettempdir(): what it does on the file system each time it is called.
from std.tempfile import gettempdir
from std.sys import argv

def main() raises:
    var n = Int(String(argv()[1]))
    for i in range(n):
        var d = gettempdir()
        print("call", i, "->", d.value() if d else String("none"))
