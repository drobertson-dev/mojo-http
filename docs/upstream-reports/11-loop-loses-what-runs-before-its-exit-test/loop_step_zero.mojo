# Report 11, fifth symptom: prints "passes: 0" when right. Mojo 1.2.0 crashes
# while compiling it.
#
#   mojo run loop_step_zero.mojo
def passes() -> Int:
    var seen = List[Int]()
    var i = 5
    var step = 0
    while i < 3:
        seen.append(i)
        i += step
    return len(seen)


def main():
    print("passes:", passes())
