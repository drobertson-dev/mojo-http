// An if yield can carry a stack address to a result used after suspension.
// CHECK-LABEL: kgen.func @if_alias_resume
// CHECK-NOT: pop.stack_allocation
// CHECK: hlcf.if
// CHECK-NOT: pop.stack_allocation
// CHECK: co.suspend
// CHECK-NOT: pop.stack_allocation
// CHECK-LABEL: kgen.func @entry
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  kgen.func @if_alias(%value: index, %fallback: !kgen.pointer<index>) async -> index {
    %slot = pop.stack_allocation 1 x index
    pop.store %value, %slot : !kgen.pointer<index>
    %zero = kgen.param.constant: index = <0>
    %one = kgen.param.constant: index = <1>
    %positive = index.cmp sge(%value, %zero)
    %condition = pop.cast_from_builtin %positive : i1 to !kgen.scalar<bool>
    %alias = hlcf.if %condition -> !kgen.pointer<index> {
      hlcf.yield %slot : !kgen.pointer<index>
    } else {
      hlcf.yield %fallback : !kgen.pointer<index>
    }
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
  kgen.func @entry(%value: index, %fallback: !kgen.pointer<index>) {
    %coro = co.invoke[(index, !kgen.pointer<index>) async -> index: @if_alias](%value, %fallback)
    hlcf.return
  }
}
