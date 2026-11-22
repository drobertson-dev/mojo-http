// RUN: kgen-opt -lower-async-functions %s | FileCheck %s
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  // The unmarked allocation has lexical lifetime through the suspension, even
  // though its SSA uses are all before the suspension. Frame replacement must
  // rewrite these same-state uses too, before deleting the allocation.
  // CHECK-LABEL: kgen.func @local_resume
  // CHECK-NOT: pop.stack_allocation
  // CHECK: pop.store
  // CHECK: pop.load
  // CHECK: co.suspend
  kgen.func @local(%value: index) async -> index {
    %slot = pop.stack_allocation 1 x index align 1
    pop.store %value, %slot : !kgen.pointer<index>
    %loaded = pop.load %slot : !kgen.pointer<index>
    co.suspend (%hdl) { co.suspend.end }
    hlcf.return %loaded : index
  }
  kgen.func @entry(%value: index) {
    %coro = co.invoke[(index) async -> index: @local](%value)
    hlcf.return
  }
}
