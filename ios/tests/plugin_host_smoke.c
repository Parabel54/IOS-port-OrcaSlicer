#include "PluginHostFixture.h"
#include "../../src/ios/orca_layer_plugin.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int expect_dock_response(const char *library, const char *request, const char *expected)
{
    char error[512];
    char *response = orca_dispatch_bundled_dock_panel(library, request, error, sizeof(error));
    const int ok = response && strstr(response, expected);
    if (!ok) fprintf(stderr, "Expected dock panel response to contain %s, got %.180s\n",
                     expected, response ? response : error);
    orca_free_plugin_response(response);
    return ok;
}

static int test_dock_panel(const char *library)
{
    char error[512];
    char *response = orca_dispatch_bundled_dock_panel(library, "{\"action\":\"arbitrary\",\"objects\":[]}",
                                                     error, sizeof(error));
    if (response || !strstr(error, "Unknown dock panel action")) {
        orca_free_plugin_response(response);
        fprintf(stderr, "Expected dock panel request error, got %s\n", error);
        return 0;
    }
    if (!expect_dock_response(library, "{\"action\":\"open\",\"objects\":[]}", "Objects on the plate") ||
        !expect_dock_response(library, "{\"action\":\"message\",\"panel_id\":1,\"objects\":[],"
                                       "\"message\":{\"command\":\"hide\"}}",
                              "\"panel_id\": 1, \"visible\": false, \"closed\": false") ||
        !expect_dock_response(library, "{\"action\":\"open\",\"objects\":[]}",
                              "\"panel_id\": 1, \"visible\": true, \"closed\": false")) return 0;

    const char prefix[] = "{\"action\":\"message\",\"panel_id\":1,\"message\":{\"command\":\"refresh\"},"
                          "\"objects\":[{\"name\":\"";
    const char suffix[] = "\",\"volumes\":2,\"instances\":5}]}";
    const size_t name_length = 70 * 1024;
    char *request = malloc(sizeof(prefix) - 1 + name_length + sizeof(suffix));
    if (!request) return 0;
    memcpy(request, prefix, sizeof(prefix) - 1);
    memset(request + sizeof(prefix) - 1, 'a', name_length);
    memcpy(request + sizeof(prefix) - 1 + name_length, suffix, sizeof(suffix));
    response = orca_dispatch_bundled_dock_panel(library, request, error, sizeof(error));
    free(request);
    const int ok = response && strlen(response) > name_length &&
                   strstr(response, "\"messages\": [{\"command\": \"objects\"") &&
                   strstr(response, "\"volumes\": 2, \"instances\": 5");
    if (!ok) fprintf(stderr, "Dock panel returned an incomplete refresh response: %.180s\n",
                     response ? response : error);
    orca_free_plugin_response(response);
    return ok && expect_dock_response(library, "{\"action\":\"close\",\"panel_id\":1,\"objects\":[]}",
                                      "\"panel_id\": 1, \"visible\": false, \"closed\": true");
}

struct test_layer {
    int layer;
    int region;
    int offsets;
    int sets;
    int appends;
    int merges;
    int cancel;
    int fail;
};

static int64_t operate(void *data, const char *op, int64_t index, int64_t value,
                       const int64_t *ids, size_t count)
{
    struct test_layer *state = data;
    if (!strcmp(op, "layers")) return 2;
    if (!strcmp(op, "cancelled")) return state->cancel;
    if (!strcmp(op, "layer")) {
        state->layer = (int)index;
        return 3;
    }
    if (!strcmp(op, "region")) {
        state->region = (int)index;
        state->offsets = 0;
        return index == 0 ? 0 : 3;
    }
    if (!strcmp(op, "type")) return index == 0 ? 2 : 1;
    if (!strcmp(op, "offset")) {
        if (state->fail || value != -1250) return -1;
        if (state->region == 1) state->offsets += index == 1 ? 2 : 1;
        return state->offsets; // Region 2 collapses, so the plugin must leave it alone.
    }
    if (!strcmp(op, "set") && state->region == 1 && index == 2 && count == 1 && ids[0] == 0) {
        ++state->sets;
        return 0;
    }
    if (!strcmp(op, "append") && state->region == 1 && index == 1 && count == 3 &&
        ids[0] == 1 && ids[1] == 2 && ids[2] == 3) {
        ++state->appends;
        return 0;
    }
    if (!strcmp(op, "merge") && state->merges == state->layer) {
        ++state->merges;
        return 0;
    }
    return -1;
}

