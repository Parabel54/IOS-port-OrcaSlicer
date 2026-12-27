// Embed the app's prelinked CPython only on first use. The interpreter owns
// no application signals, environment-provided search paths or user site.
#include <Python.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "PluginHost.h"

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
