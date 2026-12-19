# Report 12, second fault: prints 0 when it builds. With Mojo 1.2.0 at the
# default optimization level the build fails more often than not, each time
# differently (a crash, or an error naming a parameter from elsewhere in the
# program); with a fresh cache, 12 of 18 builds failed. It always builds at
# -O0.
#
#   mojo build set_before_known_return.mojo
def f(n: Int) -> Int:
    var v = n
    var k = 0
    while k < 3:
        if k == 0:
            v += 1
            return 0
        k += 1
    return v


def main():
    print(f(5))
