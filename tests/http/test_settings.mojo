# A settings file: what it changes, what it leaves, and that a mistake in it stops the server
# rather than leaving a setting at its default without a word.

from std.testing import assert_equal, assert_false, assert_raises, assert_true, TestSuite

from mojo_http.http import ServerConfig
from mojo_http.http.settings import parse_settings


def test_an_empty_file_is_the_defaults() raises:
    var c = parse_settings("\n# nothing\n   \n")
    var d = ServerConfig.default()
    assert_equal(c.max_body, d.max_body)
    assert_equal(c.date_header, d.date_header)
    assert_true(c.date_header)


def test_lines_set_their_fields_and_only_those() raises:
    var c = parse_settings(
        "# behind Caddy\n"
        "date_header = false  # it adds its own\n"
        "max_body=10_485_760\n"
        "  pin_workers   =   false\n"
    )
    assert_false(c.date_header)
    assert_equal(c.max_body, 10_485_760)
    assert_false(c.pin_workers)
    assert_equal(c.max_head, ServerConfig.default().max_head)
    assert_true(c.h2)
    assert_true(c.h1)
    assert_false(parse_settings("h1 = false\n").h1)  # a listener for HTTP/2 alone
    # The memory budget: worked out (0) unless given, in bytes; -1 is none, and the one
    # negative figure a settings file may hold.
    assert_equal(c.memory_budget, 0)
    assert_equal(parse_settings("memory_budget = 3_221_225_472\n").memory_budget, 3221225472)
    assert_equal(parse_settings("memory_budget = -1\n").memory_budget, -1)
    with assert_raises():
        _ = parse_settings("memory_budget = -2\n")
    with assert_raises():
        _ = parse_settings("max_body = -1\n")


def test_what_long_lived_connections_and_uploads_need_is_in_the_file() raises:
    # A service that holds WebSockets open, takes large messages and large
    # uploads changes these without a rebuild.
    var c = parse_settings(
        "ws_max_message = 67_108_864\n"
        "ws_message_timeout_ms = 600_000\n"
        "write_timeout_ms = 120_000\n"
        "idle_timeout_ms = 300_000\n"
        "body_idle_timeout_ms = 60_000\n"
        "max_upload = 1_073_741_824\n"
        "max_upload_memory = 33_554_432\n"
        "shutdown_grace_ms = 600_000\n"
    )
    assert_equal(c.ws_max_message, 64 * 1024 * 1024)
    assert_equal(c.ws_message_timeout_ms, 600_000)
    assert_equal(c.write_timeout_ms, 120_000)
    assert_equal(c.idle_timeout_ms, 300_000)
    assert_equal(c.body_idle_timeout_ms, 60_000)
    assert_equal(c.max_upload, 1 << 30)
    assert_equal(c.max_upload_memory, 32 * 1024 * 1024)
    assert_equal(c.shutdown_grace_ms, 600_000)
    assert_equal(c.max_body, ServerConfig.default().max_body)


def test_a_mistake_says_which_line() raises:
    with assert_raises(contains="line 2"):
        _ = parse_settings("max_body = 1\nmax_bdy = 2\n")
    with assert_raises(contains="line 1"):
        _ = parse_settings("date_header = maybe\n")
    with assert_raises(contains="line 1"):
        _ = parse_settings("max_body = true\n")
    with assert_raises(contains="line 1"):
        _ = parse_settings("max_body = -1\n")
    with assert_raises(contains="line 3"):
        _ = parse_settings("\n\n[server]\n")
    with assert_raises(contains="line 1"):
        _ = parse_settings("max_body = 99999999999999999999999\n")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
