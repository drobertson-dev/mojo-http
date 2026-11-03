# The compressor as a command, for tests/compress/zlib_check.py:
#   gz c LEVEL IN OUT       gzip IN into OUT
#   gz d IN OUT             gunzip IN into OUT (exit 1 if it's refused)
#   gz bench LEVEL IN N     compress IN N times: "<ns per run> <bytes out>"
#   gz s LEVEL IN OUT K     gzip IN into OUT as a stream of K-byte pieces

from std.sys import argv, exit
from std.time import perf_counter_ns

from mojo_http.compress import INFLATE_OK, Gzip
from mojo_http.http.buffer import ByteBuf


def read_file(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def write_buf(path: String, b: ByteBuf) raises:
    var bytes = List[UInt8](capacity=b.readable())
    var p = Pointer[UInt8, ImmUntrackedOrigin](unsafe_from_address=b.read_ptr())
    for i in range(b.readable()):
        bytes.append(p[unsafe_offset=i])
    with open(path, "w") as f:
        f.write_bytes(Span(bytes))


def compress(mut g: Gzip, data: List[UInt8], mut out: ByteBuf):
    g.compress(Int(data.unsafe_ptr()), len(data), out)


def piece(mut g: Gzip, data: List[UInt8], at: Int, n: Int, crc: UInt32, mut out: ByteBuf) -> UInt32:
    return g.piece(Int(data.unsafe_ptr()) + at, n, crc, out)


def decompress(mut g: Gzip, data: List[UInt8], mut out: ByteBuf) -> Int:
    return g.decompress(Int(data.unsafe_ptr()), len(data), out, 1 << 30)


def main() raises:
    var args = argv()
    var mode = String(args[1])
    if mode == "c":
        var g = Gzip(Int(String(args[2])))
        var data = read_file(String(args[3]))
        var out = ByteBuf(len(data) + 64)
        compress(g, data, out)
        write_buf(String(args[4]), out)
    elif mode == "d":
        var g = Gzip()
        var data = read_file(String(args[2]))
        var out = ByteBuf(64)
        if decompress(g, data, out) != INFLATE_OK:
            exit(1)
        write_buf(String(args[3]), out)
    elif mode == "s":
        var g = Gzip(Int(String(args[2])))
        var data = read_file(String(args[3]))
        var k = Int(String(args[5]))
        var out = ByteBuf(len(data) + 64)
        Gzip.start_stream(out)
        var crc = UInt32(0)
        var at = 0
        while at < len(data):
            var m = min(k, len(data) - at)
            crc = piece(g, data, at, m, crc, out)
            at += m
        Gzip.end_stream(crc, len(data), out)
        write_buf(String(args[4]), out)
    else:
        var g = Gzip(Int(String(args[2])))
        var data = read_file(String(args[3]))
        var runs = Int(String(args[4]))
        var out = ByteBuf(len(data) + 64)
        compress(g, data, out)  # warm the tables
        var size = out.readable()
        var start = perf_counter_ns()
        for _ in range(runs):
            out.clear()
            compress(g, data, out)
        var per = (perf_counter_ns() - start) // runs
        print(per, size)
