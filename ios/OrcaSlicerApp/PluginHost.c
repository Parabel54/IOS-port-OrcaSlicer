// Embed the app's prelinked CPython only on first use. The interpreter owns
// no application signals, environment-provided search paths or user site.
#include <Python.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "PluginHost.h"
#ifdef __APPLE__
#include <mach-o/dyld.h>
#include <limits.h>
#endif

static pthread_mutex_t plugin_lock = PTHREAD_MUTEX_INITIALIZER;
static int owns_python;

static int init_runtime(const char *library, char *error, size_t capacity)
{
    if (owns_python) return 1;
    if (Py_IsInitialized()) {
        snprintf(error, capacity, "A different Python interpreter is already active");
        return 0;
    }
    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.site_import = 0;
    config.write_bytecode = 0;
    config.install_signal_handlers = 0;
    config.configure_c_stdio = 0;
    config.module_search_paths_set = 1;
    PyStatus status = PyConfig_SetBytesString(&config, &config.home, library);
#ifdef __APPLE__
    // CPython's AppleFrameworkLoader resolves .fwork paths relative to the
    // executable. Keep that base at the app bundle, never the Python home.
    char executable[PATH_MAX];
    uint32_t size = (uint32_t)sizeof(executable);
    if (!PyStatus_Exception(status)) {
        if (_NSGetExecutablePath(executable, &size) != 0)
            status = PyStatus_Error("Cannot find the application executable");
        else
            status = PyConfig_SetBytesString(&config, &config.executable, executable);
    }
#endif
    if (!PyStatus_Exception(status))
        status = PyWideStringList_Append(&config.module_search_paths, config.home);
    if (!PyStatus_Exception(status))
        status = Py_InitializeFromConfig(&config);
    if (PyStatus_Exception(status))
        snprintf(error, capacity, "%s", status.err_msg ? status.err_msg : "Cannot start bundled Python");
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) return 0;
    owns_python = 1;
    PyEval_SaveThread();
    return 1;
}

static int lock_runtime(const char *library, char *error, size_t capacity)
{
    error[0] = '\0';
    pthread_mutex_lock(&plugin_lock);
    if (init_runtime(library, error, capacity)) return 1;
    pthread_mutex_unlock(&plugin_lock);
    return 0;
}

static void report_python_error(char *error, size_t capacity)
{
    PyObject *exc = PyErr_GetRaisedException();
    PyObject *text = exc ? PyObject_Str(exc) : NULL;
    const char *detail = text ? PyUnicode_AsUTF8(text) : NULL;
    snprintf(error, capacity, "%s", detail ? detail : "Bundled plugin failed");
    Py_XDECREF(text);
    Py_XDECREF(exc);
    PyErr_Clear();
}

static int dispatch(const char *library, const char *file, const char *target,
                    const char *name, const char *host, const char *json,
                    char *error, size_t capacity)
{
    if (!library || !file || !name || !host || !json || !error || !capacity) return -1;
    if (!lock_runtime(library, error, capacity)) return -1;
    PyGILState_STATE state = PyGILState_Ensure();
    PyObject *module = PyImport_ImportModule("orca");
    PyObject *result = module ? PyObject_CallMethod(module, "dispatch", "ssssz", file, name, host, json, target) : NULL;
    const int ok = result == Py_True;
    if (!ok) report_python_error(error, capacity);
    Py_XDECREF(result);
    Py_XDECREF(module);
    PyGILState_Release(state);
    pthread_mutex_unlock(&plugin_lock);
    return ok ? 0 : -1;
}

int orca_run_bundled_postprocess(const char *library, const char *file,
                                const char *name, const char *host, const char *json,
                                char *error, size_t capacity)
{
    return dispatch(library, file, NULL, name, host, json, error, capacity);
}

int orca_stream_bundled_gcode_stamp(const char *library, const char *source, const char *target,
                                   const char *name, const char *host, const char *json,
                                   char *error, size_t capacity)
{
    if (!target) return -1;
    return dispatch(library, source, target, name, host, json, error, capacity);
}

