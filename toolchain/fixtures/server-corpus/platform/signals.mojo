"""Scoped SIGINT/SIGTERM ownership for a process controller.

Only one controller may own these process-wide dispositions at a time. Install
before starting a server; restore after joining its workers. No signal handler
captures a Mojo owner or enters the executor. A process-directed signal may run
on any unblocked thread, including compiler-runtime threads created before main.

SIGTERM's kernel disposition is the stop latch. The first handler atomically
replaces it with SIG_DFL; the controller observes that change with sigaction.
Another SIGTERM takes the default action. Another SIGINT enters the handler,
observes the already-default SIGTERM disposition, and exits immediately. This
avoids a mutable global, a fixed descriptor, or an unsafe callback into Mojo.
"""
from std.ffi import external_call
from std.os import abort
from std.sys import CompilationTarget

comptime SIGINT = 2
comptime SIGTERM = 15
comptime _ACTION_WORDS = 19 if CompilationTarget.is_linux() else 2
comptime _FLAGS_OFFSET = 136 if CompilationTarget.is_linux() else 12
comptime _RESTART = 0x10000000 if CompilationTarget.is_linux() else 2
comptime _UNBLOCK = 1 if CompilationTarget.is_linux() else 2
comptime _SETMASK = 2 if CompilationTarget.is_linux() else 3
comptime StopHandler = def(Int32) thin abi("C") -> None


struct SignalAction(Movable):
    # glibc ARM64/x86-64: 152 bytes; Darwin ARM64: 16, all aligned to 8.
    # Full previous actions (including masks/restorers) are retained verbatim.
    var words: Array[UInt64, _ACTION_WORDS]

    def __init__(out self):
        self.words = Array[UInt64, _ACTION_WORDS](fill=0)

    def handler(self) -> UInt64:
        return self.words[0]

    def configure(mut self):
        self.words[0] = _handler_address()
        self.words[1] = (UInt64(1) << (SIGINT - 1)) | (
            UInt64(1) << (SIGTERM - 1)
        )
        Pointer(to=self.words).unsafe_bitcast[Int32]()[
            unsafe_offset=_FLAGS_OFFSET // 4
        ] = Int32(_RESTART)


@always_inline
def _handler_address() -> UInt64:
    var handler: StopHandler = _handle_stop
    return Pointer(to=handler).unsafe_bitcast[UInt64]()[]


@always_inline
def _errno_pointer() -> Pointer[Int32, MutUntrackedOrigin]:
    comptime if CompilationTarget.is_linux():
        return external_call[
            "__errno_location", Pointer[Int32, MutUntrackedOrigin]
        ]()
    else:
        return external_call["__error", Pointer[Int32, MutUntrackedOrigin]]()


def _handle_stop(number: Int32) abi("C"):
    # No heap allocation, locks, I/O, exceptions, or runtime entry. Preserve the
    # interrupted thread's errno. sigaction and _exit are async-signal-safe.
    var error = _errno_pointer()
    var saved_error = error[]
    var normal = SignalAction()
    var previous = SignalAction()
    var result = external_call["sigaction", Int32](
        Int32(SIGTERM), Int(Pointer(to=normal)), Int(Pointer(to=previous))
    )
    # C receives integer addresses; keep the input object live through its use.
    _ = normal^
    if result != 0 or previous.handler() == 0:
        external_call["_exit", NoneType](Int32(128) + number)
    error[] = saved_error


struct StopSignals(Movable):
    var _term: SignalAction
    var _interrupt: SignalAction
    var _mask: Array[UInt64, 16]
    var _active: Bool

    def __init__(out self) raises:
        comptime assert (
            CompilationTarget.is_macos() or CompilationTarget.is_linux()
        ), "macOS/Linux signal ABI only"
        self._term = SignalAction()
        self._interrupt = SignalAction()
        self._mask = Array[UInt64, 16](fill=0)
        self._active = False
        if (
            external_call["sigaction", Int32](
                Int32(SIGTERM), Int(0), Int(Pointer(to=self._term))
            )
            != 0
            or external_call["sigaction", Int32](
                Int32(SIGINT), Int(0), Int(Pointer(to=self._interrupt))
            )
            != 0
        ):
            raise Error("cannot inspect stop signal dispositions")
        if self._term.handler() == _handler_address() or (
            self._interrupt.handler() == _handler_address()
        ):
            raise Error("stop signals already have a controller")
        var action = SignalAction()
        action.configure()
        if (
            external_call["sigaction", Int32](
                Int32(SIGTERM), Int(Pointer(to=action)), Int(0)
            )
            != 0
        ):
            raise Error("cannot install SIGTERM handler")
        var installed = external_call["sigaction", Int32](
            Int32(SIGINT), Int(Pointer(to=action)), Int(0)
        )
        _ = action^
        if installed != 0:
            _ = external_call["sigaction", Int32](
                Int32(SIGTERM), Int(Pointer(to=self._term)), Int(0)
            )
            raise Error("cannot install SIGINT handler")
        # Guarantee a recipient even if the controller inherited blocked stop
        # signals. Preserve every other bit, and restore the original mask.
        var set = Array[UInt64, 16](fill=0)
        set[0] = (UInt64(1) << (SIGINT - 1)) | (UInt64(1) << (SIGTERM - 1))
        var unblocked = external_call["pthread_sigmask", Int32](
            Int32(_UNBLOCK), Int(Pointer(to=set)), Int(Pointer(to=self._mask))
        )
        _ = set^
        if unblocked != 0:
            self._restore_actions()
            raise Error("cannot unblock stop signals")
        self._active = True

    def requested(self) -> Bool:
        var current = SignalAction()
        if (
            external_call["sigaction", Int32](
                Int32(SIGTERM), Int(0), Int(Pointer(to=current))
            )
            != 0
        ):
            abort("cannot inspect stop signal latch")
        return current.handler() != _handler_address()

    def _restore_actions(self):
        if (
            external_call["sigaction", Int32](
                Int32(SIGINT), Int(Pointer(to=self._interrupt)), Int(0)
            )
            != 0
            or external_call["sigaction", Int32](
                Int32(SIGTERM), Int(Pointer(to=self._term)), Int(0)
            )
            != 0
        ):
            abort("cannot restore stop signal dispositions")

    def __deinit__(deinit self):
        if self._active:
            self._restore_actions()
            if (
                external_call["pthread_sigmask", Int32](
                    Int32(_SETMASK), Int(Pointer(to=self._mask)), Int(0)
                )
                != 0
            ):
                abort("cannot restore controller signal mask")
