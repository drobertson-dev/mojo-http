# Two values modified in a `while` loop that awaits are both used after the
# loop: one of them comes back wrong. Uses only the stdlib AsyncRT.
from std.runtime._asyncrt import _run, create_task


__async def ten() -> Int:
    return 10


__async def two_values_after_loop() -> Int:
    var got = 0
    var reads = 0
    while reads < 5:
        got += __await create_task(ten())
        reads += 1
    return got * 100 + reads  # expect 50 * 100 + 5 = 5005


__async def one_value_after_loop() -> Int:
    var got = 0
    var reads = 0
    while reads < 5:
        got += __await create_task(ten())
        reads += 1
    return got  # expect 50


__async def for_range_offset() -> Int:
    var total = 0
    for i in range(1, 4):
        total += __await create_task(ten()) + i
    return total  # expect 30 + 6 = 36


def main():
    print("two values after loop:", _run(two_values_after_loop()), "(expect 5005)")
    print("one value after loop :", _run(one_value_after_loop()), "(expect 50)")
    print("for i in range(1, 4)  :", _run(for_range_offset()), "(expect 36)")
