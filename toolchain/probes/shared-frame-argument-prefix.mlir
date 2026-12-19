// RUN: kgen-opt -lower-async-functions %s | FileCheck %s
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  kgen.func @observe(%value: i64) { hlcf.return }

  // The child is started cold by one caller and hot by another, and both
  // ramps fill one frame: the argument used after the suspension is stored
  // in the same field by both, and read back from that field.
  // CHECK-LABEL: kgen.func @dual_hot_ramp(
  // CHECK: [[HOT:%.*]] = kgen.struct.gep %0[8]
  // CHECK-NEXT: pop.store %arg3, [[HOT]] : !kgen.pointer<index>
  // CHECK-LABEL: kgen.func @dual_ramp(
  // CHECK: [[COLD:%.*]] = kgen.struct.gep %0[8]
  // CHECK-NEXT: pop.store %arg1, [[COLD]] : !kgen.pointer<index>
  // CHECK-LABEL: kgen.func @dual_resume(
  // CHECK: co.suspend
  // CHECK: [[SHARED:%.*]] = kgen.struct.gep %arg0[8]
  // CHECK-NEXT: pop.load [[SHARED]] : !kgen.pointer<index>
  kgen.func @dual(%firstOnly: i64, %shared: index) async -> index {
    kgen.call @observe(%firstOnly) : (i64) -> ()
    co.suspend { co.suspend.end }
    hlcf.return %shared : index
  }
  kgen.func @cold(%firstOnly: i64, %shared: index) {
    %co = co.invoke[(i64, index) async -> index: @dual](%firstOnly, %shared)
    hlcf.return
  }
  kgen.func @hot(%firstOnly: i64, %shared: index) async -> index {
    %result = co.hot_invoke[(i64, index) async -> index: @dual](%firstOnly, %shared)
    hlcf.return %result : index
  }
  kgen.func @entry(%firstOnly: i64, %shared: index) {
    %co = co.invoke[(i64, index) async -> index: @hot](%firstOnly, %shared)
    hlcf.return
  }
}
