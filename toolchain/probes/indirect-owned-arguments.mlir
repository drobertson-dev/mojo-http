// RUN: kgen-opt -lower-arg-conventions -verify-parameters %s | FileCheck %s
!payload = !kgen.struct<(index, index) memoryOnly>
!ptr = !kgen.pointer<!payload>
!handler = !kgen.generator<(!ptr owned_in_mem, !ptr imm_mem, !kgen.pointer<index> byref_result) async -> ()>

// The callee is operand zero, not an owned payload. Transform only its actual
// arguments. The borrowed payload remains a pointer; result slots are omitted.
// CHECK-LABEL: kgen.func @indirect_owned(
// CHECK-SAME: !kgen.generator<(!kgen.struct<(index, index) memoryOnly> owned,
// CHECK: [[OWNED:%.*]] = pop.load %arg1
// CHECK: co.invoke_indirect %arg0([[OWNED]], %arg2)
// CHECK-SAME: !kgen.struct<(index, index) memoryOnly>
kgen.func @indirect_owned(%f: !handler, %owned: !ptr, %borrowed: !ptr) -> !co.routine {
  %co = co.invoke_indirect %f(%owned, %borrowed) : (!handler, !ptr, !ptr) -> !co.routine
  hlcf.return %co : !co.routine
}
