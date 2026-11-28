// RUN: kgen-opt -lower-async-functions %s | FileCheck %s
// RUN: kgen-opt -lower-async-functions='use-liveness-frame-evaluation=true' %s | FileCheck %s
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  kgen.func @observe(%value: i64) { hlcf.return }

  // The argument used after suspension must occupy the same field in both
  // layouts. The cold-only argument belongs after that common prefix.
  // CHECK-LABEL: kgen.func @dual_resume(
  // CHECK: [[COLD:%.*]] = pop.pointer.bitcast %arg0
  // CHECK: [[FIRST:%.*]] = kgen.struct.gep [[COLD]][8]
  // CHECK: pop.load [[FIRST]]
  // CHECK: co.suspend
  // CHECK: [[SHARED:%.*]] = kgen.struct.gep %arg0[7]
  // CHECK: pop.load [[SHARED]]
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
