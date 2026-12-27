#include "PluginHost.h"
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

int main(int argc, char **argv)
{
    if (argc != 4) return 2;
    const char *library = argv[1], *file = argv[2], *target = argv[3];
    if (!test_dock_panel(library)) return 1;
    char error[512], output[512] = {0};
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
