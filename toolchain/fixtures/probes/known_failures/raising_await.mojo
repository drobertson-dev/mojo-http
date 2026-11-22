"""Minimal Mojo 1.1.0 compiler failure; intentionally excluded from pass suite.

Run: pixi run mojo build -I . probes/known_failures/raising_await.mojo
Expected: pop.cast_from_builtin cannot convert scalar bool to scalar bool.
"""

from runtime.coroutine_bridge import DriverState, drive


async def child() raises -> Int:
    raise Error("probe")


async def root() -> Int:
    try:
        return await child()
    except:
        return 42


def main():
    var state = DriverState()
    print(drive(root(), state))
