"""OS predicates are independent of String operations during precompilation."""
from std.ffi import c_char
from std.sys import CompilationTarget
from std.testing import assert_equal, assert_false, assert_true
from target_os_package import size


comptime Linux = CompilationTarget[
    _mlir_value=__mlir_attr.`#kgen.target<triple = "aarch64-unknown-linux-gnu", arch = "generic", features = ""> : !kgen.target`
]
comptime Darwin = CompilationTarget[
    _mlir_value=__mlir_attr.`#kgen.target<triple = "aarch64-apple-darwin", arch = "generic", features = ""> : !kgen.target`
]
comptime MacOS = CompilationTarget[
    _mlir_value=__mlir_attr.`#kgen.target<triple = "aarch64-apple-macosx", arch = "generic", features = ""> : !kgen.target`
]
comptime Windows = CompilationTarget[
    _mlir_value=__mlir_attr.`#kgen.target<triple = "x86_64-pc-windows-msvc", arch = "generic", features = ""> : !kgen.target`
]
comptime GPU = CompilationTarget[
    _mlir_value=__mlir_attr.`#kgen.target<triple = "nvptx64-nvidia-cuda", arch = "sm_80", features = ""> : !kgen.target`
]


def main() raises:
    assert_true(Linux.is_linux())
    assert_false(Linux.is_macos())
    assert_true(Darwin.is_macos())
    assert_false(Darwin.is_linux())
    assert_true(MacOS.is_macos())
    assert_false(MacOS.is_linux())
    assert_false(Windows.is_linux())
    assert_false(Windows.is_macos())
    assert_false(GPU.is_linux())
    assert_false(GPU.is_macos())
    assert_false(CompilationTarget._unknown.is_linux())
    assert_false(CompilationTarget._unknown.is_macos())
    comptime if CompilationTarget.is_linux() and CompilationTarget.is_arm():
        assert_equal(c_char.dtype, DType.uint8)
    else:
        assert_equal(c_char.dtype, DType.int8)
    var text = String("a\x00b")
    assert_equal(size(text.as_bytes()), 3)
    var empty = String("")
    assert_equal(size(empty.as_bytes()), 0)
    print("PASS target OS predicates, C char ABI and precompiled span package")
