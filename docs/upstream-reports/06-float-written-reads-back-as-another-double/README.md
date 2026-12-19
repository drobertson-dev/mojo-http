# [BUG] Some Float64 values are written with too few digits, and read back as another double

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: fixed; its nightly 1.4.0.dev2026121809: fixed. Not on Modular's tracker.

**Reproduction:** [float_repr.mojo](float_repr.mojo)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

Unlike reports 01-05, this one is in the standard library, not the
compiler's async lowering.

### Bug description

### Actual behavior

`String(v)` (and `repr(v)`, and writing a `Float64` to a `Writer`) goes
wrong for two kinds of double.

**A neighbour's digits (another double).** Some are written with too few
digits, and the text reads back as a neighbouring double:

```
1.2945809220076821e+17 -> 1.294580922007682e+17 round-trips: False
9.223720368547781e+16 -> 9.22372036854778e+16 round-trips: False
1.0020000000000001e+22 -> 1.002e+22 round-trips: False
1.8889465931530242e+22 -> 1.888946593153024e+22 round-trips: False
```

These are doubles beside a midpoint (halfway to the next double) that is a
short decimal. The text written is the midpoint's, but the midpoint reads
back as the other double, since its significand is even. They occur from
about 1e15 to 1e39. About 1 in 75 random doubles from 1e16 to 1e20 is
affected; past 1e20 random sampling rarely finds them, but 16,766 of
594,000 doubles chosen beside such midpoints were.

**A tie's odd digit (the same double).** Some doubles are exactly halfway
between the two closest 17-digit decimals, and both read back. Python,
Ryu and JavaScript take the even last digit here; Mojo takes the odd one:

```
2.9802322387695312e-08 -> 2.9802322387695313e-08 (2^-25)
239905980008.20312 -> 239905980008.20313
1743746592103460.2 -> 1743746592103460.3
```

These occur from about 3e-8 to 1e16.

**The likely cause.** Both are in `_to_decimal`
(`std/builtin/_format_float.mojo`), in the branches that run when an
interval endpoint or the value is exactly a decimal at the scale it
checks:
- interval endpoints are treated the same for every significand, but
  round-to-nearest-even includes them only for an even one;
- an exact tie keeps the candidate it has, not the even one.

The toolchain's patch 0026 corrects those branches. With it, the
standard library writes all of the 2.5 million doubles of the workaround's
check (below) as Python does.

Found by differential fuzzing of a JSON encoder against Python's `json`
module: a response's number silently changed.

### Expected behavior

The shortest text that reads back as the same double, and of those the
closest to it, as Python's `repr`, JavaScript's `Number.toString` and
Ryu do. Parsing (`atof`) is correct for every value tried; only writing is
off.

### Steps to reproduce

```sh
mojo run float_repr.mojo
```

### System information

Mojo 1.2.0, macOS 26 arm64 and Ubuntu 24.04 arm64.

### Workaround

mojo-http checks, with a few integer operations, whether the value or
either midpoint beside it is a decimal of at most 19 digits. Those doubles
are written from exact integers in a `UInt128`: the fewest digits that read
back, and of the two decimals beside the value the closer, the even one on
a tie (`mojo_http/api/json.mojo`, `write_float`). The rest go through
`String(v)`. On 2.5 million doubles, random and chosen, the output matches
Python's `repr`.
