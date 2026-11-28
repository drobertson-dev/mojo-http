"""Address-stable intrusive lists shared by the executor and child scopes.

CompletionGroup storage is owned by ChildScope. Task records borrow it only
while members of that scope; dropping its owner with active children is an
error. The executor unlinks members before reclaiming their result records.
"""
from runtime.scheduling import TaskId


struct WaitList:
    var head: TaskId
    var tail: TaskId
    var count: Int

    def __init__(out self):
        self.head = TaskId()
        self.tail = TaskId()
        self.count = 0


struct CompletionGroup:
    var head: TaskId
    var tail: TaskId
    var completed: WaitList
    var waiters: WaitList
    var count: Int
    var active: Int

    def __init__(out self):
        self.head = TaskId()
        self.tail = TaskId()
        self.completed = WaitList()
        self.waiters = WaitList()
        self.count = 0
        self.active = 0
