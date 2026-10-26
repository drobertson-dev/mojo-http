"""Readiness polling: the platform's `PollerBackend`, chosen at compile time.

`Poller` is what the runtime's I/O driver uses: kqueue on macOS
(`KqueuePoller`, `kqueue.mojo`), epoll on Linux (`EpollPoller`,
`epoll.mojo`). Both implement `PollerBackend` (`readiness.mojo`), so a
further backend (io_uring, a portable `poll` fallback) is another struct
implementing the trait. See docs/MODULARITY.md.
"""

from std.sys.info import CompilationTarget, platform_type_map

from .readiness import PollerBackend
from .kqueue import KqueuePoller
from .epoll import EpollPoller

comptime Poller = platform_type_map[
    Trait=PollerBackend, linux=EpollPoller, macos=KqueuePoller
]
comptime BACKEND = "kqueue" if CompilationTarget.is_macos() else "epoll"
