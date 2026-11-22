# RUN: %parse-mojo-isolated %s --mlir-print-debuginfo -o %t.mlir
# RUN: kgen-opt %t.mlir -lower-semantic-cf -check-lifetimes -verify-parameters | FileCheck %s

# Whole-storage lifetimes differ from field-value liveness. A partial overwrite
# must not end the storage used by surviving fields; fieldwise construction
# must begin the initializer's local storage before writing those fields.


# CHECK-LABEL: lit.struct.decl @TrivialPair
struct TrivialPair(ImplicitlyCopyable, TrivialRegisterPassable):
    var left: Int
    var right: Int

    # CHECK-LABEL: lit.fn @"__init__
    # CHECK: %self = lit.var.decl "self" initoutarg
    # CHECK-NEXT: lit.var.lifetime.start %self
    # CHECK: lit.ref.struct.ger %self[left]
    # CHECK: lit.ref.store
    # CHECK: lit.ref.struct.ger %self[right]
    # CHECK: lit.ref.store
    # CHECK: lit.load.consume %self
    # CHECK-NEXT: lit.var.lifetime.end %self
    def __init__(out self):
        self.left = 1
        self.right = 2

    def touch(mut self) -> Int:
        self.left += 1
        return self.left


# CHECK-LABEL: lit.fn @"partial_store
# CHECK: lit.call {{.*}}@"touch(
# CHECK-NOT: lit.var.lifetime.end %pair
# CHECK: lit.ref.store
# CHECK: lit.var.lifetime.end %pair
# CHECK: hlcf.return
def partial_store() -> Int:
    var pair = TrivialPair()
    _ = pair.touch()
    pair.right = pair.left + 1
    return pair.left + pair.right


# CHECK-LABEL: lit.fn @"partial_store_loop
# CHECK: lit.call {{.*}}@"touch(
# CHECK-NOT: lit.var.lifetime.end %pair
# CHECK: lit.ref.store
# CHECK: hlcf.loop
# CHECK: lit.var.lifetime.end %pair
# CHECK: hlcf.break
def partial_store_loop() -> Int:
    var pair = TrivialPair()
    _ = pair.touch()
    pair.right = pair.left + 3
    while pair.left < pair.right:
        _ = pair.touch()
    return 42


# A whole-value reassignment still ends the old value and starts new storage
# before the replacement is stored. This control must retain both markers.
# CHECK-LABEL: lit.fn @"whole_store_control
# CHECK: lit.call {{.*}}@"touch(
# CHECK-NEXT: lit.var.lifetime.end %pair
# CHECK: lit.var.lifetime.start %pair
# CHECK-NEXT: lit.ref.store
def whole_store_control() -> Int:
    var pair = TrivialPair()
    _ = pair.touch()
    pair = TrivialPair()
    return pair.left


@fieldwise_init
struct Cycle(Iterator, TrivialRegisterPassable):
    comptime Element = Int
    var remaining: Int

    def __iter__(self) -> Self:
        return self

    def __next__(mut self) raises StopIteration -> Int:
        if self.remaining > 0:
            self.remaining -= 1
            return 1
        raise StopIteration()


struct Piece(Movable):
    var value: Int

    def __init__(out self):
        self.value = 1

    def touch(mut self):
        self.value += 1

    def __deinit__(deinit self):
        pass


# A nested loop's fixed point must not demand an initializer field that is
# initialized only after the loop. In particular StopIteration must not run a
# destructor for `later` before its first initialization.
# CHECK-LABEL: lit.struct.decl @PartialOwner
struct PartialOwner(Movable):
    var count: Int
    var first: Piece
    var later: Piece

    # CHECK-LABEL: lit.fn @"__init__
    # CHECK-NOT: __deinit__
    # CHECK: hlcf.loop
    # CHECK-NOT: __deinit__
    # CHECK: hlcf.loop
    # CHECK-NOT: __deinit__
    # CHECK: lit.ref.struct.ger %self[later]
    # CHECK: lit.call {{.*}}@Piece::@"__init__
    # CHECK-NOT: __deinit__
    # CHECK: hlcf.return
    def __init__(out self, count: Int):
        self.count = count
        self.first = Piece()
        for _ in Cycle(2):
            while self.count > 0:
                self.count -= 1
            self.first.touch()
        self.later = Piece()
