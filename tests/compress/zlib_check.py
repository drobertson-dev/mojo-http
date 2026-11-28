"""mojo_http.compress against Python's zlib, both ways, and how it
compares in size and speed.

  python3 tests/compress/zlib_check.py BUILD/gz [DATASET.json]

For each input of a corpus (text, JSON like HttpArena's json-comp
responses, HTML, binary, incompressible bytes, runs, empty), at levels 1,
4, 6 and 9:
- what `gz c` writes, `gzip.decompress` reads back exactly;
- what zlib writes (gzip.compress at that level), `gz d` reads back
  exactly;
- `gz bench` gives the time per compression, set beside zlib's own.
Exit status 1 if any input doesn't round-trip.
"""

import gzip
import json
import os
import random
import subprocess
import sys
import tempfile
import time
import zlib

LEVELS = (1, 4, 6, 9)


def corpus(dataset):
    rnd = random.Random(1)
    words = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau".split()
    text = " ".join(rnd.choice(words) for _ in range(60000)).encode()
    items = []
    for i in range(50):
        items.append({
            "id": i + 1, "name": f"Item {i}", "category": rnd.choice(["electronics", "tools", "garden"]),
            "price": rnd.randint(10, 999), "quantity": rnd.randint(1, 50), "active": rnd.random() < 0.7,
            "tags": rnd.sample(["fast", "new", "sale", "eco", "pro"], 2),
            "rating": {"score": rnd.randint(10, 50), "count": rnd.randint(1, 900)},
        })
    cases = {
        "empty": b"",
        "one byte": b"x",
        "text 300 KB": text,
        "json 25 items": json.dumps({"items": items[:25], "count": 25}).encode(),
        "json 50 items": json.dumps({"items": items, "count": 50}).encode(),
        "html": (b"<div class=\"card\"><h2>Title</h2><p>" + b"Lorem ipsum dolor sit amet. " * 40 + b"</p></div>\n") * 60,
        "binary": bytes(rnd.getrandbits(8) if i % 7 else i % 256 for i in range(120000)),
        "incompressible 64 KB": bytes(rnd.getrandbits(8) for _ in range(65536)),
        "run 1 MB": b"a" * (1 << 20),
    }
    if dataset:
        with open(dataset, "rb") as f:
            cases["HttpArena dataset"] = f.read()
    return cases


def main():
    gz = sys.argv[1]
    dataset = sys.argv[2] if len(sys.argv) > 2 else None
    failures = 0
    rows = []
    rows_stream = []
    with tempfile.TemporaryDirectory() as tmp:
        for name, data in corpus(dataset).items():
            src = os.path.join(tmp, "in")
            with open(src, "wb") as f:
                f.write(data)
            for level in LEVELS:
                ours = os.path.join(tmp, "ours.gz")
                subprocess.run([gz, "c", str(level), src, ours], check=True)
                with open(ours, "rb") as f:
                    packed = f.read()
                try:
                    ok_ours = gzip.decompress(packed) == data
                except Exception as e:
                    ok_ours = False
                    print(f"FAIL {name} level {level}: zlib refuses ours: {e}")
                theirs = gzip.compress(data, compresslevel=level, mtime=0)
                zfile = os.path.join(tmp, "theirs.gz")
                back = os.path.join(tmp, "back")
                with open(zfile, "wb") as f:
                    f.write(theirs)
                r = subprocess.run([gz, "d", zfile, back])
                ok_theirs = r.returncode == 0 and open(back, "rb").read() == data
                if not ok_ours or not ok_theirs:
                    failures += 1
                    print(f"FAIL {name} level {level}: ours read back {ok_ours}, zlib's read back {ok_theirs}")
                if len(data) >= 1000:
                    runs = max(3, min(2000, 20_000_000 // max(len(data), 1)))
                    out = subprocess.run([gz, "bench", str(level), src, str(runs)], capture_output=True, text=True, check=True)
                    ns, size = (int(x) for x in out.stdout.split())
                    start = time.perf_counter_ns()
                    for _ in range(runs):
                        z = zlib.compressobj(level, zlib.DEFLATED, 31)  # gzip, as ours
                        z.compress(data)
                        z.flush()
                    zns = (time.perf_counter_ns() - start) // runs
                    rows.append((name, level, len(data), size, len(theirs), ns, zns))
        # Streams of pieces: zlib reads the whole member, and after each
        # piece's sync flush, exactly the bytes sent so far.
        for name, data in corpus(dataset).items():
            if len(data) < 2:
                continue
            for piece in (100, 4096, 70_000):
                src = os.path.join(tmp, "in")
                with open(src, "wb") as f:
                    f.write(data)
                ours = os.path.join(tmp, "stream.gz")
                subprocess.run([gz, "s", "1", src, ours, str(piece)], check=True)
                packed = open(ours, "rb").read()
                ok = gzip.decompress(packed) == data
                # Feed it in pieces' worth of input: a sync flush means the
                # output so far is a prefix of the data, never ahead of it.
                d = zlib.decompressobj(31)
                got = b""
                for i in range(0, len(packed), 997):
                    got += d.decompress(packed[i : i + 997])
                    if not data.startswith(got):
                        ok = False
                        break
                got += d.flush()
                ok = ok and got == data
                if not ok:
                    failures += 1
                    print(f"FAIL {name} as a stream of {piece}-byte pieces")
                rows_stream.append((name, piece, len(data), len(packed)))
    print(f"{'input':<22} {'level':>5} {'bytes':>9} {'ours':>9} {'zlib':>9} {'ours MB/s':>10} {'zlib MB/s':>10}")
    for name, level, n, size, zsize, ns, zns in rows:
        print(f"{name:<22} {level:>5} {n:>9} {size:>9} {zsize:>9} {n / ns * 1000:>10.0f} {n / zns * 1000:>10.0f}")
    print(f"{'stream of pieces':<22} {'piece':>6} {'bytes':>9} {'coded':>9}")
    for name, piece, n, size in rows_stream:
        print(f"{name:<22} {piece:>6} {n:>9} {size:>9}")
    total = len(corpus(dataset)) * len(LEVELS) + len(rows_stream)
    if failures:
        print(f"FAIL {failures} of {total} round trips")
        sys.exit(1)
    print(f"ok   {total} round trips, both ways, against zlib {zlib.ZLIB_VERSION}")


if __name__ == "__main__":
    main()
