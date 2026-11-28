/* An extension module that doesn't declare it can run without the GIL (a
   single-phase module, with no Py_mod_gil slot): importing it on a
   free-threaded CPython turns the GIL on, with a RuntimeWarning naming it.
   scripts/asgi-check.sh builds it to check the ASGI bridge's GIL check
   (tests/asgi/gil_app.py imports it). */
#include <Python.h>

static struct PyModuleDef module = {PyModuleDef_HEAD_INIT, "gil_ext", NULL, -1, NULL};

PyMODINIT_FUNC PyInit_gil_ext(void) { return PyModule_Create(&module); }
