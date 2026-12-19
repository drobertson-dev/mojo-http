@no_inline
def f(n: Int) -> Int:
    var t = List[Int]()
    t.append(n)
    var u = 0
    for i in range(0, 5):
        u = 0
        while u < 2:
            u += 1
        else:
            break
    return t[0] + u

def main():
    print("f", f(40))
