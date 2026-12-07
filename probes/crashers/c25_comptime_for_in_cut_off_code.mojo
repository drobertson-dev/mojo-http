# EXPECT: compiler crash at -O1 and above (a segmentation fault while the comptime for is expanded)
# FIXED: 100110 100113 100112 100115 100117 100119
# LEVELS: -O0 -O1 -O3
# The code after a `comptime if` arm that ends in a jump is not reached (c24).
# Here it holds a `comptime for` under a run-time `if`: the expansion still
# had that loop on its list, and unrolled it with a value the `comptime if`
# had taken away. The toolchain's patch 0068 takes the code out when it is
# cut off. Modular's 1.2.0 crashes on this file at the default level.


@no_inline
def f(m: Int) -> Int:
    var h = m
    comptime for i in range(2):
        if m < 50:
            comptime if i == 0:
                h += 10
                continue
            if m % 2 == 1:
                comptime for j in range(0):
                    h += 1
                else:
                    h += 2
        h += 100
    else:
        h += 100000
    return h


def main():
    print(f(0), f(1), f(2), f(3), f(5), f(7))
