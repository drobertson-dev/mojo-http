# Templates (mojo_http/template/): Vue's syntax rendered on the server
# over typed data. Escaping, values of each type, v-if chains, v-for over
# lists and counts, <template>, bound attributes, v-html, v-text, v-pre,
# raw elements, comments, expressions (precedence, strings, comparisons,
# && and || returning operands, ?:, .length, indexing), nested and
# Optional data; then the errors a template is refused with at load
# time, each with its line and column.

from std.testing import assert_equal, assert_raises, assert_true, TestSuite

from mojo_http.template import Template, TextRef, escape_html


@fieldwise_init
struct Tag(Copyable):
    var name: String
    var weight: Float64


@fieldwise_init
struct Item(Copyable):
    var id: Int
    var name: String
    var active: Bool
    var price: Float64
    var tags: List[Tag]
    var note: Optional[String]
    var best: Optional[Tag]


@fieldwise_init
struct Page(Copyable):
    var title: String
    var count: Int
    var items: List[Item]
    var words: List[String]
    var html: String
    var none: Optional[Int]


def _page() -> Page:
    var items = List[Item]()
    var t1 = List[Tag]()
    t1.append(Tag("new", 1.5))
    t1.append(Tag("eco", 0.25))
    items.append(Item(1, "Widget <A>", True, 9.5, t1^, String("a \"note\""), Tag("top", 2.0)))
    items.append(Item(2, "Gadget & Co", False, 12.0, List[Tag](), None, None))
    var words = List[String]()
    words.append("ünï")
    words.append("b'c")
    return Page("T & <t>", 3, items^, words^, "<b>bold</b>", None)


def render(src: StringSpan) raises -> String:
    var t = Template[Page].parse(src, "test.html")
    return t.render(_page())


def refused(src: StringSpan) -> String:
    """The load error's text, or "accepted"."""
    try:
        _ = Template[Page].parse(src, "test.html")
    except e:
        return String(e)
    return "accepted"


def test_values_and_escaping() raises:
    assert_equal(render("<h1>{{ title }}</h1>"), "<h1>T &amp; &lt;t&gt;</h1>")
    assert_equal(render("{{ items[0].note }}"), "a &quot;note&quot;")
    assert_equal(render("{{ words[1] }}"), "b&#39;c")
    assert_equal(render("{{ count }} {{ items[0].price }} {{ items[1].price }} {{ items[0].active }}"), "3 9.5 12.0 true")
    assert_equal(render("[{{ none }}][{{ items[1].note }}]"), "[][]")  # null writes nothing
    assert_equal(render("{{ items[0].best }}"), "{&quot;name&quot;:&quot;top&quot;,&quot;weight&quot;:2.0}")  # a model: JSON
    assert_equal(render("{{ words }}"), "[&quot;ünï&quot;,&quot;b&#39;c&quot;]")
    assert_equal(render("{{ items[0].best.name }}|{{ items[1].best.name }}"), "top|")  # through None: nothing


@fieldwise_init
struct Row(Copyable):
    var id: Int
    var text: TextRef


@fieldwise_init
struct Rows(Copyable):
    var rows: List[Row]
    var head: TextRef


comptime _BYTES = "Gadget & <Co> \"q\" 'a'"


def test_text_refs() raises:
    # A TextRef (an address and a length the data outlives) writes as a
    # String does: escaped, raw with v-html, its length, compared, and as
    # JSON; from a loop's item too (the field fast path).
    var src = String(_BYTES)
    var data = Rows(List[Row](), TextRef(src))
    data.rows.append(Row(1, TextRef(src)))
    data.rows.append(Row(2, TextRef("plain")))
    var t = Template[Rows].parse(
        "<td v-for=\"r in rows\">{{ r.id }}:{{ r.text }}</td>|<b v-html=\"head\"></b>|{{ head.length }}"
        + "|{{ rows[1].text == 'plain' }}|{{ rows }}",
        "rows.html",
    )
    var out = t.render(data)
    _ = src^
    assert_equal(
        out,
        "<td>1:Gadget &amp; &lt;Co&gt; &quot;q&quot; &#39;a&#39;</td><td>2:plain</td>|<b>"
        + _BYTES
        + "</b>|21|true|[{&quot;id&quot;:1,&quot;text&quot;:&quot;Gadget &amp; &lt;Co&gt; \\&quot;q\\&quot; &#39;a&#39;&quot;},{&quot;id&quot;:2,&quot;text&quot;:&quot;plain&quot;}]",
    )


