# EXPECT: compiler crash at -O1 and above (a segmentation fault in simplify-cf)
# FIXED: 2 2
# LEVELS: -O0 -O1 -O2 -O3
# A loop that every pass leaves by returning takes the rest of its block
# with it when the optimizer removes it, and a `try` in that rest was still
# on the list of those to elide afterwards: the pass then worked on an
# operation it had erased. The toolchain's patch 0053 takes it off the list.


@no_inline
def use(x: Int):
    print("u", x)


@no_inline
def f(n: Int) -> Int:
    var i = 0
    while i < 3:
        i += 1
        try:
            use(n)
        except e:
            pass
        else:
            return 2
    try:
        use(n)
    except e:
        pass
    return n


def main():
    print(f(1), f(5))
