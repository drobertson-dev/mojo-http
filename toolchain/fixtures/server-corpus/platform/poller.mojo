"""Native readiness backend selected at compile time; no scheduler state."""

from std.sys import CompilationTarget
from std.sys.info import platform_type_map
from platform.events import (
    EVFILT_READ,
    EVFILT_WRITE,
    EVFILT_USER,
    EV_DELETE,
    EV_RECEIPT,
    EV_ERROR,
    EV_EOF,
    KEvent,
    TimeSpec,
    PollerBackend,
)
from platform.kqueue import Poller as KQueue, wake_descriptor as wake_kqueue
from platform.epoll import Poller as EPoll, wake_descriptor as wake_epoll

comptime Poller = platform_type_map[
    Trait=PollerBackend, linux=EPoll, macos=KQueue
]


def wake_descriptor(descriptor: Int) -> Int:
    comptime if CompilationTarget.is_linux():
        return wake_epoll(descriptor)
    else:
        return wake_kqueue(descriptor)
