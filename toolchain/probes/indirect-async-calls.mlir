// RUN: kgen-opt -lower-async-functions -split-input-file %s | FileCheck %s
// RUN: kgen-opt -lower-async-functions='use-liveness-frame-evaluation=true' -split-input-file %s | FileCheck %s

!handler = !kgen.generator<(index, !kgen.pointer<index> byref_result) async -> ()>
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
// An address-only async function must retain a cold entry point.
// CHECK-LABEL: kgen.func @leaf_ramp(
// CHECK-SAME: index) -> !kgen.pointer<struct<
// CHECK-LABEL: kgen.func @leaf_resume(
kgen.func @leaf(%x: index, %result: !kgen.pointer<index> byref_result) async {
  co.suspend { co.suspend.end }
  pop.store %x, %result : !kgen.pointer<index>
  hlcf.return
}

// CHECK-LABEL: kgen.func @get_handler()
// CHECK-SAME: !kgen.generator<(index) -> !kgen.pointer<struct<
// CHECK: kgen.param.constant
// CHECK-SAME: @leaf_ramp
kgen.func @get_handler() -> !handler {
  %f = kgen.param.constant : (index, !kgen.pointer<index> byref_result) async -> () = <@leaf>
  hlcf.return %f : !handler
}

// CHECK-LABEL: kgen.func @invoke(
// CHECK-SAME: !kgen.generator<(index) -> !kgen.pointer<struct<
// CHECK: kgen.call_indirect %arg0(%arg1)
// CHECK-NOT: co.invoke_indirect
kgen.func @invoke(%f: !handler, %x: index) -> !co.routine {
  %co = co.invoke_indirect %f(%x) : (!handler, index) -> !co.routine
  hlcf.return %co : !co.routine
}

// The callable is spilled across suspension. Nested function types in the
// coroutine frame and load/store pointers must change to the cold signature.
// CHECK-LABEL: kgen.func @through_frame_ramp(
// CHECK-SAME: !kgen.generator<(index) -> !kgen.pointer<struct<
// CHECK-LABEL: kgen.func @through_frame_resume(
// CHECK: kgen.call_indirect
kgen.func @through_frame(%f: !handler, %x: index) async -> !co.routine {
  co.suspend { co.suspend.end }
  %co = co.invoke_indirect %f(%x) : (!handler, index) -> !co.routine
  hlcf.return %co : !co.routine
}
kgen.func @start(%f: !handler, %x: index) -> !co.routine {
  %co = co.invoke[(!handler, index) async -> !co.routine: @through_frame](%f, %x)
  hlcf.return %co : !co.routine
}
}

// -----

// A zero-argument signature must round-trip and lower without inventing slots.
!handler = !kgen.generator<() async -> index>
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
// CHECK-LABEL: kgen.func @no_args(
// CHECK-SAME: !kgen.generator<() -> !kgen.pointer<struct<
// CHECK: kgen.call_indirect %arg0()
kgen.func @no_args(%f: !handler) -> !co.routine {
  %co = co.invoke_indirect %f() : (!handler) -> !co.routine
  hlcf.return %co : !co.routine
}
}

// -----

!handler = !kgen.generator<(index) async -> index>
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
// The same function has direct hot callers and an address taken at runtime.
// CHECK-LABEL: kgen.func @both_hot_ramp(
// CHECK-LABEL: kgen.func @both_ramp(
// CHECK-LABEL: kgen.func @both_resume(
kgen.func @both(%x: index) async -> index {
  co.suspend { co.suspend.end }
  hlcf.return %x : index
}
// CHECK-LABEL: kgen.func @take_address()
// CHECK: kgen.param.constant
// CHECK-SAME: @both_ramp
kgen.func @take_address() -> !handler {
  %f = kgen.param.constant : (index) async -> index = <@both>
  hlcf.return %f : !handler
}
kgen.func @direct(%x: index) async -> index {
  %result = co.hot_invoke[(index) async -> index: @both](%x)
  hlcf.return %result : index
}
kgen.func @start_direct(%x: index) -> !co.routine {
  %co = co.invoke[(index) async -> index: @direct](%x)
  hlcf.return %co : !co.routine
}
}
