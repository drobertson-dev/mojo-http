// RUN: kgen-opt -lower-async-functions -split-input-file %s | FileCheck %s

// A hot-only coroutine must save the next resume state at every suspension,
// including suspensions reached after its initial hot ramp has returned.
// Keep this case free of branches, loops, and by-reference results so it tests
// state updates independently of frame construction and control-flow lowering.
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {

// CHECK-LABEL: kgen.func @hot_two_sites_resume(
// CHECK-SAME: [[HOT_FRAME:%[a-zA-Z0-9_]+]]:
// CHECK-NOT: kgen.func
// CHECK-NOT: co.suspend
// CHECK: [[HOT_STATE1:%.*]] = kgen.param.constant: i32 = <1>
// CHECK-NEXT: [[HOT_SLOT1:%.*]] = kgen.struct.gep [[HOT_FRAME]][0]
// CHECK-NEXT: pop.store [[HOT_STATE1]], [[HOT_SLOT1]] : !kgen.pointer<i32>
// CHECK-NEXT: co.suspend {
// CHECK-NEXT: co.suspend.end
// CHECK-NEXT: }
// CHECK-NOT: kgen.func
// CHECK-NOT: co.suspend
// CHECK: [[HOT_STATE2:%.*]] = kgen.param.constant: i32 = <2>
// CHECK-NEXT: [[HOT_SLOT2:%.*]] = kgen.struct.gep [[HOT_FRAME]][0]
// CHECK-NEXT: pop.store [[HOT_STATE2]], [[HOT_SLOT2]] : !kgen.pointer<i32>
// CHECK-NEXT: co.suspend {
// CHECK-NEXT: co.suspend.end
// CHECK-NEXT: }
// CHECK-NOT: kgen.func
// CHECK-NOT: co.suspend
// CHECK: hlcf.return
// CHECK-NEXT: }
kgen.func @hot_two_sites(%value: index) async -> index {
  co.suspend (%hdl) {
    co.suspend.end
  }
  co.suspend (%hdl) {
    co.suspend.end
  }
  hlcf.return %value : index
}

// Only a hot invocation references hot_two_sites. A direct cold invocation of
// it would select the shared cold/hot construction path and mask this defect.
kgen.func @start_hot(%value: index) async {
  %result = co.hot_invoke[(index) async -> index: @hot_two_sites](%value)
  hlcf.return
}

kgen.func @entry(%value: index) {
  %coro = co.invoke[(index) async -> (): @start_hot](%value)
  hlcf.return
}

}
