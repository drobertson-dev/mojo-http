"""Select the locked host ASAN library for development subprocesses."""
from pathlib import Path
import subprocess
import sys


def configure(root: Path, environment: dict) -> Path:
    runtime = Path(subprocess.check_output(
        ['bash', str(root / 'toolchain/checks/sanitizer-runtime.sh')], text=True).strip())
    variable = 'DYLD_LIBRARY_PATH' if sys.platform == 'darwin' else 'LD_LIBRARY_PATH'
    directory = str(runtime.parent)
    previous = environment.get(variable)
    environment[variable] = directory + (':' + previous if previous else '')
    options = environment.get('ASAN_OPTIONS', '')
    environment['ASAN_OPTIONS'] = (options + ':' if options else '') + 'detect_stack_use_after_return=1'
    return runtime


def link_flags(runtime: Path) -> list[str]:
    # The Linux driver otherwise adds the system GCC libasan as well.
    return ['-Xlinker' if sys.platform == 'darwin' else '--external-libasan', str(runtime)]