def _reference_escape(b: List[UInt8]) -> String:
    var out = String()
    for c in b:
        if c == 38:
            out += "&amp;"
        elif c == 60:
            out += "&lt;"
        elif c == 62:
            out += "&gt;"
        elif c == 34:
            out += "&quot;"
        elif c == 39:
            out += "&#39;"
        else:
            out += chr(Int(c))
    return out^


def test_escape_html_every_position() raises:
    # Each special byte at each position of strings 0 to 40 long (the
    # eight-at-a-time scan, its overlapping last window, the byte tail), and
    # two specials at once, against a byte-at-a-time reference.
    var specials = [UInt8(38), UInt8(60), UInt8(62), UInt8(34), UInt8(39)]
    for n in range(41):
        var clean = List[UInt8](length=n, fill=UInt8(97))
        var got = List[UInt8]()
        escape_html(Int(clean.unsafe_ptr()), n, got)
        assert_equal(String(unsafe_from_utf8=Span(got)), _reference_escape(clean))
        for at in range(n):
            for sp in specials:
                var b = List[UInt8](length=n, fill=UInt8(98))
                b[at] = sp
                if n - 1 - at != at:
                    b[n - 1 - at] = UInt8(60)
                var o = List[UInt8]()
                escape_html(Int(b.unsafe_ptr()), n, o)
                assert_equal(String(unsafe_from_utf8=Span(o)), _reference_escape(b), String("n ", n, " at ", at))


def test_escape_html_long_and_dense() raises:
    # Past the sixteen-byte windows: every length to 100 with specials
    # spread by a small generator (none, a few, most of the bytes), onto
    # output that already holds something and has no room to spare, and
    # text that is nothing but specials (six bytes out for each in).
    var specials = [UInt8(38), UInt8(60), UInt8(62), UInt8(34), UInt8(39)]
    var seed = 12345
    for n in range(101):
        for density in [0, 3, 17, 60, 100]:
            var b = List[UInt8](length=n, fill=UInt8(120))
            for i in range(n):
                seed = (seed * 1103515245 + 12345) % 2147483648
                if (seed >> 8) % 100 < density:
                    b[i] = specials[(seed >> 16) % 5]
                else:
                    b[i] = UInt8(97 + (seed >> 20) % 26)
            var o = List[UInt8](capacity=3)
            o.append(UInt8(62))
            o.append(UInt8(62))
            o.append(UInt8(32))
            escape_html(Int(b.unsafe_ptr()), n, o)
            assert_equal(String(unsafe_from_utf8=Span(o)), String(">> ", _reference_escape(b)), String("n ", n, " density ", density))
    var quotes = List[UInt8](length=4000, fill=UInt8(34))
    var out = List[UInt8]()
    escape_html(Int(quotes.unsafe_ptr()), len(quotes), out)
    assert_equal(len(out), 6 * 4000)
    assert_equal(String(unsafe_from_utf8=Span(out)), _reference_escape(quotes))


@fieldwise_init
struct Line(Copyable):
    var n: Int
    var name: String
    var text: TextRef


@fieldwise_init
struct Lines(Copyable):
    var lines: List[Line]
    var maybe: List[Optional[Line]]
    var nums: List[Int]


comptime _LONG = "\"quoted\" & <tagged> text, longer than one window of sixteen bytes: it's true"


