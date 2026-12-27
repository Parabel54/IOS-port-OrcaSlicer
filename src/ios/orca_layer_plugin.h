#pragma once

#include <stddef.h>
#include <stdint.h>

// Synchronous, borrowed interface for the reviewed posSlice capability.
// Neither the host nor Python owns the PrintObject or retains a mesh pointer.
struct orca_layer_plugin {
    void *object;
    double mm_per_unit;
    int64_t (*invoke)(void *object, const char *operation, int64_t index, int64_t value,
                      const int64_t *handles, size_t count);
    // Ring zero is the contour. The return value counts x/y coordinates.
    int64_t (*read_ring)(void *object, int64_t surface, int64_t ring, int64_t *xy, size_t capacity);
};