char *orca_dispatch_bundled_dock_panel(const char *library, const char *request_json,
                                      char *error, size_t capacity)
{
    if (!library || !request_json || !error || !capacity) return NULL;
    if (!lock_runtime(library, error, capacity)) return NULL;
    PyGILState_STATE state = PyGILState_Ensure();
    PyObject *module = PyImport_ImportModule("orca");
    PyObject *result = module ? PyObject_CallMethod(module, "dispatch_dock_panel", "s", request_json) : NULL;
    Py_ssize_t length;
    const char *json = result ? PyUnicode_AsUTF8AndSize(result, &length) : NULL;
    char *response = NULL;
    if (json) {
        response = malloc((size_t)length + 1);
        if (response) memcpy(response, json, (size_t)length + 1);
        else PyErr_NoMemory();
    }
    if (!response) report_python_error(error, capacity);
    Py_XDECREF(result);
    Py_XDECREF(module);
    PyGILState_Release(state);
    pthread_mutex_unlock(&plugin_lock);
    return response;
}

void orca_free_plugin_response(char *response)
{
    free(response);
}

#include "../../src/ios/orca_layer_plugin.h"
#include "../../src/ios/orca_slice_c_api.h"
#include <math.h>

static PyObject *layer_operation(PyObject *capsule, PyObject *args)
{
    struct orca_layer_plugin *view = PyCapsule_GetPointer(capsule, "orca.layer");
    if (!view) return NULL;
    const char *operation;
    long long index = 0, value = 0;
    PyObject *items = NULL;
    if (!PyArg_ParseTuple(args, "s|LLO!", &operation, &index, &value, &PyList_Type, &items))
        return NULL;
    const Py_ssize_t count = items ? PyList_GET_SIZE(items) : 0;
    if ((size_t)count > SIZE_MAX / sizeof(int64_t)) return PyErr_NoMemory();
    int64_t *handles = count ? PyMem_Malloc((size_t)count * sizeof(int64_t)) : NULL;
    if (count && !handles) return PyErr_NoMemory();
    for (Py_ssize_t i = 0; i < count; ++i) {
        handles[i] = PyLong_AsLongLong(PyList_GET_ITEM(items, i));
        if (PyErr_Occurred()) {
            PyMem_Free(handles);
            return NULL;
        }
    }
    int64_t result = view->invoke(view->object, operation, index, value, handles, (size_t)count);
    PyMem_Free(handles);
    if (result < 0) {
        PyErr_Format(PyExc_RuntimeError, "Layer operation failed: %s", operation);
        return NULL;
    }
    return PyLong_FromLongLong(result);
}

int orca_run_bundled_inset(const char *library, double mm, const struct orca_layer_plugin *view,
                           char *error, size_t capacity)
{
    static PyMethodDef method = {"_layer_operation", layer_operation, METH_VARARGS, NULL};
    if (!error || !capacity) return -1;
    if (!library || !view || !view->invoke || !isfinite(mm) || mm < 0.01 || mm > 10.0 ||
        !isfinite(view->mm_per_unit) || view->mm_per_unit <= 0.0) {
        snprintf(error, capacity, "Invalid layer plugin settings");
        return -1;
    }
    if (!lock_runtime(library, error, capacity)) return -1;
    PyGILState_STATE state = PyGILState_Ensure();
    PyObject *module = PyImport_ImportModule("orca");
    PyObject *capsule = module ? PyCapsule_New((void *)view, "orca.layer", NULL) : NULL;
    PyObject *call = capsule ? PyCFunction_New(&method, capsule) : NULL;
    PyObject *result = call ? PyObject_CallMethod(module, "dispatch_inset", "Odd", call, view->mm_per_unit, mm) : NULL;
    const int ok = result == Py_True;
    if (!ok) report_python_error(error, capacity);
    // Tracebacks or reference cycles must not extend the borrowed view's life.
    if (capsule) PyCapsule_SetName(capsule, "orca.expired");
    Py_XDECREF(result);
    Py_XDECREF(call);
    Py_XDECREF(capsule);
    Py_XDECREF(module);
    PyGILState_Release(state);
    pthread_mutex_unlock(&plugin_lock);
    return ok ? 0 : -1;
}

