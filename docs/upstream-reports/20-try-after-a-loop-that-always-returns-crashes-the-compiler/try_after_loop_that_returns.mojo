# Report 20: a `try` after a loop that every pass leaves by returning.
# Expected: u 1, u 5, then 2 2.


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