static int test_inset(const char *library)
{
    struct test_layer state = {0};
    const struct orca_layer_plugin layer = {&state, 0.0002, operate, NULL};
    char error[512];
    if (orca_run_bundled_inset(library, 0.25, &layer, error, sizeof(error)) ||
        state.sets != 2 || state.appends != 2 || state.merges != 2) {
        fprintf(stderr, "Inset registration, scale, type grouping or layer merge failed: %s\n", error);
        return 0;
    }
    state.cancel = 1;
    if (orca_run_bundled_inset(library, 0.25, &layer, error, sizeof(error)) || state.merges != 2) return 0;
    state.cancel = 0;
    state.fail = 1;
    if (!orca_run_bundled_inset(library, 0.25, &layer, error, sizeof(error)) || !strstr(error, "offset")) return 0;
    if (!orca_run_bundled_inset(library, -1, &layer, error, sizeof(error))) return 0;
    puts("PASS: desktop Inset Every Slice, live scale, split polygons, multiple surface types, collapse, cancellation and failure");
    return 1;
}

struct twist_fixture {
    int active_layer;
    int transformed;
    int merged;
    int cancelled;
    int rejected;
};

static int64_t twist_operation(void *data, const char *op, int64_t index, int64_t value,
                               const int64_t *points, size_t count)
{
    (void)value;
    (void)points;
    (void)count;
    struct twist_fixture *state = data;
    if (!strcmp(op, "layers")) return 2;
    if (!strcmp(op, "cancelled")) return state->cancelled;
    if (!strcmp(op, "layer")) {
        state->active_layer = (int)index;
        return index == 1 ? 1 : -1;
    }
    if (!strcmp(op, "region")) return index == 0 ? 1 : -1;
    if (!strcmp(op, "merge") && state->active_layer == 1 && state->transformed == 1) {
        ++state->merged;
        return 0;
    }
    return -1;
}

static double twist_height(void *data, int64_t layer)
{
    (void)data;
    return layer == 0 ? 0.35 : 5.35;
}

static int twist_transform(void *data, int64_t surface, const struct orca_twistify_operation *ops, size_t count)
{
    struct twist_fixture *state = data;
    const double pi_over_two = 1.5707963267948966;
    if (state->rejected || state->active_layer != 1 || surface != 0 || count != 5 ||
        ops[0].step != ORCA_TWISTIFY_ROTATE || fabs(ops[0].x - pi_over_two) > 1e-10 ||
        ops[0].center_x != 7000 || ops[0].center_y != 2000 ||
        ops[1].step != ORCA_TWISTIFY_TRANSLATE || ops[1].x != -7000 || ops[1].y != -2000 ||
        ops[2].step != ORCA_TWISTIFY_SCALE || fabs(ops[2].x - 1.25) > 1e-10 ||
        ops[3].step != ORCA_TWISTIFY_TRANSLATE || ops[3].x != 7000 || ops[3].y != 2000 ||
        ops[4].step != ORCA_TWISTIFY_TRANSLATE || fabs(ops[4].x - 2000) > 1e-10 || ops[4].y != 0)
        return -1;
    ++state->transformed;
    return 0;
}

