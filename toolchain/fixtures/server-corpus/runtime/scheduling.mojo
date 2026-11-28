"""Worker-local scheduling identities, a FIFO, and cancellable timers.

Containers contain values and indices only: growing their storage never moves
callback state or a coroutine. They are owned by one executor and are not
thread-safe. A timer token identifies the task's particular wait; the executor
must validate that token before waking its task.
"""

from std.collections import List, Optional
from std.os import abort


struct TaskId(ImplicitlyCopyable):
    var slot: Int
    var generation: UInt64

    def __init__(out self, slot: Int = -1, generation: UInt64 = 0):
        self.slot = slot
        self.generation = generation

    def __eq__(self, other: Self) -> Bool:
        return self.slot == other.slot and self.generation == other.generation

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct WaitToken(ImplicitlyCopyable):
    var task: TaskId
    var generation: UInt64

    def __init__(out self, task: TaskId = TaskId(), generation: UInt64 = 0):
        self.task = task
        self.generation = generation

    def __eq__(self, other: Self) -> Bool:
        return self.task == other.task and self.generation == other.generation

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct ReadyQueue(Sized):
    """Reusable FIFO ring. Duplicate suppression belongs to the task state."""

    var _storage: List[TaskId]
    var _head: Int
    var _count: Int

    def __init__(out self):
        self._storage = List[TaskId]()
        self._head = 0
        self._count = 0

    def __len__(self) -> Int:
        return self._count

    def enqueue(mut self, task: TaskId):
        if self._count == len(self._storage):
            var old_capacity = len(self._storage)
            var capacity = max(8, old_capacity * 2)
            var replacement = List[TaskId](capacity=capacity)
            for i in range(self._count):
                replacement.append(
                    self._storage[(self._head + i) % old_capacity]
                )
            for _ in range(self._count, capacity):
                replacement.append(TaskId())
            self._storage = replacement^
            self._head = 0
        self._storage[(self._head + self._count) % len(self._storage)] = task
        self._count += 1

    def dequeue(mut self) -> Optional[TaskId]:
        if self._count == 0:
            return None
        var task = self._storage[self._head]
        self._head = (self._head + 1) % len(self._storage)
        self._count -= 1
        return task


struct TimerId(ImplicitlyCopyable):
    var slot: Int
    var generation: UInt64

    def __init__(out self, slot: Int = -1, generation: UInt64 = 0):
        self.slot = slot
        self.generation = generation

    def __eq__(self, other: Self) -> Bool:
        return self.slot == other.slot and self.generation == other.generation

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct _TimerSlot(ImplicitlyCopyable):
    var token: WaitToken
    var deadline: Int
    var order: UInt64
    var generation: UInt64
    var position: Int
    var next_free: Int

    def __init__(out self, token: WaitToken, deadline: Int, order: UInt64):
        self.token = token
        self.deadline = deadline
        self.order = order
        self.generation = 1
        self.position = -1
        self.next_free = -1


struct TimerHeap(Sized):
    """Indexed minheap: insert/remove O(log n), earliest deadline O(1).

    Slot records are referred to by index, never pointer. Cancellation removes
    the heap entry immediately, so canceled far-future waits do not accumulate.
    Slots use an O(1) free-list; exhausted generations retire permanently.
    Equal deadlines fire in insertion order. Exhausting that order aborts
    rather than silently reversing the tie order.
    """

    var _slots: List[_TimerSlot]
    var _heap: List[Int]
    var _free: Int
    var _next_order: UInt64

    def __init__(out self):
        self._slots = List[_TimerSlot]()
        self._heap = List[Int]()
        self._free = -1
        self._next_order = 0

    def __len__(self) -> Int:
        return len(self._heap)

    def _less(self, a: Int, b: Int) -> Bool:
        var left = self._slots[a]
        var right = self._slots[b]
        return left.deadline < right.deadline or (
            left.deadline == right.deadline and left.order < right.order
        )

    def _swap(mut self, a: Int, b: Int):
        var first = self._heap[a]
        var second = self._heap[b]
        self._heap[a] = second
        self._heap[b] = first
        self._slots[first].position = b
        self._slots[second].position = a

    def _sift_up(mut self, var position: Int):
        while position > 0:
            var parent = (position - 1) // 2
            if not self._less(self._heap[position], self._heap[parent]):
                return
            self._swap(position, parent)
            position = parent

    def _sift_down(mut self, var position: Int):
        while position * 2 + 1 < len(self._heap):
            var child = position * 2 + 1
            if child + 1 < len(self._heap) and self._less(
                self._heap[child + 1], self._heap[child]
            ):
                child += 1
            if not self._less(self._heap[child], self._heap[position]):
                return
            self._swap(position, child)
            position = child

    def schedule(mut self, deadline: Int, token: WaitToken) -> TimerId:
        if self._next_order == ~UInt64(0):
            abort("timer insertion order exhausted")
        var slot = self._free
        if slot < 0:
            slot = len(self._slots)
            self._slots.append(_TimerSlot(token, deadline, self._next_order))
        else:
            self._free = self._slots[slot].next_free
            self._slots[slot].generation += 1
            self._slots[slot].token = token
            self._slots[slot].deadline = deadline
            self._slots[slot].order = self._next_order
            self._slots[slot].next_free = -1
        self._next_order += 1
        self._slots[slot].position = len(self._heap)
        self._heap.append(slot)
        self._sift_up(len(self._heap) - 1)
        return TimerId(slot, self._slots[slot].generation)

    def _remove_at(mut self, position: Int) -> WaitToken:
        var slot = self._heap[position]
        var token = self._slots[slot].token
        var last = self._heap.pop()
        if position < len(self._heap):
            self._heap[position] = last
            self._slots[last].position = position
            if position > 0 and self._less(
                last, self._heap[(position - 1) // 2]
            ):
                self._sift_up(position)
            else:
                self._sift_down(position)
        self._slots[slot].position = -1
        if self._slots[slot].generation != ~UInt64(0):
            self._slots[slot].next_free = self._free
            self._free = slot
        return token

    def cancel(mut self, id: TimerId) -> Bool:
        if id.slot < 0 or id.slot >= len(self._slots):
            return False
        if self._slots[id.slot].generation != id.generation:
            return False
        var position = self._slots[id.slot].position
        if position < 0:
            return False
        _ = self._remove_at(position)
        return True

    def pop_due(mut self, now: Int) -> Optional[WaitToken]:
        if len(self._heap) == 0:
            return None
        if self._slots[self._heap[0]].deadline > now:
            return None
        return self._remove_at(0)

    def next_deadline(self) -> Optional[Int]:
        if len(self._heap) == 0:
            return None
        return self._slots[self._heap[0]].deadline