def test_fields_in_a_loop() raises:
    # A loop's item's fields are written straight from the item: a String,
    # a text ref and an integer, escaped and with v-html. Around them,
    # static text of every length from none to forty bytes (up to sixteen
    # are moved as sixteen, more are copied), and integers of every size.
    # Then a loop over values that aren't addresses (integers, with their
    # index) and one whose items may be none (the general way).
    var long_text = String(_LONG)
    var data = Lines(List[Line](), List[Optional[Line]](), List[Int]())
    var ns = [0, 7, -1, 10, 99, 100, 12345678901234, -9223372036854775807 - 1, 9223372036854775807]
    for n in ns:
        data.lines.append(Line(n, String("n<", n, ">"), TextRef(long_text)))
    data.maybe.append(Line(1, "one", TextRef("1")))
    data.maybe.append(None)
    data.nums.append(5)
    data.nums.append(-6)
    var escaped = _reference_escape(List[UInt8](long_text.as_bytes()))
    for pad in range(41):
        var gap = String()
        for _ in range(pad):
            gap += "-"
        var t = Template[Lines].parse(
            String("<i v-for=\"l in lines\">{{ l.n }}", gap, "{{ l.name }}", gap, "<b v-html=\"l.text\"></b>", gap, "{{ l.text }}</i>"),
            "lines.html",
        )
        var want = String()
        for n in ns:
            want += String("<i>", n, gap, "n&lt;", n, "&gt;", gap, "<b>", long_text, "</b>", gap, escaped, "</i>")
        assert_equal(t.render(data), want, String("pad ", pad))
    var t2 = Template[Lines].parse(
        "<i v-for=\"(v, i) in nums\">{{ i }}:{{ v }};</i><u v-for=\"m in maybe\">[{{ m.name }}]</u>", "lines.html"
    )
    assert_equal(t2.render(data), "<i>0:5;</i><i>1:-6;</i><u>[one]</u><u>[]</u>")
    _ = long_text^


def test_conditions() raises:
    var src = "<p v-if=\"count > 5\">many</p>\n  <p v-else-if=\"count > 2\">some</p>\n<p v-else>few</p>!"
    assert_equal(render(src), "<p>some</p>!")
    assert_equal(render("<i v-if=\"false\">x</i><b v-else>y</b>"), "<b>y</b>")
    assert_equal(render("<i v-if=\"items.length\">has</i>"), "<i>has</i>")
    assert_equal(render("<i v-if=\"none\">n</i>|<i v-if=\"!none\">not</i>"), "|<i>not</i>")
    assert_equal(render("<template v-if=\"true\">a<b>b</b></template>"), "a<b>b</b>")
    assert_equal(render("<template><b>kept</b></template>"), "<template><b>kept</b></template>")


def test_loops() raises:
    assert_equal(render("<ul><li v-for=\"it in items\">{{ it.id }}:{{ it.name }}</li></ul>"), "<ul><li>1:Widget &lt;A&gt;</li><li>2:Gadget &amp; Co</li></ul>")
    assert_equal(render("<b v-for=\"(w, i) in words\">{{ i }}={{ w }}</b>"), "<b>0=ünï</b><b>1=b&#39;c</b>")
    assert_equal(render("<i v-for=\"n of 3\">{{ n }}</i>"), "<i>1</i><i>2</i><i>3</i>")
    assert_equal(render("<i v-for=\"n in 0\">{{ n }}</i>-"), "-")
    var nested = "<p v-for=\"it in items\"><template v-for=\"t in it.tags\">{{ it.id }}{{ t.name }};</template></p>"
    assert_equal(render(nested), "<p>1new;1eco;</p><p></p>")
    assert_equal(render("<template v-for=\"it in items\"><i v-if=\"it.active\">{{ it.name }}</i><i v-else>off</i></template>"), "<i>Widget &lt;A&gt;</i><i>off</i>")
    # The loop variable shadows a field of the same name; outside, the field.
    assert_equal(render("<i v-for=\"title in words\">{{ title }}</i>{{ title }}"), "<i>ünï</i><i>b&#39;c</i>T &amp; &lt;t&gt;")


