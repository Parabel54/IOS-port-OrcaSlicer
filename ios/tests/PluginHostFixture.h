#pragma once

#include "../OrcaSlicerApp/PluginHost.h"

// Run the reviewed Fuzzy Slices script on a fixture layer and verify the
// contour, hole and merge callbacks. Returns zero on success.
int orca_test_bundled_fuzzy(const char *library, char *error, size_t capacity);
