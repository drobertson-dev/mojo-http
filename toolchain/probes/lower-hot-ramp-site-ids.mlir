// RUN: kgen-opt -lower-async-functions %s | FileCheck %s
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  // The ramp retains only the first suspension on either arm: IDs 1 and 3.
  // CHECK-LABEL: kgen.func @branch_gap_hot_ramp
  // CHECK: hlcf.if
  // CHECK: kgen.param.constant: i32 = <1>
  // CHECK: } else {
  // CHECK: kgen.param.constant: i32 = <3>
  // CHECK-LABEL: kgen.func @branch_gap_resume
  // CHECK: kgen.param.constant: i32 = <1>
  // CHECK: kgen.param.constant: i32 = <2>
  // CHECK: kgen.param.constant: i32 = <3>
  kgen.func @branch_gap(%selected: !kgen.scalar<bool>, %value: index) async -> index {
    hlcf.if %selected {
      co.suspend (%hdl) { co.suspend.end }
      co.suspend (%hdl) { co.suspend.end }
      hlcf.yield
    } else {
      co.suspend (%hdl) { co.suspend.end }
      hlcf.yield
    }
    hlcf.return %value : index
  }
  kgen.func @root(%selected: !kgen.scalar<bool>, %value: index) async {
    %result = co.hot_invoke[(!kgen.scalar<bool>, index) async -> index: @branch_gap](%selected, %value)
    hlcf.return
  }
  kgen.func @entry(%selected: !kgen.scalar<bool>, %value: index) {
    %coro = co.invoke[(!kgen.scalar<bool>, index) async -> (): @root](%selected, %value)
    hlcf.return
  }
}
