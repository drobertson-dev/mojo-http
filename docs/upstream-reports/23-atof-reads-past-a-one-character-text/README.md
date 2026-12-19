# [BUG] `atof` reads one byte past a text that is only a sign, white space or one letter

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: present. On Modular's tracker: [#8056](https://github.com/modular/modular/issues/8056), open. Modular opened the issue on 16 December.

**Reproduction:** [atof_short_text.mojo](atof_short_text.mojo) · **Fix:** [0054-atof-reads-a-text-no-shorter-than-inf.patch](0054-atof-reads-a-text-no-shorter-than-inf.patch)
<!-- status:end -->

Suggested labels: `mojo`, `mojo-stdlib`.

### Bug description

### Actual behavior

```mojo
var bytes = List[UInt8](../capacity=1)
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
mojo build --sanitize address -g1 atof_short_text.mojo
./atof_short_text
```

### System information

Mojo 1.2.0, 1.3.0 and the nightly 1.4.0.dev2026121417, Linux x86-64.
