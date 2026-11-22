// RUN: kgen-opt -lower-arg-conventions -verify-parameters %s | FileCheck %s

!payload = !kgen.struct<(index, index) memoryOnly>
!ptr = !kgen.pointer<!payload>
!result = !kgen.pointer<index>

// Owned storage is transferred by value; borrowed storage stays a pointer.
// CHECK-LABEL: kgen.func @consume(
// CHECK-SAME: %arg0: !kgen.struct<(index, index) memoryOnly> owned,
// CHECK-SAME: %arg1: !kgen.pointer<struct<(index, index) memoryOnly>> imm_mem,
// CHECK-SAME: %arg2: !kgen.pointer<struct<(index, index) memoryOnly>> mut,
// CHECK-SAME: %arg3: !kgen.pointer<index> byref_result) async
// CHECK: [[LOCAL:%.*]] = pop.stack_allocation 1 x struct<(index, index) memoryOnly>
// CHECK: pop.store %arg0, [[LOCAL]]
kgen.func @consume(%owned: !ptr owned_in_mem, %read: !ptr imm_mem,
                   %write: !ptr mut, %result: !result byref_result) async {
  %field = kgen.struct.gep %owned[0] : <!payload>
  %value = pop.load %field : !kgen.pointer<index>
  co.suspend { co.suspend.end }
  pop.store %value, %result : !result
  hlcf.return
}

// The cold call omits its trailing result slot.
// CHECK-LABEL: kgen.func @cold(
// CHECK: [[VALUE:%.*]] = pop.load %arg0
// CHECK: co.invoke[(!kgen.struct<(index, index) memoryOnly> owned,
// CHECK-SAME: @consume]([[VALUE]], %arg1, %arg2)
kgen.func @cold(%owned: !ptr, %read: !ptr, %write: !ptr) {
  %co = co.invoke[(!ptr owned_in_mem, !ptr imm_mem, !ptr mut,
                   !result byref_result) async -> (): @consume](%owned, %read, %write)
  hlcf.return
}

// A hot call retains its trailing result slot.
// CHECK-LABEL: kgen.func @hot(
// CHECK: [[VALUE:%.*]] = pop.load %arg0
// CHECK: co.hot_invoke[(!kgen.struct<(index, index) memoryOnly> owned,
// CHECK-SAME: @consume]([[VALUE]], %arg1, %arg2, %arg3)
kgen.func @hot(%owned: !ptr, %read: !ptr, %write: !ptr, %result: !result) async {
  co.hot_invoke[(!ptr owned_in_mem, !ptr imm_mem, !ptr mut,
                 !result byref_result) async -> (): @consume](%owned, %read, %write, %result)
  hlcf.return
}
