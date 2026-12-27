#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <catch2/matchers/catch_matchers.hpp>
#include <cstddef>
#include <fstream>
#include <string>
#include <vector>
#include "libslic3r/Config.hpp"
#include "libslic3r/GCodeReader.hpp"
#include "libslic3r/PrintConfig.hpp"
#include "test_utils.hpp"

using namespace Slic3r;

namespace {

// The extrusion of the second of two moves that both give E1.
float second_move_extrusion(GCodeReader &reader)
{
    float extrusion = -1.f;
    reader.parse_buffer("G1 X1 E1\nG1 X2 E1\n", [&extrusion](GCodeReader &reader, const GCodeReader::GCodeLine &line) {
        extrusion = line.dist_E(reader);
    });
    return extrusion;
}

} // namespace

TEST_CASE("A G-code reader measures extrusion as relative or absolute as its config says", "[GCodeReader]")
{
    const bool  relative = GENERATE(false, true);
    const float expected = relative ? 1.f : 0.f;

    GCodeConfig config;
    config.use_relative_e_distances.value = relative;
    GCodeReader applied;
    applied.apply_config(config);
    CHECK(applied.config().use_relative_e_distances.value == relative);
    CHECK_THAT(second_move_extrusion(applied), Catch::Matchers::WithinAbs(expected, 1e-6));

    DynamicPrintConfig dynamic;
    dynamic.set_key_value("use_relative_e_distances", new ConfigOptionBool(relative));
    GCodeReader applied_dynamic;
    applied_dynamic.apply_config(dynamic);
    CHECK_THAT(second_move_extrusion(applied_dynamic), Catch::Matchers::WithinAbs(expected, 1e-6));

    GCodeReader copy = applied;
    CHECK(copy.config().use_relative_e_distances.value == relative);
    CHECK_THAT(second_move_extrusion(copy), Catch::Matchers::WithinAbs(expected, 1e-6));
}

TEST_CASE("A G-code reader without a config uses the default one", "[GCodeReader]")
{
    const bool  relative = GCodeConfig().use_relative_e_distances.value;
    GCodeReader reader;
    CHECK(reader.config().use_relative_e_distances.value == relative);
    CHECK_THAT(second_move_extrusion(reader), Catch::Matchers::WithinAbs(relative ? 1.f : 0.f, 1e-6));
}

TEST_CASE("G-code reader preserves source line numbers across file chunks", "[GCodeReader]")
{
    const bool crlf = GENERATE(false, true);
    constexpr size_t chunk_size = 65536 * 10;
    std::string gcode(chunk_size - 1, ' ');
    gcode.front() = ';';
    gcode += crlf ? "\r\n" : "\r";
    const size_t first_line_end = gcode.size();
    gcode += "G90\r\n\r\nM83\n";

    const ScopedTemporaryFile file(".gcode");
    std::ofstream stream(file.string(), std::ios::binary);
    stream << gcode;
    stream.close();
    REQUIRE(stream.good());

    std::vector<std::string> commands;
    std::vector<size_t> line_ends;
    GCodeReader reader;
    REQUIRE(reader.parse_file(file.string(), [&commands](GCodeReader &, const GCodeReader::GCodeLine &line) {
        commands.emplace_back(line.cmd());
    }, line_ends));
    const std::vector<std::string> expected_commands{"", "G90", "", "M83"};
    CHECK(commands == expected_commands);

    std::vector<size_t> expected_line_ends;
    if (crlf)
        expected_line_ends.push_back(first_line_end);
    expected_line_ends.insert(expected_line_ends.end(), {first_line_end + 5, first_line_end + 7, gcode.size()});
    CHECK(line_ends == expected_line_ends);
}
