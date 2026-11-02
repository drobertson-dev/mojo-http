# [BUG] Some Float64 values are written with too few digits, and read back as another double

Suggested labels: `mojo`, `stdlib`.

Unlike reports 01-05, this one is in the standard library, not the
compiler's async lowering.

### Bug description

### Actual behavior

`String(v)` (and `repr(v)`, and writing a `Float64` to a `Writer`) writes some
doubles from 1e16 to 1e20 with 16 significant digits where 17 are needed, so
the text reads back as a neighbouring double:

```
1.2945809220076821e+17 -> 1.294580922007682e+17 round-trips: False
4.6610286190088877e+17 -> 4.661028619008888e+17 round-trips: False
6.0258873422000644e+19 -> 6.025887342200064e+19 round-trips: False
92237203685477808 -> 9.22372036854778e+16 round-trips: False
```

About 1 in 75 random doubles in that range, none outside it, in 290,000
random doubles. From 1e12 to 1e16, some are written with another last digit
than the closest (both read back as the value): `1743746592103460.3` where
Python writes `1743746592103460.2`.

Found by differential fuzzing of a JSON encoder against Python's `json`
module: a response's number silently changed.

### Expected behavior

The shortest text that reads back as the same double, and of those the
closest to it, as Python's `repr`, JavaScript's `Number.toString` and
Ryu do. Parsing (`atof`) is correct for every value tried; only writing is
off.

### Steps to reproduce

```sh
pixi run mojo run docs/upstream-reports/repros/float_repr.mojo
```

### System information

Mojo 1.2.0, macOS 26 arm64 and Ubuntu 24.04 arm64.

### Workaround

mojo-http writes doubles from 1e12 to 1e22 from their exact value (the
significand times a power of 2, or of 5, in a `UInt128`), rounding to 1-17
digits until one reads back (`mojo_http/api/json.mojo`, `write_float`).
