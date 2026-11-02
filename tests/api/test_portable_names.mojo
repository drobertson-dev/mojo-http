# The names http_app.api shares with mojo-native-http's (http_app/api): the
# value types added since the first ones, imported the portable way.

from std.testing import assert_equal, assert_true, TestSuite

from http_app.api import Date, DateTime, IntEnum, IntOneOf, Map, UUID, from_json, to_json


comptime Priority = IntEnum["Priority", 1, 2, 3]


@fieldwise_init
struct Task(Copyable):
    var due: Date
    var at: DateTime
    var id: UUID
    var priority: Priority
    var level: IntOneOf[1, 2]
    var owners: Map[Int]


def test_values_through_the_portable_names() raises:
    var body = '{"due":"2026-11-02","at":"2026-11-02T09:30:00Z","id":"a8098c1a-f86e-11da-bd1a-00112444be1e","priority":2,"level":1,"owners":{"ana":7}}'
    var t = from_json[Task](body)
    assert_true(t.due == Date(2026, 11, 2) and t.priority == 2 and t.owners["ana"] == 7)
    assert_equal(to_json(t), body)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
