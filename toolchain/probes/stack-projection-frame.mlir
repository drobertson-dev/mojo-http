// A projected pointer, rather than the allocation result, is used after
// suspension in a loop with an early return. The enclosing region terminates
// in unreachable, so its state does not describe the allocation's lifetime.
// Spilling only the projection leaves it pointing into a returned resume stack.
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  // CHECK-LABEL: kgen.func @projection_resume
  // CHECK-NOT: pop.stack_allocation
  // CHECK: [[SLOT:%.*]] = kgen.struct.gep %arg0[7]
  // CHECK: [[ALIAS:%.*]] = pop.pointer.bitcast [[SLOT]]
  // CHECK: pop.store {{.*}}, [[ALIAS]]
  // CHECK: co.suspend
  // CHECK-NOT: pop.stack_allocation
  // CHECK: [[SAVED:%.*]] = kgen.struct.gep %arg0[8]
  // CHECK: [[RESUMED:%.*]] = pop.load {{.*}}[[SAVED]]
  // CHECK: pop.load {{.*}}[[RESUMED]]
  // CHECK-LABEL: kgen.func @entry
  kgen.func @projection(%value: index) async -> index {
    %slot = pop.stack_allocation 1 x struct<(index)>
    %alias = pop.pointer.bitcast %slot : !kgen.pointer<struct<(index)>> to !kgen.pointer<index>
    pop.store %value, %alias : !kgen.pointer<index>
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
    %coro = co.invoke[(index) async -> index: @projection](%value)
    hlcf.return
  }
}