static PyObject *read_ring(PyObject *capsule, PyObject *args)
{
    struct orca_layer_plugin *view = PyCapsule_GetPointer(capsule, "orca.layer");
    long long surface, ring;
    if (!view || !PyArg_ParseTuple(args, "LL", &surface, &ring))
        return NULL;
    const int64_t count = view->read_ring(view->object, surface, ring, NULL, 0);
    if (count < 0 || count % 2 || count > 524288) {
        PyErr_SetString(PyExc_RuntimeError, "Cannot read the selected slice ring");
        return NULL;
    }
    int64_t *xy = count ? PyMem_Malloc((size_t)count * sizeof(int64_t)) : NULL;
    if (count && !xy) return PyErr_NoMemory();
    if (count && view->read_ring(view->object, surface, ring, xy, (size_t)count) != count) {
        PyMem_Free(xy);
        PyErr_SetString(PyExc_RuntimeError, "Slice ring changed while reading");
        return NULL;
    }
    PyObject *points = PyList_New((Py_ssize_t)count / 2);
    if (points) {
        for (int64_t i = 0; i < count; i += 2) {
            PyObject *point = Py_BuildValue("(LL)", (long long)xy[i], (long long)xy[i + 1]);
            if (!point) {
                Py_CLEAR(points);
                break;
            }
            PyList_SET_ITEM(points, (Py_ssize_t)i / 2, point);
        }
    }
    PyMem_Free(xy);
    return points;
}

int orca_run_bundled_fuzzy(const char *library, const orca_fuzzy_settings_t *settings,
                           const struct orca_layer_plugin *view, char *error, size_t capacity)
{
    static PyMethodDef operate = {"_layer_operation", layer_operation, METH_VARARGS, NULL};
    static PyMethodDef read_points = {"_read_ring", read_ring, METH_VARARGS, NULL};
    if (!error || !capacity) return -1;
    if (!library || !settings || !view || !view->invoke || !view->read_ring ||
        !isfinite(view->mm_per_unit) || view->mm_per_unit <= 0.0 ||
        !(settings->thickness_mm >= 0.01 && settings->thickness_mm <= 1.0) ||
        !(settings->point_distance_mm >= 0.1 && settings->point_distance_mm <= 10.0) ||
        (settings->fuzz_holes != 0 && settings->fuzz_holes != 1) ||
        (settings->skip_first_layer != 0 && settings->skip_first_layer != 1)) {
        snprintf(error, capacity, "Invalid Fuzzy Slices settings");
        return -1;
    }
    if (!lock_runtime(library, error, capacity)) return -1;
    PyGILState_STATE state = PyGILState_Ensure();
    PyObject *module = PyImport_ImportModule("orca");
    PyObject *capsule = module ? PyCapsule_New((void *)view, "orca.layer", NULL) : NULL;
    PyObject *call = capsule ? PyCFunction_New(&operate, capsule) : NULL;
    PyObject *read = call ? PyCFunction_New(&read_points, capsule) : NULL;
    PyObject *result = read ? PyObject_CallMethod(module, "dispatch_fuzzy", "OOdddii", call, read, view->mm_per_unit,
        settings->thickness_mm, settings->point_distance_mm, settings->fuzz_holes, settings->skip_first_layer) : NULL;
    const int ok = result == Py_True;
    if (!ok) report_python_error(error, capacity);
    if (capsule) PyCapsule_SetName(capsule, "orca.expired");
    Py_XDECREF(result);
    Py_XDECREF(read);
    Py_XDECREF(call);
    Py_XDECREF(capsule);
    Py_XDECREF(module);
    PyGILState_Release(state);
    pthread_mutex_unlock(&plugin_lock);
    return ok ? 0 : -1;
}

static PyObject *twistify_z(PyObject *capsule, PyObject *args)
{
    const struct orca_twistify_view *view = PyCapsule_GetPointer(capsule, "orca.twistify");
    long long index;
    if (!view || !PyArg_ParseTuple(args, "L", &index)) return NULL;
    const double z = view->layer_z(view->layer->object, index);
    if (isfinite(z)) return PyFloat_FromDouble(z);
    PyErr_SetString(PyExc_RuntimeError, "Cannot read the Twistify layer height");
    return NULL;
}

