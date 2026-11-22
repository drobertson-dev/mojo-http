"""Exercise the same Python bindings binary against both CPython ABIs.

Run in a fresh process for each interpreter and GIL setting. This checks
storage and ownership, not concurrent access to shared Mojo values.
"""

from std.ffi import _Global
from std.os import abort
from std.python import Python, PythonObject
from std.python.bindings import PythonModuleBuilder
from std.testing import assert_equal, assert_true, assert_false, assert_raises


comptime DESTRUCTIONS = _Global[StorageType=Int, "PYTHON_ABI_DESTRUCTIONS", Int.__init__]


struct Payload(Defaultable, Movable, Writable):
    var text: String
    var value: Int

    def __init__(out self):
        self.text = "owned Mojo payload"
        self.value = 41

    def __deinit__(deinit self):
        try:
            DESTRUCTIONS.get_or_create_ptr()[] += 1
        except:
            abort("Could not access destruction counter")

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text, " ", self.value)

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


def increment(arg: PythonObject) raises -> PythonObject:
    return PythonObject(Int(py=arg) + 1)


def failure() raises -> PythonObject:
    raise Error("ABI probe exception")


def read_value(self: Pointer[Payload, MutUnsafeAnyOrigin]) raises -> PythonObject:
    return PythonObject(self[].value)


def exercise_owned_object() raises:
    var obj = PythonObject(alloc=Payload())
    var ptr = obj.downcast_value_ptr[Payload]()
    assert_equal(ptr[].text, "owned Mojo payload")
    assert_equal(ptr[].value, 41)
    ptr[].value = 73
    assert_equal(Int(py=obj.read_value()), 73)
    var alias = obj
    assert_equal(alias.downcast_value_ptr[Payload]()[].value, 73)
    assert_true("73" in String(Python.import_module("builtins").repr(alias)))


def exercise_python_object(module: PythonObject) raises:
    var obj = module.Payload()
    assert_equal(Int(py=obj.read_value()), 41)
    # Reinitialization destroys the old Mojo value before replacing it.
    _ = Python.import_module("builtins").getattr(obj, "__init__")()
    assert_equal(obj.downcast_value_ptr[Payload]()[].text, "owned Mojo payload")


def exercise_uninitialized(module: PythonObject) raises:
    var obj = module.Payload.__new__(module.Payload)
    assert_false(Bool(obj._try_downcast_value[Payload]()))
    assert_true("uninitialized" in String(Python.import_module("builtins").repr(obj)))


def main() raises:
    var sys = Python.import_module("sys")
    var builtins = Python.import_module("builtins")
    var sysconfig = Python.import_module("sysconfig")
    var free_threaded = Bool(sysconfig.get_config_var("Py_GIL_DISABLED"))
    var gil_before = True
    if Bool(builtins.hasattr(sys, "_is_gil_enabled")):
        gil_before = Bool(sys._is_gil_enabled())
    assert_equal(Python().cpython().object_header_size, Int(py=builtins.object.__basicsize__))

    var builder = PythonModuleBuilder("_mojo_python_abi")
    builder.def_function[increment]("increment")
    builder.def_function[failure]("failure")
    _ = builder.add_type[Payload]("Payload").def_init_defaultable[Payload]().def_method[read_value]("read_value")
    var module = builder.finalize()
    assert_equal(String(module.__name__), "_mojo_python_abi")
    assert_equal(Int(py=module.increment(41)), 42)
    with assert_raises(contains="ABI probe exception"):
        _ = module.failure()
    with assert_raises():
        _ = module.increment("invalid integer")

    # Builtin conversion/type predicates must use the loaded ABI as well.
    assert_equal(Int(py=PythonObject(123)), 123)
    assert_equal(Float64(py=PythonObject(1.5)), 1.5)
    assert_true(Bool(PythonObject(True)))
    assert_false(Bool(PythonObject(False)))
    assert_false(Bool(PythonObject(7)._try_downcast_value[Payload]()))

    var type_refs_before = Int(py=sys.getrefcount(module.Payload))
    var before = DESTRUCTIONS.get_or_create_ptr()[]
    for _ in range(2000):
        exercise_owned_object()
    assert_equal(DESTRUCTIONS.get_or_create_ptr()[] - before, 2000)
    if not free_threaded:
        assert_equal(Int(py=sys.getrefcount(module.Payload)), type_refs_before)
    exercise_python_object(module)
    assert_equal(DESTRUCTIONS.get_or_create_ptr()[] - before, 2002)
    exercise_uninitialized(module)
    assert_equal(DESTRUCTIONS.get_or_create_ptr()[] - before, 2002)

    # The embedding path must not silently change the current GIL setting.
    # Extension import retains CPython's default GIL-required declaration.
    if Bool(builtins.hasattr(sys, "_is_gil_enabled")):
        assert_equal(Bool(sys._is_gil_enabled()), gil_before)
    print("PASS Python ABI", "free_threaded", free_threaded,
          "gil_enabled", gil_before, "header", Python().cpython().object_header_size,
          "destructions", DESTRUCTIONS.get_or_create_ptr()[] - before)
