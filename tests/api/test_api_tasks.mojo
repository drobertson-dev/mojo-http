# What an async route and an async dependency cost in tasks: none. An
# AsyncRoute's `handle`, an AsyncDependency's or AsyncResolver's `resolve`
# (a route's own, the application's, or an override's replacement) and a
# function-scope AsyncCleanup are awaited where they are called, in the
# connection's own task. Request-scope cleanups that wait run after the
# response, in one task the server supervises: one task a request.
#
# Measured, not assumed: every route returns how many tasks its worker has
# spawned so far, and the difference between two requests is what one costs.
# A synchronous route gives what a request costs whatever its handler (the
# test client's connection); the async ones are judged against it.

from std.testing import assert_equal, TestSuite

from mojo_http.api import (
    Api,
    AsyncCleanup,
    AsyncDependency,
    AsyncResolver,
    AsyncRoute,
    CleanupContext,
    Depends,
    Ending,
    NoState,
    Request,
    Resolver,
    Route,
)
from mojo_http.runtime import current_executor, sleep_ms
from mojo_http.testing import TestClient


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


struct Fixed(Resolver):
    """A dependency that doesn't wait: overridden below by one that does."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        return 1


struct Slowly(AsyncResolver):
    comptime Out = Int

    __async def resolve(self) raises -> Int:
        _ = __await sleep_ms(1)
        return 2


struct OnFixed(Route):
    comptime Out = Count
    var fixed: Depends[Fixed]

    def handle(self) raises -> Count:
        return Count(spawned_so_far())


struct Returned(AsyncCleanup, Resolver):
    """A dependency whose cleanup waits."""

    comptime Out = Int

    def resolve(self) raises -> Int:
        return 7

    __async def cleanup(self, ref value: Int, ending: Ending, context: CleanupContext) raises:
        _ = __await context.context().sleep_ms(1)


struct ReturnedEarly(Route):
    comptime Out = Count
    var r: Depends[Returned, scope="function"]

    def handle(self) raises -> Count:
        return Count(spawned_so_far())


struct ReturnedLate(Route):
    comptime Out = Count
    var r: Depends[Returned]

    def handle(self) raises -> Count:
        return Count(spawned_so_far())


def make_api() -> Api[NoState]:
    var api = Api[NoState](NoState(), title="tasks")
    api.get[Plain]("/plain")
    api.get[Waiting]("/waiting")
    api.get[WaitingOnOne]("/waiting-on-one")
    api.get[ReturnedEarly]("/returned-early")
    api.get[ReturnedLate]("/returned-late")
    return api^


def make_api_with_a_dependency_of_its_own() -> Api[NoState]:
    var api = Api[NoState](NoState(), title="tasks")
    api.depends[Depends[Late]]()
    api.get[Plain]("/plain")
    api.get[Waiting]("/waiting")
    return api^


def make_api_with_an_override() -> Api[NoState]:
    var api = Api[NoState](NoState(), title="tasks")
    api.get[OnFixed]("/on-fixed")
    api.override[Fixed, Slowly]()
    return api^


def count(mut client: TestClient, path: StringSpan) raises -> Int:
    var r = client.get(path)
    assert_equal(r.status, 200, r.text())
    var text = r.text()  # {"spawned":N}
    return Int(String(text[byte = text.find(":").or_else(-1) + 1 : text.byte_length() - 1]))


def tasks_a_request(mut client: TestClient, path: StringSpan) raises -> Int:
    """What one request to `path` adds to the worker's count of tasks: the
    same between the first and second as between the second and third."""
    var a = count(client, path)
    var b = count(client, path)
    var c = count(client, path)
    assert_equal(b - a, c - b, String(path))
    return b - a


def test_an_async_route_spawns_nothing() raises:
    var client = TestClient(make_api())
    var plain = tasks_a_request(client, "/plain")
    # The route's `handle`.
    assert_equal(tasks_a_request(client, "/waiting"), plain)
    # Its dependency's `resolve`, and its `handle`.
    assert_equal(tasks_a_request(client, "/waiting-on-one"), plain)


def test_the_applications_own_dependencies_and_overrides_spawn_nothing() raises:
    var client = TestClient(make_api())
    var plain = tasks_a_request(client, "/plain")
    # A dependency of the application's that waits, before every route.
    var with_its_own = TestClient(make_api_with_a_dependency_of_its_own())
    assert_equal(tasks_a_request(with_its_own, "/plain"), plain)
    assert_equal(tasks_a_request(with_its_own, "/waiting"), plain)
    # A replacement that waits, for a dependency that doesn't.
    var overridden = TestClient(make_api_with_an_override())
    assert_equal(tasks_a_request(overridden, "/on-fixed"), plain)


def test_a_cleanup_that_waits() raises:
    var client = TestClient(make_api())
    var plain = tasks_a_request(client, "/plain")
    # Function scope: awaited before the response, by the request's task.
    assert_equal(tasks_a_request(client, "/returned-early"), plain)
    # Request scope: after the response, in the task the server supervises.
    assert_equal(tasks_a_request(client, "/returned-late"), plain + 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
