# Report 11, second symptom: prints 10 when right. Mojo 1.2.0 does not build
# it ("'sccp' can only be run on operations with all single block regions").
#
#   mojo run loop_nested_exit_test.mojo
@no_inline
def run(limit: Int, gate: Int) -> Int:
    var i = 0
    var work = 0
    while True:
        if work >= gate:
            if i < limit:
                pass
            else:
                break
        work += 1
        i += 1
    return work


def main():
    print(run(3, 10))
