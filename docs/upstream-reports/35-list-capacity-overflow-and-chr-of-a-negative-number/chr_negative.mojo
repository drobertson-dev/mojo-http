from std.sys import argv


def main():
    var n = -15 - len(argv())          # -16 without arguments
    var s = String("abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk")
    s += chr(n)
    var t = s.lower()
    print(s.byte_length(), t.byte_length())
