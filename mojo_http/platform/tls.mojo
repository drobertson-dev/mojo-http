"""Worker-local state via pthread thread-specific data.

Mojo (1.1.0, 1.2.0) has no module-level `var`s and no thread-local facility, so the
key lives in a process-wide `_Global` and values are read with
`pthread_getspecific`. A full lookup costs ~7 ns (probe p12); hot paths get
their executor from the object they operate on instead.
"""

from std.ffi import external_call, c_int, _Global
from std.memory import MutOpaquePointer
from std.sys.info import CompilationTarget

comptime pthread_key_t = Scalar[
    DType.uint64 if CompilationTarget.is_macos() else DType.uint32
]


def _make_key() -> pthread_key_t:
    var key: pthread_key_t = 0
    var rc = external_call["pthread_key_create", c_int](
        Pointer(to=key), Optional[MutOpaquePointer[MutUntrackedOrigin]](None)
    )
    if rc != 0:
        return pthread_key_t.max
    return key


comptime _EXECUTOR_KEY = _Global["mojo_http.executor_key", _make_key]


@always_inline
def _key() -> pthread_key_t:
    try:
        return _EXECUTOR_KEY.get_or_create_ptr()[]
    except:
        return pthread_key_t.max


def set_current_executor(addr: Int):
    """Bind an executor address (0 to clear) to the calling thread."""
    _ = external_call["pthread_setspecific", c_int](_key(), addr)


def current_executor_addr() -> Int:
    """The executor bound to the calling thread, or 0."""
    return external_call["pthread_getspecific", Int](_key())
