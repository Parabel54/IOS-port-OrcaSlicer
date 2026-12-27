#pragma once

#include <stddef.h>
#include <stdint.h>
#include "orca_slice_c_api.h"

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

enum orca_twistify_step {
    ORCA_TWISTIFY_ROTATE, ORCA_TWISTIFY_TRANSLATE, ORCA_TWISTIFY_SCALE
};

struct orca_twistify_operation {
    enum orca_twistify_step step;
    double x, y;
    int64_t center_x, center_y;
};

enum { ORCA_TWISTIFY_MAX_OPERATIONS = 5 };

struct orca_twistify_view {
    const struct orca_layer_plugin *layer;
    int64_t bounds[4]; // Desktop's scaled min X, min Y, max X and max Y.
    double (*layer_z)(void *object, int64_t layer);
    int (*transform)(void *object, int64_t surface, const struct orca_twistify_operation *ops, size_t count);
};

static inline int orca_twistify_settings_valid(const orca_twistify_settings_t *s)
{
    return s && s->twist_deg_per_mm >= -20.0 && s->twist_deg_per_mm <= 20.0 &&
        s->taper_per_mm >= -0.05 && s->taper_per_mm <= 0.05 &&
        s->wobble_ampl_mm >= 0.0 && s->wobble_ampl_mm <= 10.0 &&
        s->wobble_period_mm >= 1.0 && s->wobble_period_mm <= 120.0 &&
        s->min_scale >= 0.01 && s->min_scale <= 1.0;
}
