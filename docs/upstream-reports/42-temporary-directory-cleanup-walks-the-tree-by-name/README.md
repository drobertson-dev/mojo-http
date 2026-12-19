# [BUG] `TemporaryDirectory` cleanup walks the tree by name

<!-- status:begin -->
**Status, 19 December 2026.** Modular's release 1.3.0: present (by reading); its nightly 1.4.0.dev2026121809: present (by reading). On Modular's tracker: [#7778](https://github.com/modular/modular/issues/7778), closed. The closed issue is the case of a link inside the tree, which is fixed.

**Fix:** [0070-tempfile-trees-removed-by-descriptor-and-given-names-made-new.patch](0070-tempfile-trees-removed-by-descriptor-and-given-names-made-new.patch)
<!-- status:end -->

Suggested labels: `mojo`, `stdlib`.

From the security audit of this project ([where these came from](../README.md#where-these-came-from)).

### Bug description

### Actual behavior

The change of 1 December ("Temporary directory clean up when it contains
symlink") made cleanup work when the tree holds a link, which fixes one face
of this. The walk still goes by name: `listdir`, then
`join`, `islink`/`isfile` and `remove` on each whole path. So a directory
inside the tree that is swapped for a link while the walk is under way has the
files of the directory the link leads to removed in its place, with the
cleaning process's rights. In the audit's runs against 1.2.0's library code,
its race program deleted between 91 and about 3,000 files outside the tree
within a few seconds. `_rmtree("link/")` walks through the link, since
`islink` is false for a path ending in a slash. This one was checked by
reading `tempfile.mojo` on `main` (14 December), not run. The audit's suggestion
is to walk by descriptor (`openat` with `O_NOFOLLOW|O_DIRECTORY`, `fdopendir`,
`unlinkat`), as CPython's `shutil.rmtree` does.

This project's patch 0070 walks the tree by descriptor (`openat` with `O_NOFOLLOW|O_DIRECTORY`, `fdopendir`, `unlinkat`), as CPython's `shutil.rmtree` does.

### Expected behavior

The files of a directory outside the tree are never removed.

### System information

First seen on Mojo 1.2.0; the status lines above say where it shows now. Linux x86-64.
