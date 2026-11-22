# Mojo 1.2 compiler and standard-library patches

Apply the files listed in `series`, in order, to upstream commit
`527d069ee11a41ac5320af1f9402db0a66b2b868`. Setup verifies patch bytes and
reconstructed sources against [toolchain.lock.json](../../toolchain.lock.json).

The shared patches cover async lowering and frame ownership, owned and
raising awaits, storage lifetimes, indirect async calls, stack safety, the
free-threaded Python ABI, float formatting, associated fields and destruction
of process-global values. Computed global names are normalized to static
bytes, avoiding a leaked materialization on every lookup.
Target-OS predicates use string-literal comparisons, avoiding a recursive
declaration cycle through C char, String operations and diagnostic printing
when precompiling a generic byte-span function.
The remaining patches cover contextual conditional expressions,
byte ordering for typed memory comparisons, masked SIMD alignment, the exit
behaviour, exit path, exit tests and early exits of loops raised to counted
for-loops, stack slots in loops that leave early, the removal of loops that
may never end, what SCCP concludes where control leaves (regions that may
not run, returns and raises, for-loops that make no pass), the for-loop's
test at its start and its yield, and the `lit.try` a raise names.
Linux then applies the driver repair from `../linux/series`.

The [toolchain guide](../../README.md) describes builds and checks, and [the notes](../../NOTES.md) each patch.
Filenames retain their original numbers; superseded historical patch series
are not part of this recipe.
