// RUN: kgen-opt -lower-async-functions %s | FileCheck %s
// Many incomparable first-state branch regions expose the partial-dominance
// sort's invalid parent/child deletion order. Every branch is pruned from the
// hot resume, but all side effects must remain in the hot ramp.
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  // CHECK-LABEL: kgen.func @cleanup_hot_ramp(
  // CHECK-COUNT-12: kgen.call @observe
  // CHECK-NOT: kgen.call @observe
  // CHECK-LABEL: kgen.func @cleanup_resume(
  // CHECK-NOT: kgen.call @observe
  // CHECK: co.suspend {
  kgen.func @cleanup(%condition: !kgen.scalar<bool>, %value: index) async -> index {
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    hlcf.if %condition {
      hlcf.if %condition {
        kgen.call @observe(%value) : (index) -> ()
        hlcf.yield
      } else { hlcf.yield }
      hlcf.yield
    } else { hlcf.yield }
    co.suspend (%hdl) { co.suspend.end }
    hlcf.return %value : index
  }
  kgen.func @observe(%value: index) { hlcf.return }
  kgen.func @root(%condition: !kgen.scalar<bool>, %value: index) async {
    %result = co.hot_invoke[(!kgen.scalar<bool>, index) async -> index: @cleanup](%condition, %value)
    hlcf.return
  }
  kgen.func @entry(%condition: !kgen.scalar<bool>, %value: index) {
    %coro = co.invoke[(!kgen.scalar<bool>, index) async -> (): @root](%condition, %value)
    hlcf.return
  }
}
