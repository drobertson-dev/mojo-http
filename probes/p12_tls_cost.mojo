# Probe 12: cost of reaching worker-local state without language globals.
#   (a) _Global lookup (process-global, name-keyed, via CompilerRT)
#   (b) pthread_getspecific with a key already in hand
#   (c) (a) + (b): the full "current executor" lookup via TLS

from std.ffi import external_call, c_int, _Global
from std.time import perf_counter_ns
from std.sys.info import CompilationTarget

comptime pthread_key_t = Scalar[DType.uint64 if CompilationTarget.is_macos() else DType.uint32]


def _make_key() -> pthread_key_t:
    var key: pthread_key_t = 0
    _ = external_call["pthread_key_create", c_int](
        Pointer(to=key), Optional[MutOpaquePointer[MutUntrackedOrigin]](None)
    )
    return key


comptime TLS_KEY = _Global["mojo_http_probe_tls_key", _make_key]


@no_inline
def global_key() raises -> pthread_key_t:
    return TLS_KEY.get_or_create_ptr()[]


@no_inline
def tls_get(key: pthread_key_t) -> Int:
    return external_call["pthread_getspecific", Int](key)


def main() raises:
    comptime N = 10_000_000
    var key = global_key()
    _ = external_call["pthread_setspecific", c_int](key, Int(0xABC))

    var t0 = perf_counter_ns()
    var s: pthread_key_t = 0
    for _ in range(N):
        s += global_key()
    var t1 = perf_counter_ns()
    print("(a) _Global lookup           :", Float64(t1 - t0) / N, "ns  (", s, ")")

    t0 = perf_counter_ns()
    var acc = 0
    for _ in range(N):
        acc += tls_get(key)
    t1 = perf_counter_ns()
    print("(b) pthread_getspecific      :", Float64(t1 - t0) / N, "ns  (", acc, ")")

    t0 = perf_counter_ns()
    acc = 0
    for _ in range(N):
        acc += tls_get(global_key())
    t1 = perf_counter_ns()
    print("(c) _Global + getspecific    :", Float64(t1 - t0) / N, "ns  (", acc, ")")
