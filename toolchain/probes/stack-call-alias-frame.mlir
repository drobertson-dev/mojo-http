// An opaque call can return its stack-address argument. A pointer result used
// after suspension must not point into a returned resume stack.
// CHECK-LABEL: kgen.func @call_alias_resume
// CHECK-NOT: pop.stack_allocation
// CHECK: kgen.call @identity
// CHECK-NOT: pop.stack_allocation
// CHECK: co.suspend
// CHECK-NOT: pop.stack_allocation
// CHECK-LABEL: kgen.func @entry
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  kgen.func @identity(%ptr: !kgen.pointer<index>) -> !kgen.pointer<index> {
    hlcf.return %ptr : !kgen.pointer<index>
  }
  kgen.func @call_alias(%value: index) async -> index {
    %slot = pop.stack_allocation 1 x index
    pop.store %value, %slot : !kgen.pointer<index>
    %alias = kgen.call @identity(%slot) : (!kgen.pointer<index>) -> !kgen.pointer<index>
    %zero = kgen.param.constant: index = <0>
    %one = kgen.param.constant: index = <1>
    hlcf.loop (%i = %zero : index) {
      co.suspend (%hdl) { co.suspend.end }
      %result = pop.load %alias : !kgen.pointer<index>
      %next = index.add %i, %one
      %done = index.cmp sge(%next, %value)
      %ready = pop.cast_from_builtin %done : i1 to !kgen.scalar<bool>
      hlcf.if %ready {
        hlcf.return %result : index
      } else {
        hlcf.continue %next : index
      }
      hlcf.unreachable
    }
    hlcf.unreachable
  }
  kgen.func @entry(%value: index) {
    %coro = co.invoke[(index) async -> index: @call_alias](%value)
    hlcf.return
  }
}
