#include "PluginHostFixture.h"
#include "../../src/ios/orca_layer_plugin.h"
#include "../../src/ios/orca_slice_c_api.h"
#include <stdio.h>
#include <string.h>

struct fixture_layer {
    int layer;
    int contours;
    int holes;
    int merges;
    int contour_jittered;
    int hole_jittered;
    int cancelled;
};

// The square fixtures have axis-aligned edges. Resampling alone leaves
// every vertex on one of those lines. Require an offset within the
// configured 0.3 mm thickness at the fixture's 0.001 mm coordinate scale.
static int has_jitter(const int64_t *xy, size_t count, int64_t low, int64_t high)
{
    int jittered = 0;
    for (size_t i = 0; i < count; i += 2) {
        const int64_t x = xy[i], y = xy[i + 1];
        if (x < low - 300 || x > high + 300 || y < low - 300 || y > high + 300)
            return 0;
        if (x != low && x != high && y != low && y != high)
            jittered = 1;
    }
    return jittered;
}

static int64_t operate(void *data, const char *op, int64_t index, int64_t value,
                       const int64_t *points, size_t count)
{
    (void)value;
    struct fixture_layer *state = data;
    if (!strcmp(op, "layers")) return 2;
    if (!strcmp(op, "cancelled")) return state->cancelled;
    if (!strcmp(op, "layer")) {
        state->layer = (int)index;
        return 1;
    }
    if (!strcmp(op, "region")) return 1;
    if (!strcmp(op, "hole_count")) return 1;
    if (state->layer != 1) return -1;
    if (!strcmp(op, "contour") && points && count > 8 && count % 2 == 0) {
        ++state->contours;
        state->contour_jittered = has_jitter(points, count, 0, 10000);
        return 0;
    }
    if (!strcmp(op, "holes") && points && count > 10 && count % 2 == 0 &&
        points[0] == 1 && points[1] == (int64_t)(count - 2)) {
        ++state->holes;
        state->hole_jittered = has_jitter(points + 2, count - 2, 2000, 6000);
        return 0;
    }
    if (!strcmp(op, "merge")) {
        ++state->merges;
        return 0;
    }
    return -1;
}

static int64_t read_ring(void *data, int64_t surface, int64_t ring, int64_t *xy, size_t count)
{
    (void)data;
    if (surface != 0 || ring < 0 || ring > 1 || (xy && count != 8)) return -1;
    const int64_t contour[] = {0, 0, 10000, 0, 10000, 10000, 0, 10000};
    const int64_t hole[] = {2000, 2000, 2000, 6000, 6000, 6000, 6000, 2000};
    if (xy) memcpy(xy, ring == 0 ? contour : hole, sizeof(contour));
    return 8;
}

int orca_test_bundled_fuzzy(const char *library, char *error, size_t capacity)
{
    struct fixture_layer state = {0};
    const struct orca_layer_plugin layer = {&state, 0.001, operate, read_ring};
    orca_fuzzy_settings_t settings = {0.3, 0.8, 1, 1};
    if (orca_run_bundled_fuzzy(library, &settings, &layer, error, capacity)) return -1;
    if (state.contours != 1 || state.holes != 1 || state.merges != 1 ||
        !state.contour_jittered || !state.hole_jittered) {
        snprintf(error, capacity, "Expected a jittered contour and hole and one merged layer "
                 "(contours=%d, holes=%d, merges=%d, contour jitter=%d, hole jitter=%d)",
                 state.contours, state.holes, state.merges, state.contour_jittered, state.hole_jittered);
        return -1;
    }
    state = (struct fixture_layer){.cancelled = 1};
    if (orca_run_bundled_fuzzy(library, &settings, &layer, error, capacity)) return -1;
    if (state.contours || state.holes || state.merges) {
        snprintf(error, capacity, "Fuzzy Slices edited a cancelled layer");
        return -1;
    }
    settings.point_distance_mm = 0.0;
    if (!orca_run_bundled_fuzzy(library, &settings, &layer, error, capacity) ||
        !strstr(error, "Invalid Fuzzy Slices settings")) {
        snprintf(error, capacity, "Fuzzy Slices accepted invalid point spacing");
        return -1;
    }
    error[0] = '\0';
    return 0;
}
