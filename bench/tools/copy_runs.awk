# Functions in which a struct is copied whole: a long unbroken run of plain moves between
# memory and registers in the compiler's assembly. The stock Mojo 1.2 compiler hands a
# concrete struct to a method that changes it (`mut self`, a `mut` argument) one field at
# a time and takes it back the same way, an inline array's elements each as a field; and a
# method that changes its struct and also writes through an address the compiler can't
# tell from the struct's has every field loaded before and stored back after
# (bench/README.md, "A struct copied whole").
#
#   mojo build --emit asm --target-triple x86_64-unknown-linux-gnu --target-cpu znver4 \
#       -I . bench/httparena/server.mojo -o /tmp/arena.s
#   awk -f bench/tools/copy_runs.awk /tmp/arena.s | sort -n -r | head -40
#
# Output: the longest run, the function's instructions, its name. MIN=n sets the shortest
# run reported (default 28). A run isn't proof: a constructor fills a struct the same way.
BEGIN { if (MIN == "") MIN = 28 }
/^"?[A-Za-z_][^ ]*.*:$/ && !/^\.L/ { name = $0; run = 0; best = 0; n = 0; on = 1; next }
on && /^\.Lfunc_end/ { if (best >= MIN) printf "%4d %5d  %s\n", best, n, substr(name, 1, 160); on = 0 }
on && /^\t[a-z]/ {
    n++
    if ($0 ~ /^\tmov(q|zbl|b|l)\t(-?[0-9]*\(%r[a-z0-9]+\), %[a-z0-9]+|%[a-z0-9]+, -?[0-9]*\(%r[a-z0-9]+\))$/) {
        run++
        if (run > best) best = run
    } else run = 0
}
