"""The memory budget's decisions (`ServerConfig.memory_budget`), apart from what they are
made about: when a worker (`_budget_look` in lifecycle.mojo) looks again, when it walks its
connections, when it adds up what they hold itself, and how much it asks of them. Kept
here so that they can be tested with figures, without a flood to produce them."""

comptime WATCH_MS = 50
"""How often a busy worker compares what its container holds with the budget: an attack
fills two gigabytes a second through two workers, a hundred megabytes in this. (A worker
that sleeps is not looked at, and has no timer for it: nothing of its grows.)"""
comptime WATCH_NEAR_MS = 10
"""The same close to the budget, or with half of the connections' share of it held that
cannot be given back."""
comptime WATCH_PACE_MS = 1000
"""Past the budget, a worker with nothing else to wake it looks this often: for what is
decided by time (a fruitless walk's retry, the worker's own sum after a shed)."""
comptime WATCH_AGAIN_NS = 1_000_000_000
"""A walk that found no connection worth closing is made again after this long though
no more is held: the same total can come to be held differently."""
comptime SHED_FLOOR = 16 * 1024
"""A connection holding less than this is never shed: closing it gives nothing back, and
it is what an ordinary request looks like."""


struct BudgetWatch(Copyable):
    var budget: Int
    var base: Int
    """Of the budget, what no connection holds: the application's own memory as the
    server took its first connection (`_budget_base` in lifecycle.mojo), which an
    automatic budget was worked out from (`automatic_budget` in platform/memory.mojo).
    The rest of the budget is the connections' share of it, and it is that share a
    shed gives an eighth of back and a look is close to."""
    var ceiling: Int
    """Past this, a walk is made at every look whatever happened before: a quarter
    of the way from the budget to the limit. (A flood of small buffers, HTTP/2
    streams with no window, is what climbs to it: the allocator keeps small blocks
    it is given back, so each shed leaves the count where it was. A third of the way
    left 540 MiB of 4 GiB at the worst of nine runs; this leaves more.)"""
    var quiet: Int
    """What was held at the last walk that found no connection above the floor, or -1."""
    var quiet_at: Int
    """When that walk was."""
    var mark: Int
    """The least held since the last walk that closed something, or -1: what that
    shed left held, as far as the kernel's count shows it."""
    var mark_at: Int
    """When that walk was."""
    var above: Bool
    """The last look found the count past the ceiling."""
    var crossed: Bool
    """This look is the first past the ceiling since one at or under it."""
    var live: Int
    """What this worker's connections at the floor or above were left holding between
    them by the last selection, as the worker adds them up itself; or -1. The kernel's
    count cannot say when they have grown back into pages the allocator kept."""
    var live_at: Int
    """When they were last added up."""
    var workers: Int
    var hold: Int
    """No walk before this: the last one closed nothing because connections already
    told to go covered what was asked, and they need a moment to be gone."""

    def __init__(out self, budget: Int, limit: Int = 0, workers: Int = 1, base: Int = 0):
        self.budget = budget
        self.base = min(max(base, 0), max(budget, 0))
        self.ceiling = budget + max(limit - budget, 0) // 4
        self.quiet = -1
        self.quiet_at = 0
        self.mark = -1
        self.mark_at = 0
        self.above = False
        self.crossed = False
        self.live = -1
        self.live_at = 0
        self.workers = max(workers, 1)
        self.hold = 0

    def target(self) -> Int:
        """What a shed brings what is held back towards: the budget less an eighth of
        the connections' share of it. Seven eighths of a budget with no base. (Counted
        from the whole budget, the target of an application that holds most of its
        container would be under what the application holds alone, and one crossing
        would close every connection at the floor.)"""
        return self.base + (self.budget - self.base) // 8 * 7

    def slack(self) -> Int:
        """How much more must be held than at the last walk, or than a shed left, for
        it to count as more: a 128th of the budget, 8 MiB at least (the count moves by
        megabytes with nothing happening)."""
        return max(self.budget // 128, 8 * 1024 * 1024)

    def period(self, used: Int, held: Int) -> Int:
        """Milliseconds until a busy worker's next look. `used` is what the container
        holds by the cheap count, page cache and all; `held` what it holds and cannot
        give back, which is read only once `used` is past the budget (else 0)."""
        if self.quiet >= 0:
            return WATCH_MS  # past the budget with nothing to close: no hurry, and each look reads two files
        if held > self.base + (self.budget - self.base) // 2:
            return WATCH_NEAR_MS
        if held == 0 and used > self.target():
            return WATCH_NEAR_MS  # close to it by the only count there is under it
        return WATCH_MS

    def seen(mut self, held: Int):
        """A look found `held` held, past the budget: what a shed left is followed
        down as it is given back, and a first look past the ceiling is noted."""
        if self.mark >= 0 and held < self.mark:
            self.mark = held
        var over = held > self.ceiling
        self.crossed = over and not self.above
        self.above = over

    def under(mut self):
        """The worker is idle, or the container is back within the budget: the next
        time it is past it is a new episode, judged afresh."""
        self.quiet = -1
        self.mark = -1
        self.hold = 0
        self.above = False
        self.crossed = False
        self.live = -1

    def walk(self, held: Int, now: Int) -> Bool:
        """Whether to walk the connections now, `held` being what the container holds
        and cannot give back. Past the budget, yes; unless the last walk found nothing
        worth closing (a million idle connections hold what they hold; another process
        may hold the rest; the allocator may not have given pages back yet), in which
        case not until more is held than was then, or a second has passed. A walk
        visits every connection; the figure itself is read at every look, so a flood
        that resumes shows at once."""
        if held <= self.budget:
            return False
        if self.crossed:
            return True  # the ceiling was just passed: whatever came before, look
        if now < self.hold:
            return False
        if self.quiet >= 0:
            return held > self.quiet + self.slack() or now - self.quiet_at >= WATCH_AGAIN_NS
        if self.mark >= 0 and held <= self.ceiling:
            # Something was closed since the budget was passed, and the count has
            # not come back under it. That count includes the pages the allocator
            # keeps of what a shed freed, which the next buffers are made of: while
            # no more is held than the shed left, nothing new is held, and closing
            # more would close connections for memory that is already free. More
            # than it left is a flood going on. (Past the ceiling this is not
            # trusted: there is too little room left to be wrong in.)
            return held > self.mark + self.slack()
        return True

    def walked(mut self, held: Int, worth: Int, closed: Int, left: Int, now: Int):
        """A walk was made with `held` held: it found `worth` connections at the floor
        or above (those already told to go among them), closed `closed`, and `left`
        is what those it did not close hold between them."""
        if worth == 0:
            self.quiet = held
            self.quiet_at = now
        else:
            self.quiet = -1
        if closed > 0:
            self.mark = held
            self.mark_at = now
        elif worth > 0:
            self.hold = now + WATCH_MS * 1_000_000
        self.live = left
        self.live_at = now

    def recheck(self, now: Int) -> Bool:
        """Whether to add up what this worker's connections hold, now that the count
        gives no reason to walk: a shed was made, the count has not come back under
        the budget, and a second has passed since they were last added up. What a shed
        freed and the allocator kept is what the next buffers are made of, so the
        connections can grow back to all they held before with the count not moving;
        only the worker's own sum shows it."""
        return self.mark >= 0 and self.live >= 0 and now - self.live_at >= WATCH_AGAIN_NS

    def rechecked(mut self, live: Int, held: Int, now: Int) -> Int:
        """They hold `live` now. Less than they were left with is followed down. More,
        by this worker's share of the slack, is growth the count did not show: how
        much of it to shed, the growth and no more than the count's own excess asks
        for. 0: nothing."""
        self.live_at = now
        if live < self.live:
            self.live = live
        if live <= self.live + max(self.slack() // self.workers, 1024 * 1024):
            return 0
        return min(live - self.live, self.need(held))

    def reshed(mut self, left: Int, now: Int):
        """The shed `rechecked` asked for was made: `left` is what stays held."""
        self.live = left
        self.live_at = now

    def need(self, held: Int) -> Int:
        """What this worker is to free: its share of the excess over the target."""
        return max((held - self.target()) // self.workers, SHED_FLOOR)
