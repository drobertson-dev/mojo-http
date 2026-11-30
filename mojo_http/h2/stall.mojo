"""Responses that flow control has stopped (HTTP/2): what the peer owes for them.

A response waits in memory until the peer's windows let it go, so a peer
that will not open them is not left to keep it: it is held to a rate. The
rate is the same wherever the response is stopped: `STALL_PROGRESS` bytes in
each write timeout for each response held, or all that is queued of it.

- A stream stopped by its **own** window answers for itself (`StreamStall`):
  from the moment it is stopped it has one write timeout to send
  `STALL_PROGRESS` bytes, to end, or to send all that is queued. A window
  opened a byte at a time buys nothing; a stream whose peer took everything
  owes nothing, however little that was.
- A stream stopped only by the **connection's** window is waiting its turn
  behind the others, and whether it moves is the scheduler's doing, not the
  peer's. It is the connection that is timed (`ConnStall`), in periods of a
  write timeout: it must send `STALL_PROGRESS` bytes for each response that
  waited through the period. If it sends less, the responses it did send
  enough for stay, the oldest first, and the rest are reset: a slow
  connection keeps as many responses as it takes, not none.

Nothing here reads a clock: the caller says what time it is.
"""

from mojo_http.platform.clock import deadline_after

comptime STALL_PROGRESS = 16384
"""What is owed for a stopped response in each write timeout: a default
frame's worth."""


@fieldwise_init
struct StreamStall(ImplicitlyCopyable, Movable):
    """One stream's part."""

    var until: Int
    """When a stream stopped by its own window is reset; -1 if it is not
    held to one."""
    var sent: Int
    """Body bytes it has sent since `until` was set."""
    var waiting: Int
    """Since when it has waited for the connection's window, its own being
    open; -1 if it does not."""

    @staticmethod
    def none() -> Self:
        return Self(-1, 0, -1)

    @always_inline
    def shut(mut self, now: Int, timeout: Int):
        """Its own window stops it, with body queued."""
        self.waiting = -1
        if self.until < 0:
            self.until = deadline_after(now, timeout)
            self.sent = 0

    @always_inline
    def wait(mut self, now: Int) -> Bool:
        """Only the connection's window stops it. Whether it now waits for
        the connection (`ConnStall.wait`): not while a deadline of its own
        stands, which the connection's window does not lift."""
        if self.until >= 0:
            return False
        if self.waiting < 0:
            self.waiting = now
        return True

    @always_inline
    def moved(mut self, n: Int, drained: Bool):
        """It sent `n` bytes of body. `drained`: nothing of it is queued now
        (or it ended). A stream that waits for the connection goes on
        waiting until then, whatever it sends: what it sends is counted
        for the connection (`ConnStall.moved`)."""
        if self.until >= 0:
            self.sent += n
            if drained or self.sent >= STALL_PROGRESS:
                self.until = -1
        if drained:
            self.waiting = -1

    @always_inline
    def overdue(self, now: Int) -> Bool:
        return self.until >= 0 and now >= self.until


@fieldwise_init
struct ConnStall(ImplicitlyCopyable, Movable):
    """The connection's part."""

    var until: Int
    """The end of the period, -1 while no response waits for the
    connection's window."""
    var since: Int
    """The period's start."""
    var sent: Int
    """Body bytes the connection has sent in it, on any stream."""

    @staticmethod
    def none() -> Self:
        return Self(-1, 0, 0)

    @always_inline
    def wait(mut self, now: Int, timeout: Int):
        """A response waits for the connection's window."""
        if self.until < 0:
            self.since = now
            self.until = deadline_after(now, timeout)
            self.sent = 0

    @always_inline
    def moved(mut self, n: Int):
        if self.until >= 0:
            self.sent += n

    @always_inline
    def due(self, now: Int) -> Bool:
        return self.until >= 0 and now >= self.until

    @always_inline
    def judged(self, waiting: Int) -> Bool:
        """Whether a stream that has waited since `waiting` waited through
        the whole period: one that came to wait during it is not counted
        until the next."""
        return waiting >= 0 and waiting <= self.since

    @always_inline
    def rest(mut self):
        """The connection's window has room: nothing waits for it."""
        self.until = -1

    def settle(mut self, now: Int, timeout: Int, judged: Int, waiting: Int) -> Int:
        """The period is over and the connection's window is shut. `judged`
        responses waited through the period, of `waiting` that wait now.
        How many of the judged are to be reset, the newest first: those
        past what the connection sent `STALL_PROGRESS` bytes for. The next
        period starts if any response still waits."""
        var shed = max(judged - self.sent // STALL_PROGRESS, 0)
        if waiting - shed > 0:
            self.since = now
            self.until = deadline_after(now, timeout)
            self.sent = 0
        else:
            self.until = -1
        return shed
