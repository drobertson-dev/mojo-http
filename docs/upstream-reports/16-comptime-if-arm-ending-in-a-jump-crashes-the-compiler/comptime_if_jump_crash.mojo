# In a `comptime for`: a `comptime if` arm that ends in `continue`, inside a
# run-time `if`, with another `comptime if ...: continue` after it. Mojo
# 1.2.0 crashes while compiling this file at the default level (a
# segmentation fault; it builds with -O0). Expected: `11 207`, then
# `100113 100112`.


@no_inline
def f(m: Int) -> Int:
    var h = m
    comptime for i in range(2):
        if m < 5:
            comptime if i == 0:
                h += 10
                continue
            comptime if i == 1:
                continue
        h += 100
    return h


@no_inline
def g(m: Int) -> Int:
    # The code the first arm cuts off holds a `comptime for` under a run-time
    # `if`: a crash of its own (remove `f` to see it). Expected: `100113 100112`.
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
    print(f(1), f(7))
    print(g(1), g(2))
