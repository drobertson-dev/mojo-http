# Report 06: a Float64 written by the standard library reads back as another
# double. Expected: every line prints "round-trips: True".
def main() raises:
    for text in ["1.2945809220076821e+17", "4.6610286190088877e+17", "6.0258873422000644e+19", "92237203685477808"]:
        var v = atof(text)
        var written = String(v)
        print(text, "->", written, "round-trips:", atof(written) == v)
