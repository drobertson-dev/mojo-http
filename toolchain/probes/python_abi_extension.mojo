"""Extension-import check for the repaired module definition and GIL policy."""

from std.os import abort
from std.python import PythonObject
from std.python.bindings import PythonModuleBuilder


struct Payload(Defaultable, Movable, Writable):
    var text: String

    def __init__(out self):
        self.text = "owned extension payload"

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def increment(arg: PythonObject) raises -> PythonObject:
    return PythonObject(Int(py=arg) + 1)


def read_value(self: Pointer[Payload, MutUnsafeAnyOrigin]) raises -> PythonObject:
    return PythonObject(41 if self[].text == "owned extension payload" else -1)


@export
def PyInit__mojo_python_abi_extension() abi("C") -> PythonObject:
    try:
        var builder = PythonModuleBuilder("_mojo_python_abi_extension")
        builder.def_function[increment]("increment")
        _ = builder.add_type[Payload]("Payload").def_init_defaultable[Payload]().def_method[read_value]("read_value")
        return builder.finalize()
    except error:
        abort(String("Python ABI extension initialization failed: ", error))
