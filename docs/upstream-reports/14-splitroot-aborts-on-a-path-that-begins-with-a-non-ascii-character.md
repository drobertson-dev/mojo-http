# [BUG] `os.path.splitroot` ends the process on a path that begins with a non-ASCII character

**Status, 14 December 2026:** Still present in 1.3.0rc1 and the nightly 1.4.0.dev2026121417.

Suggested labels: `mojo`, `stdlib`.

### Bug description

### Actual behavior

```mojo
from std.os.path import splitroot

var drive, root, tail = splitroot("éa/b")
```

```
At: Mojo/stdlib/std/collections/string/string_span.mojo:404:41: Assert Error:
String span ends on, 1 which is not a codepoint boundary.
```

The same for an absolute path, `splitroot("/éa/b")` ("ends on, 2").

**The cause.** `splitroot` (`std/os/path/path.mojo`) tests for leading
separators with `p[byte=:1]`, `p[byte=1:2]` and `p[byte=2:3]`. A byte
slice must end between characters, and byte 1 (or 2) is inside the first
character when that character is longer than one byte.

This project's patch 0064 compares those bytes as bytes
(`p.as_bytes()[0]`).

### Expected behavior

`("", "", "éa/b")` and `("", "/", "éa/b")`, as for ASCII paths.

### Steps to reproduce

```sh
pixi run mojo run docs/upstream-reports/repros/splitroot_non_ascii.mojo
```

### System information

Mojo 1.2.0 and the nightlies 1.3.0.dev2026113005 and 1.3.0.dev2026120405, Linux
x86-64.
