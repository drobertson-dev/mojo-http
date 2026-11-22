// RUN: kgen-opt -lower-async-functions %s | FileCheck %s
module attributes {M.target_info = #M.target<triple="", arch="", features="", data_layout="", simd_bit_width=128>} {
  kgen.func @observe(%value: i64) { hlcf.return }

  // Address rematerialization must stay beside both uses. The loop region and
  // its successor share an abstract state; hoisting one clone above the loop
  // would make the frame-loaded base unavailable at both resumed entries.
  // CHECK-LABEL: kgen.func @local_gep_resume
  // CHECK: hlcf.loop
  // CHECK: co.suspend
  // CHECK: [[BASE1:%.*]] = pop.load
  // CHECK-NEXT: [[FIELD1:%.*]] = kgen.struct.gep [[BASE1]][0]
  // CHECK-NEXT: [[VALUE1:%.*]] = pop.load {{ *}}[[FIELD1]]
  // CHECK: co.suspend
  // CHECK: [[BASE2:%.*]] = pop.load
  // CHECK-NEXT: [[FIELD2:%.*]] = kgen.struct.gep [[BASE2]][0]
  // CHECK-NEXT: [[VALUE2:%.*]] = pop.load {{ *}}[[FIELD2]]
  kgen.func @local_gep(%pointer: !kgen.pointer<struct<(i64)>>, %count: index) async -> i64 {
    %zero = kgen.param.constant: index = <0>
    %one = kgen.param.constant: index = <1>
    %slot = kgen.struct.gep %pointer[0] : <struct<(i64)>>
    hlcf.loop (%i = %zero : index) {
      co.suspend (%hdl) { co.suspend.end }
      %value = pop.load %slot : !kgen.pointer<i64>
      kgen.call @observe(%value) : (i64) -> ()
      %next = index.add %i, %one
      %done = index.cmp sge(%next, %count)
      %bool = pop.cast_from_builtin %done : i1 to !kgen.scalar<bool>
      hlcf.if %bool {
        hlcf.break
      } else {
        hlcf.continue %next : index
      }
      hlcf.unreachable
    }
    co.suspend (%hdl) { co.suspend.end }
    %result = pop.load %slot : !kgen.pointer<i64>
    hlcf.return %result : i64
  }
  kgen.func @entry(%pointer: !kgen.pointer<struct<(i64)>>, %count: index) {
    %coro = co.invoke[(!kgen.pointer<struct<(i64)>>, index) async -> i64: @local_gep](%pointer, %count)
    hlcf.return
  }
}
