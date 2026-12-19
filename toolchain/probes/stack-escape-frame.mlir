// A pointer to a stack allocation is stored in another local before a
// suspension, and after it the pointee is reached only through the holder.
// The pointee's lifetime ends after the suspension (as the front end marks
// it: an origin in use keeps its storage), so it must be backed by the
// coroutine frame too.
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  // CHECK-LABEL: kgen.func @escape_resume
  // CHECK-NOT: pop.stack_allocation
  // CHECK: [[PERSISTENT:%.*]] = kgen.struct.gep %arg0[7]
  // CHECK: pop.store {{.*}}, [[PERSISTENT]]
  // CHECK: pop.store [[PERSISTENT]], {{.*}}
  // CHECK: co.suspend
  // CHECK-NOT: pop.stack_allocation
  // CHECK-LABEL: kgen.func @entry
  kgen.func @escape(%value: index) async -> index {
    %slot = pop.stack_allocation 1 x index marked
    %holder = pop.stack_allocation 1 x !kgen.pointer<index> marked
    pop.stack_alloc.lifetime.start(%slot, %holder) : !kgen.pointer<index>, !kgen.pointer<!kgen.pointer<index>>
    pop.store %value, %slot : !kgen.pointer<index>
    pop.store %slot, %holder : !kgen.pointer<!kgen.pointer<index>>
    co.suspend (%hdl) { co.suspend.end }
    %pointer = pop.load %holder : !kgen.pointer<!kgen.pointer<index>>
    %result = pop.load %pointer : !kgen.pointer<index>
    pop.stack_alloc.lifetime.end(%slot, %holder) : !kgen.pointer<index>, !kgen.pointer<!kgen.pointer<index>>
    hlcf.return %result : index
  }
  kgen.func @entry(%value: index) {
    %coro = co.invoke[(index) async -> index: @escape](%value)
    hlcf.return
  }
}
