# Report 23: `atof` of a text that is only a sign, white space or one letter
# reads one byte past the text's end.
#
# Each text is put in an allocation of exactly its length, which a build with
# `--sanitize address` watches.
# Expected: six lines "not a number", and no sanitizer report.


def try_one(text: StaticString):
    var bytes = List[UInt8](capacity=text.byte_length())
    for byte in text.as_bytes():
        bytes.append(byte)
    var exact = StringSpan(unsafe_from_utf8=Span(bytes))
    try:
        print("a number:", atof(exact))
    except e:
        print("not a number")


def main():
    try_one("-")
    try_one("+")
    try_one(" ")
    try_one("i")
    try_one("n")
    try_one("F")