static PyObject *twistify_transform(PyObject *capsule, PyObject *args)
{
    const struct orca_twistify_view *view = PyCapsule_GetPointer(capsule, "orca.twistify");
    long long surface;
    PyObject *operations;
    if (!view || !PyArg_ParseTuple(args, "LO!", &surface, &PyList_Type, &operations)) return NULL;
    const Py_ssize_t count = PyList_GET_SIZE(operations);
    if (count <= 0 || count > ORCA_TWISTIFY_MAX_OPERATIONS) {
        PyErr_SetString(PyExc_ValueError, "Invalid Twistify operation count");
        return NULL;
    }
    struct orca_twistify_operation ops[ORCA_TWISTIFY_MAX_OPERATIONS];
    for (Py_ssize_t i = 0; i < count; ++i) {
        int step;
        long long cx, cy;
        double x, y;
        if (!PyArg_ParseTuple(PyList_GET_ITEM(operations, i), "iddLL", &step, &x, &y, &cx, &cy)) return NULL;
        if (step < ORCA_TWISTIFY_ROTATE || step > ORCA_TWISTIFY_SCALE || !isfinite(x) || !isfinite(y)) {
            PyErr_SetString(PyExc_ValueError, "Invalid Twistify geometry operation");
            return NULL;
        }
        ops[i] = (struct orca_twistify_operation){step, x, y, cx, cy};
    }
    if (view->transform(view->layer->object, surface, ops, (size_t)count) == 0) Py_RETURN_NONE;
    PyErr_SetString(PyExc_RuntimeError, "Twistify could not transform the selected surface");
    return NULL;
}

int orca_run_bundled_twistify(const char *library, const orca_twistify_settings_t *settings,
                              const struct orca_twistify_view *view, char *error, size_t capacity)
{
    static PyMethodDef operate = {"_layer_operation", layer_operation, METH_VARARGS, NULL};
    static PyMethodDef z_method = {"_twistify_z", twistify_z, METH_VARARGS, NULL};
    static PyMethodDef transform_method = {"_twistify_transform", twistify_transform, METH_VARARGS, NULL};
    if (!error || !capacity) return -1;
    if (!library || !orca_twistify_settings_valid(settings) || !view || !view->layer || !view->layer_z ||
        !view->transform || !view->layer->invoke || !isfinite(view->layer->mm_per_unit) || view->layer->mm_per_unit <= 0.0) {
        snprintf(error, capacity, "Invalid Twistify settings or layer view");
        return -1;
    }
    if (!lock_runtime(library, error, capacity)) return -1;
    PyGILState_STATE state = PyGILState_Ensure();
    PyObject *module = PyImport_ImportModule("orca");
    PyObject *layer = module ? PyCapsule_New((void *)view->layer, "orca.layer", NULL) : NULL;
    PyObject *capsule = layer ? PyCapsule_New((void *)view, "orca.twistify", NULL) : NULL;
    PyObject *call = capsule ? PyCFunction_New(&operate, layer) : NULL;
    PyObject *z = call ? PyCFunction_New(&z_method, capsule) : NULL;
    PyObject *transform = z ? PyCFunction_New(&transform_method, capsule) : NULL;
    PyObject *result = transform ? PyObject_CallMethod(module, "dispatch_twistify", "OOO(LLLL)dddddd",
        call, z, transform, (long long)view->bounds[0], (long long)view->bounds[1],
        (long long)view->bounds[2], (long long)view->bounds[3], view->layer->mm_per_unit,
        settings->twist_deg_per_mm, settings->taper_per_mm, settings->wobble_ampl_mm,
        settings->wobble_period_mm, settings->min_scale) : NULL;
    const int ok = result == Py_True;
    if (!ok) report_python_error(error, capacity);
    if (layer) PyCapsule_SetName(layer, "orca.expired");
    if (capsule) PyCapsule_SetName(capsule, "orca.expired");
    Py_XDECREF(result);
    Py_XDECREF(transform);
    Py_XDECREF(z);
    Py_XDECREF(call);
    Py_XDECREF(capsule);
    Py_XDECREF(layer);
    Py_XDECREF(module);
    PyGILState_Release(state);
    pthread_mutex_unlock(&plugin_lock);
    return ok ? 0 : -1;
}
