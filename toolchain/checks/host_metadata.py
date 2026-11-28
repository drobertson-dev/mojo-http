"""Host details and native resource units for development measurements."""
import json
import os
from pathlib import Path
import platform
import subprocess
import sys


def cpu_description() -> str:
    if sys.platform == 'darwin':
        return subprocess.check_output(
            ['sysctl', '-n', 'machdep.cpu.brand_string', 'hw.memsize'], text=True).strip()
    info = Path('/proc/cpuinfo').read_text()
    names = [line.split(':', 1)[1].strip() for line in info.splitlines()
             if line.split(':', 1)[0].strip() in ('model name', 'Hardware')]
    memory = next(line for line in Path('/proc/meminfo').read_text().splitlines()
                  if line.startswith('MemTotal:'))
    return '\n'.join([names[0] if names else platform.machine(), memory])


def peak_rss_bytes(value: int) -> int:
    return value * (1024 if sys.platform.startswith('linux') else 1)


def details() -> dict:
    result = {'machine': platform.platform(), 'cpu': cpu_description(),
              'logical_cpus_visible': os.cpu_count(),
              'ru_maxrss_native_unit': 'KiB' if sys.platform.startswith('linux') else 'bytes'}
    if sys.platform.startswith('linux'):
        for name in ('cpu.max', 'memory.max', 'memory.swap.max'):
            path = Path('/sys/fs/cgroup') / name
            if path.is_file():
                result['cgroup_' + name] = path.read_text().strip()
    return result


if __name__ == '__main__':
    print(json.dumps(details(), indent=2))
