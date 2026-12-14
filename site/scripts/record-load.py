"""Capture the docs replay on Linux. Run from the checkout root, see site/README.md.

Only launches a local, one-worker example and the repository's own HTTP client.
No visitor or page can start a load test or specify a destination.
"""

import datetime
import json
import os
from pathlib import Path
import re
import subprocess
import time

RATES = [500, 2_000, 5_000, 10_000, 20_000, 35_000, 50_000, 70_000, 90_000]
CONNECTIONS = [8, 32, 128]
SECONDS = 2
ROUTES = {"hello": "/_demo/hello/Mojo", "scores": "/_demo/scores"}


def output(*cmd):
    return subprocess.check_output(cmd, text=True).strip()


def cpu_seconds(pid):
    # User and kernel time across all of the server's threads.
    fields = Path(f"/proc/{pid}/stat").read_text().split()
    return (int(fields[13]) + int(fields[14])) / os.sysconf("SC_CLK_TCK")


def rss(pid):
    for line in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines():
        if line.startswith("Rss:"):
            return int(line.split()[1])
    raise RuntimeError("Missing RSS reading")


def measure(pid, client, rate):
    start = time.monotonic()
    cpu = cpu_seconds(pid)
    peak = rss(pid)
    with subprocess.Popen(
        [*client, "-rate", str(rate), "-d", f"{SECONDS}s"], stdout=subprocess.PIPE, text=True
    ) as load:
        try:
            while load.poll() is None:
                peak = max(peak, rss(pid))
                try:
                    load.wait(timeout=0.05)
                except subprocess.TimeoutExpired:
                    if time.monotonic() - start > 12:
                        raise RuntimeError("Client exceeded the recording window")
            elapsed = time.monotonic() - start
            used = cpu_seconds(pid) - cpu
            data = load.stdout.read()
        finally:
            if load.poll() is None:
                load.kill()
    if load.returncode or "non200=0 errors=0" not in data:
        raise RuntimeError(data)
    throughput = int(re.search(r"throughput: (\d+)", data)[1])
    matches = re.search(r"latency: .*? p99=([0-9.]+)(ns|µs|ms|s) ", data)
    p99 = float(matches[1]) * {"s": 1000, "ms": 1, "µs": 0.001, "ns": 0.000001}[matches[2]]
    requests = int(re.search(r"requests=(\d+)", data)[1])
    return dict(offered=rate, rps=throughput, p99=round(p99, 3), rssKiB=peak,
                cpu=round(100 * used / elapsed, 1), cpuUs=round(used * 1e6 / requests, 3))


def sweep(path, count):
    server = subprocess.Popen(
        ["build/docs_playground", "site/.output/public", "0"], text=True, stdout=subprocess.PIPE,
        env={**os.environ, "PREVIEW_HOST": "127.0.0.1", "MOJO_HTTP_IO_URING": "0"},
    )
    try:
        port = re.search(r"127\.0\.0\.1 port (\d+)", server.stdout.readline())[1]
        client = ["build/httpload", "-addr", "127.0.0.1:" + port,
                  "-c", str(count), "-path", path, "-p", "1"]
        output(*client, "-d", "1s", "-rate", "2000")
        rows = []
        for rate in RATES:
            row = measure(server.pid, client, rate)
            print(path, count, row, flush=True)
            rows.append(row)
        return rows
    finally:
        server.terminate()
        server.wait(timeout=12)


def main():
    os.environ["GOMAXPROCS"] = "3"
    model = re.search(r"model name\s+: (.+)", Path("/proc/cpuinfo").read_text())[1]
    quota, period = Path("/sys/fs/cgroup/cpu.max").read_text().split()
    memory = Path("/sys/fs/cgroup/memory.max").read_text().strip()
    data = dict(
        date=datetime.datetime.now(datetime.timezone.utc).date().isoformat(),
        build=output("git", "log", "-1", "--format=%h", "--", "mojo_http", "examples/docs_playground.mojo", "toolchain/dist.lock.json"),
        model=model, quota=None if quota == "max" else int(quota) / int(period),
        ramGiB=None if memory == "max" else round(int(memory) / 2**30, 1),
        seconds=SECONDS, connections=CONNECTIONS, paths=ROUTES,
        runs={key: {n: sweep(route, n) for n in CONNECTIONS} for key, route in ROUTES.items()},
    )
    Path("site/app/load.json").write_text(json.dumps(data, indent=2) + "\n")


if __name__ == "__main__":
    main()
