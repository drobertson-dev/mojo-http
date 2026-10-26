"""Readiness bits reported by every I/O backend (see `poller.mojo`)."""

comptime READABLE = 1
comptime WRITABLE = 2
comptime HANGUP = 4
"""The peer closed its side (EOF) or the connection is gone."""
comptime ERROR = 8
