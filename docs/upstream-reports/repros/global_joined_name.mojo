# Report 09: a `std.ffi._Global` whose name joins a literal and a parameter
# allocates on every lookup and never frees it. Expected: no growth for
# either key; on Mojo 1.2.0 the joined key grows peak RSS by about 125 MB
# over 2,000,000 lookups (64 bytes each), the get_static_string key by none.
from std.collections.string.string_span import get_static_string
from std.ffi import _Global, external_call


def _seven() -> Int:
    return 7


def joined[name: StaticString]() raises -> Int:
    comptime G = _Global["global_joined_name:" + name, _seven]
    return G.get_or_create_ptr()[]


def static_joined[name: StaticString]() raises -> Int:
    comptime G = _Global[get_static_string["global_joined_name:", name](), _seven]
    return G.get_or_create_ptr()[]


def peak_rss() -> Int:
    # getrusage(RUSAGE_SELF).ru_maxrss: bytes on macOS, KiB on Linux.
    var usage = List[Int](length=18, fill=0)
    _ = external_call["getrusage", Int32](Int32(0), usage.unsafe_ptr())
    return usage[4]


def main() raises:
    var total = 0
    var before = peak_rss()
    for _ in range(2_000_000):
        total += static_joined["some.module.SomeRouteTypeName"]()
    var middle = peak_rss()
    for _ in range(2_000_000):
        total += joined["some.module.SomeRouteTypeName"]()
    var after = peak_rss()
    print("get_static_string key: peak RSS grew", middle - before)
    print("joined key:            peak RSS grew", after - middle)
    print("(units: bytes on macOS, KiB on Linux)", total)
