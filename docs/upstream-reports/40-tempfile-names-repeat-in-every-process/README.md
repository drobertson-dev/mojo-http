# [BUG] `std.tempfile` names repeat in every process, and `gettempdir` probes through a link

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present; its nightly 1.4.0.dev2026122109: present. On Modular's tracker: [#6849](https://github.com/modular/modular/issues/6849), open. #6853, also open, is about the names too.

**Reproduction:** [tempfile_names.mojo](tempfile_names.mojo) · **Fix:** [0057-tempfile-new-private-files-under-names-from-the-system.patch](0057-tempfile-new-private-files-under-names-from-the-system.patch)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

From the security audit of this project ([where these came from](../README.md#where-these-came-from)).

### Bug description

### Actual behavior

The names come from the global random generator, whose seed is a constant, so
every process makes the same sequence (Modular's open issues #6849 and #6853):

```mojo
from std.sys import argv
from std.tempfile import NamedTemporaryFile


def main() raises:
    with NamedTemporaryFile(dir=String(argv()[1])) as f:
        print(f.name)
```

```
$ ./tempfile_names /some/dir; ./tempfile_names /some/dir
/some/dir/tmphu1xiw5e
/some/dir/tmphu1xiw5e
```

`gettempdir()` checks that a directory can be written by creating a probe
file under the next name of that sequence. It uses `exists()`, which follows
links, then `open` with `O_CREAT|O_TRUNC` and no `O_EXCL` or `O_NOFOLLOW`. It
runs on every call. So whoever can create entries in the temporary directory
can plant a link at the known name and make the program create a file
wherever its user may write:

```mojo
# std.tempfile.gettempdir(): what it does on the file system each time it is called.
from std.tempfile import gettempdir
from std.sys import argv

def main() raises:
    var n = Int(String(argv()[1]))
    for i in range(n):
        var d = gettempdir()
        print("call", i, "->", d.value() if d else String("none"))
```

```
$ mkdir -p tmpdir elsewhere
$ ln -s $PWD/elsewhere/made-through-the-link tmpdir/hu1xiw5e
$ TMPDIR=$PWD/tmpdir ./gettempdir_probe 1
call 0 -> .../tmpdir
$ ls elsewhere
made-through-the-link
```

This project's patch 0057 takes the names from the system's random source (`getentropy`) and makes every file new and private (`O_CREAT|O_EXCL`, mode 0600), which refuses a link whether or not it leads anywhere. It changes behaviour, so it is with the reports that are ours by design.

### Expected behavior

Two processes make different names, and a probe creates nothing through a link.

### Steps to reproduce

```sh
mojo build tempfile_names.mojo
mkdir -p /tmp/names && ./tempfile_names /tmp/names; ./tempfile_names /tmp/names
```

### System information

First seen on Mojo 1.2.0; the status lines above say where it shows now. Linux x86-64.
