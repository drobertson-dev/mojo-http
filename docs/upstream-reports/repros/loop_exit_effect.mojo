# Report 11: prints "sends: 5" when right. Mojo 1.2.0 prints "sends: 4": the
# send on the pass that leaves the loop is dropped.
#
#   mojo run loop_exit_effect.mojo
def main():
    var sent = List[Int]()
    var tries = 0
    while True:
        sent.append(tries)
        if tries > 3:
            break
        tries += 1
    print("sends:", len(sent), "tries:", tries)
