"""Stop signals (SIGTERM, SIGINT), for a graceful shutdown.

A signal sent to a process goes to one thread that doesn't block it, or that
waits for it in `sigwait`, and both kernels try the main thread first (Linux:
the thread-group leader; XNU: the first thread in the process's list). So:
- threads this runtime starts block both signals (`spawn_thread`);
- the main thread waits for them (`wait_stop_signal`), then unblocks them,
  so a second signal takes the default action and ends the process at once.

The Mojo runtime starts a few threads of its own before `main`, and they keep
the default action. A stop signal that arrives while the main thread isn't
waiting therefore still ends the process, as it always did.
"""

from std.ffi import external_call, c_int
from std.sys.info import platform_map

comptime SIGINT = 2
comptime SIGTERM = 15
comptime _SIG_BLOCK = c_int(platform_map["SIG_BLOCK", linux=0, macos=1]())
comptime _SIG_UNBLOCK = c_int(platform_map["SIG_UNBLOCK", linux=1, macos=2]())
comptime _SIGSET_BYTES = 128
"""Room for a `sigset_t`: 128 bytes with glibc, 4 on macOS."""


def _stop_set() -> List[UInt8]:
    var set = List[UInt8](length=_SIGSET_BYTES, fill=0)
    _ = external_call["sigemptyset", c_int](set.unsafe_ptr())
    _ = external_call["sigaddset", c_int](set.unsafe_ptr(), c_int(SIGTERM))
    _ = external_call["sigaddset", c_int](set.unsafe_ptr(), c_int(SIGINT))
    return set^


def _mask(how: c_int):
    var set = _stop_set()
    _ = external_call["pthread_sigmask", c_int](how, set.unsafe_ptr(), Int(0))
    _ = set^


def block_stop_signals():
    """Block SIGTERM and SIGINT in the calling thread."""
    _mask(_SIG_BLOCK)


def unblock_stop_signals():
    """Unblock SIGTERM and SIGINT in the calling thread (default action)."""
    _mask(_SIG_UNBLOCK)


def wait_stop_signal() -> Int:
    """Block the calling thread until SIGTERM or SIGINT arrives; returns its
    number (or a negative error). The signals stay blocked in this thread
    afterwards; `unblock_stop_signals` restores the default action."""
    block_stop_signals()
    var set = _stop_set()
    var sig = c_int(0)
    var rc = external_call["sigwait", c_int](set.unsafe_ptr(), Pointer(to=sig))
    _ = set^
    if rc != 0:
        return -Int(rc)
    return Int(sig)