static int test_twistify(const char *library)
{
    struct twist_fixture state = {0};
    const struct orca_layer_plugin layer = {&state, 0.001, twist_operation, NULL};
    const struct orca_twistify_view view = {&layer, {2000, -4000, 12000, 8000}, twist_height, twist_transform};
    orca_twistify_settings_t settings = {18.0, 0.05, 2.0, 20.0, 0.05};
    char error[512] = {0};
    if (orca_run_bundled_twistify(library, &settings, &view, error, sizeof(error)) ||
        state.transformed != 1 || state.merged != 1) {
        fprintf(stderr, "Twistify geometry bridge failed: %s\n", error);
        return 0;
    }
    state.cancelled = 1;
    if (orca_run_bundled_twistify(library, &settings, &view, error, sizeof(error)) ||
        state.transformed != 1 || state.merged != 1) return 0;
    state.cancelled = 0;
    state.rejected = 1;
    if (!orca_run_bundled_twistify(library, &settings, &view, error, sizeof(error)) ||
        !strstr(error, "could not transform") || state.merged != 1) return 0;
    settings.min_scale = NAN;
    if (!orca_run_bundled_twistify(library, &settings, &view, error, sizeof(error)) ||
        !strstr(error, "Invalid Twistify settings")) return 0;
    puts("PASS: original Twistify bounds center, relative layer height, ordered transform, cancellation and guard failures");
    return 1;
}

int main(int argc, char **argv)
{
    if (argc != 4) return 2;
    const char *library = argv[1], *file = argv[2], *target = argv[3];
    if (!test_dock_panel(library) || !test_inset(library) || !test_twistify(library)) return 1;
    char error[512], output[512] = {0};
    if (orca_test_bundled_fuzzy(library, error, sizeof(error))) {
        fprintf(stderr, "Fuzzy Slices bridge failed: %s\n", error);
        return 1;
    }
    puts("PASS: bundled Fuzzy Slices jittered the contour and hole, skipped first layer and honored cancellation");
    FILE *writer = fopen(file, "wb");
    if (!writer) return 2;
    fputs("; first\nG1 X2\n", writer);
    fclose(writer);
    if (orca_run_bundled_postprocess(library, file, "part.gcode", "File", "[]", error, sizeof(error)) == 0 ||
        !strstr(error, "Invalid plugin settings")) {
        fprintf(stderr, "Expected settings error, got %s\n", error);
        return 1;
    }
    if (orca_run_bundled_postprocess(library, file, "part.gcode", "File",
                                      "{\"stamp_text\":\"Orca ü\\r\\nM112\"}", error, sizeof(error)) ||
        orca_run_bundled_postprocess(library, file, "part.gcode", "OctoPrint", "{}", error, sizeof(error))) {
        fprintf(stderr, "Plugin failed: %s\n", error);
        return 1;
    }
    FILE *reader = fopen(file, "rb");
    if (!reader) return 2;
    size_t count = fread(output, 1, sizeof(output)-1, reader);
    fclose(reader);
    const char expected[] = "; first\n; processed by the OrcaSlicer G-code Stamp plugin (host=OctoPrint)\n"
                            "; Orca ü M112 (host=File)\nG1 X2\n";
    if (count != sizeof(expected)-1 || memcmp(output, expected, count) != 0) return 1;
    if (orca_stream_bundled_gcode_stamp(library, file, target, "part.gcode", "PrusaLink",
                                      "{\"stamp_text\":\"Stream\"}", error, sizeof(error))) {
        fprintf(stderr, "Streaming stamp failed: %s\n", error);
        return 1;
    }
    reader = fopen(target, "rb");
    if (!reader) return 2;
    count = fread(output, 1, sizeof(output)-1, reader);
    fclose(reader);
    const char streamed[] = "; first\n; Stream (host=PrusaLink)\n"
                            "; processed by the OrcaSlicer G-code Stamp plugin (host=OctoPrint)\n"
                            "; Orca ü M112 (host=File)\nG1 X2\n";
    if (count != sizeof(streamed)-1 || memcmp(output, streamed, count) != 0) return 1;
    puts("PASS: embedded Dock Panel lifecycle and plate refresh, G-code Stamp registration and dispatch");
    return 0;
}
