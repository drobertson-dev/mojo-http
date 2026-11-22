// Owned inputs must be captured at coroutine creation, before caller storage dies.
// EARLY checks the pre-ABI canonicalizer; LOWER checks capture before lifetime.end.
!payload = !kgen.struct<(index, index) memoryOnly>
!ptr = !kgen.pointer<!payload>
kgen.func @consume(%value: !ptr owned_in_mem) async {
  "use"(%value) : (!ptr) -> ()
  co.suspend { co.suspend.end }
  hlcf.return
}
kgen.func @destroy(%value: !ptr deinit_mem) async {
  "use"(%value) : (!ptr) -> ()
  co.suspend { co.suspend.end }
  hlcf.return
}
kgen.func @scalar(%value: index) async {
  "use"(%value) : (index) -> ()
  co.suspend { co.suspend.end }
  hlcf.return
}
// EARLY-LABEL: kgen.func @owned(
// EARLY: co.invoke
// EARLY: pop.stack_alloc.lifetime.end
// EARLY: co.await
// LOWER-LABEL: kgen.func @owned(
// LOWER: [[OWNED:%.*]] = pop.load
// LOWER: pop.stack_alloc.lifetime.end
// LOWER: co.hot_invoke
// LOWER-SAME: @consume]([[OWNED]])
kgen.func @owned() async {
  %p = pop.stack_allocation 1 x !payload marked
  pop.stack_alloc.lifetime.start(%p) : !ptr
  "initialize"(%p) : (!ptr) -> ()
  %co = co.invoke[(!ptr owned_in_mem) async -> (): @consume](%p)
  pop.stack_alloc.lifetime.end(%p) : !ptr
  co.await %co : (!co.routine) -> ()
  hlcf.return
}
// EARLY-LABEL: kgen.func @deinit_owned(
// EARLY: co.invoke
// EARLY: pop.stack_alloc.lifetime.end
// EARLY: co.await
// LOWER-LABEL: kgen.func @deinit_owned(
// LOWER: [[DEINIT:%.*]] = pop.load
// LOWER: pop.stack_alloc.lifetime.end
// LOWER: co.hot_invoke
// LOWER-SAME: @destroy]([[DEINIT]])
kgen.func @deinit_owned() async {
  %p = pop.stack_allocation 1 x !payload marked
  pop.stack_alloc.lifetime.start(%p) : !ptr
  "initialize"(%p) : (!ptr) -> ()
  %co = co.invoke[(!ptr deinit_mem) async -> (): @destroy](%p)
  pop.stack_alloc.lifetime.end(%p) : !ptr
  co.await %co : (!co.routine) -> ()
  hlcf.return
}
// EARLY-LABEL: kgen.func @no_owned_memory(
// EARLY-NOT: co.invoke
// EARLY: co.hot_invoke
// LOWER-LABEL: kgen.func @no_owned_memory(
// LOWER-NOT: co.invoke
// LOWER: co.hot_invoke
kgen.func @no_owned_memory(%n: index) async {
  %co = co.invoke[(index) async -> (): @scalar](%n)
  co.await %co : (!co.routine) -> ()
  hlcf.return
}
