# Templates

Render HTML from Mojo structs with a subset of Vue template syntax.
The template runs on the server and produces ordinary HTML.

Save this as `page.mojo` in the [starter project](GETTING-STARTED.md).
It renders a heading and escapes the ampersand in the title.

```mojo
from mojo_http.template import Template


@fieldwise_init
struct Page(Copyable):
    var title: String


def main() raises:
    var page = Template[Page].parse("<h1>{{ title }}</h1>", "page.html")
    print(page.render(Page("Docs & examples")))
```

```sh
pixi run mojo-patched build page.mojo
./page
```

```html
<h1>Docs &amp; examples</h1>
```

For a larger page, use `Template[Page].load("page.html")` at startup.
Set `Content-Type` to `text/html; charset=utf-8` and pass the result of
`render` to `res.text` in your handler. The [fortunes template](../bench/httparena/fortunes.html)
shows how to render a list of rows.

## Checked when loaded

`load` (a file) and `parse` (a string) read the template once:
- its syntax;
- every name in it, against the data's type.

The data's type is read by reflection, as the API layer's JSON is. A
misspelled field fails at startup with its place:

```
templates/fortunes.html:2:41: `mesage` isn't a field of Fortune (it has id, message)
```

A `Template` is read-only once loaded. Load it once and render it from
any worker.

Each render runs a short list of instructions over the data in place:
- static bytes copied;
- values written, escaped;
- branches and loops.

Nothing is cached between renders, and the data isn't copied.

## The data

The data is a struct. Its fields may be:
- `String`, `Int`, `Float64` and `Bool`;
- `TextRef` (`mojo_http.template`): text written as a `String` is, but held
  as an address and a length, for bytes that outlive the render (a database
  row's text in the result it came in, a constant), so the data needn't
  copy each one into a `String` first. Keep what it points into alive until
  the render returns: an address keeps nothing alive;
- `List`, `Optional` and [`Dict[String, T]`](API.md#dictionaries) of these types;
- other structs;
- the API layer's `Field`, `Enum`, `IntEnum`, `Map`, `Date`, `DateTime`
  and `UUID`.

An empty `Optional` is `null`. A dictionary renders as a whole JSON
object. For example, if `scores` contains the key `Ada` with the value
`42`, `{{ scores }}` displays `{"Ada":42}` in the browser. To look up
one score, read the key in Mojo and pass the value to the template.
Template indexing works on lists and named struct fields.

## Syntax

The syntax is a subset of Vue's, with the same meanings.

| Syntax | Meaning |
|---|---|
| `{{ expr }}` | The value, HTML-escaped |
| `v-if="expr"`, `v-else-if="expr"`, `v-else` | The element only when the condition holds. The branches are adjacent elements; white space between them is dropped |
| `v-for="item in expr"`, `v-for="(item, index) in expr"` | The element once per item of a list, or for `n in 5`, once for each of 1 to 5. `of` works as `in` |
| `<template v-if>`, `<template v-for>` | A group: the content renders, the `<template>` tag doesn't. A `<template>` with no directive is kept as written |
| `:name="expr"`, `v-bind:name="expr"` | An attribute from a value, escaped. `true` writes the name alone (`disabled`); `false` and `null` leave it out |
| `v-html="expr"` | The element's content is the value, unescaped. Use it only for markup you trust |
| `v-text="expr"` | The element's content is the value, escaped |
| `v-pre` | The element's content is copied as written, `{{ }}` included |
| `@click`, `v-on:*` | Dropped: events are the browser's |

**How values are written:**

| Value | Written as |
|---|---|
| Strings | As they are |
| Integers | In decimal |
| Floats | In their shortest exact form (`2.5`, `12.0`) |
| Booleans | `true` or `false` |
| `null` | Nothing |
| Lists, structs and string-keyed dictionaries | JSON |

`&`, `<`, `>`, `"` and `'` are escaped as entities in text and in bound
attributes.

**Other markup:**
- Comments are left out.
- `<!DOCTYPE>` and everything else is copied as written, with white space
  kept.
- `<script>` and `<style>` content is copied as written.
- Plain attributes are copied, with no interpolation inside them; bind
  with `:name` instead.
- Elements need their close tags, as Vue's compiler wants. Void elements
  (`<br>`, `<img>`, `<input>`...) and self-closing tags (`<x-a/>`) don't.

## Expressions

An expression may use:
- literals: `12`, `1.5`, `'text'` or `"text"`, `true`, `false`, `null`;
- names: a loop's variables, then the data's fields;
- member access, `a.b`, and indexing: `items[0]`, `item['name']`;
- `.length`, of lists and strings (in characters);
- `!` and unary `-`;
- `*`, `/` and `%`, then `+` and `-`. `+` joins strings when either side
  is one. `/` is always floating point, and `%` takes the dividend's sign,
  as in JavaScript;
- `<`, `<=`, `>` and `>=`, for numbers and for strings (by bytes);
- `==` and `!=` (or `===` and `!==`, the same): no conversions, except
  between integers and floats;
- `&&` and `||`, which return the deciding operand
  (`note || 'none'`), and `a ? b : c`.

**Truthiness:**
- `false`, `0`, `NaN`, `""` and `null` are false;
- everything else is true, empty lists included, as in JavaScript (test
  `items.length`).

**At load time:**
- An unknown field is refused.
- Member access on something that isn't a struct is refused.
- An integer index selects a list item. A literal field name such as
  `item['name']` selects the same struct field as `item.name`.
- `v-for` accepts a list or an integer count.

**At render time:**
- An index past the end, or a path through `null`, is `null`.

## Not supported

- Components, slots and `v-model`;
- `v-show`, and `:class` or `:style` objects;
- filters and function calls;
- mustaches inside attribute values.

A `v-` directive outside the table above is refused when the template
loads.

**Checked by:** `tests/template/test_template.mojo`, and HttpArena's
`fortunes` profile (`bench/httparena/fortunes.html`).