def test_attributes() raises:
    assert_equal(render("<a class=\"x\" :href=\"'/items/' + count\" data-a='1'>go</a>"), "<a class=\"x\" href=\"/items/3\" data-a='1'>go</a>")
    assert_equal(render("<input :disabled=\"items[0].active\" :checked=\"items[1].active\" :value=\"title\">"), "<input disabled value=\"T &amp; &lt;t&gt;\">")
    assert_equal(render("<x-a v-bind:title=\"none\" :n=\"count * 2\"/>"), "<x-a n=\"6\"/>")
    assert_equal(render("<button @click=\"go()\" v-on:keyup=\"x\" type=\"button\">b</button>"), "<button type=\"button\">b</button>")


def test_raw_content() raises:
    assert_equal(render("<div v-html=\"html\"></div><div v-text=\"html\"></div>"), "<div><b>bold</b></div><div>&lt;b&gt;bold&lt;/b&gt;</div>")
    assert_equal(render("<div v-pre>{{ raw }} <div>{{ x }}</div></div>"), "<div>{{ raw }} <div>{{ x }}</div></div>")
    assert_equal(render("<script>if (a < b && c) { x = '{{ y }}' }</script>"), "<script>if (a < b && c) { x = '{{ y }}' }</script>")
    assert_equal(render("<!DOCTYPE html><!-- gone --><p>a</p>"), "<!DOCTYPE html><p>a</p>")


def test_expressions() raises:
    assert_equal(render("{{ 1 + 2 * 3 }} {{ (1 + 2) * 3 }} {{ 7 % 3 }} {{ -7 % 3 }} {{ 7 / 2 }} {{ 10 - 2 - 3 }}"), "7 9 1 -1 3.5 5")
    assert_equal(render("{{ 'a' + 1 + 2 }} {{ 1 + 2 + 'a' }} {{ title.length }} {{ words[0].length }}"), "a12 3a 7 3")
    assert_equal(render("{{ count == 3 }} {{ count === 3.0 }} {{ count != 3 }} {{ 'b' > 'a' }} {{ 2 <= 1 }}"), "true true false true false")
    assert_equal(render("{{ none || 'fallback' }} {{ count && 'yes' }} {{ items[1].active && 'no' }}"), "fallback yes false")
    assert_equal(render("{{ count > 2 ? 'big' : 'small' }} {{ !count }} {{ -count }}"), "big false -3")
    assert_equal(render("{{ items[5].name }}|{{ items[count - 2]['name'] }}"), "|Gadget &amp; Co")
    assert_equal(render("{{ \"q\\\"uote\" }}"), "q&quot;uote")
    assert_equal(render("{{ -9223372036854775807 - 1 }} {{ 9223372036854775807 }} {{ -1 }}"), "-9223372036854775808 9223372036854775807 -1")


def test_errors() raises:
    var e = refused("<p>\n  {{ items[0].nmae }}</p>")
    assert_true(e.startswith("test.html:2:"), e)
    assert_true("`nmae` isn't a field of Item (it has id, name, active, price, tags, note, best)" in e, e)
    assert_true("isn't closed" in refused("<div><p>x</p>"), refused("<div><p>x</p>"))
    assert_true("</span> where <div>" in refused("<div>x</span>"), refused("<div>x</span>"))
    assert_true("v-else-if and v-else follow" in refused("<p v-else>x</p>"))
    assert_true("separate elements" in refused("<p v-if=\"true\" v-for=\"w in words\">x</p>"))
    assert_true("leave it empty" in refused("<p v-html=\"html\">x</p>"))
    assert_true("isn't supported" in refused("<p v-show=\"true\">x</p>"))
    assert_true("has no fields" in refused("{{ title.size }}"), refused("{{ title.size }}"))
    assert_true("{{ isn't closed" in refused("a {{ title"))
    assert_true("unexpected" in refused("{{ count + * 2 }}"), refused("{{ count + * 2 }}"))
    assert_true("over a list or a count" in refused("<i v-for=\"x in title\"></i>"))
    assert_true("only lists are indexed" in refused("{{ count[0] }}"))
    assert_true("closes nothing" in refused("</p>"))
    assert_equal(refused("<p>{{ title }}</p>"), "accepted")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
