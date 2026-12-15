# [BUG] `atof` reads one byte past a text that is only a sign, white space or one letter

**Status, 14 December 2026:** Still present in 1.3.0rc1 and the nightly 1.4.0.dev2026121417. Found under AddressSanitizer.

Suggested labels: `mojo`, `mojo-stdlib`.

### Bug description

### Actual behavior

```mojo
var bytes = List[UInt8](capacity=1)
bytes.append(UInt8(ord("-")))
var exact = StringSpan(unsafe_from_utf8=Span(bytes))
_ = atof(exact)  # raises, as it should; and reads bytes[1]
```

Built with `--sanitize address`:

```
ERROR: AddressSanitizer: heap-buffer-overflow
READ of size 1
    #0 _is_inf  std/collections/string/_parsing_numbers/parsing_floats.mojo:820
    #1 _atof    std/collections/string/_parsing_numbers/parsing_floats.mojo
    #2 atof     std/collections/string/string.mojo
0x... is located 0 bytes after 1-byte region
```

The same for `"+"`, `" "`, `"i"`, `"n"` and `"F"`. Without the sanitizer
the call raises as it should, so the over-read is the whole fault: one byte
past the end of the text's storage.

**The likely cause.** `_is_inf` looks at the first two bytes of what is
left of the text before it looks at its length.

This project's patch 0054 looks at the length first: `"in"` (what is left
of `"inf"` once the `f` is taken for a suffix) or `"infinity"`, and nothing
shorter is read.

### Expected behavior

Six lines `not a number`, and no sanitizer report.

### Steps to reproduce

```sh
pixi run mojo build --sanitize address -g1 docs/upstream-reports/repros/atof_short_text.mojo
./atof_short_text
```

### System information

Mojo 1.2.0, 1.3.0rc1 and the nightly 1.4.0.dev2026121417, Linux x86-64.
