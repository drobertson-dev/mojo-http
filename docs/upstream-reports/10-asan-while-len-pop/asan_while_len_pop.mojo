# Report 10: builds and prints 4950 normally; with `--sanitize address` on
# linux-64 the build fails ("operand #0 does not dominate this use").
#
#   mojo build --sanitize address asan_while_len_pop.mojo
def main() raises:
    var want = List[Int]()
    for i in range(100):
        want.append(i)
    var n = 0
    while len(want) > 0:
        n += want.pop(0)
    print(n)
