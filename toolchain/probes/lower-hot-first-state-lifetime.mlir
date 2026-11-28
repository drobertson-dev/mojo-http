// RUN: kgen-opt -lower-async-functions %s | FileCheck %s
// A first-state region starts with a frame allocation and lifetime marker.
// Both disappear during frame insertion; pruning must not retain their address.
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  // CHECK-LABEL: kgen.func @branch_resume(
  // CHECK: co.suspend {
  // CHECK: co.suspend {
  kgen.func @branch(%selected: !kgen.scalar<bool>, %value: index) async -> index {
    hlcf.if %selected {
      %slot = pop.stack_allocation 1 x index align 1 marked
      pop.stack_alloc.lifetime.start(%slot) : !kgen.pointer<index>
      pop.store %value, %slot : !kgen.pointer<index>
      co.suspend (%hdl) {
        %loaded = pop.load %slot : !kgen.pointer<index>
        kgen.call @observe(%loaded) : (index) -> ()
        co.suspend.end
      }
      pop.stack_alloc.lifetime.end(%slot) : !kgen.pointer<index>
      hlcf.yield
    } else {
      co.suspend (%hdl) { co.suspend.end }
      hlcf.yield
    }
    hlcf.return %value : index
  }
  kgen.func @observe(%value: index) { hlcf.return }
  kgen.func @root(%selected: !kgen.scalar<bool>, %value: index) async {
    %result = co.hot_invoke[(!kgen.scalar<bool>, index) async -> index: @branch](%selected, %value)
    hlcf.return
  }
  kgen.func @entry(%selected: !kgen.scalar<bool>, %value: index) {
    %coro = co.invoke[(!kgen.scalar<bool>, index) async -> (): @root](%selected, %value)
    hlcf.return
  }
}
