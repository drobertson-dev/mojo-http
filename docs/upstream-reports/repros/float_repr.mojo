# Report 06: a Float64 written by the standard library reads back as another
# double, or takes a tie's odd last digit. Expected: every line prints its
# input unchanged (Python's repr of the double), and "round-trips: True".
def main() raises:
    for text in [
        "1.2945809220076821e+17",
        "9.223720368547781e+16",
        "1.0020000000000001e+22",
        "1.8889465931530242e+22",
        "2.9802322387695312e-08",
        "239905980008.20312",
    ]:
        var v = atof(text)
        var written = String(v)
        print(text, "->", written, "round-trips:", atof(written) == v)
