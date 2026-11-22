# The toolchain's seam in the API layer (`mojo_http_toolchain.await_raising`):
# what an async route and an async dependency cost in tasks.
#
# On the stock release only a task's root coroutine may raise, so an
# AsyncRoute's `handle` and an AsyncDependency's `resolve` each run as a task
# of their own, joined, on top of the task the request's handler is. On the
# patched toolchain each is awaited where it is called, in the connection's
# own task: an async route costs no task at all.
#
# Measured, not assumed: every route returns how many tasks its worker has
# spawned so far, and the difference between two requests is what one costs.
# A synchronous route gives what a request costs whatever its handler (the
# test client's connection); the async ones are judged against it.

from std.testing import assert_equal, assert_true, TestSuite

from mojo_http.api import Api, AsyncDependency, AsyncRoute, Depends, NoState, Request, Route
from mojo_http.runtime import current_executor, sleep_ms
from mojo_http.testing import TestClient
from mojo_http_toolchain import DIRECT_AWAITS, DIRECT_HANDLERS, TOOLCHAIN


@fieldwise_init
struct Count(Copyable):
    var spawned: Int


@no_inline
def spawned_so_far() -> Int:
    return current_executor()[].spawned


struct Plain(Route):
    comptime Out = Count

    def handle(self) raises -> Count:
        return Count(spawned_so_far())


struct Waiting(AsyncRoute):
    comptime Out = Count

    __async def handle(self) raises -> Count:
        _ = __await sleep_ms(1)
        return Count(spawned_so_far())


@fieldwise_init
struct Late(Copyable, AsyncDependency):
    """A dependency that waits."""

    var n: Int

    @staticmethod
    __async def resolve(req: Request) raises -> Self:
        _ = __await sleep_ms(1)
        return Late(1)


struct WaitingOnOne(AsyncRoute):
    comptime Out = Count
    var late: Depends[Late]

    __async def handle(self) raises -> Count:
        _ = __await sleep_ms(1)
        return Count(spawned_so_far())


def make_api() -> Api[NoState]:
    var api = Api[NoState](NoState(), title="seam")
    api.get[Plain]("/plain")
    api.get[Waiting]("/waiting")
    api.get[WaitingOnOne]("/waiting-on-one")
    return api^


def count(mut client: TestClient, path: StringSpan) raises -> Int:
    var r = client.get(path)
    assert_equal(r.status, 200, r.text())
    var text = r.text()  # {"spawned":N}
    return Int(String(text[byte = text.find(":") + 1 : text.byte_length() - 1]))


def tasks_a_request(mut client: TestClient, path: StringSpan) raises -> Int:
    """What one request to `path` adds to the worker's count of tasks: the
    same between the first and second as between the second and third."""
    var a = count(client, path)
    var b = count(client, path)
    var c = count(client, path)
    assert_equal(b - a, c - b, String(path))
    return b - a


def test_what_an_async_route_costs_in_tasks() raises:
    assert_true(TOOLCHAIN == "stock" or TOOLCHAIN == "patched", TOOLCHAIN)
    var client = TestClient(make_api())
    var plain = tasks_a_request(client, "/plain")
    var handler = 0 if DIRECT_HANDLERS else 1  # the request's async handler
    var awaited = 0 if DIRECT_AWAITS else 1  # each `await_raising`
    # The route's `handle`.
    assert_equal(tasks_a_request(client, "/waiting") - plain, handler + awaited)
    # Its dependency's `resolve`, and its `handle`.
    assert_equal(tasks_a_request(client, "/waiting-on-one") - plain, handler + 2 * awaited)


def test_the_patched_toolchain_spawns_nothing_for_an_async_route() raises:
    assert_equal(DIRECT_AWAITS, TOOLCHAIN == "patched")
    comptime if DIRECT_HANDLERS and DIRECT_AWAITS:
        var client = TestClient(make_api())
        var plain = tasks_a_request(client, "/plain")
        assert_equal(tasks_a_request(client, "/waiting"), plain)
        assert_equal(tasks_a_request(client, "/waiting-on-one"), plain)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
