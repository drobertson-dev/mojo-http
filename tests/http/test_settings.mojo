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
