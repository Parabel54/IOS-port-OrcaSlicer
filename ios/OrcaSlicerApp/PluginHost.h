#pragma once
#include <stddef.h>
// The caller supplies the application's immutable OrcaPython directory and
// a private working file. No user-provided module path or source is accepted.
int orca_run_bundled_postprocess(const char *library, const char *file,
                                 const char *name, const char *host, const char *json,
                                 char *error, size_t capacity);

// Stream the export to a new working file owned by the caller.
int orca_stream_bundled_gcode_stamp(const char *library, const char *source, const char *target,
                                   const char *name, const char *host, const char *json,
                                   char *error, size_t capacity);

// Dispatch open, message or close to the bundled Dock Panel Demo. Requests include
// objects (name, volumes, instances) for the current plate. Message and close also
// require panel_id, and message carries a page message object. Responses report
// panel_id, visible, closed and messages. Open adds html, title, width, height and dock.
// Release a successful JSON response with orca_free_plugin_response. On failure the
// response is NULL and error receives the diagnostic.
char *orca_dispatch_bundled_dock_panel(const char *library, const char *request_json,
                                      char *error, size_t capacity);
void orca_free_plugin_response(char *response);

// The engine supplies a borrowed view during its posSlice hook. The module
// to execute is fixed in the reviewed bridge, never resolved from a project.
struct orca_layer_plugin;
int orca_run_bundled_inset(const char *library, double mm, const struct orca_layer_plugin *view,
                           char *error, size_t capacity);

struct orca_fuzzy_settings;
int orca_run_bundled_fuzzy(const char *library, const struct orca_fuzzy_settings *settings,
                           const struct orca_layer_plugin *view, char *error, size_t capacity);

struct orca_twistify_settings;
struct orca_twistify_view;
int orca_run_bundled_twistify(const char *library, const struct orca_twistify_settings *settings,
                              const struct orca_twistify_view *view, char *error, size_t capacity);
