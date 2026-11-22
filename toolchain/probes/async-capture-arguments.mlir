// RUN: kgen-opt -lower-arg-conventions -verify-parameters %s | FileCheck %s

// A register-passable closure is passed by reference before argument lowering.
// Its fields remain references to the caller's captured storage. Both forms of
// coroutine invocation must load the closure, just as an ordinary call does.
!capture = !kgen.struct<(pointer<index>, pointer<i32>)>
!storage = !kgen.pointer<!capture>
!result = !kgen.pointer<index>

// CHECK-LABEL: kgen.func @closure(
// CHECK-SAME: %arg0: !kgen.struct<(pointer<index>, pointer<i32>)>,
// CHECK-SAME: %arg1: !kgen.pointer<index> byref_result) async
kgen.func @closure(%env: !storage imm_mem, %result: !result byref_result) async {
  %field = kgen.struct.gep %env[0] : <!capture>
  %number = pop.load %field : !kgen.pointer<pointer<index>>
  co.suspend { co.suspend.end }
  %value = pop.load %number : !result
  pop.store %value, %result : !result
  hlcf.return
}

// CHECK-LABEL: kgen.func @cold(
// CHECK: [[ENV:%.*]] = pop.load %arg0
// CHECK: co.invoke[(!kgen.struct<(pointer<index>, pointer<i32>)>,
// CHECK-SAME: @closure]([[ENV]])
kgen.func @cold(%env: !storage) {
  %co = co.invoke[(!storage imm_mem, !result byref_result) async -> (): @closure](%env)
  hlcf.return
}

// CHECK-LABEL: kgen.func @hot(
// CHECK: [[ENV:%.*]] = pop.load %arg0
// CHECK: co.hot_invoke[(!kgen.struct<(pointer<index>, pointer<i32>)>,
// CHECK-SAME: @closure]([[ENV]], %arg1)
kgen.func @hot(%env: !storage, %result: !result) async {
  co.hot_invoke[(!storage imm_mem, !result byref_result) async -> (): @closure](%env, %result)
  hlcf.return
}
