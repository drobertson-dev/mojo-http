// RUN: kgen-opt %s -pass-pipeline='builtin.module(lower-kgen-to-llvm,llvm.func(lower-pop-to-llvm))' | FileCheck %s
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  // Empty values require no memory access, including without optimization.
  // CHECK-LABEL: @empty_access
  // CHECK-NOT: llvm.load
  // CHECK-NOT: llvm.store
  // CHECK: llvm.mlir.undef : !llvm.struct<()>
  // CHECK-NOT: llvm.load
  // CHECK-NOT: llvm.store
  // CHECK: llvm.return
  kgen.func @empty_access(%ptr: !kgen.pointer<struct<()>>) -> !kgen.struct<()> {
    %value = pop.load %ptr : !kgen.pointer<struct<()>>
    pop.store %value, %ptr : !kgen.pointer<struct<()>>
    hlcf.return %value : !kgen.struct<()>
  }
  // CHECK-LABEL: @nonempty_access
  // CHECK: llvm.load
  // CHECK: llvm.store
  kgen.func @nonempty_access(%ptr: !kgen.pointer<i8>) -> i8 {
    %value = pop.load %ptr : !kgen.pointer<i8>
    pop.store %value, %ptr : !kgen.pointer<i8>
    hlcf.return %value : i8
  }
}
