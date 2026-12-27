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
