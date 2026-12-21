# [BUG] `os.listdir` reads past the end of readdir's buffer

<!-- status:begin -->
**Status, 21 December 2026.** Modular's release 1.3.0: present (by reading); its nightly 1.4.0.dev2026122109: present (by reading). Not on Modular's tracker.

**Reproduction:** [listdir_overread.mojo](listdir_overread.mojo) · **Fix:** [0055-listdir-reads-a-name-within-its-record.patch](0055-listdir-reads-a-name-within-its-record.patch)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

Like report 06, this one is in the standard library.

### Bug description

### Actual behavior

Built with AddressSanitizer, listing a directory of a few hundred entries
on macOS reports a heap-buffer-overflow:

```
ERROR: AddressSanitizer: heap-buffer-overflow
READ of size 16 ... 4 bytes after 8192-byte region
    #0 in __init__ array.mojo:639
    #1 in unsafe_take_pointee pointer.mojo:2470
    #2 in _list_macos os.mojo:179
    #3 in list os.mojo:133
    #4 in listdir os.mojo:232
allocated by thread T0 here:
    #2 in _readdir_unlocked (libsystem_c)
```

**The likely cause.** `_DirHandle._list_macos` takes each entry as
`ep.unsafe_value().unsafe_take_pointee().name`. That copies a whole
`_dirent_macos`, whose `name` is an `Array[c_char, 1024]` (1048 bytes in
all), out of the record `readdir` returned. A record is only `d_reclen`
bytes, though, and readdir packs them into its own buffer (8 KiB on macOS).
So once a directory has enough entries to fill that buffer, copying a
record near its end reads past it. `_list_linux` has the same shape with
`Array[c_char, 256]`, though glibc's larger buffer may make the over-read
rarer there.

Without AddressSanitizer the over-read goes unnoticed: the bytes past the
name are discarded. It could fault if the buffer ended at an unmapped page.

Found when mojo-http's AddressSanitizer lane failed in a test that counts
the files in the temporary directory.

### Expected behavior

Each name read within its record: `d_namlen` bytes on macOS, or up to the
NUL within `d_reclen` on Linux, with nothing copied past the record.

### Steps to reproduce

```sh
mojo build -g1 --sanitize address listdir_overread.mojo -o listdir_overread
./listdir_overread
```

On macOS, AddressSanitizer needs an upstream (non-Apple) compiler-rt, linked
explicitly; scripts/sanitize.sh in mojo-http shows how. Without ASAN, the
program prints "300 entries".

### System information

Mojo 1.2.0, macOS 27 arm64.

### Workaround

This project's toolchain repairs `os.listdir` (patch 0055): each name is
read where it lies, within its own record. Until then mojo-http listed
directories with its own `opendir`/`readdir`/`closedir` calls.
