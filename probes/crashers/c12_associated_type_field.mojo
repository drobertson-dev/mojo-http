# EXPECT: build failure "use of uninitialized value 'h.value'"
# FIXED: ana
# (Mojo 1.2.0, found 2026-11-02 designing Depends for dependencies with
# inputs; fails at -O0 and -O3, and on mojo-native-http's toolchain
# bd144c0f too, which plans a repair.) A struct field typed by a trait's
# associated type, `Self.T.Out`, reads as never initialized at its first
# use, though `__init__` sets it. A comptime alias of it fails the same
# way. Workaround: a type parameter that defaults to it, `struct Holder[T:
# _Value, V: ... = T.Out]` with `var value: Self.V` (mojo_http.api's
# `Depends`). If this builds, expect "ana".


trait _Value(Copyable, Deinitable):
    comptime Out: Copyable & Deinitable


@fieldwise_init
struct User(Copyable):
    var name: String


@fieldwise_init
struct CurrentUser(_Value):
    comptime Out = User
    var token: String


struct Holder[T: _Value](Copyable):
    var value: Self.T.Out

    def __init__(out self, var value: Self.T.Out):
        self.value = value^


def main() raises:
    var h = Holder[CurrentUser](User("ana"))
    print(h.value.name)
