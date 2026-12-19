// RUN: kgen-opt -lower-async-functions -split-input-file %s | FileCheck %s

module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
kgen.func @pair(%a: i32, %b: i64) -> (i32, i64) {
  hlcf.return %a, %b : i32, i64
}

// Both results of one operation survive suspension. Each has its own slot.
// CHECK-LABEL: kgen.func @multiple_resume
// CHECK: [[PAIR:%.*]]:2 = kgen.call @pair
// (The two stores come in either order.)
// CHECK-DAG: pop.store [[PAIR]]#0, {{%[0-9]+}} : !kgen.pointer<i32>
// CHECK-DAG: pop.store [[PAIR]]#1, {{%[0-9]+}} : !kgen.pointer<i64>
// CHECK: co.suspend
// CHECK: [[BACK0:%.*]] = pop.load {{%[0-9]+}} : !kgen.pointer<i32>
// CHECK: [[BACK1:%.*]] = pop.load {{%[0-9]+}} : !kgen.pointer<i64>
// CHECK: pop.store [[BACK0]], {{%[0-9]+}} : !kgen.pointer<i32>
// CHECK: pop.store [[BACK1]], {{%[0-9]+}} : !kgen.pointer<i64>
kgen.func @multiple(%a: i32, %b: i64) async -> (i32, i64) {
  %first, %second = kgen.call @pair(%a, %b) : (i32, i64) -> (i32, i64)
  co.suspend (%handle) {
    co.suspend.end
  }
  hlcf.return %first, %second : i32, i64
}
kgen.func @entry(%a: i32, %b: i64) {
  %coro = co.invoke[(i32, i64) async -> (i32, i64): @multiple](%a, %b)
  hlcf.return
}
}

// -----

module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
kgen.func @pair(%a: i32, %b: i64) -> (i32, i64) {
  hlcf.return %a, %b : i32, i64
}
kgen.func @sink(%a: i32) {
  hlcf.return
}

// Only the second result survives. Its slot/type must not be inferred from
// result zero or a contiguous run beginning at the operation's first result.
// CHECK-LABEL: kgen.func @second_only_resume
// CHECK: [[PAIR:%.*]]:2 = kgen.call @pair
// CHECK-NEXT: [[SLOT:%.*]] = kgen.struct.gep %arg0
// CHECK-NEXT: pop.store [[PAIR]]#1, [[SLOT]] : !kgen.pointer<i64>
// CHECK-NOT: pop.store [[PAIR]]#0
// CHECK: co.suspend
kgen.func @second_only(%a: i32, %b: i64) async -> i64 {
  %first, %second = kgen.call @pair(%a, %b) : (i32, i64) -> (i32, i64)
  kgen.call @sink(%first) : (i32) -> ()
  co.suspend (%handle) {
    co.suspend.end
  }
  hlcf.return %second : i64
}
kgen.func @entry(%a: i32, %b: i64) {
  %coro = co.invoke[(i32, i64) async -> i64: @second_only](%a, %b)
  hlcf.return
}
}
