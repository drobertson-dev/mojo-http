// RUN: kgen-opt -lower-async-functions -split-input-file %s | FileCheck %s
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  // CHECK-LABEL: kgen.func @ready_ramp(
  // CHECK-NOT: kgen.call_indirect
  // CHECK: hlcf.return
  // CHECK-LABEL: kgen.func @ready_resume(
  // CHECK: pop.store
  // CHECK: hlcf.return
  kgen.func @ready(%value: index) async -> index {
    hlcf.return %value : index
  }
  // This function has a direct suspension on every return path. It still must
  // be cold: the ready child can synchronously resume its unpublished parent.
  // CHECK-LABEL: kgen.func @middle_ramp(
  // CHECK-NOT: kgen.call_indirect
  // CHECK: hlcf.return
  // CHECK-LABEL: kgen.func @middle_resume(
  // CHECK: [[CHILD:%.*]] = kgen.call @ready_ramp
  // CHECK-NEXT: [[SLOT:%.*]] = kgen.struct.gep %arg0
  // CHECK-NEXT: pop.store [[CHILD]], [[SLOT]]
  // CHECK: co.suspend {
  // CHECK: kgen.call_indirect musttail {{.*}}([[CHILD]])
  // CHECK-NEXT: co.suspend.end
  // CHECK-NEXT: }
  // CHECK: [[LOADED:%.*]] = pop.load
  // CHECK: [[READY_RESULT:%.*]] = pop.load
  // CHECK: pop.aligned_free [[LOADED]]
  // CHECK: co.suspend {
  kgen.func @middle(%value: index) async -> index {
    %result = co.hot_invoke[(index) async -> index: @ready](%value)
    co.suspend (%hdl) { co.suspend.end }
    hlcf.return %result : index
  }
  // CHECK-LABEL: kgen.func @outer_resume(
  // CHECK: [[MID:%.*]] = kgen.call @middle_ramp
  // CHECK: pop.store [[MID]]
  // CHECK: co.suspend {
  // CHECK: kgen.call_indirect musttail {{.*}}([[MID]])
  // CHECK: pop.aligned_free
  kgen.func @outer(%value: index) async -> index {
    %result = co.hot_invoke[(index) async -> index: @middle](%value)
    hlcf.return %result : index
  }
  kgen.func @entry(%value: index) {
    %root = co.invoke[(index) async -> index: @outer](%value)
    hlcf.return
  }
}

// -----

module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  // A guaranteed direct first suspension keeps the existing hot protocol.
  // CHECK-LABEL: kgen.func @delayed_hot_ramp(
  // CHECK: pop.store
  // CHECK: hlcf.return
  // CHECK-LABEL: kgen.func @delayed_resume(
  // CHECK: co.suspend {
  kgen.func @delayed(%value: index) async -> index {
    co.suspend (%hdl) { co.suspend.end }
    hlcf.return %value : index
  }
  // CHECK-LABEL: kgen.func @outer_resume(
  // CHECK: co.suspend {
  // CHECK: kgen.call @delayed_hot_ramp
  // CHECK: pop.aligned_free
  kgen.func @outer(%value: index) async -> index {
    %result = co.hot_invoke[(index) async -> index: @delayed](%value)
    hlcf.return %result : index
  }
  kgen.func @entry(%value: index) {
    %root = co.invoke[(index) async -> index: @outer](%value)
    hlcf.return
  }
}
