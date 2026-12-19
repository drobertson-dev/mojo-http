# [BUG] `NamedTemporaryFile(name=...)` opens the name through a link

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026121809: present. Not on Modular's tracker.

**Reproduction:** [named_temporary_file_link.mojo](named_temporary_file_link.mojo) · **Fix:** [0070-tempfile-trees-removed-by-descriptor-and-given-names-made-new.patch](0070-tempfile-trees-removed-by-descriptor-and-given-names-made-new.patch)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

From the security audit of this project ([where these came from](../README.md#where-these-came-from)).

### Bug description

### Actual behavior

A name the caller gives is opened as any file is: through a link at it, over
whatever is there, and with the mode the umask leaves.

```mojo
import std.os
from std.tempfile import NamedTemporaryFile, mkdtemp


def main() raises:
    var dir = mkdtemp()
    var target = String(dir, "/target")
    with open(target, "w") as f:
        f.write("as it was")
    var link = String(dir, "/link")
    std.os.symlink(target, link)
    # A name given to NamedTemporaryFile is opened as any file is: through the
    # link at it, and over what is there.
    with NamedTemporaryFile(name=link, delete=False) as t:
        t.write("written through name=")
    with open(target, "r") as f:
        print("the file the link points to now holds:", f.read())
```

```
the file the link points to now holds: written through name=
```

The audit also saw that, in 1.2.0, a second `close()` removes whatever has the
name by then.

This project's patch 0070 makes a given name new or refuses it (`O_CREAT|O_EXCL`, mode 0600). It changes behaviour, so it is with the reports that are ours by design.

### Expected behavior

A name that exists, a link included, is refused, and the new file is its owner's alone.

### Steps to reproduce

```sh
mojo build named_temporary_file_link.mojo
./named_temporary_file_link
```

### System information

First seen on Mojo 1.2.0; the status lines above say where it shows now. Linux x86-64.
