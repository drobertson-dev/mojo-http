"""Monotonic time."""

from std.time import monotonic


@always_inline
def monotonic_ns() -> Int:
    """Nanoseconds from an arbitrary fixed point; never goes backwards."""
    return monotonic()
