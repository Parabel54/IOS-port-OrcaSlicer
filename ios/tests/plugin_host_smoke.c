#include "PluginHost.h"
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv)
{
    if (argc != 4) return 2;
    const char *library = argv[1], *file = argv[2], *target = argv[3];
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
    puts("PASS: embedded Python registration, desktop and mobile dispatch, recovery, defaults and single-line comments");
    return 0;
}
