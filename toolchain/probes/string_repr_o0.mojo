"""Standalone non-Python reproducer for an unresolved O0 stdlib failure.

The previous accepted compiler and patch 24 both abort in CodepointSliceIter
at O0; O3 prints the quoted string. Keep this separate from Python ABI tests.
"""


def main():
    var value = String("owned Mojo payload")
    var output = String()
    value.write_repr_to(output)
    print(output)
