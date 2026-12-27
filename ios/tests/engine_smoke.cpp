// Exercise import -> slice -> processed preview -> export through the mobile ABI.
#include "orca_slice_c_api.h"

#define MINIZ_NO_ZLIB_COMPATIBLE_NAMES
#include "../../deps_src/miniz/miniz.h"

#include <algorithm>
#include <cmath>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <limits>
#include <memory>
#include <optional>
#include <set>
#include <sstream>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

static bool test_desktop_support_preview(const std::string &directory, const char *resources)
{
    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)> session(
        orca_session_create(resources), orca_session_destroy);
    if (!session || orca_session_load_gcode(session.get(), (directory + "/desktop-support.gcode").c_str()) != 0)
        return false;
    const orca_preview_segment_t *moves = nullptr;
    size_t count = 0, total = 0;
    std::unique_ptr<orca_preview_buffer_t, decltype(&orca_preview_buffer_destroy)> preview(
        orca_session_take_preview(session.get(), &moves, &count, &total), orca_preview_buffer_destroy);
    if (!preview || !moves || !count || count != total)
        return false;
    std::set<int> support, interface, walls;
    for (size_t i = 0; i < count; ++i) {
        const auto &move = moves[i];
        if (move.travel || move.move_type != 10)
            continue;
        const std::string_view role = orca_preview_role_name(move.role);
        auto *heights = role == "Support" ? &support : role == "Support interface" ? &interface :
                        role == "Outer wall" ? &walls : nullptr;
        if (!heights)
            continue;
        if (!std::isfinite(move.end_z) || !(move.width > 0 && move.height > 0))
            return false;
        heights->insert(int(std::lround(move.end_z * 100)));
    }
    std::printf("DESKTOP_AD5X moves=%zu walls=%zu support=%zu interface=%zu\n",
                count, walls.size(), support.size(), interface.size());
    // Desktop's 0.25 mm first layer, followed by 0.20 mm layers. Compare
    // physical Z, independent of mobile preview's internal layer numbering.
    for (int layer = 0; layer < 130; ++layer) {
        const int z = 25 + 20 * layer;
        if (!walls.count(z) || bool(support.count(z)) != (layer < 97) ||
            bool(interface.count(z)) != (layer == 97 || layer == 98)) {
            std::fprintf(stderr, "AD5X desktop toolpath mismatch at layer %d, Z %.2f\n", layer + 1, z * 0.01);
            return false;
        }
    }
    return walls.size() == 130 && support.size() == 97 && interface.size() == 2;
}

static bool test_support_reference(const std::string &directory, const char *resources)
{
    std::puts("RUN: native T-overhang support reference, enabled and disabled");
    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
        session(orca_session_create(resources), orca_session_destroy);
    if (!session)
        return false;
    auto *s = session.get();
    const auto require = [s](bool condition, const char *message) {
        if (!condition)
            std::fprintf(stderr, "Support reference %s: %s\n", message, orca_session_last_error(s));
        return condition;
    };
    const std::string input = directory + "/support-reference.stl";
    int facets = 0, open_edges = 0, parts = 0;
    float volume = 0, box[6]{};
    if (!require(orca_session_load_model(s, input.c_str()) == 0, "imports STL") ||
        !require(orca_session_object_count(s) == 1 &&
                 orca_session_mesh_stats(s, 0, &facets, &open_edges, &parts, &volume) == 0 &&
                 facets == 28 && open_edges == 0 && parts == 1 && std::abs(volume - 7808.f) < 0.01f &&
                 orca_session_model_bounds(s, box, box + 1, box + 2, box + 3, box + 4, box + 5) == 0 &&
                 std::abs(box[3] - box[0] - 48.f) < 0.01f && std::abs(box[4] - box[1] - 16.f) < 0.01f &&
                 std::abs(box[2]) < 0.01f && std::abs(box[5] - 26.f) < 0.01f,
                 "matches the desktop watertight 48 x 16 x 26 mm model"))
        return false;

    // Match the geometry-related settings of the desktop AD5X / 0.20 mm Standard
    // reference with Normal (auto), 45 degrees, and three top interface layers.
    const char *options[][2] = {
        {"gcode_flavor", "klipper"}, {"use_relative_e_distances", "1"}, {"layer_change_gcode", "G92 E0"},
        {"nozzle_diameter", "0.4"}, {"filament_diameter", "1.75"},
        {"printable_area", "0x0,220x0,220x220,0x220"}, {"printable_height", "220"},
        {"layer_height", "0.2"}, {"initial_layer_print_height", "0.25"},
        {"support_type", "normal(auto)"}, {"support_threshold_angle", "45"},
        {"support_line_width", "0.42"}, {"support_base_pattern", "rectilinear"},
        {"support_base_pattern_spacing", "2.5"}, {"support_object_xy_distance", "0.3"},
        {"support_top_z_distance", "0.16"}, {"support_bottom_z_distance", "0.16"},
        {"support_interface_bottom_layers", "2"}, {"support_interface_top_layers", "3"},
        {"support_interface_spacing", "0.2"},
    };
    for (const auto &option : options)
        if (!require(orca_session_set_option(s, option[0], option[1]) == 0, option[0]))
            return false;

    for (bool enabled : {true, false}) {
        const char *variant = enabled ? "enabled" : "disabled";
        const std::string output = directory + "/support-reference-" + variant + ".gcode";
        if (!require(orca_session_set_option(s, "enable_support", enabled ? "1" : "0") == 0, "toggles supports") ||
            !require(orca_session_slice_to_gcode(s, output.c_str()) == 0, variant))
            return false;

        float support_mm3 = 0.f;
        int layers = 0;
        if (!require(orca_session_last_slice_analysis(s, nullptr, nullptr, nullptr, nullptr, &support_mm3,
                                                     nullptr, &layers) == 0, "records native slice statistics"))
            return false;
        const orca_preview_segment_t *moves = nullptr;
        size_t count = 0, total = 0;
        std::unique_ptr<orca_preview_buffer_t, decltype(&orca_preview_buffer_destroy)> preview(
            orca_session_take_preview(s, &moves, &count, &total), orca_preview_buffer_destroy);
        if (!require(preview && moves && count > 0 && count == total, "provides complete processed preview"))
            return false;

        struct RolePaths {
            size_t segments = 0;
            std::set<float> z_values;
        } support, interface, wall;
        for (size_t i = 0; i < count; ++i) {
            const auto &move = moves[i];
            if (move.travel || move.move_type != 10)
                continue;
            const std::string_view role = orca_preview_role_name(move.role);
            RolePaths *paths = role == "Support" ? &support : role == "Support interface" ? &interface :
                               role == "Outer wall" ? &wall : nullptr;
            if (!paths)
                continue;
            const float length = std::hypot(move.end_x - move.start_x, move.end_y - move.start_y);
            ++paths->segments;
            if (std::isfinite(length) && length > 0 && std::isfinite(move.width) && move.width > 0 &&
                std::isfinite(move.height) && move.height > 0 &&
                std::isfinite(move.end_z) && move.end_z > 0 && move.layer_id > 0)
                paths->z_values.insert(move.end_z);
        }
        std::printf("SUPPORT_REFERENCE %s native_layers=%d outer_wall_paths=%zu outer_wall_layers=%zu "
                    "support_paths=%zu support_layers=%zu interface_paths=%zu interface_layers=%zu support_mm3=%.3f\n",
                    variant, layers, wall.segments, wall.z_values.size(), support.segments, support.z_values.size(),
                    interface.segments, interface.z_values.size(), support_mm3);
        if (!require(layers > 100 && wall.z_values.size() > 100 && std::abs(*wall.z_values.rbegin() - 26.f) < 0.3f,
                     "prints the complete model in both variants"))
            return false;
        if (enabled) {
            if (!require(support.z_values.size() > 2 && *support.z_values.begin() < 1.f &&
                         !interface.z_values.empty() && *interface.z_values.rbegin() >= 18.f &&
                         *interface.z_values.rbegin() <= 20.f && std::isfinite(support_mm3) && support_mm3 > 0,
                         "prints bulk support from the bed and an interface beneath the overhang"))
                return false;
        } else if (!require(support.segments == 0 && interface.segments == 0 && support_mm3 == 0,
                            "clears support extrusion and volume when supports are disabled")) {
            return false;
        }
    }
    std::puts("PASS: native T-overhang support roles and physical layers");
    return true;
}

static int test_dense_mesh_import(const std::string &directory, const char *resources)
{
    // Match --mesh-subdivisions in scripts/test_ios_simulator.sh.
    constexpr int subdivisions = 600;
    constexpr int expected_facets = 4 * subdivisions * subdivisions + 8 * subdivisions;
    std::printf("RUN: native import of dense 3MF with %d facets\n", expected_facets);
    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
        session(orca_session_create(resources), orca_session_destroy);
    if (!session)
        return 3;
    const std::string path = directory + "/dense-mesh.3mf";
    if (orca_session_load_model(session.get(), path.c_str()) != 0) {
        std::fprintf(stderr, "Dense 3MF import failed: %s\n", orca_session_last_error(session.get()));
        return 4;
    }
    if (orca_session_object_count(session.get()) != 1 || orca_session_model_part_count(session.get(), 0) != 1) {
        std::fprintf(stderr, "Dense 3MF should import as one object with one model part\n");
        return 4;
    }

    int facets = 0, open_edges = 0, parts = 0;
    float volume = 0, box[6]{};
    // Mesh volume sums over a million facet volumes in single precision.
    if (orca_session_mesh_stats(session.get(), 0, &facets, &open_edges, &parts, &volume) != 0 ||
        facets != expected_facets || open_edges != 0 || parts != 1 || !(std::abs(volume - 8000.f) < 40.f)) {
        std::fprintf(stderr, "Dense 3MF mesh stats mismatch (facets %d, open edges %d, parts %d, volume %.2f): %s\n",
                     facets, open_edges, parts, volume, orca_session_last_error(session.get()));
        return 4;
    }
    if (orca_session_model_bounds(session.get(), box, box + 1, box + 2, box + 3, box + 4, box + 5) != 0 ||
        !(std::abs(box[2]) < 0.01f && std::abs(box[3] - box[0] - 20.f) < 0.01f &&
          std::abs(box[4] - box[1] - 20.f) < 0.01f && std::abs(box[5] - box[2] - 20.f) < 0.01f)) {
        std::fprintf(stderr, "Dense 3MF bounds should form a 20 mm box on the bed: %s\n",
                     orca_session_last_error(session.get()));
        return 4;
    }
    float *positions = nullptr;
    uint32_t *indices = nullptr;
    size_t vertices = 0, index_count = 0;
    float rendered_volume = 0;
    const int rc = orca_session_export_object_mesh(session.get(), 0, &positions, &vertices, &indices, &index_count);
    const bool valid = rc == 0 && positions && indices && vertices > 0 && index_count == 3 * expected_facets &&
        *std::max_element(indices, indices + index_count) < vertices &&
        orca_session_model_info(session.get(), nullptr, &rendered_volume) == 0 &&
        std::abs(rendered_volume - volume) < 0.1f;
    orca_free(positions);
    orca_free(indices);
    if (!valid) {
        std::fprintf(stderr, "Dense 3MF viewport topology or scaled volume mismatch\n");
        return 4;
    }
    std::printf("PASS: dense 3MF imported as a watertight 20 mm box with %d facets\n", facets);
    return 0;
}

static bool test_clone_selection(const std::string &directory, const char *resources)
{
    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)> session(orca_session_create(resources), orca_session_destroy);
    auto *s = session.get();
    const auto require = [s](bool okay, const char *message) {
        if (!okay) std::fprintf(stderr, "Clone %s: %s\n", message, orca_session_last_error(s));
        return okay;
    };
    if (!require(s && orca_session_set_option(s, "printable_area", "0x0,60x0,60x60,0x60") == 0 &&
                 orca_session_add_primitive(s, 0, 8, 8, 8) == 0 && orca_session_add_primitive(s, 0, 8, 8, 8) == 1 &&
                 orca_session_translate_object(s, 1, 14, 0, 0) == 0 && orca_session_paint_fill(s, 0, 0, 1) > 0 &&
                 orca_session_set_object_option(s, 0, "wall_loops", "4") == 0, "fixture")) return false;
    const auto center = [s](int object, int copy) {
        std::array<float, 3> result{};
        if (orca_session_object_instance_center(s, object, copy, result.data()) != 0)
            result.fill(std::numeric_limits<float>::quiet_NaN());
        return result;
    };
    const auto first = center(0, 0), second = center(1, 0);
    const std::string undo = directory + "/clone-selection-undo.3mf";
    if (!require(orca_session_snapshot(s, undo.c_str()) == 0 &&
                 orca_session_capture_model_selection(s, 1, -1, -1, 0) == 0 &&
                 orca_session_clone_selection(s, 0, -1, 1001, 0, 0, 0, 0, 0) < 0 &&
                 orca_session_clone_selection(s, -1, -1, 0, 0, 1, 0, 0, 0) < 0 &&
                 orca_session_clone_selection(s, -1, -1, 4, 1, 0, 100, 0, 0) < 0 &&
                 orca_session_object_count(s) == 2 && center(0, 0) == first && center(1, 0) == second,
                 "invalid counts and failed arrangements leave the plate intact")) return false;
    if (!require(orca_session_clone_selection(s, -1, -1, 2, 0, 0, 0, 0, 0) == 4 &&
                 orca_session_object_count(s) == 6 && center(0, 0) == first && center(1, 0) == second,
                 "two independent repeats of the active plate selection")) return false;
    for (int i : {2, 4}) {
        const auto a = center(i, 0), b = center(i + 1, 0);
        char value[16]{};
        int painted = 0;
        if (!require(std::abs(b[0] - a[0] - 14.f) < 0.01f && std::abs(b[1] - a[1]) < 0.01f && a != first &&
                     orca_session_get_object_option(s, i, "wall_loops", value, sizeof(value)) == 0 &&
                     std::string(value) == "4" && orca_session_paint_stats(s, i, 0, 1, &painted) == 0 && painted > 0,
                     "preserves relative placement, settings and paint")) return false;
    }
    int clipboard_paint = -1;
    if (!require(orca_session_paste_model_selection(s, -1) == 6 &&
                 orca_session_paint_stats(s, 6, 0, 1, &clipboard_paint) == 0 && clipboard_paint == 0 &&
                 orca_session_restore_snapshot(s, undo.c_str()) == 0 && orca_session_object_count(s) == 2 &&
                 orca_session_set_object_instances(s, 0, 2) == 0 &&
                 orca_session_clone_selection(s, 0, 1, 1, 1, 0, 1, 0, 0) == 1 &&
                 orca_session_object_instance_count(s, 0) == 2 && orca_session_object_instance_count(s, 2) == 1,
                 "clipboard survives, Undo restores and cloning one copy produces one independent instance")) return false;
    if (!require(orca_session_restore_snapshot(s, undo.c_str()) == 0, "restore before fill")) return false;
    const int filled = orca_session_clone_selection(s, 0, 0, 0, 0, 1, 2, 0, 0);
    if (!require(filled > 0 && orca_session_object_count(s) == 2 &&
                 orca_session_object_instance_count(s, 0) == filled + 1 && center(1, 0) == second,
                 "Fill adds linked instances and leaves the other object fixed")) return false;
    for (int i = 0; i <= filled; ++i) {
        const auto a = center(0, i);
        if (!require(a[0] >= 3.99f && a[0] <= 56.01f && a[1] >= 3.99f && a[1] <= 56.01f &&
                     (std::abs(a[0] - second[0]) >= 7.99f || std::abs(a[1] - second[1]) >= 7.99f),
                     "Fill keeps instances in bounds and clear of other objects")) return false;
        for (int j = 0; j < i; ++j) {
            const auto b = center(0, j);
            if (!require(std::abs(a[0] - b[0]) >= 7.99f || std::abs(a[1] - b[1]) >= 7.99f,
                         "Fill lays out linked instances without overlap")) return false;
        }
    }
    std::printf("PASS: Clone Selected, rollback, Undo, and Fill with %d additional instances\n", filled);
    return true;
}

static bool test_calibration_towers(const std::string &directory, const char *resources)
{
    using Session = std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>;
    Session session(orca_session_create(resources), orca_session_destroy);
    if (!session) return false;
    auto *s = session.get();
    const auto require = [s](bool success, const char *message) {
        if (!success)
            std::fprintf(stderr, "Calibration towers %s: %s\n", message, orca_session_last_error(s));
        return success;
    };
    const char *options[][2] = {
        {"use_relative_e_distances", "1"}, {"layer_change_gcode", "G92 E0"},
        {"nozzle_diameter", "0.4"}, {"layer_height", "0.2"}, {"initial_layer_print_height", "0.2"},
        {"filament_diameter", "1.75"}, {"filament_max_volumetric_speed", "2"},
        {"filament_flow_ratio", "0.95"}, {"printable_area", "0x0,220x0,220x220,0x220"},
        {"printable_height", "250"}
    };
    for (const auto &option : options)
        if (!require(orca_session_set_option(s, option[0], option[1]) == 0, option[0]))
            return false;
    if (!require(orca_session_add_primitive(s, 0, 5, 5, 5) == 0 &&
                 orca_session_set_object_option(s, 0, "wall_loops", "4") == 0, "existing plate fixture"))
        return false;

    orca_tower_result_t plan{};
    char value[64]{};
    float bounds[6]{};
    const auto read_bounds = [s, &bounds] {
        return orca_session_model_bounds(s, bounds, bounds + 1, bounds + 2, bounds + 3, bounds + 4, bounds + 5) == 0;
    };
    if (!require(orca_session_prepare_tower(s, ORCA_TOWER_MAX_FLOW, 5, 9, 0, 1, 1, 0, &plan) < 0 &&
                 orca_session_prepare_tower(s, ORCA_TOWER_MAX_FLOW, 5, 5.1, 0.5, 1, 1, 0, &plan) < 0 &&
                 orca_session_prepare_tower(s, ORCA_TOWER_VFA, 10, 30, 10, 1, 1, 0, &plan) < 0 &&
                 orca_session_prepare_tower(s, ORCA_TOWER_VFA, 40, 40 + 1e-12, 1e-13, 1, 1, 0, &plan) < 0 &&
                 orca_session_prepare_tower(s, ORCA_TOWER_VFA, 40, 60, 10, 1, 0, 0, &plan) == 1 &&
                 plan.adjustment == ORCA_TOWER_SPEED_LIMITED && plan.wall_speed_limit < 60 &&
                 read_bounds() && std::abs(bounds[5] - bounds[2] - 5) < 0.01f &&
                 orca_session_get_object_option(s, 0, "wall_loops", value, sizeof(value)) == 0 &&
                 std::string(value) == "4" && orca_session_get_calib_mode(s) == 0,
                 "invalid and unconfirmed requests preserve the original model and settings") ||
        !require(orca_session_prepare_tower(s, ORCA_TOWER_VFA, 40, 60, 10, 0, 1, 1, &plan) == 0 &&
                 plan.adjustment == ORCA_TOWER_SPEED_LIMITED && plan.end == 60 &&
                 std::abs(plan.layer_height - 0.2) < 1e-6 && orca_session_get_calib_mode(s) == 8,
                 "confirmed clamping keeps the requested VFA sweep and preset height"))
        return false;

    auto slice_with_sweep = [&](const char *basename, double start_speed, double end_speed) {
        const std::string output = directory + "/" + basename;
        if (orca_session_slice_to_gcode(s, output.c_str()) != 0)
            return false;
        const orca_preview_segment_t *moves = nullptr;
        size_t count = 0, total = 0;
        std::unique_ptr<orca_preview_buffer_t, decltype(&orca_preview_buffer_destroy)> buffer(
            orca_session_take_preview(s, &moves, &count, &total), orca_preview_buffer_destroy);
        if (!buffer || !moves || count == 0 || total != count)
            return false;

        std::optional<unsigned int> lower_layer;
        for (size_t i = 0; i < count; ++i) {
            const auto &move = moves[i];
            if (move.travel || std::strcmp(orca_preview_role_name(move.role), "Outer wall") != 0)
                continue;
            const double speed = move.feedrate / 60.0;
            if (!lower_layer && std::abs(speed - start_speed) < 2.5)
                lower_layer = move.layer_id;
            if (lower_layer && move.layer_id > *lower_layer && std::abs(speed - end_speed) < 2.5)
                return true;
        }
        return false;
    };

    // The desktop maximum flow tower uses 0.7 mm width, 0.32 mm layer
    // height, and the filament ratio to convert mm³/s into wall speed.
    const double bead_rate = (0.32 * (0.7 - 0.32) + std::acos(-1.0) * 0.16 * 0.16) * 0.95;
    if (!require(orca_session_prepare_tower(s, ORCA_TOWER_MAX_FLOW, 5, 9, 1, 1, 1, 0, &plan) == 0 &&
                 orca_session_object_count(s) == 1 && orca_session_get_calib_mode(s) == 7 &&
                 std::abs(plan.layer_height - 0.32) < 1e-6 &&
                 std::abs(plan.engine_start - 5 / bead_rate) < 1e-5 &&
                 std::abs(plan.engine_step - 1 / bead_rate) < 1e-5 &&
                 read_bounds() && std::abs(bounds[5] - bounds[2] - 5) < 0.1f &&
                 orca_session_get_object_option(s, 0, "outer_wall_line_width", value, sizeof(value)) == 0 &&
                 std::abs(std::strtod(value, nullptr) - 0.7) < 1e-6,
                 "desktop flow cross-section and cropped tower geometry") ||
        !require(slice_with_sweep("calibration-max-flow.gcode", plan.engine_start, plan.engine_end),
                 "max-flow outer-wall speeds progress in exported G-code"))
        return false;

    if (!require(orca_session_set_option(s, "filament_max_volumetric_speed", "20") == 0 &&
                 orca_session_prepare_tower(s, ORCA_TOWER_VFA, 30, 50, 10, 1, 1, 0, &plan) == 0 &&
                 orca_session_get_calib_mode(s) == 8 && plan.adjustment == ORCA_TOWER_AS_REQUESTED &&
                 plan.engine_start == 30 && plan.engine_end == 50 && plan.engine_step == 10 &&
                 std::abs(plan.layer_height - 0.2) < 1e-6 &&
                 read_bounds() && std::abs(bounds[5] - bounds[2] - 15) < 0.1f,
                 "VFA uses three reference-height blocks") ||
        !require(slice_with_sweep("calibration-vfa.gcode", plan.engine_start, plan.engine_end),
                 "VFA outer-wall speed reaches the final band") ||
        !require(orca_session_set_option(s, "nozzle_diameter", "0.6") == 0 &&
                 orca_session_prepare_tower(s, ORCA_TOWER_VFA, 30, 50, 10, 1, 1, 0, &plan) == 0 &&
                 std::abs(plan.layer_height - 0.3) < 1e-6 &&
                 read_bounds() && std::abs(bounds[5] - bounds[2] - 22.5) < 0.1f,
                 "VFA rescales the nozzle and layer height while preserving band count"))
        return false;

    std::printf("PASS: max-flow and VFA tower geometry, units, range validation and sliced wall speeds\n");
    return true;
}

static bool test_temperature_calibration(const std::string &directory, const char *resources)
{
    using Session = std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>;
    Session session(orca_session_create(resources), orca_session_destroy);
    if (!session) return false;
    auto *s = session.get();
    const auto require = [s](bool success, const char *message) {
        if (!success)
            std::fprintf(stderr, "Temperature calibration %s: %s\n", message, orca_session_last_error(s));
        return success;
    };
    const char *options[][2] = {
        {"gcode_flavor", "marlin2"}, {"nozzle_diameter", "0.4"},
        {"layer_height", "0.2"}, {"initial_layer_print_height", "0.2"},
        {"nozzle_temperature", "218"}, {"nozzle_temperature_initial_layer", "220"},
        {"printable_area", "0x0,220x0,220x220,0x220"}, {"printable_height", "250"}
    };
    for (const auto &option : options)
        if (!require(orca_session_set_option(s, option[0], option[1]) == 0, option[0]))
            return false;

    const auto height_is = [s](float expected) {
        float bounds[6]{};
        return orca_session_model_bounds(s, bounds, bounds + 1, bounds + 2, bounds + 3, bounds + 4, bounds + 5) == 0 &&
            std::abs(bounds[2]) < 0.05f && std::abs(bounds[5] - expected) < 0.05f;
    };
    const auto option_is = [s](const char *key, const char *expected) {
        char value[64]{};
        return orca_session_get_option(s, key, value, sizeof(value)) == 0 && std::string(value) == expected;
    };
    if (!require(orca_session_add_primitive(s, 0, 5, 5, 5) == 0 &&
                 orca_session_prepare_temperature_tower(s, 250, 230, 0, 1) < 0 &&
                 orca_session_prepare_temperature_tower(s, 250, 235, 10, 1) < 0 &&
                 orca_session_prepare_temperature_tower(s, 251, 229, 11, 1) < 0 &&
                 orca_session_prepare_temperature_tower(s, 505, 485, 10, 1) < 0 &&
                 orca_session_prepare_temperature_tower(s, 165, 145, 10, 1) < 0 &&
                 height_is(5) && option_is("nozzle_temperature", "218") &&
                 orca_session_get_calib_mode(s) == 0,
                 "invalid ranges and steps preserve the previous plate and temperatures"))
        return false;
    if (!require(orca_session_prepare_temperature_tower(s, 250, 230, 5, 0) == 0 &&
                 orca_session_object_count(s) == 1 && height_is(50) &&
                 option_is("nozzle_temperature_initial_layer", "250") &&
                 option_is("nozzle_temperature", "250") && orca_session_get_calib_mode(s) == 6,
                 "the standard tower crops to five engraved sections at the requested range"))
        return false;

    const auto snapshot = directory + "/temperature-tower-snapshot.3mf";
    if (!require(orca_session_prepare_temperature_tower(s, 250, 230, 10, 1) == 0 &&
                 orca_session_object_count(s) == 1 && height_is(30) &&
                 orca_session_snapshot(s, snapshot.c_str()) == 0 && orca_session_clear_calib(s) == 0 &&
                 orca_session_restore_snapshot(s, snapshot.c_str()) == 0 &&
                 orca_session_set_calib(s, 6, 250, 230, 10) == 0,
                 "a 10 °C step keeps three labelled sections through snapshot restore"))
        return false;

    const auto output = directory + "/temperature-tower.gcode";
    if (!require(orca_session_slice_to_gcode(s, output.c_str()) == 0, "exports the prepared sweep to G-code"))
        return false;
    std::ifstream gcode(output);
    std::vector<int> temperatures;
    std::vector<double> heights;
    double z = 0.0;
    for (std::string line; std::getline(gcode, line);) {
        double layer_z;
        if (std::sscanf(line.c_str(), ";Z:%lf", &layer_z) == 1)
            z = layer_z;
        int temperature;
        if (z > 0 && std::sscanf(line.c_str(), "M104 S%d", &temperature) == 1 && temperature > 0 &&
            (temperatures.empty() || temperatures.back() != temperature)) {
            temperatures.push_back(temperature);
            heights.push_back(z);
        }
    }
    if (!require(temperatures == std::vector<int>{250, 240, 230} && heights[0] < 0.4 &&
                 std::abs(heights[1] - 10.2) < 0.4 && std::abs(heights[2] - 20.2) < 0.4,
                 "G-code changes temperature at each engraved section and reaches the requested end"))
        return false;
    if (!require(orca_session_set_option(s, "nozzle_diameter", "0.6") == 0 &&
                 orca_session_prepare_temperature_tower(s, 240, 220, 10, 1) == 0 &&
                 height_is(45) && option_is("initial_layer_print_height", "0.3"),
                 "nozzle scaling preserves the section count and uses half the nozzle diameter"))
        return false;
    if (!require(orca_session_set_option(s, "belt_printer", "1") == 0 &&
                 orca_session_set_option(s, "belt_slice_rotation", "x") == 0 &&
                 orca_session_set_option(s, "belt_slice_rotation_angle", "45") == 0 &&
                 orca_session_prepare_temperature_tower(s, 250, 230, 10, 0) == 0 &&
                 orca_session_object_count(s) == 3 && std::string(orca_session_object_name(s, 0)) == "temp_250" &&
                 std::string(orca_session_object_name(s, 1)) == "temp_240" &&
                 std::string(orca_session_object_name(s, 2)) == "temp_230" && height_is(10),
                 "Standard belt calibration produces one native temperature specimen per selected step"))
        return false;
    std::printf("PASS: temperature tower validation, resizing, restored step, upright G-code and belt geometry\n");
    return true;
}

static bool test_pressure_advance_calibration(const std::string &directory, const char *resources)
{
    using Session = std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>;
    Session session(orca_session_create(resources), orca_session_destroy);
    if (!session) return false;
    auto *s = session.get();
    const auto require = [s](bool success, const char *message) {
        if (!success)
            std::fprintf(stderr, "Pressure advance %s: %s\n", message, orca_session_last_error(s));
        return success;
    };
    const char *options[][2] = {
        {"gcode_flavor", "klipper"}, {"use_relative_e_distances", "1"}, {"layer_change_gcode", "G92 E0"},
        {"nozzle_diameter", "0.4"}, {"layer_height", "0.2"}, {"initial_layer_print_height", "0.2"},
        {"filament_max_volumetric_speed", "20"},
        {"printable_area", "0x0,220x0,220x220,0x220"}, {"printable_height", "250"}
    };
    for (const auto &option : options)
        if (!require(orca_session_set_option(s, option[0], option[1]) == 0, option[0]))
            return false;
    if (!require(orca_session_add_primitive(s, 0, 5, 5, 9) == 0, "create original plate fixture"))
        return false;

    double resolved = 0;
    const orca_pa_calibration_t invalid{ORCA_PA_TOWER, 0, 10, 0.0001, 0, nullptr, 0, nullptr, 0};
    if (!require(orca_session_prepare_pressure_advance(s, &invalid, &resolved) < 0 &&
                 orca_session_object_count(s) == 1 && orca_session_get_calib_mode(s) == 0,
                 "rejects oversized sweeps without replacing the plate"))
        return false;

    const auto slice = [&](const char *filename) {
        const std::string path = directory + "/" + filename;
        if (!require(orca_session_slice_to_gcode(s, path.c_str()) == 0, filename))
            return std::string{};
        std::ifstream file(path);
        return std::string(std::istreambuf_iterator<char>(file), {});
    };
    const auto pressure_ramp = [](const std::string &gcode, const char *first, const char *last) {
        const auto start = gcode.find(first);
        return start != std::string::npos && gcode.find(last, start) != std::string::npos;
    };
    const orca_pa_calibration_t tower{ORCA_PA_TOWER, 0.02, 0.061, 0.01, 0, nullptr, 0, nullptr, 0};
    float box[6]{};
    if (!require(orca_session_prepare_pressure_advance(s, &tower, &resolved) == 0 &&
                 orca_session_get_calib_mode(s) == ORCA_PA_TOWER && std::abs(resolved - 0.06) < 1e-8 &&
                 orca_session_model_bounds(s, box, box + 1, box + 2, box + 3, box + 4, box + 5) == 0 &&
                 std::abs(box[5] - box[2] - 5) < 0.1f, "bundled tower is cropped to the selected increments"))
        return false;
    if (!require(pressure_ramp(slice("pa-tower.gcode"), "SET_PRESSURE_ADVANCE ADVANCE=0.02", "SET_PRESSURE_ADVANCE ADVANCE=0.06"),
                 "tower emits the native pressure advance ramp across layers"))
        return false;

    const double speeds[] = {95.0, 110.0};
    const double acceleration = 2700;
    const orca_pa_calibration_t pattern{ORCA_PA_PATTERN, 0.01, 0.03, 0.01, 1, speeds, 2, &acceleration, 1};
    if (!require(orca_session_set_option(s, "belt_printer", "1") == 0 &&
                 orca_session_prepare_pressure_advance(s, &pattern, &resolved) < 0 &&
                 orca_session_get_calib_mode(s) == ORCA_PA_TOWER &&
                 orca_session_set_option(s, "belt_printer", "0") == 0,
                 "preserves the existing tower when a belt profile rejects Pattern"))
        return false;
    const std::string snapshot = directory + "/pa-pattern.3mf";
    if (!require(orca_session_prepare_pressure_advance(s, &pattern, &resolved) == 0 &&
                 orca_session_get_calib_mode(s) == ORCA_PA_PATTERN && orca_session_object_count(s) == 2 &&
                 orca_session_snapshot(s, snapshot.c_str()) == 0 && orca_session_clear_calib(s) == 0 &&
                 orca_session_restore_snapshot(s, snapshot.c_str()) == 0 &&
                 orca_session_restore_pressure_advance(s, &pattern) == 0,
                 "prepares a two-speed pattern and restores its settings from a plate snapshot"))
        return false;
    const std::string pattern_gcode = slice("pa-pattern.gcode");
    const auto pattern_start = pattern_gcode.find("; start pressure advance pattern for layer");
    if (!require(pattern_start != std::string::npos &&
                 pattern_gcode.find("; start pressure advance pattern for layer", pattern_start + 1) != std::string::npos &&
                 pressure_ramp(pattern_gcode, "SET_PRESSURE_ADVANCE ADVANCE=0.01", "SET_PRESSURE_ADVANCE ADVANCE=0.03"),
                 "pattern custom layers contain real calibrated geometry moves"))
        return false;

    if (!require(orca_session_translate_object(s, 0, 1000, 0, 0) == 0 &&
                 orca_session_slice_to_gcode(s, (directory + "/pa-outside.gcode").c_str()) < 0,
                 "moving a pattern handle outside the plate blocks export"))
        return false;
    const orca_pa_calibration_t line{ORCA_PA_LINE, 0.0, 0.02, 0.01, 0, nullptr, 0, nullptr, 0};
    if (!require(orca_session_prepare_pressure_advance(s, &line, &resolved) == 0 &&
                 orca_session_get_calib_mode(s) == ORCA_PA_LINE,
                 "existing line method remains selectable with optional numbering"))
        return false;
    std::printf("PASS: pressure advance tower, pattern batch, range validation and snapshot restoration\n");
    return true;
}

static bool test_motion_calibration(const std::string &directory, const char *resources)
{
    using Session = std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>;
    Session session(orca_session_create(resources), orca_session_destroy);
    if (!session) return false;
    auto *s = session.get();
    const auto require = [s](bool success, const char *message) {
        if (!success)
            std::fprintf(stderr, "Motion calibration %s: %s\n", message, orca_session_last_error(s));
        return success;
    };
    const char *options[][2] = {
        {"gcode_flavor", "klipper"}, {"use_relative_e_distances", "1"}, {"layer_change_gcode", "G92 E0"},
        {"nozzle_diameter", "0.4"}, {"layer_height", "0.25"}, {"initial_layer_print_height", "0.2"},
        {"printable_area", "0x0,220x0,220x220,0x220"}, {"printable_height", "250"}
    };
    for (const auto &option : options)
        if (!require(orca_session_set_option(s, option[0], option[1]) == 0, option[0]))
            return false;
    if (!require(orca_session_add_primitive(s, 0, 5, 5, 5) == 0 &&
                 orca_session_cornering_kind(s) == ORCA_CORNERING_SQUARE_CORNER_VELOCITY &&
                 std::string(orca_session_motion_shapers(s)).find("MZV") != std::string::npos, "Klipper capabilities"))
        return false;

    orca_motion_calibration_t frequency{ORCA_MOTION_FREQUENCY, 0, "MZV", 0.15, 0, 20, 55, 30, 80};
    orca_motion_calibration_t invalid = frequency;
    invalid.y_end = std::numeric_limits<double>::infinity();
    if (!require(orca_session_prepare_motion_calibration(s, &invalid) < 0, "rejects a nonfinite sweep"))
        return false;
    invalid = frequency;
    invalid.shaper = "DAA";
    if (!require(orca_session_prepare_motion_calibration(s, &invalid) < 0 && orca_session_get_calib_mode(s) == 0 &&
                 orca_session_object_count(s) == 1, "rejects an unsupported shaper without changing the plate"))
        return false;

    const auto slice = [&](const char *filename) {
        const std::string path = directory + "/" + filename;
        if (!require(orca_session_slice_to_gcode(s, path.c_str()) == 0, filename))
            return std::string();
        std::ifstream exported(path);
        return std::string(std::istreambuf_iterator<char>(exported), {});
    };
    const auto sweeps = [](const std::string &gcode, const std::string &command, const std::string &parameter,
                           double lower, double upper, double tolerance) {
        std::istringstream lines(gcode);
        std::string line;
        bool found_lower = false;
        while (std::getline(lines, line)) {
            if (line.rfind(command, 0) != 0) continue;
            const size_t field = line.find(parameter);
            if (field == std::string::npos) continue;
            const double value = std::strtod(line.c_str() + field + parameter.size(), nullptr);
            if (found_lower && std::abs(value - upper) <= tolerance) return true;
            if (std::abs(value - lower) <= tolerance) found_lower = true;
        }
        return false;
    };

    const std::string snapshot = directory + "/motion-frequency.3mf";
    char value[64]{};
    if (!require(orca_session_prepare_motion_calibration(s, &frequency) == 0 &&
                 orca_session_get_calib_mode(s) == ORCA_MOTION_FREQUENCY &&
                 orca_session_get_option(s, "layer_height", value, sizeof(value)) == 0 &&
                 std::abs(std::strtod(value, nullptr) - 0.2) < 1e-6 &&
                 orca_session_snapshot(s, snapshot.c_str()) == 0 && orca_session_clear_calib(s) == 0 &&
                 orca_session_restore_snapshot(s, snapshot.c_str()) == 0 &&
                 orca_session_restore_motion_calibration(s, &frequency) == 0, "frequency model and restored two-axis sweep"))
        return false;
    const std::string klipper = slice("motion-frequency.gcode");
    if (!require(klipper.find("SET_INPUT_SHAPER SHAPER_TYPE=MZV DAMPING_RATIO_X=0.150 DAMPING_RATIO_Y=0.150") != std::string::npos &&
                 sweeps(klipper, "SET_INPUT_SHAPER", "SHAPER_FREQ_X=", 20, 55, 2.0) &&
                 sweeps(klipper, "SET_INPUT_SHAPER", "SHAPER_FREQ_Y=", 30, 80, 2.0), "independent Klipper frequency ramps"))
        return false;

    const orca_motion_calibration_t cornering{ORCA_MOTION_CORNERING, 2, nullptr, 0.10, 0.25, 0, 0, 0, 0};
    const orca_motion_calibration_t damping{ORCA_MOTION_DAMPING, 1, "ZVD", 0.1, 0.4, 32, 0, 89, 0};
    if (!require(orca_session_set_option(s, "gcode_flavor", "reprapfirmware") == 0 &&
                 orca_session_cornering_kind(s) == ORCA_CORNERING_UNSUPPORTED &&
                 orca_session_prepare_motion_calibration(s, &cornering) < 0 &&
                 orca_session_prepare_motion_calibration(s, &damping) == 0 &&
                 orca_session_get_calib_mode(s) == ORCA_MOTION_DAMPING, "RepRapFirmware's shared-frequency damping mode"))
        return false;
    const std::string reprap = slice("motion-damping.gcode");
    if (!require(reprap.find("M593 P\"ZVD\" F32.00") != std::string::npos && reprap.find("M593 P\"ZVD\" F89.00") == std::string::npos &&
                 sweeps(reprap, "M593", " S", 0.1, 0.4, 0.02), "RepRapFirmware damping ramps using one frequency"))
        return false;

    invalid = cornering;
    invalid.end = 0.301;
    if (!require(orca_session_set_option(s, "gcode_flavor", "marlin2") == 0 &&
                 orca_session_set_option(s, "machine_max_junction_deviation", "0.15") == 0 &&
                 orca_session_cornering_kind(s) == ORCA_CORNERING_JUNCTION_DEVIATION &&
                 orca_session_prepare_motion_calibration(s, &invalid) < 0 &&
                 orca_session_prepare_motion_calibration(s, &cornering) == 0 &&
                 orca_session_get_calib_mode(s) == ORCA_MOTION_CORNERING, "Marlin junction deviation and SCV-V2 model"))
        return false;
    const std::string marlin = slice("motion-cornering.gcode");
    if (!require(sweeps(marlin, "M205 J", " J", 0.1, 0.25, 0.02), "Marlin junction deviation ramps across the tower"))
        return false;

    if (!require(orca_session_set_option(s, "gcode_flavor", "marlin") == 0 &&
                 orca_session_prepare_motion_calibration(s, &frequency) < 0 &&
                 orca_session_get_calib_mode(s) == ORCA_MOTION_CORNERING,
                 "legacy Marlin rejects input shaping without replacing the active test"))
        return false;
    if (!require(orca_session_set_option(s, "gcode_flavor", "klipper") == 0 &&
                 orca_session_set_option(s, "belt_printer", "1") == 0 &&
                 orca_session_set_option(s, "belt_slice_rotation", "x") == 0 &&
                 orca_session_set_option(s, "belt_slice_rotation_angle", "45") == 0 &&
                 orca_session_prepare_motion_calibration(s, &frequency) == 0 &&
                 orca_session_get_object_option(s, 0, "enable_support", value, sizeof(value)) == 0 &&
                 std::string(value) == "1" &&
                 orca_session_get_object_option(s, 0, "brim_type", value, sizeof(value)) == 0 &&
                 std::string(value) == "no_brim", "tilted belt uses a per-object support wedge with vase mode"))
        return false;
    std::printf("PASS: bundled motion models, firmware validation, snapshot restore and native sweeps\n");
    return true;
}

static bool replace_project_plate_metadata(const std::filesystem::path &source,
                                           const std::filesystem::path &output,
                                           const std::string &metadata)
{
    mz_zip_archive reader{}, writer{};
    if (!mz_zip_reader_init_file(&reader, source.c_str(), 0))
        return false;
    if (!mz_zip_writer_init_file(&writer, output.c_str(), 0)) {
        mz_zip_reader_end(&reader);
        return false;
    }
    bool ok = true;
    bool replaced = false;
    for (mz_uint index = 0; ok && index < mz_zip_reader_get_num_files(&reader); ++index) {
        mz_zip_archive_file_stat file{};
        if (!mz_zip_reader_file_stat(&reader, index, &file)) {
            ok = false;
        } else if (!std::strcmp(file.m_filename, "Metadata/model_settings.config")) {
            ok = mz_zip_writer_add_mem(&writer, file.m_filename, metadata.data(), metadata.size(), MZ_DEFAULT_COMPRESSION);
            replaced = ok;
        } else {
            ok = mz_zip_writer_add_from_zip_reader(&writer, &reader, index);
        }
    }
    ok = ok && replaced && mz_zip_writer_finalize_archive(&writer);
    mz_zip_writer_end(&writer);
    mz_zip_reader_end(&reader);
    return ok;
}

static bool test_assembly_view(const std::string &directory, const char *resources)
{
    namespace fs = std::filesystem;
    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)> session(orca_session_create(resources), orca_session_destroy);
    auto *s = session.get();
    const auto require = [s](bool condition, const char *message) {
        if (!condition) std::fprintf(stderr, "Assembly %s: %s\n", message, orca_session_last_error(s));
        return condition;
    };
    const fs::path source = fs::path(directory) / "model-export.3mf";
    const fs::path snapshot = fs::path(directory) / "assembly-base.3mf";
    const fs::path fixture = fs::path(directory) / "assembly-poses.3mf";
    if (!require(s && orca_session_assembly_count(s) == 0 && orca_session_load_model(s, source.c_str()) == 0 &&
                 orca_session_capture_model_selection(s, 0, -1, 0, 0) == 0 &&
                 orca_session_paste_model_selection(s, 0) == 0 &&
                 orca_session_transform_selection(s, 0, -1, 1, ORCA_TRANSFORM_MOVE, 0, 31, 4, 2) == 0 &&
                 orca_session_set_object_instances(s, 0, 4) == 0 && orca_session_snapshot(s, snapshot.c_str()) == 0,
                 "writes two solids, modifier volumes and four copies to a native 3MF")) return false;

    mz_zip_archive archive{};
    if (!require(mz_zip_reader_init_file(&archive, snapshot.c_str(), 0), "opens the native snapshot")) return false;
    size_t size = 0;
    std::unique_ptr<void, decltype(&mz_free)> xml(
        mz_zip_reader_extract_file_to_heap(&archive, "Metadata/model_settings.config", &size, 0), mz_free);
    mz_zip_reader_end(&archive);
    if (!require(bool(xml), "reads desktop assembly metadata")) return false;
    std::string metadata(static_cast<const char *>(xml.get()), size);
    const std::string object_tag = "<object id=\"";
    const size_t object_tag_start = metadata.find(object_tag);
    const size_t assemble_start = metadata.find("<assemble>");
    const size_t assemble_end = metadata.find("</assemble>", assemble_start);
    if (!require(object_tag_start != std::string::npos && assemble_start != std::string::npos && assemble_end != std::string::npos,
                 "finds the desktop object and assembly elements")) return false;
    const size_t id_start = object_tag_start + object_tag.size();
    const size_t id_end = metadata.find('"', id_start);
    if (!require(id_end != std::string::npos, "reads the generated object ID")) return false;
    const std::string item = "<assemble_item object_id=\"" + metadata.substr(id_start, id_end - id_start) + "\" ";
    const std::string poses = "<assemble>\n" +
        item + R"(instance_id="0" transform="1 0 0 0 1 0 0 0 1 10 20 30" offset="1 2 3"/>)" + "\n" +
        item + R"(instance_id="1" transform="0 2 0 3 0 0 0 0 4 90 80 70" offset="7 11 13"/>)" + "\n" +
        item + R"(instance_id="2" transform="0 0 0 0 1 0 0 0 1 50 60 70" offset="0 0 0"/>)" + "\n</assemble>";
    metadata.replace(assemble_start, assemble_end + std::strlen("</assemble>") - assemble_start, poses);
    if (!require(replace_project_plate_metadata(snapshot, fixture, metadata) &&
                 orca_session_restore_snapshot(s, fixture.c_str()) == 0 && orca_session_object_volume_count(s, 0) == 4 &&
                 orca_session_model_part_count(s, 0) == 2 && orca_session_assembly_count(s) == 8,
                 "imports saved poses and enumerates only the solid parts of each linked instance")) return false;

    using Point = std::array<float, 3>;
    struct Part { std::vector<float> positions; std::vector<uint32_t> indices; Point explode{}; };
    std::array<Part, 8> parts;
    for (size_t i = 0; i < parts.size(); ++i) {
        float *positions = nullptr;
        uint32_t *indices = nullptr;
        size_t vertex_count = 0, index_count = 0;
        int object = -1, solid = -1, instance = -1;
        const int rc = orca_session_export_assembly_part(s, int(i), &positions, &vertex_count, &indices, &index_count,
            parts[i].explode.data(), &object, &solid, &instance);
        std::unique_ptr<float, decltype(&orca_free)> position_guard(positions, orca_free);
        std::unique_ptr<uint32_t, decltype(&orca_free)> index_guard(indices, orca_free);
        if (!require(rc == 0 && positions && indices && vertex_count == 8 && index_count == 36 &&
                     object == 0 && solid == int(i % 2) && instance == int(i / 2) &&
                     *std::max_element(indices, indices + index_count) < vertex_count,
                     "returns cube topology and solid-part ordinals in instance order")) return false;
        parts[i].positions.assign(positions, positions + 3 * vertex_count);
        parts[i].indices.assign(indices, indices + index_count);
    }
    const auto near = [](float a, float b) { return std::abs(a - b) < 0.002f; };
    const auto near_point = [&near](const Point &a, const Point &b) {
        return std::equal(a.begin(), a.end(), b.begin(), near);
    };
    const auto reflected_linear = [](const Point &p) { return Point{3 * p[1], 2 * p[0], 4 * p[2]}; };
    for (size_t i = 0; i < 2; ++i) {
        const Part &original = parts[i], &reflected = parts[i + 2];
        for (size_t p = 0; p < original.positions.size(); p += 3) {
            const auto &v = original.positions;
            const Point transformed = reflected_linear({v[p] - 10, v[p + 1] - 20, v[p + 2] - 30});
            if (!require(near_point({transformed[0] + 90, transformed[1] + 80, transformed[2] + 70},
                         {reflected.positions[p], reflected.positions[p + 1], reflected.positions[p + 2]}),
                         "uses the saved reflected, rotated and scaled pose at ratio 1")) return false;
        }
        for (size_t p = 0; p < original.indices.size(); p += 3)
            if (!require(reflected.indices[p] == original.indices[p] && reflected.indices[p + 1] == original.indices[p + 2] &&
                         reflected.indices[p + 2] == original.indices[p + 1], "preserves outward winding under reflection")) return false;
        const Point &v = original.explode;
        if (!require(near_point(reflected.explode, reflected_linear({v[0] + 6, v[1] + 9, v[2] + 10})),
                     "applies the combined linear transform to the saved explode offset")) return false;
    }
    if (!require(near_point({parts[1].explode[0] - parts[0].explode[0], parts[1].explode[1] - parts[0].explode[1],
                             parts[1].explode[2] - parts[0].explode[2]}, {31, 4, 2}),
                 "includes the volume's local offset in the explode vector")) return false;

    float *positions = nullptr;
    uint32_t *indices = nullptr;
    size_t vertex_count = 0, index_count = 0;
    const int rc = orca_session_export_object_mesh(s, 0, &positions, &vertex_count, &indices, &index_count);
    std::unique_ptr<float, decltype(&orca_free)> prepare_positions(positions, orca_free);
    std::unique_ptr<uint32_t, decltype(&orca_free)> prepare_indices(indices, orca_free);
    if (!require(rc == 0 && vertex_count == 8 * 8 && index_count == 8 * 36,
                 "editing geometry retains all eight solids")) return false;
    for (size_t i = 4; i < parts.size(); ++i)
        if (!require(std::equal(parts[i].positions.begin(), parts[i].positions.end(), positions + i * 24, near),
                     "singular and uninitialized assembly poses fall back to editing coordinates")) return false;
    if (!require(orca_session_add_primitive(s, 0, 3, 4, 5) == 1 && orca_session_assembly_count(s) == 9,
                 "count includes solid parts across objects")) return false;
    int other_object = -1;
    const int last = orca_session_export_assembly_part(s, 8, &positions, &vertex_count, &indices, &index_count,
                                                      nullptr, &other_object, nullptr, nullptr);
    std::unique_ptr<float, decltype(&orca_free)> last_positions(positions, orca_free);
    std::unique_ptr<uint32_t, decltype(&orca_free)> last_indices(indices, orca_free);
    if (!require(last == 0 && other_object == 1, "returns the second object with optional metadata omitted") ||
        !require(orca_session_export_assembly_part(s, 9, &positions, &vertex_count, &indices, &index_count,
                    nullptr, nullptr, nullptr, nullptr) < 0 && !positions && !indices && vertex_count == 0 && index_count == 0,
                 "rejects an out-of-range part without returning partial buffers")) return false;
    std::puts("PASS: native assembly poses, offsets, reflected meshes and current-transform fallback");
    return true;
}

static bool test_opened_project_plates(orca_session_t *source, orca_session_t *opened,
                                      const std::filesystem::path &outputs,
                                      const std::filesystem::path &archive,
                                      const std::filesystem::path &original_plate,
                                      const std::string &archive_metadata)
{
    namespace fs = std::filesystem;
    const auto require = [opened](bool condition, const char *label) {
        if (!condition)
            std::fprintf(stderr, "Open multi-plate project %s: %s\n", label, orca_session_last_error(opened));
        return condition;
    };
    const auto metadata = [opened] {
        const char *value = orca_session_opened_plates_json(opened);
        return value ? std::string(value) : std::string();
    };
    const auto same_center = [](orca_session_t *first, int first_copy, orca_session_t *second, int second_copy) {
        std::array<float, 3> a{}, b{};
        if (orca_session_object_instance_center(first, 0, first_copy, a.data()) != 0 ||
            orca_session_object_instance_center(second, 0, second_copy, b.data()) != 0)
            return false;
        return std::equal(a.begin(), a.end(), b.begin(), [](float x, float y) { return std::abs(x - y) < 0.01f; });
    };
    const auto setup = [](const fs::path &directory) { return fs::create_directory(directory); };
    const fs::path staged = outputs / "open-plates";
    const fs::path later_staged = outputs / "open-later-plates";
    const fs::path rejected = outputs / "rejected-plates";
    const std::string saved = original_plate.string();
    if (!require(setup(staged) && setup(later_staged) && setup(rejected), "create empty staging directories"))
        return false;

    const std::string empty = R"({"name":"","occupied":false})";
    const std::string full = R"({"name":"","occupied":true})";
    if (!require(orca_session_open_project(opened, archive.c_str(), staged.c_str()) == 0 &&
                 metadata() == "{\"active\":0,\"plates\":[" + full + "," + empty + "," + full + "]}" &&
                 orca_session_object_count(opened) == 1 &&
                 orca_session_object_instance_count(opened, 0) == 2 &&
                 orca_session_object_volume_count(opened, 0) == 3 &&
                 same_center(source, 0, opened, 0) && same_center(source, 1, opened, 1) &&
                 !fs::exists(staged / "0.3mf") && !fs::exists(staged / "1.3mf") &&
                 fs::is_regular_file(staged / "2.3mf"), "keep geometry, both linked copies and the blank plate"))
        return false;

    const auto leaf_start = archive_metadata.find("<model_instance>");
    const auto leaf_end = archive_metadata.find("</model_instance>", leaf_start);
    const auto name = archive_metadata.find(R"(key="plater_name" value="")");
    if (!require(leaf_start != std::string::npos && leaf_end != std::string::npos && name != std::string::npos,
                 "generated desktop membership fixture"))
        return false;
    const size_t leaf_size = leaf_end + std::strlen("</model_instance>") - leaf_start;
    const fs::path duplicate = outputs / "duplicate-membership.3mf";
    const fs::path unassigned = outputs / "unassigned-membership.3mf";
    const fs::path named = outputs / "named-plate.3mf";
    auto duplicate_xml = archive_metadata;
    duplicate_xml.insert(leaf_start, archive_metadata.substr(leaf_start, leaf_size));
    auto unassigned_xml = archive_metadata;
    unassigned_xml.erase(leaf_start, leaf_size);
    auto named_xml = archive_metadata;
    named_xml.replace(name, std::strlen(R"(key="plater_name" value="")"), "key=\"plater_name\" value=\"Café\"");
    if (!require(replace_project_plate_metadata(archive, duplicate, duplicate_xml) &&
                 replace_project_plate_metadata(archive, unassigned, unassigned_xml) &&
                 replace_project_plate_metadata(archive, named, named_xml), "write named, duplicate and unassigned fixtures"))
        return false;

    const std::string previous = metadata();
    for (const auto &invalid : {duplicate, unassigned}) {
        if (!require(orca_session_open_project(opened, invalid.c_str(), rejected.c_str()) < 0 &&
                     fs::is_empty(rejected) && metadata() == previous &&
                     orca_session_object_count(opened) == 1 && orca_session_object_instance_count(opened, 0) == 2 &&
                     same_center(source, 0, opened, 0), "invalid membership leaves previous model and metadata intact"))
            return false;
    }
    if (!require(orca_session_open_project(opened, named.c_str(), rejected.c_str()) == 0 &&
                 metadata().find(R"("name":"Café")") != std::string::npos, "preserve UTF-8 plate names"))
        return false;

    const fs::path late = outputs / "late-active.3mf";
    const char *plates[] = {nullptr, nullptr, nullptr, saved.c_str()};
    if (!require(orca_session_export_models(source, ORCA_MODEL_EXPORT_GENERIC_3MF, plates, 4, 2, late.c_str()) == 0 &&
                 orca_session_open_project(opened, late.c_str(), later_staged.c_str()) == 0 &&
                 metadata() == "{\"active\":2,\"plates\":[" + empty + "," + empty + "," + full + "," + full + "]}" &&
                 same_center(source, 0, opened, 0) && same_center(source, 1, opened, 1) &&
                 fs::is_regular_file(later_staged / "3.3mf"), "activate the first occupied plate and rebase both grid coordinates"))
        return false;
    std::array<float, 3> inactive_center{}, expected_center{};
    if (!require(orca_session_restore_snapshot(opened, (later_staged / "3.3mf").c_str()) == 0 &&
                 orca_session_object_count(opened) == 1 && orca_session_object_instance_count(opened, 0) == 1 &&
                 orca_session_object_volume_count(opened, 0) == 3 &&
                 orca_session_object_instance_center(opened, 0, 0, inactive_center.data()) == 0 &&
                 orca_session_open_project(opened, original_plate.c_str(), nullptr) == 0 && metadata().empty() &&
                 orca_session_object_instance_center(opened, 0, 0, expected_center.data()) == 0 &&
                 std::equal(inactive_center.begin(), inactive_center.end(), expected_center.begin(),
                            [](float x, float y) { return std::abs(x - y) < 0.01f; }),
                 "restored inactive snapshot matches its original local placement"))
        return false;
    std::puts("PASS: desktop multi-plate membership, named and blank slots, local placements, and atomic rejection");
    return true;
}

static bool test_saved_project_plates(orca_session_t *active, orca_session_t *other,
                                      const std::filesystem::path &outputs,
                                      const std::filesystem::path &original_plate)
{
    namespace fs = std::filesystem;
    const auto require = [active, other](bool condition, const char *label) {
        if (!condition)
            std::fprintf(stderr, "Save multi-plate project %s: %s / %s\n", label,
                         orca_session_last_error(active), orca_session_last_error(other));
        return condition;
    };
    const fs::path staged = outputs / "reopen-desktop-project";
    const fs::path override_plate = outputs / "override-plate.3mf";
    const fs::path project = outputs / "desktop-project.3mf";
    const char *names[] = {"Active", "Empty", "Café & tea"};
    if (!require(fs::create_directory(staged) &&
                 orca_session_restore_snapshot(other, original_plate.c_str()) == 0 &&
                 orca_session_set_option(other, "skirt_start_angle", "22.5") == 0 &&
                 orca_session_set_layer_action(other, 0.4, ORCA_LAYER_CUSTOM, 0, "; Check fixture") == 0 &&
                 orca_session_snapshot(other, override_plate.c_str()) == 0, "write an independently configured plate"))
        return false;
    const char *snapshots[] = {nullptr, nullptr, override_plate.c_str()};
    if (!require(orca_session_save_project(active, project.c_str(), snapshots, names, 3, 0) == 0 &&
                 orca_session_save_project(active, project.c_str(), snapshots, names, 3, 0) < 0 &&
                 orca_session_object_instance_count(active, 0) == 2,
                 "write one editable project without overwriting or changing the current model"))
        return false;

    mz_zip_archive archive{};
    if (!require(mz_zip_reader_init_file(&archive, project.c_str(), 0), "inspect the project archive"))
        return false;
    size_t size = 0;
    std::unique_ptr<void, decltype(&mz_free)> config(
        mz_zip_reader_extract_file_to_heap(&archive, "Metadata/project_settings.config", &size, 0), mz_free);
    mz_zip_reader_end(&archive);
    if (!require(config && std::string(static_cast<const char *>(config.get()), size).find("model-export-private-") == std::string::npos,
                 "project copy excludes live printer credentials") ||
        !require(orca_session_open_project(other, project.c_str(), staged.c_str()) == 0,
                 "reopen the saved desktop project"))
        return false;
    const char *layout = orca_session_opened_plates_json(other);
    char value[96]{};
    if (!require(layout && std::strstr(layout, R"("name":"Café & tea","occupied":true)") &&
                 std::strstr(layout, R"("name":"Empty","occupied":false)") &&
                 orca_session_object_instance_count(other, 0) == 2 &&
                 orca_session_restore_snapshot(other, (staged / "2.3mf").c_str()) == 0 &&
                 orca_session_get_option(other, "skirt_start_angle", value, sizeof(value)) == 0 &&
                 std::abs(std::strtod(value, nullptr) - 22.5) < 1e-6,
                 "restore names, blank slots and plate overrides"))
        return false;
    const char *events = orca_session_layer_actions_json(other);
    if (!require(events && std::strstr(events, "Check fixture"), "restore per-plate layer events"))
        return false;

    const fs::path incompatible = outputs / "different-process.3mf";
    const fs::path rejected = outputs / "incompatible-project.3mf";
    if (!require(orca_session_set_option(other, "layer_height", "0.33") == 0 &&
                 orca_session_snapshot(other, incompatible.c_str()) == 0, "write incompatible process settings"))
        return false;
    const char *different[] = {nullptr, incompatible.c_str()};
    if (!require(orca_session_save_project(active, rejected.c_str(), different, nullptr, 2, 0) == 1 &&
                 !fs::exists(rejected) && orca_session_object_instance_count(active, 0) == 2,
                 "direct incompatible settings to separate files without writing or mutating the session"))
        return false;

    const fs::path blank = outputs / "blank-active-project.3mf";
    const fs::path blank_staging = outputs / "reopen-blank-active";
    const char *inactive_only[] = {nullptr, nullptr, original_plate.c_str()};
    if (!require(orca_session_clear_model(other) == 0 &&
                 orca_session_save_project(other, blank.c_str(), inactive_only, names, 3, 0) == 0 &&
                 fs::create_directory(blank_staging) &&
                 orca_session_open_project(other, blank.c_str(), blank_staging.c_str()) == 0 &&
                 orca_session_opened_plates_json(other) &&
                 std::strstr(orca_session_opened_plates_json(other), R"("active":2)") &&
                 orca_session_object_instance_count(other, 0) == 1,
                 "save occupied snapshots while the active plate is empty"))
        return false;
    std::puts("PASS: one desktop project round-trips named plates, overrides, layers and fallback");
    return true;
}

static bool test_model_exports(const std::string &directory, const char *resources)
{
    namespace fs = std::filesystem;
    using Session = std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>;
    Session source(orca_session_create(resources), orca_session_destroy);
    Session reloaded(orca_session_create(resources), orca_session_destroy);
    if (!source || !reloaded) return false;
    auto require = [&](bool condition, const char *label) {
        if (!condition)
            std::fprintf(stderr, "Model export %s: %s / %s\n", label,
                         orca_session_last_error(source.get()), orca_session_last_error(reloaded.get()));
        return condition;
    };
    const std::string fixture = directory + "/model-export.3mf";
    const fs::path outputs = fs::path(directory) / "model-exports";
    fs::remove_all(outputs);
    fs::create_directory(outputs);
    const fs::path snapshot = outputs / "plate.3mf";
    if (!require(orca_session_export_models(source.get(), ORCA_MODEL_EXPORT_STL, nullptr, 1, 0,
                                            (outputs / "empty.stl").c_str()) < 0 &&
                 !fs::exists(outputs / "empty.stl"), "reject empty export") ||
        !require(orca_session_load_model(source.get(), fixture.c_str()) == 0 &&
                 orca_session_object_volume_count(source.get(), 0) == 3 &&
                 orca_session_model_part_count(source.get(), 0) == 1 &&
                 orca_session_snapshot(source.get(), snapshot.c_str()) == 0, "load modifier fixture") ||
        !require(orca_session_scale_object_axes(source.get(), 0, 1.5f, 1, 1) == 0 &&
                 orca_session_rotate_object_z(source.get(), 0, 90) == 0 &&
                 orca_session_mirror_object(source.get(), 0, 1) == 0 &&
                 orca_session_set_object_instances(source.get(), 0, 2) == 0 &&
                 orca_session_set_option(source.get(), "printhost_apikey", "model-export-private-key") == 0 &&
                 orca_session_set_option(source.get(), "flashforge_serial_number", "model-export-private-serial") == 0,
                 "transform repeated copies"))
        return false;

    const char *saved_plates[] = {nullptr, nullptr, snapshot.c_str()};
    auto export_models = [&](orca_model_export_format_t format, const fs::path &path) {
        return orca_session_export_models(source.get(), format, saved_plates, 3, 0, path.c_str());
    };
    auto read_mesh = [&](const fs::path &path, float expected_volume) {
        float volume = 0;
        return orca_session_load_model(reloaded.get(), path.c_str()) == 0 &&
            orca_session_model_info(reloaded.get(), nullptr, &volume) == 0 &&
            std::abs(volume - expected_volume) < 5;
    };
    // The negative cube removes 10 × 15 × 15 mm³. The active plate
    // has two copies scaled by 1.5. The saved plate has one unscaled copy.
    constexpr float single = 20 * 20 * 20 - 10 * 15 * 15;
    constexpr float copies = single * 1.5f * 2;
    for (bool drc : {false, true}) {
        const char *extension = drc ? ".drc" : ".stl";
        const fs::path combined = outputs / (std::string("all") + extension);
        const fs::path separate = outputs / (drc ? "drcs" : "stls");
        if (!require(export_models(drc ? ORCA_MODEL_EXPORT_DRC : ORCA_MODEL_EXPORT_STL, combined) == 0 &&
                     read_mesh(combined, single + copies), "combined mesh with copies, negative parts and modifiers") ||
            !require(export_models(drc ? ORCA_MODEL_EXPORT_DRCS : ORCA_MODEL_EXPORT_STLS, separate) == 0 &&
                     read_mesh(separate / (std::string("Export cube") + extension), copies) &&
                     read_mesh(separate / (std::string("Export cube(1)") + extension), single),
                     "per-object meshes with collision-safe names and copies"))
            return false;
    }

    // An anisotropic cube makes the precision observable after decoding. With
    // 8 bits Draco uses a shared 47/255 mm step, which changes its Z extent.
    Session precision(orca_session_create(resources), orca_session_destroy);
    constexpr float fixture_width = 47.f, fixture_height = 2.718f;
    const float quantized_height = std::round(fixture_height * 255 / fixture_width) * fixture_width / 255;
    const auto draco_export = [&](orca_model_export_format_t format, const fs::path &path, int bits) {
        const int rc = orca_session_export_models_with_draco_bits(precision.get(), format, nullptr, 1, 0, path.c_str(), bits);
        if (rc != 0 && (bits == 8 || bits == 30))
            std::fprintf(stderr, "Draco export at %d bits: %s\n", bits, orca_session_last_error(precision.get()));
        return rc;
    };
    const auto has_height = [&](const fs::path &path, float expected) {
        float low = 0, high = 0;
        return orca_session_load_model(reloaded.get(), path.c_str()) == 0 &&
            orca_session_model_bounds(reloaded.get(), nullptr, nullptr, &low, nullptr, nullptr, &high) == 0 &&
            std::abs((high - low) - expected) < 0.002f;
    };
    const fs::path lossless = outputs / "lossless.drc", coarse = outputs / "8-bit.drc";
    const fs::path fine = outputs / "30-bit.drc", coarse_parts = outputs / "8-bit-parts";
    const fs::path invalid_drc = outputs / "invalid.drc", invalid_drcs = outputs / "invalid-drcs";
    if (!require(precision && orca_session_add_primitive(precision.get(), 0, fixture_width, 12.345f, fixture_height) == 0 &&
                 orca_session_export_models(precision.get(), ORCA_MODEL_EXPORT_DRC, nullptr, 1, 0, lossless.c_str()) == 0 &&
                 has_height(lossless, fixture_height), "legacy Draco export preserves full precision") ||
        !require(draco_export(ORCA_MODEL_EXPORT_DRC, coarse, 8) == 0 && has_height(coarse, quantized_height) &&
                 draco_export(ORCA_MODEL_EXPORT_DRCS, coarse_parts, 8) == 0 &&
                 has_height(coarse_parts / "Cube.drc", quantized_height), "both Draco export modes quantize positions") ||
        !require(draco_export(ORCA_MODEL_EXPORT_DRC, fine, 30) == 0 && has_height(fine, fixture_height),
                 "maximum Draco bit depth preserves geometry within the test tolerance") ||
        !require(draco_export(ORCA_MODEL_EXPORT_DRC, invalid_drc, 7) < 0 && !fs::exists(invalid_drc) &&
                 draco_export(ORCA_MODEL_EXPORT_DRCS, invalid_drcs, 31) < 0 && !fs::exists(invalid_drcs),
                 "reject out-of-range Draco bit depths before writing"))
        return false;

    const fs::path generic = outputs / "generic.3mf";
    const fs::path invalid = outputs / "invalid";
    const std::string missing = (outputs / "missing.3mf").string();
    const char *broken_plates[] = {nullptr, missing.c_str()};
    if (!require(orca_session_export_models(source.get(), ORCA_MODEL_EXPORT_STLS, broken_plates, 2, 0,
                                            invalid.c_str()) < 0 && !fs::exists(invalid),
                 "missing plate leaves no partial export") ||
        !require(export_models(ORCA_MODEL_EXPORT_GENERIC_3MF, generic) == 0 &&
                 export_models(ORCA_MODEL_EXPORT_GENERIC_3MF, generic) < 0 &&
                 orca_session_load_model(reloaded.get(), generic.c_str()) == 0 &&
                 orca_session_object_count(reloaded.get()) == 2 &&
                 orca_session_object_instance_count(reloaded.get(), 0) == 2 &&
                 orca_session_object_volume_count(reloaded.get(), 0) == 3 &&
                 orca_session_object_volume_count(reloaded.get(), 1) == 3,
                 "generic 3MF preserves copies and modifier types"))
        return false;

    mz_zip_archive archive{};
    if (!require(mz_zip_reader_init_file(&archive, generic.c_str(), 0), "read generic archive"))
        return false;
    auto entry = [&](const char *name) {
        size_t size = 0;
        std::unique_ptr<void, decltype(&mz_free)> bytes(
            mz_zip_reader_extract_file_to_heap(&archive, name, &size, 0), mz_free);
        return bytes ? std::string(static_cast<const char *>(bytes.get()), size) : std::string();
    };
    const auto geometry = entry("3D/3dmodel.model");
    const auto settings = entry("Metadata/project_settings.config");
    const auto model_settings = entry("Metadata/model_settings.config");
    mz_zip_reader_end(&archive);
    char original[128]{};
    if (!require(!geometry.empty() && geometry.find("requiredextensions=") == std::string::npos &&
                 !settings.empty() && settings.find("model-export-private-") == std::string::npos &&
                 orca_session_get_option(source.get(), "printhost_apikey", original, sizeof(original)) == 0 &&
                 std::string(original) == "model-export-private-key",
                 "generic core model, scrubbed credentials and preserved editing session"))
        return false;

    if (!test_opened_project_plates(source.get(), reloaded.get(), outputs, generic, snapshot, model_settings) ||
        !test_saved_project_plates(source.get(), reloaded.get(), outputs, snapshot))
        return false;

    // Desktop's published format is tag-less and carries only an explicit
    // payload, separate from the editable project and its printer credentials.
    const fs::path published = outputs / "published.3mf";
    if (!require(orca_session_set_option(source.get(), "layer_height", "0.27") == 0, "change layer height"))
        return false;
    const char *menu = orca_session_publish_options(source.get());
    if (!require(menu && std::strstr(menu, "layer_height") && !std::strstr(menu, "model-export-private-"),
                 "review actual publishable settings without host credentials"))
        return false;
    for (const char *invalid : {
             R"({"keys":["printhost_apikey"],"materials":[]})",
             R"({"keys":["inherits"],"materials":[]})",
             R"({"keys":["layer_height","layer_height"],"materials":[]})",
             R"({"keys":[],"materials":[{"slot":-1,"keys":[],"full":true}]})"}) {
        if (!require(orca_session_publish_3mf(source.get(), published.c_str(), invalid) < 0 &&
                     !fs::exists(published), "reject invalid published settings before writing"))
            return false;
    }
    const char *selection = R"({"keys":["layer_height"],"materials":[{"slot":0,"keys":[],"full":false,"publish_color":true,"publish_type":true}]})";
    archive = {};
    if (!require(orca_session_publish_3mf(source.get(), published.c_str(), selection) == 0 &&
                 orca_session_publish_3mf(source.get(), published.c_str(), selection) < 0 &&
                 mz_zip_reader_init_file(&archive, published.c_str(), 0), "create one protected published copy"))
        return false;
    const auto xml = entry("3D/3dmodel.model");
    const auto local = entry("Metadata/model_settings.config");
    const bool omitted_project = mz_zip_reader_locate_file(&archive, "Metadata/project_settings.config", nullptr, 0) < 0;
    mz_zip_reader_end(&archive);
    if (!require(omitted_project && xml.find("orca_published_keys") != std::string::npos &&
                 xml.find("orca_published_material_keys") != std::string::npos &&
                 xml.find("orca_published_config") != std::string::npos &&
                 xml.find("layer_height = 0.27") != std::string::npos &&
                 xml.find("wall_loops = ") == std::string::npos &&
                 xml.find("model-export-private-") == std::string::npos &&
                 local.find("model-export-private-") == std::string::npos &&
                 orca_session_object_volume_count(source.get(), 0) == 3,
                 "match desktop publish envelope, filter payload and keep live volumes"))
        return false;
    char height[64]{}, walls[64]{};
    if (!require(orca_session_set_option(reloaded.get(), "layer_height", "0.19") == 0 &&
                 orca_session_set_option(reloaded.get(), "wall_loops", "7") == 0 &&
                 orca_session_open_project(reloaded.get(), published.c_str(), nullptr) == 0 &&
                 orca_session_import_notice(reloaded.get()) != nullptr &&
                 orca_session_get_option(reloaded.get(), "layer_height", height, sizeof(height)) == 0 &&
                 std::abs(std::atof(height) - 0.27) < 0.0001 &&
                 orca_session_get_option(reloaded.get(), "wall_loops", walls, sizeof(walls)) == 0 &&
                 std::atoi(walls) == 7, "apply published layer height without overwriting the receiving wall count"))
        return false;
    if (!require(orca_session_set_option(reloaded.get(), "layer_height", "0.19") == 0 &&
                 orca_session_add_model_geometry(reloaded.get(), published.c_str()) == 0 &&
                 orca_session_import_notice(reloaded.get()) == nullptr &&
                 orca_session_get_option(reloaded.get(), "layer_height", height, sizeof(height)) == 0 &&
                 std::abs(std::atof(height) - 0.19) < 0.0001, "geometry-only import must ignore published metadata"))
        return false;
    std::printf("PASS: selective published 3MF, excluded settings and credentials, protected destination\n");

    const fs::path project = outputs / "editable.3mf";
    archive = {};
    if (!require(orca_session_save_3mf(source.get(), project.c_str()) == 0 &&
                 mz_zip_reader_init_file(&archive, project.c_str(), 0), "open editable 3MF"))
        return false;
    const auto config = entry("Metadata/Slic3r_PE.config");
    const auto objects = entry("Metadata/Slic3r_PE_model.config");
    mz_zip_reader_end(&archive);
    if (!require(!config.empty() && !objects.empty() && config.find("model-export-private-") == std::string::npos &&
                 objects.find("model-export-private-") == std::string::npos &&
                 orca_session_get_option(source.get(), "printhost_apikey", original, sizeof(original)) == 0 &&
                 std::string(original) == "model-export-private-key", "editable project excludes credentials"))
        return false;
    std::printf("PASS: all five model exports, transformed copies, negative parts, modifiers and inactive plates\n");
    return true;
}

static bool test_simplify_detail(const char *resources)
{
    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)> session(orca_session_create(resources), orca_session_destroy);
    auto *s = session.get();
    const auto require = [s](bool condition, const char *message) {
        if (!condition) std::fprintf(stderr, "Simplify detail %s: %s\n", message, orca_session_last_error(s));
        return condition;
    };
    const auto faces = [s](int object, int instance, int part) {
        orca_selection_info info{};
        return orca_session_selection_info(s, object, instance, part, &info) == 0 ? info.triangles : uint64_t(0);
    };
    if (!require(s && orca_session_add_primitive(s, 1, 20, 20, 20) == 0 &&
                 orca_session_capture_model_selection(s, 0, -1, 0, 0) == 0 &&
                 orca_session_paste_model_selection(s, 0) == 0 && orca_session_model_part_count(s, 0) == 2 &&
                 orca_session_set_object_instances(s, 0, 2) == 0 && orca_session_paint_fill(s, 0, 0, 1) > 0,
                 "creates two identical painted cylinder parts shared by linked copies")) return false;
    const uint64_t original = faces(0, 0, 0);
    if (!require(original > 64 && faces(0, 0, 1) == original &&
                 orca_session_simplify_part_detail(s, -1, 0, 2) < 0 &&
                 orca_session_simplify_part_detail(s, 0, 2, 2) < 0 &&
                 orca_session_simplify_part_detail(s, 0, 0, 5) < 0 && faces(0, 0, 0) == original,
                 "rejects invalid selection and detail without changing the mesh")) return false;

    const int high = orca_session_simplify_part_detail(s, 0, 0, 0);
    const uint64_t high_faces = faces(0, 0, 0);
    if (!require(high >= 0 && high_faces == (high == 0 ? original : uint64_t(high)) &&
                 high_faces > 0 && high_faces <= original && faces(0, 0, 1) == original,
                 "Extra high simplifies only the requested part")) return false;
    const int low = orca_session_simplify_part_detail(s, 0, 1, 4);
    int painted = 0;
    if (!require(low > 0 && uint64_t(low) < high_faces && faces(0, 0, 0) == high_faces &&
                 faces(0, 0, 1) == uint64_t(low) && faces(0, 1, 1) == uint64_t(low) &&
                 orca_session_paint_stats(s, 0, 0, 1, &painted) == 0 && uint64_t(painted) == high_faces + uint64_t(low),
                 "Extra low collapses more triangles and preserves paint and linked geometry")) return false;
    if (!require(orca_session_add_primitive(s, 0, 20, 20, 20) == 1 && faces(1, 0, 0) == 12 &&
                 orca_session_simplify_part_detail(s, 1, 0, 0) == 0 && faces(1, 0, 0) == 12,
                 "an already simple cube reports no change at Extra high")) return false;
    std::puts("PASS: Simplify Detail level thresholds, part scope, linked copies and paint");
    return true;
}

static bool test_model_clipboard(const std::string &directory, const char *resources,
                                 const std::string &preview_file)
{
    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
        session(orca_session_create(resources), orca_session_destroy);
    if (!session) return false;
    auto *s = session.get();
    auto require = [s](bool condition, const char *message) {
        if (!condition)
            std::fprintf(stderr, "Model clipboard %s: %s\n", message, orca_session_last_error(s));
        return condition;
    };

    const std::string model = directory + "/model-export.3mf";
    const std::string source_plate = directory + "/clipboard-source.3mf";
    const std::string destination_plate = directory + "/clipboard-destination.3mf";
    float before[2][3]{}, after[2][3]{};
    char value[64]{};
    int painted = 0;
    if (!require(orca_session_paste_model_selection(s, -1) < 0 &&
                 orca_session_load_model(s, model.c_str()) == 0 &&
                 orca_session_set_override(s, 0, 0, 0, "wall_loops", "5") == 0 &&
                 orca_session_set_override(s, 0, 1, 0, "wall_loops", "7") == 0 &&
                 orca_session_paint_fill(s, 0, 1, 1) >= 0 &&
                 orca_session_set_object_instances(s, 0, 2) == 0 &&
                 orca_session_rotate_object_z(s, 0, 37) == 0 &&
                 orca_session_object_instance_center(s, 0, 0, before[0]) == 0 &&
                 orca_session_object_instance_center(s, 0, 1, before[1]) == 0 &&
                 orca_session_snapshot(s, source_plate.c_str()) == 0 &&
                 orca_session_load_gcode(s, preview_file.c_str()) == 0,
                 "create source with copies, modifiers, annotations and overrides") ||
        !require(orca_session_capture_model_selection(s, 0, -1, -1, 0) == 0 &&
                 orca_session_preview_metadata_json(s) != nullptr &&
                 orca_session_object_count(s) == 1 &&
                 orca_session_set_override(s, 0, 0, 0, "wall_loops", "3") == 0 &&
                 orca_session_paint_clear(s, 0, 1) == 0 &&
                 orca_session_clear_model(s) == 0 &&
                 orca_session_set_option(s, "layer_height", "0.27") == 0 &&
                 orca_session_paste_model_selection(s, -1) == 0 &&
                 orca_session_object_volume_count(s, 0) == 3 &&
                 orca_session_object_instance_count(s, 0) == 2 &&
                 orca_session_get_option(s, "layer_height", value, sizeof(value)) == 0 &&
                 std::abs(std::strtod(value, nullptr) - 0.27) < 1e-6 &&
                 orca_session_get_override(s, 0, 0, 0, "wall_loops", value, sizeof(value)) == 0 &&
                 std::string(value) == "5" &&
                 orca_session_get_override(s, 0, 1, 0, "wall_loops", value, sizeof(value)) == 0 &&
                 std::string(value) == "7" &&
                 orca_session_paint_stats(s, 0, 1, 1, &painted) == 0 && painted > 0 &&
                 orca_session_object_instance_center(s, 0, 0, after[0]) == 0 &&
                 orca_session_object_instance_center(s, 0, 1, after[1]) == 0,
                 "paste into an empty plate without replacing its global settings"))
        return false;
    for (size_t axis = 0; axis < 3; ++axis)
        if (!require(std::abs((before[1][axis] - before[0][axis]) - (after[1][axis] - after[0][axis])) < 0.001f,
                     "retain linked copies' relative transforms"))
            return false;

    if (!require(orca_session_snapshot(s, destination_plate.c_str()) == 0 &&
                 orca_session_load_gcode(s, preview_file.c_str()) == 0 &&
                 orca_session_capture_model_selection(s, 0, 1, -1, 1) == 0 &&
                 orca_session_preview_metadata_json(s) == nullptr &&
                 orca_session_object_instance_count(s, 0) == 1 &&
                 orca_session_restore_snapshot(s, destination_plate.c_str()) == 0 &&
                 orca_session_object_instance_count(s, 0) == 2 &&
                 orca_session_load_gcode(s, preview_file.c_str()) == 0 &&
                 orca_session_paste_model_selection(s, -1) == 1 &&
                 orca_session_preview_metadata_json(s) == nullptr &&
                 orca_session_object_instance_count(s, 1) == 1 &&
                 orca_session_paste_model_selection(s, -1) == 2 &&
                 orca_session_paint_clear(s, 1, 1) == 0 &&
                 orca_session_paint_stats(s, 2, 1, 1, &painted) == 0 && painted > 0 &&
                 orca_session_restore_snapshot(s, source_plate.c_str()) == 0 &&
                 orca_session_paste_model_selection(s, -1) == 1 &&
                 orca_session_object_instance_count(s, 0) == 2 &&
                 orca_session_object_instance_count(s, 1) == 1,
                 "cut one copy, restore snapshots, and paste independently on both plates"))
        return false;

    const std::string parts = directory + "/part-names.STP";
    if (!require(orca_session_load_model(s, parts.c_str()) == 0 &&
                 orca_session_model_part_count(s, 0) == 3 &&
                 orca_session_set_override(s, 0, 1, 1, "wall_loops", "8") == 0 &&
                 orca_session_capture_model_selection(s, 0, -1, 1, 1) == 0 &&
                 orca_session_model_part_count(s, 0) == 2 &&
                 orca_session_capture_model_selection(s, 0, -1, 99, 1) < 0 &&
                 orca_session_model_part_count(s, 0) == 2 &&
                 orca_session_paste_model_selection(s, -1) < 0 &&
                 orca_session_add_primitive(s, 0, 5, 5, 5) == 1 &&
                 orca_session_paste_model_selection(s, 1) == 1 &&
                 orca_session_model_part_count(s, 1) == 2 &&
                 orca_session_get_override(s, 1, 1, 1, "wall_loops", value, sizeof(value)) == 0 &&
                 std::string(value) == "8",
                 "paste a distinct solid part onto another object with its own settings"))
        return false;

    if (!require(orca_session_capture_model_selection(s, -1, -1, -1, 1) == 0 &&
                 orca_session_object_count(s) == 0 &&
                 orca_session_paste_model_selection(s, -1) == 0 &&
                 orca_session_object_count(s) == 2, "cut and paste All"))
        return false;

    std::printf("PASS: native model clipboard, independent copies, preserved overrides and annotations, and plate transfer\n");
    return true;
}

static bool test_collision_volume_preview(const char *resources)
{
    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
        session(orca_session_create(resources), orca_session_destroy);
    if (!session)
        return false;
    auto *s = session.get();
    auto set = [s](const char *key, const char *value) {
        if (orca_session_set_option(s, key, value) == 0)
            return true;
        std::fprintf(stderr, "Collision preview fixture %s: %s\n", key, orca_session_last_error(s));
        return false;
    };
    auto array = [s](const char *key) {
        std::vector<double> values;
        const char *raw = orca_session_collision_volume_preview_json(s);
        if (!raw)
            return values;
        const std::string json(raw);
        const auto field = json.find(std::string("\"") + key + "\":[");
        if (field == std::string::npos)
            return values;
        std::istringstream tokens(json.substr(json.find('[', field) + 1));
        for (double value; tokens >> value;) {
            values.push_back(value);
            char delimiter = 0;
            tokens >> delimiter;
            if (delimiter != ',')
                break;
        }
        return values;
    };
    const char *default_volume = "10x10,20x10,20x20,10x20";
    const char *concave_raised = "30..50;25x10,45x10,45x15,35x15,35x25,25x25";
    const std::string two_volumes = std::string(default_volume) + "|" + concave_raised;
    if (!set("printable_height", "100") || !set("bed_exclude_area", "70x70,80x70,80x80,70x80") ||
        !set("bed_exclude_volume_mode", "shared") || !set("bed_exclude_volumes", two_volumes.c_str()))
        return false;

    auto positions = array("positions");
    bool full_height = false, raised_floor = false, raised_cap = false;
    for (size_t i = 0; i + 2 < positions.size(); i += 3) {
        const double x = positions[i], z = positions[i + 2];
        if (x >= 70.)
            return false; // legacy material keep-out is omitted
        full_height |= x <= 20. && std::abs(z - 100.) < 1e-6;
        raised_floor |= x >= 25. && std::abs(z - 30.) < 1e-6;
        raised_cap |= x >= 25. && std::abs(z - 50.) < 1e-6;
    }
    if (!full_height || !raised_floor || !raised_cap || array("indices").size() != 78 ||
        array("footprint").size() != 60 || orca_session_object_count(s) != 0)
        return false;

    if (!set("bed_exclude_volumes", default_volume) || !set("nozzle_diameter", "0.4,0.4") ||
        !set("extruder_offset", "0x0,7x5") || !set("bed_exclude_volume_mode", "toolhead_offset"))
        return false;
    positions = array("positions");
    bool shifted = false;
    for (size_t i = 0; i + 2 < positions.size(); i += 3)
        shifted |= std::abs(positions[i] - 27.) < 1e-6 && std::abs(positions[i + 1] - 25.) < 1e-6;
    if (!shifted || array("indices").size() != 60 || array("colors").size() != 64)
        return false;
    std::printf("PASS: native full Z range, concave cap, nozzle offsets and collision-only geometry on an empty plate\n");
    return true;
}

static int test_filament_migration(const std::string &directory, const char *resources)
{
    namespace fs = std::filesystem;
    const fs::path data = fs::path(directory) / "filament-migration";
    const fs::path user = data / "user";
    const fs::path folder = user / "default/filament";
    fs::create_directories(folder);
    struct Cleanup {
        fs::path path;
        ~Cleanup() { std::error_code error; fs::remove_all(path, error); }
    } cleanup{data};

    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
        session(orca_session_create(resources), orca_session_destroy);
    if (!session)
        return 3;
    const auto require = [&](bool condition, const char *label) {
        if (!condition)
            std::fprintf(stderr, "Filament migration: %s (%s)\n", label, orca_session_last_error(session.get()));
        return condition;
    };
    const auto write = [](const fs::path &path, const std::string &text) {
        std::ofstream stream(path, std::ios::binary);
        stream << text;
        return bool(stream);
    };
    const auto read = [](const fs::path &path) {
        std::ifstream stream(path, std::ios::binary);
        return std::string(std::istreambuf_iterator<char>(stream), {});
    };
    const auto preset = [](const char *name, const char *options = "") {
        return std::string(R"({"type":"filament","from":"User","version":"1.0.0.0","inherits":"Creality Generic PETG @K1-all","name":")")
            + name + '"' + options + '}';
    };

    const fs::path local = folder / "iOS legacy PETG.json";
    const fs::path owned = folder / "iOS owned PETG.json";
    const fs::path manual = folder / "iOS explicit PETG.json";
    const std::string original = preset("iOS legacy PETG");
    const std::string owned_original = preset("iOS owned PETG");
    const std::string manual_original = preset("iOS explicit PETG", R"(,"compatible_printers":[])");
    if (!require(write(local, original) && write(manual, manual_original) &&
                 write(owned, owned_original) &&
                 write(folder / "iOS owned PETG.info", "user_id = fixture-owner\nsetting_id = fixture-id\n"),
                 "seed local, cloud-owned and explicitly configured presets") ||
        !require(orca_session_set_data_dir(session.get(), data.c_str()) == 0 &&
                 orca_session_load_all_presets(session.get()) == 0, "load official catalog"))
        return 4;

    const auto migrate = [&](bool apply) {
        const char *response = orca_session_filament_preset_migration(session.get(), apply ? 1 : 0);
        return response ? std::string(response) : std::string();
    };
    const auto find = [](const std::string &data, const char *fragment) { return data.find(fragment) != std::string::npos; };
    if (!require(find(migrate(true), R"("state":"stale")"), "applying requires a review"))
        return 4;

    const auto review = migrate(false);
    if (!require(find(review, "iOS legacy PETG") && find(review, "Generic PETG @Creality K1-all") &&
                 find(review, "Creality K1C 0.4 nozzle") && !find(review, "iOS explicit PETG") &&
                 !find(review, "iOS owned PETG"), "review reports only eligible local changes") ||
        !require(read(local) == original, "review leaves the preset intact"))
        return 4;

    const std::string external_edit = preset("iOS legacy PETG", R"(,"compatible_printers":["Creality K1C 0.8 nozzle"])");
    if (!require(write(local, external_edit) && find(migrate(true), R"("state":"stale")") &&
                 read(local) == external_edit, "catalog changes invalidate consent"))
        return 4;

    fs::create_directory_symlink(data, user / "linked-folder");
    if (!require(write(local, original) && find(migrate(false), "iOS legacy PETG") &&
                 find(migrate(true), R"("state":"backupFailed")") && read(local) == original,
                 "linked folder makes the backup fail safely"))
        return 4;
    fs::remove(user / "linked-folder");

    if (!require(find(migrate(false), "iOS legacy PETG"), "review again after backup failure"))
        return 4;
    const std::string result = migrate(true);
    fs::path backup;
    for (const fs::directory_entry &entry : fs::directory_iterator(data))
        if (entry.path().extension() == ".zip")
            backup = entry.path();
    const std::string migrated = read(local);
    if (!require(find(result, R"("state":"finished")") && find(result, R"("failed":[])") &&
                 !backup.empty() && result.find(backup.filename().string()) != std::string::npos,
                 "save backup and report success") ||
        !require(find(migrated, "Creality K1C 0.4 nozzle") && find(migrated, "Creality K1C 0.6 nozzle") &&
                 find(migrated, "Creality Generic PETG @K1-all"), "preserve inherited name and add the missing printers") ||
        !require(read(owned) == owned_original && read(manual) == manual_original, "keep unrelated presets intact"))
        return 4;

    mz_zip_archive archive{};
    if (!require(mz_zip_reader_init_file(&archive, backup.c_str(), 0), "open backup"))
        return 4;
    size_t count = 0;
    std::unique_ptr<void, decltype(&mz_free)> bytes(
        mz_zip_reader_extract_file_to_heap(&archive, "user/default/filament/iOS legacy PETG.json", &count, 0), mz_free);
    mz_zip_reader_end(&archive);
    if (!require(bytes && std::string(static_cast<const char *>(bytes.get()), count) == original,
                 "backup contains the exact pre-migration preset") ||
        !require(find(migrate(false), R"("presets":[])"), "migration is idempotent"))
        return 4;

    std::puts("PASS: reviewed local filament migration, stale plan rejection, backup verification and protected presets");
    return 0;
}

static bool test_support_overhang_paint(const char *resources)
{
    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)> session(orca_session_create(resources), orca_session_destroy);
    auto *s = session.get();
    const auto require = [s](bool condition, const char *message) {
        if (!condition) std::fprintf(stderr, "Support overhang paint %s: %s\n", message, orca_session_last_error(s));
        return condition;
    };
    if (!require(s && orca_session_add_primitive(s, 0, 20, 20, 20) == 0, "creates a cube")) return false;
    float *positions = nullptr;
    uint32_t *indices = nullptr;
    size_t vertices = 0, index_count = 0;
    const int rc = orca_session_export_object_mesh(s, 0, &positions, &vertices, &indices, &index_count);
    std::unique_ptr<float, decltype(&orca_free)> position_owner(positions, orca_free);
    std::unique_ptr<uint32_t, decltype(&orca_free)> index_owner(indices, orca_free);
    if (!require(rc == 0 && positions && indices && vertices > 0 && index_count == 36 &&
                 *std::max_element(indices, indices + index_count) < vertices,
                 "exports the original face order")) return false;

    struct SurfaceHit { int face = -1; float point[3]{}; float eye_z = 0; };
    const auto find_face = [&](float direction) {
        float height = positions[2];
        for (size_t i = 1; i < vertices; ++i)
            if (direction * positions[3 * i + 2] > direction * height) height = positions[3 * i + 2];
        SurfaceHit hit;
        for (size_t i = 0; i < index_count; i += 3) {
            const auto *a = positions + 3 * indices[i];
            const auto *b = positions + 3 * indices[i + 1];
            const auto *c = positions + 3 * indices[i + 2];
            if (a[2] != height || b[2] != height || c[2] != height) continue;
            hit.face = int(i / 3);
            for (int axis = 0; axis < 3; ++axis) hit.point[axis] = (a[axis] + b[axis] + c[axis]) / 3.f;
            hit.eye_z = height + direction * 80.f;
            break;
        }
        return hit;
    };
    const SurfaceHit top = find_face(1.f), bottom = find_face(-1.f);
    if (!require(top.face >= 0 && bottom.face >= 0 && top.face != bottom.face,
                 "finds upward and downward faces")) return false;

    const auto paint = [s](const SurfaceHit &hit, int mode, float highlight, float up_x, float up_z, int kind = 0) {
        return orca_session_paint_surface_filtered(s, 0, hit.face, hit.point[0], hit.point[1], hit.point[2],
            hit.point[0], hit.point[1], hit.eye_z, kind, 1, mode, 2.f, 100.f, highlight, up_x, 0.f, up_z);
    };
    int marked = 0;
    for (int mode : {0, 1, 3}) {
        if (!require(paint(top, mode, 60.f, 0.f, 1.f) == 0 && paint(bottom, mode, 60.f, 0.f, 1.f) == 1 &&
                     orca_session_paint_stats(s, 0, 0, 1, &marked) == 0 && (mode == 3 ? marked == 2 : marked > 0) &&
                     orca_session_paint_clear(s, 0, 0) == 0,
                     "both brushes and smart fill restrict painting to eligible faces")) return false;
    }
    const float tilt = std::sqrt(0.5f);
    if (!require(paint(bottom, 3, 40.f, tilt, tilt) == 0 && paint(bottom, 3, 50.f, tilt, tilt) == 1,
                 "uses the effective angle against the supplied build-up vector") ||
        !require(paint(bottom, 2, 60.f, 0.f, 1.f) == -2 && paint(bottom, 4, 60.f, 0.f, 1.f) == -2 &&
                 paint(bottom, 3, 60.f, 0.f, 1.f, 2) == -2 && paint(bottom, 3, 91.f, 0.f, 1.f) == -2 &&
                 paint(bottom, 3, 60.f, 0.f, 0.f) == -2 &&
                 orca_session_paint_stats(s, 0, 0, 1, &marked) == 0 && marked == 2,
                 "rejects unsupported filters without changing support annotations") ||
        !require(orca_session_paint_clear(s, 0, 0) == 0 &&
                 orca_session_paint_surface(s, 0, top.face, top.point[0], top.point[1], top.point[2],
                     top.point[0], top.point[1], top.eye_z, 0, 1, 3, 2.f, 100.f) == 1 &&
                 orca_session_paint_stats(s, 0, 0, 1, &marked) == 0 && marked == 12,
                 "legacy unfiltered paint still reaches the connected cube")) return false;
    std::puts("PASS: native overhang brushes, smart fill, tilt and legacy paint");
    return true;
}

int main(int argc, char **argv)
{
    // Preserve completed fixture results even if a later test stalls or aborts.
    std::setvbuf(stdout, nullptr, _IOLBF, 0);
    if (argc == 4 && std::string(argv[3]) == "--dense-mesh")
        return test_dense_mesh_import(argv[1], argv[2]);
    if (argc == 4 && std::string_view(argv[3]) == "--simplify-detail")
        return test_simplify_detail(argv[2]) ? 0 : 4;
    if (argc == 4 && std::string(argv[3]) == "--filament-migration")
        return test_filament_migration(argv[1], argv[2]);
    if (argc == 4 && std::string_view(argv[3]) == "--desktop-support")
        return test_desktop_support_preview(argv[1], argv[2]) ? 0 : 4;
    if (argc == 4 && std::string(argv[3]) == "--support-reference")
        return test_support_reference(argv[1], argv[2]) ? 0 : 4;
    if (argc == 4 && std::string_view(argv[3]) == "--clone-selection")
        return test_clone_selection(argv[1], argv[2]) ? 0 : 4;
    if (argc == 4 && std::string_view(argv[3]) == "--assembly-view")
        return test_assembly_view(argv[1], argv[2]) ? 0 : 4;
    if (argc == 4 && std::string_view(argv[3]) == "--support-overhang-paint")
        return test_support_overhang_paint(argv[2]) ? 0 : 4;
    std::printf("RUN: native mobile ABI integration fixtures\n");
    if (argc != 3)
        return 2;
    const std::string directory = argv[1];
    if (!test_support_reference(directory, argv[2]) || !test_clone_selection(directory, argv[2]) ||
        !test_assembly_view(directory, argv[2]) || !test_support_overhang_paint(argv[2]) ||
        !test_model_exports(directory, argv[2]) || !test_collision_volume_preview(argv[2]) ||
        !test_calibration_towers(directory, argv[2]) || !test_motion_calibration(directory, argv[2]) ||
        !test_pressure_advance_calibration(directory, argv[2]) || !test_temperature_calibration(directory, argv[2]))
        return 4;
    const std::string project = directory + "/cube.3mf";
    const std::string output = directory + "/cube.gcode";
    const std::string sliced_3mf = directory + "/cube.gcode.3mf";
    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
        session(orca_session_create(argv[2]), orca_session_destroy);
    if (!session)
        return 3;
    orca_session_t *diagnostic_session = session.get();
    auto require = [&](bool condition, const char *message) {
        if (!condition)
            std::fprintf(stderr, "%s: %s\n", message, orca_session_last_error(diagnostic_session));
        return condition;
    };
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            drawing(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = drawing.get();
        const std::string svg = directory + "/frame.SVG";
        std::ofstream(svg) << R"(<svg xmlns="http://www.w3.org/2000/svg" width="20mm" height="20mm" viewBox="0 0 20 20">
            <path fill-rule="evenodd" d="M0 0H20V20H0Z M5 5H15V15H5Z"/>
            </svg>)";
        int facets = 0, edges = 0, parts = 0;
        float volume = 0, box[6]{};
        if (!require(drawing && orca_session_load_model(drawing.get(), svg.c_str()) == 0, "load SVG") ||
            !require(orca_session_model_bounds(drawing.get(), box, box+1, box+2, box+3, box+4, box+5) == 0 &&
                     std::abs(box[2]) < 0.01 && std::abs(box[5] - 10) < 0.01, "SVG on bed at desktop depth") ||
            !require(orca_session_mesh_stats(drawing.get(), 0, &facets, &edges, &parts, &volume) == 0 &&
                     edges == 0 && std::abs(volume - 3000) < 2, "SVG cutout must stay open through the solid")) return 4;
        std::ofstream(svg) << "<svg/>";
        if (!require(orca_session_load_model(drawing.get(), svg.c_str()) != 0 &&
                     orca_session_object_count(drawing.get()) == 1, "invalid SVG must leave the plate intact") ||
            !require(orca_session_add_model(drawing.get(), (directory + "/part-names.STP").c_str()) == 0 &&
                     orca_session_object_volume_count(drawing.get(), 1) == 3 &&
                     orca_session_object_volume_count(drawing.get(), -1) == -1 &&
                     orca_session_model_part_count(drawing.get(), 1) == 3, "append STEP assembly as three named parts")) return 4;
        const char *name = orca_session_model_part_name(drawing.get(), 1, 0);
        if (!require(name && std::string(name) == u8"pièce", "preserve STEP part names") ||
            !require(orca_session_load_model(drawing.get(), (directory + "/textured.glb").c_str()) == 0 &&
                     orca_session_object_count(drawing.get()) == 1, "load binary glTF geometry")) return 4;
        std::printf("PASS: SVG solid with hole, STEP parts and GLB geometry\n");
        diagnostic_session = session.get();
    }
    {
        const double automatic = std::numeric_limits<double>::quiet_NaN();
        orca_gradient_anchor_t points[]{{0, 0.1, automatic, 0}, {1, 0.9, 0, automatic}};
        const char *encoded = orca_gradient_curve_encode(points, 2);
        if (!require(encoded != nullptr, "encode native custom curve with one-sided tangents")) return 4;
        const std::string custom_curve = encoded;
        const char *info = orca_gradient_curve_json(custom_curve.c_str());
        if (!require(info && std::string(info).find("\"incoming\":null") != std::string::npos &&
                     std::string(info).find("\"samples\":[") != std::string::npos,
                     "native curve inspector exposes automatic tangents and preview samples") ||
            !require(std::fabs(orca_gradient_curve_sample(custom_curve.c_str(), 0.25) - 0.225) < 1e-9,
                     "custom Hermite tangents bend the native sampled curve") ||
            !require(std::fabs(orca_gradient_curve_sample(custom_curve.c_str(), -1) - 0.1) < 1e-9 &&
                     std::fabs(orca_gradient_curve_sample(custom_curve.c_str(), 2) - 0.9) < 1e-9,
                     "native curve clamps samples outside its height interval")) return 4;
        points[0].m_out = automatic; points[1].m_in = automatic;
        encoded = orca_gradient_curve_encode(points, 2);
        if (!require(encoded && std::fabs(orca_gradient_curve_sample(encoded, 0.25) - 0.3) < 1e-9,
                     "automatic two-point curve uses native linear PCHIP defaults")) return 4;
        points[1].x = 0;
        if (!require(!orca_gradient_curve_encode(points, 2), "reject overlapping curve anchors")) return 4;
        points[1].x = 0.00001;
        if (!require(!orca_gradient_curve_encode(points, 2), "reject anchors collapsing in native four-decimal encoding")) return 4;
        points[1].x = 1; points[0].y = 0;
        if (!require(!orca_gradient_curve_encode(points, 2), "reject pure-color anchors outside native blend band")) return 4;
        points[0].y = 0.1; points[0].m_out = std::numeric_limits<double>::infinity();
        if (!require(!orca_gradient_curve_encode(points, 2), "reject infinite curve tangent") ||
            !require(!orca_gradient_curve_json("0,0.5") && !orca_gradient_curve_encode(nullptr, 2) &&
                     std::isnan(orca_gradient_curve_sample("", 0.5)) &&
                     std::isnan(orca_gradient_curve_sample(custom_curve.c_str(), automatic)),
                     "invalid curve helper inputs have explicit failure results")) return 4;
        std::printf("PASS: native gradient curve encoding, inspection, Hermite/PCHIP samples and invalid-input rejection\n");
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            objects(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = objects.get();
        char value[256]{}, global[256]{};
        if (!require(orca_object_option_supported("enable_support") == 1 &&
                     orca_object_option_supported("support_type") == 1 &&
                     orca_object_option_supported("wall_loops") == 1 &&
                     orca_object_option_supported("extruder") == 1,
                     "object settings use native object/region ownership") ||
            !require(orca_object_option_supported("nozzle_diameter") == 0 &&
                     orca_object_option_supported("post_process") == 0 &&
                     orca_object_option_supported("not_a_setting") == 0 &&
                     orca_object_option_supported(nullptr) == 0,
                     "global/printer-only settings cannot become object overrides") ||
            !require(orca_session_add_primitive(objects.get(), 0, 10, 10, 10) == 0 &&
                     orca_session_add_primitive(objects.get(), 0, 10, 10, 10) == 1 &&
                     orca_session_set_option(objects.get(), "wall_loops", "2") == 0 &&
                     orca_session_set_object_option(objects.get(), 0, "wall_loops", "5") == 0 &&
                     orca_session_set_object_option(objects.get(), 0, "enable_support", "1") == 0 &&
                     orca_session_set_object_option(objects.get(), 0, "support_type", "tree(auto)") == 0,
                     "object overrides cover numeric, boolean and enum editors") ||
            !require(orca_session_get_option(objects.get(), "wall_loops", global, sizeof(global)) == 0 &&
                     std::string(global) == "2" &&
                     orca_session_get_object_option(objects.get(), 1, "wall_loops", value, sizeof(value)) != 0,
                     "object edits leave global and neighboring object unchanged") ||
            !require(orca_session_set_object_option(objects.get(), 0, "wall_loops", "invalid") != 0 &&
                     orca_session_set_object_option(objects.get(), 0, "support_type", "not_a_support_type") != 0 &&
                     orca_session_set_object_option(objects.get(), 0, "nozzle_diameter", "0.8") != 0 &&
                     orca_session_get_object_option(objects.get(), 0, "wall_loops", value, sizeof(value)) == 0 &&
                     std::string(value) == "5" &&
                     orca_session_get_object_option(objects.get(), 0, "support_type", value, sizeof(value)) == 0 &&
                     std::string(value) == "tree(auto)", "invalid edits preserve existing object values")) return 4;
        const std::string object_snapshot = directory + "/object-settings.3mf";
        int ear_count = 0;
        if (!require(orca_session_set_option(objects.get(), "layer_height", "0.17") == 0 &&
                     orca_session_brim_ear_add(objects.get(), 0, 3.25f, 7.5f, 2.0f) >= 0 &&
                     orca_session_snapshot(objects.get(), object_snapshot.c_str()) == 0 &&
                     orca_session_brim_ear_clear(objects.get(), 0) == 0 &&
                     orca_session_set_option(objects.get(), "layer_height", "0.29") == 0 &&
                     orca_session_erase_object_option(objects.get(), 0, "wall_loops") == 0 &&
                     orca_session_get_object_option(objects.get(), 0, "wall_loops", value, sizeof(value)) != 0,
                     "reset object setting removes the override") ||
            !require(orca_session_restore_snapshot(objects.get(), object_snapshot.c_str()) == 0 &&
                     orca_session_brim_ear_count(objects.get(), 0, &ear_count) == 0 && ear_count == 1 &&
                     orca_session_brim_ear_count(objects.get(), 1, &ear_count) == 0 && ear_count == 0 &&
                     orca_session_get_object_option(objects.get(), 0, "wall_loops", value, sizeof(value)) == 0 &&
                     std::string(value) == "5" &&
                     orca_session_get_object_option(objects.get(), 0, "enable_support", value, sizeof(value)) == 0 &&
                     std::string(value) == "1" &&
                     orca_session_get_object_option(objects.get(), 0, "support_type", value, sizeof(value)) == 0 &&
                     std::string(value) == "tree(auto)" &&
                     orca_session_get_option(objects.get(), "layer_height", value, sizeof(value)) == 0 &&
                     std::fabs(std::strtod(value, nullptr) - 0.17) < 1e-6 &&
                     orca_session_get_object_option(objects.get(), 1, "wall_loops", value, sizeof(value)) != 0,
                     "3MF snapshot retains global and isolated object overrides")) return 4;
        std::printf("PASS: native object setting ownership, isolation, strict edits, reset and 3MF persistence\n");
        if (!require(orca_override_supported(1, "wall_loops") && orca_override_supported(2, "wall_loops") &&
                     !orca_override_supported(1, "enable_support") && !orca_override_supported(1, "layer_height") &&
                     orca_override_supported(2, "layer_height") && !orca_override_supported(2, "nozzle_diameter"),
                     "part and height settings match desktop region ownership")) return 4;
        auto read = [&](int scope, int child, const char *key) {
            return orca_session_get_override(objects.get(), 0, scope, child, key, value, sizeof(value)) == 0
                ? std::string(value) : std::string();
        };
        if (!require(orca_session_set_override(objects.get(), 0, 1, 0, "wall_loops", "7") == 0 &&
                     orca_session_set_override(objects.get(), 0, 1, 0, "wall_loops", "bad") < 0 &&
                     orca_session_set_override(objects.get(), 0, 1, 0, "enable_support", "0") < 0 &&
                     orca_session_set_override(objects.get(), 0, 1, 1, "wall_loops", "8") < 0 &&
                     read(1, 0, "wall_loops") == "7" && read(0, 0, "wall_loops") == "5",
                     "strict part edits are isolated and cannot address missing volumes")) return 4;
        double lo = 0, hi = 0;
        if (!require(orca_session_put_range(objects.get(), 0, -1, 3, 6) == 0 &&
                     orca_session_put_range(objects.get(), 0, -1, 1, 3) == 0 &&
                     orca_session_put_range(objects.get(), 0, -1, 2, 4) < 0 &&
                     orca_session_put_range(objects.get(), 0, 0, -1, 1) < 0 &&
                     orca_session_put_range(objects.get(), 0, 0, 2, 2) < 0 &&
                     orca_session_put_range(objects.get(), 0, 0, 0, std::numeric_limits<double>::infinity()) < 0 &&
                     orca_session_range_count(objects.get(), 0) == 2 && orca_session_range_count(objects.get(), 1) == 0 &&
                     orca_session_range_bounds(objects.get(), 0, 1, &lo, &hi) == 0 && lo == 3 && hi == 6 &&
                     read(2, 0, "layer_height") == "0.17",
                     "new height ranges are ordered, nonoverlapping and inherit the print thickness")) return 4;
        const auto range_snapshot = directory + "/part-and-range.3mf";
        if (!require(orca_session_set_override(objects.get(), 0, 2, 0, "wall_loops", "9") == 0 &&
                     orca_session_set_override(objects.get(), 0, 2, 0, "layer_height", "0.12") == 0 &&
                     orca_session_set_override(objects.get(), 0, 2, 0, "layer_height", "5") < 0 &&
                     orca_session_put_range(objects.get(), 0, 0, 6, 8) == 1 &&
                     orca_session_put_range(objects.get(), 0, 1, 5, 8) < 0 &&
                     read(2, 1, "layer_height") == "0.12" && read(2, 1, "wall_loops") == "9" &&
                     read(2, 0, "wall_loops").empty() && read(1, 0, "wall_loops") == "7" &&
                     orca_session_snapshot(objects.get(), range_snapshot.c_str()) == 0,
                     "moving a range keeps only its own overrides and rejects invalid layer heights")) return 4;
        if (!require(orca_session_remove_range(objects.get(), 0, 1) == 0 &&
                     orca_session_remove_range(objects.get(), 0, 1) < 0 &&
                     orca_session_set_override(objects.get(), 0, 1, 0, "wall_loops", nullptr) == 0 &&
                     read(1, 0, "wall_loops").empty() &&
                     orca_session_restore_snapshot(objects.get(), range_snapshot.c_str()) == 0 &&
                     orca_session_range_count(objects.get(), 0) == 2 &&
                     read(2, 1, "wall_loops") == "9" && read(1, 0, "wall_loops") == "7" &&
                     read(0, 0, "wall_loops") == "5" &&
                     orca_session_set_override(objects.get(), 0, 2, 1, "layer_height", nullptr) == 0 &&
                     read(2, 1, "layer_height") == "0.17",
                     "part and range resets and 3MF restore preserve parent values")) return 4;
        std::printf("PASS: native part and height range ownership, ordering, reset, validation and 3MF persistence\n");
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            fixture(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = fixture.get();
        auto *s = fixture.get();
        std::array<float,3> a{}, b{}, current{};
        orca_selection_info info{};
        if (!require(s && orca_session_set_printable_area(s, 200, 200, 200) == 0 &&
                     orca_session_add_primitive(s, 0, 12, 8, 6) == 0 &&
                     orca_session_set_object_instances(s, 0, 2) == 0 &&
                     orca_session_object_instance_center(s, 0, 0, a.data()) == 0 &&
                     orca_session_object_instance_center(s, 0, 1, b.data()) == 0,
                     "two linked copies") ||
            !require(orca_session_transform_selection(s, 0, 1, -1, ORCA_TRANSFORM_MOVE, 0, 5, -3, 0) == 0 &&
                     orca_session_transform_selection(s, 0, 1, -1, ORCA_TRANSFORM_ROTATE, 2, 90, 0, 0) == 0 &&
                     orca_session_object_instance_center(s, 0, 1, current.data()) == 0 &&
                     std::abs(current[0] - b[0] - 5) < 0.001 && std::abs(current[1] - b[1] + 3) < 0.001 &&
                     std::abs(current[2] - b[2]) < 0.001 &&
                     orca_session_selection_info(s, 0, 1, -1, &info) == 0 &&
                     std::abs(info.width_mm - 8.) < 0.001 && std::abs(info.depth_mm - 12.) < 0.001,
                     "a single copy turns at the translated center") ||
            !require(orca_session_transform_selection(s, 0, 0, -1, ORCA_TRANSFORM_SCALE, 0, 2, 2, 2) != 0 &&
                     orca_session_transform_selection(s, 0, 0, -1, ORCA_TRANSFORM_MOVE, 0, 1, 1, 1) != 0 &&
                     orca_session_transform_selection(s, 0, 0, -1, ORCA_TRANSFORM_ROTATE, 1, 90, 0, 0) != 0 &&
                     orca_session_transform_selection(s, 0, 0, 0, ORCA_TRANSFORM_MOVE, 0, 1, 0, 0) != 0 &&
                     orca_session_transform_selection(s, 0, -1, 0, ORCA_TRANSFORM_ROTATE, 3, 1, 0, 0) != 0 &&
                     orca_session_transform_selection(s, 0, -1, 0, ORCA_TRANSFORM_SCALE, 0, 1, 0, 1) != 0 &&
                     orca_session_transform_selection(s, 0, -1, 0, ORCA_TRANSFORM_MOVE, 0,
                                                      std::numeric_limits<double>::infinity(), 0, 0) != 0 &&
                     orca_session_object_instance_center(s, 0, 0, current.data()) == 0 && current == a &&
                     orca_session_selection_info(s, 0, 0, -1, &info) == 0 && std::abs(info.width_mm - 12.) < 0.001,
                     "invalid edits and sibling motion leave the first copy untouched")) return 4;
        std::printf("PASS: single-copy bed move and yaw, unrelated copy and shared tilt, height and scale preserved\n");
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            copies(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = copies.get();
        if (!require(orca_session_set_printable_area(copies.get(), 200, 200, 200) == 0 &&
                     orca_session_add_primitive(copies.get(), 0, 12, 8, 6) == 0 &&
                     orca_session_add_primitive(copies.get(), 0, 3, 3, 3) == 1 &&
                     orca_session_scale_object_axes(copies.get(), 0, 1.5f, 0.75f, 1.25f) == 0 &&
                     orca_session_rotate_object_axis(copies.get(), 0, 2, 29) == 0 &&
                     orca_session_translate_object(copies.get(), 0, 0, 0, 5) == 0 &&
                     orca_session_set_object_option(copies.get(), 0, "wall_loops", "5") == 0 &&
                     orca_session_paint_fill(copies.get(), 0, 2, 1) > 0,
                     "transformed painted instance fixture")) return 4;
        auto mesh = [&] {
            float *positions = nullptr; uint32_t *indices = nullptr;
            size_t vertices = 0, count = 0;
            std::pair<std::vector<float>, std::vector<uint32_t>> result;
            if (orca_session_export_object_mesh(copies.get(), 0, &positions, &vertices, &indices, &count) == 0) {
                result.first.assign(positions, positions + 3 * vertices);
                result.second.assign(indices, indices + count);
            }
            orca_free(positions); orca_free(indices);
            return result;
        };
        auto same_mesh = [&](const auto &expected) {
            const auto actual = mesh();
            if (actual.first.size() != expected.first.size() || actual.second != expected.second)
                return false;
            for (size_t i = 0; i < actual.first.size(); ++i)
                if (std::fabs(actual.first[i] - expected.first[i]) > 0.001f)
                    return false;
            return true;
        };
        auto paint_mesh = [&](int state) {
            float *positions = nullptr; uint32_t *indices = nullptr;
            size_t vertices = 0, count = 0;
            std::pair<std::vector<float>, std::vector<uint32_t>> result;
            if (orca_session_export_paint_mesh(copies.get(), 0, 2, state, &positions, &vertices, &indices, &count) == 0 && vertices) {
                result.first.assign(positions, positions + 3 * vertices);
                result.second.assign(indices, indices + count);
            }
            orca_free(positions); orca_free(indices);
            return result;
        };
        const auto single = mesh();
        const auto single_paint = paint_mesh(1);
        int painted = 0, after_paint = 0;
        if (!require(!single.first.empty() && orca_session_object_instance_count(copies.get(), 0) == 1 &&
                     orca_session_paint_stats(copies.get(), 0, 2, 1, &painted) == 0,
                     "single instance mesh and shared paint") ||
            !require(orca_session_set_object_instances(copies.get(), 0, 3) == 0 &&
                     orca_session_object_count(copies.get()) == 2 &&
                     orca_session_object_instance_count(copies.get(), 0) == 3 &&
                     orca_session_object_instance_count(copies.get(), 1) == 1,
                     "copies add instances without independent objects or neighbor changes")) return 4;
        const auto triple = mesh();
        const auto triple_paint = paint_mesh(1);
        if (!require(triple.first.size() == single.first.size() * 3 && triple.second.size() == single.second.size() * 3,
                     "instance mesh export includes every copy") ||
            !require(!single_paint.first.empty() && triple_paint.first.size() == single_paint.first.size() * 3 &&
                     triple_paint.second.size() == single_paint.second.size() * 3,
                     "painted colors render on every instance")) return 4;
        std::array<float, 3> center{};
        if (!require(orca_session_object_instance_center(copies.get(), 0, 3, center.data()) < 0 &&
                     orca_session_object_instance_center(copies.get(), 0, 0, nullptr) < 0,
                     "label anchors reject invalid instance indices and output buffers")) return 4;
        for (size_t instance = 0; instance < 3; ++instance) {
            if (!require(orca_session_object_instance_center(copies.get(), 0, int(instance), center.data()) == 0,
                         "each copy has a label anchor")) return 4;
            for (size_t axis = 0; axis < center.size(); ++axis) {
                float lo = std::numeric_limits<float>::max(), hi = -lo;
                for (size_t i = axis; i < single.first.size(); i += 3) {
                    const float point = triple.first[instance * single.first.size() + i];
                    lo = std::min(lo, point);
                    hi = std::max(hi, point);
                }
                if (!require(std::fabs(center[axis] - (lo + hi) / 2) < 0.001f,
                             "copy label center agrees with its transformed box geometry")) return 4;
            }
        }
        for (size_t instance = 0; instance < 3; ++instance)
            for (size_t i = 0; i < single.first.size(); ++i) {
                const float offset = i % 3 == 2 ? 0 : float(instance) * 10;
                if (!require(std::fabs(triple.first[instance * single.first.size() + i] - single.first[i] - offset) < 0.001f,
                             "copies preserve rotated/scaled mesh and original height with desktop bed offset")) return 4;
            }
        for (size_t instance = 0; instance < 3; ++instance)
            for (size_t i = 0; i < single_paint.first.size(); ++i) {
                const float offset = i % 3 == 2 ? 0 : float(instance) * 10;
                if (!require(std::fabs(triple_paint.first[instance * single_paint.first.size() + i] - single_paint.first[i] - offset) < 0.001f,
                             "paint overlays follow every transformed copy")) return 4;
            }
        std::array<float, 3> hit{};
        for (int axis = 0; axis < 3; ++axis)
            for (int vertex = 0; vertex < 3; ++vertex)
                hit[axis] += triple.first[3 * triple.second[2 * single.second.size() + size_t(vertex)] + size_t(axis)] / 3;
        for (int selected : {0, -1}) {
            const int color = orca_max_paint_filaments();
            int shared_faces = 0, neighbor_faces = 0;
            if (!require(orca_session_paint_fill(copies.get(), 0, 2, 1) > 0 &&
                         orca_session_paint_at(copies.get(), selected, hit[0], hit[1], hit[2], 2, color, 0.01f) > 0 &&
                         orca_session_paint_stats(copies.get(), 0, 2, color, &shared_faces) == 0 && shared_faces > 0 &&
                         orca_session_paint_stats(copies.get(), 1, 2, color, &neighbor_faces) == 0 && neighbor_faces == 0,
                         "brush on a later copy paints its shared volume for selected and automatic picks") ||
                !require(paint_mesh(color).second.size() == size_t(shared_faces) * 3 * 3,
                         "one shared annotation renders on all three copies")) return 4;
        }
        if (!require(orca_session_paint_fill(copies.get(), 0, 2, 1) > 0, "restore shared fixture colors")) return 4;
        char override_value[32]{};
        const std::string instance_snapshot = directory + "/instances.3mf";
        if (!require(orca_session_paint_stats(copies.get(), 0, 2, 1, &after_paint) == 0 && after_paint == painted &&
                     orca_session_get_object_option(copies.get(), 0, "wall_loops", override_value, sizeof(override_value)) == 0 &&
                     std::string(override_value) == "5" &&
                     orca_session_snapshot(copies.get(), instance_snapshot.c_str()) == 0,
                     "instance edits retain shared object overrides and painting")) return 4;
        for (const auto &bad : std::vector<std::pair<int, int>>{{-1, 2}, {2, 2}, {0, -1}, {0, 1001}})
            if (!require(orca_session_set_object_instances(copies.get(), bad.first, bad.second) < 0 && mesh() == triple,
                         "invalid instance edit preserves transformed geometry")) return 4;
        if (!require(orca_session_set_object_instances(copies.get(), 0, 1) == 0 && mesh() == single,
                     "fewer instances retains the original transform") ||
            !require(orca_session_restore_snapshot(copies.get(), instance_snapshot.c_str()) == 0 && same_mesh(triple) &&
                     orca_session_object_instance_count(copies.get(), 0) == 3,
                     "3MF restores instance transforms/counts") ||
            !require(orca_session_set_object_instances(copies.get(), 0, 0) == 0 &&
                     orca_session_object_count(copies.get()) == 1 && orca_session_object_instance_count(copies.get(), 0) == 1 &&
                     orca_session_set_object_instances(copies.get(), 0, 0) == 0 && orca_session_object_count(copies.get()) == 0,
                     "zero copies removes only the selected object and supports empty plates") ||
            !require(orca_session_restore_snapshot(copies.get(), instance_snapshot.c_str()) == 0 && same_mesh(triple),
                     "snapshot restores copies after deleting the final object")) return 4;
        const std::string sunk_snapshot = directory + "/sunk-instances.3mf";
        if (!require(orca_session_translate_object(copies.get(), 0, 0, 0, -8) == 0,
                     "place shared copies partly below the bed")) return 4;
        const auto sunk = mesh();
        if (!require(orca_session_snapshot(copies.get(), sunk_snapshot.c_str()) == 0 &&
                     orca_session_translate_object(copies.get(), 0, 0, 0, 20) == 0 &&
                     orca_session_restore_snapshot(copies.get(), sunk_snapshot.c_str()) == 0 && same_mesh(sunk) &&
                     orca_session_restore_snapshot(copies.get(), instance_snapshot.c_str()) == 0 && same_mesh(triple),
                     "snapshot restoration retains exact sunk and raised instance heights")) return 4;
        if (!require(orca_session_set_object_instances(copies.get(), 0, 1000) == 0 &&
                     orca_session_object_instance_count(copies.get(), 0) == 1000 &&
                     orca_session_object_instance_count(copies.get(), 1) == 1,
                     "desktop maximum copy count remains valid and isolated")) return 4;
        std::printf("PASS: native object instances, desktop offsets, retained transform/settings/paint, strict edits, fewer/zero copies and 3MF restore\n");
    }
    diagnostic_session = session.get();
    if (!require(orca_option_tooltip("layer_height") && std::string(orca_option_tooltip("layer_height")).size() > 20 &&
                 !orca_option_tooltip("not_a_setting") && !orca_option_tooltip(nullptr),
                 "settings help comes from native definitions with explicit missing-key results")) return 4;
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            layers(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = layers.get();
        auto profile = [&](int object) {
            orca_layer_profile_info_t info{};
            orca_layer_height_point_t *points = nullptr;
            std::vector<orca_layer_height_point_t> values;
            if (orca_session_export_layer_profile(layers.get(), object, &info, &points) == 0 && points)
                values.assign(points, points + info.point_count);
            orca_free(points);
            return std::make_pair(info, std::move(values));
        };
        auto height_at = [](const std::vector<orca_layer_height_point_t> &points, double z) {
            const auto next = std::upper_bound(points.begin(), points.end(), z,
                [](double position, const auto &point) { return position < point.z; });
            if (next == points.end()) return points.empty() ? 0.0 : points.back().height;
            if (next == points.begin()) return next->height;
            const auto previous = std::prev(next);
            return previous->height + (next->height - previous->height) * (z - previous->z) / (next->z - previous->z);
        };
        if (!require(orca_session_add_primitive(layers.get(), 2, 20, 20, 20) == 0 &&
                     orca_session_add_primitive(layers.get(), 0, 5, 5, 5) == 1 &&
                     orca_session_translate_object(layers.get(), 1, 30, 0, 0) == 0 &&
                     orca_session_set_option(layers.get(), "layer_height", "0.2") == 0 &&
                     orca_session_set_option(layers.get(), "initial_layer_print_height", "0.2") == 0,
                     "variable-layer sphere and independent neighbor fixture") ||
            !require(orca_session_set_option(layers.get(), "use_relative_e_distances", "1") == 0 &&
                     orca_session_set_option(layers.get(), "layer_change_gcode", "G92 E0") == 0,
                     "variable-layer fixture uses relative extrusion with a layer reset")) return 4;
        const auto baseline = profile(0);
        const auto neighbor_before_brush = profile(1);
        const double base_z = 0;
        const double stroke[] = {6, 14};
        const double mid_z = 10;
        const std::string before_brush = directory + "/before-layer-brush.3mf";
        if (!require(!baseline.second.empty() && !neighbor_before_brush.second.empty() &&
                     orca_session_snapshot(layers.get(), before_brush.c_str()) == 0 &&
                     orca_session_brush_layer_profile(layers.get(), 0, ORCA_LAYER_BRUSH_THICKER, 2, &base_z, 1) == 0 &&
                     orca_session_brush_layer_profile(layers.get(), 0, ORCA_LAYER_BRUSH_THICKER, 2, stroke, 2) == 1,
                     "brush preserves the first layer and applies a continuous sparse stroke")) return 4;
        const auto brushed = profile(0);
        const auto neighbor_after_brush = profile(1);
        if (!require(brushed.first.is_custom && !brushed.second.empty() &&
                     brushed.second.front().height == baseline.second.front().height &&
                     height_at(brushed.second, mid_z) > height_at(baseline.second, mid_z) + 0.005 &&
                     neighbor_after_brush.second.size() == neighbor_before_brush.second.size() && !neighbor_after_brush.first.is_custom &&
                     std::equal(neighbor_before_brush.second.begin(), neighbor_before_brush.second.end(), neighbor_after_brush.second.begin(),
                         [](const auto &a, const auto &b) { return a.z == b.z && a.height == b.height; }),
                     "stroke fills gaps between touches and preserves the neighboring object's exact curve") ||
            !require(std::is_sorted(brushed.second.begin(), brushed.second.end(),
                         [](const auto &a, const auto &b) { return a.z < b.z; }) &&
                     std::all_of(brushed.second.begin(), brushed.second.end(), [&](const auto &point) {
                         return point.height >= brushed.first.min_height && point.height <= brushed.first.max_height;
                     }), "brushed profile stays ordered and within nozzle limits") ||
            !require(orca_session_brush_layer_profile(layers.get(), 0, ORCA_LAYER_BRUSH_SMOOTH, 2, stroke, 1) == 1 &&
                     orca_session_brush_layer_profile(layers.get(), 0, ORCA_LAYER_BRUSH_RESTORE, 2, &mid_z, 1) == 1 &&
                     height_at(profile(0).second, mid_z) < height_at(brushed.second, mid_z) &&
                     orca_session_brush_layer_profile(layers.get(), 0, ORCA_LAYER_BRUSH_THINNER, 2, &mid_z, 1) == 1,
                     "native localized smoothing, return toward default and thinning") ||
            !require(orca_session_restore_snapshot(layers.get(), before_brush.c_str()) == 0,
                     "restore the pre-stroke snapshot for undo")) return 4;
        const auto after_brush_undo = profile(0);
        if (!require(!after_brush_undo.second.empty() && !after_brush_undo.first.is_custom &&
                     after_brush_undo.second.size() == baseline.second.size() &&
                     std::equal(after_brush_undo.second.begin(), after_brush_undo.second.end(), baseline.second.begin(),
                         [](const auto &a, const auto &b) { return std::fabs(a.z-b.z) < 1e-5 && std::fabs(a.height-b.height) < 1e-5; }),
                     "undo restores the effective pre-stroke curve")) return 4;
        if (!require(!baseline.second.empty() && !baseline.first.is_custom && baseline.first.min_height > 0 &&
                     baseline.first.max_height >= baseline.first.min_height && baseline.first.object_height > 0,
                     "effective default profile comes from real native slicing parameters") ||
            !require(orca_session_edit_layer_profile(layers.get(), 0, 0, 0, 0, 0) == 0,
                     "native adaptive variable-layer algorithm")) return 4;
        const auto adaptive = profile(0);
        if (!require(adaptive.first.is_custom && adaptive.second.size() > baseline.second.size(),
                     "adaptive profile adds a custom curve to the chosen object")) return 4;
        const auto neighbor = profile(1);
        if (!require(!neighbor.second.empty() && !neighbor.first.is_custom,
                     "adaptive profile leaves the neighbor on its default curve")) return 4;
        double previous_z = -1;
        for (const auto &point : adaptive.second) {
            if (!require(std::isfinite(point.z) && std::isfinite(point.height) && point.z >= previous_z &&
                         point.height >= adaptive.first.min_height - 1e-5 && point.height <= adaptive.first.max_height + 1e-5,
                         "adaptive heights remain ordered and within native nozzle limits")) return 4;
            previous_z = point.z;
        }
        if (!require(std::fabs(previous_z - adaptive.first.object_height) < 0.001,
                     "adaptive profile reaches the top of the object") ||
            !require(orca_session_edit_layer_profile(layers.get(), 0, 0, std::numeric_limits<float>::quiet_NaN(), 0, 0) != 0 &&
                     orca_session_edit_layer_profile(layers.get(), 0, 1, 0, 0, 0) != 0 &&
                     orca_session_edit_layer_profile(layers.get(), 0, 99, 0, 5, 0) != 0,
                     "invalid layer-profile operations are rejected")) return 4;
        const auto unchanged = profile(0);
        if (!require(unchanged.second.size() == adaptive.second.size() &&
                     std::equal(unchanged.second.begin(), unchanged.second.end(), adaptive.second.begin(),
                         [](const auto &a, const auto &b) { return a.z == b.z && a.height == b.height; }),
                     "rejected profile edits preserve the prior curve") ||
            !require(orca_session_edit_layer_profile(layers.get(), 0, 1, 0, 5, 1) == 0,
                     "native profile smoothing with preserved minimums")) return 4;
        const auto smoothed = profile(0);
        const std::string saved_profile = directory + "/variable-layers.3mf";
        if (!require(smoothed.first.is_custom && !smoothed.second.empty() &&
                     orca_session_snapshot(layers.get(), saved_profile.c_str()) == 0 &&
                     orca_session_edit_layer_profile(layers.get(), 0, 2, 0, 0, 0) == 0,
                     "save and reset the custom variable-layer profile")) return 4;
        const auto reset = profile(0);
        if (!require(!reset.second.empty() && !reset.first.is_custom, "reset returns to an effective default curve") ||
            !require(orca_session_restore_snapshot(layers.get(), saved_profile.c_str()) == 0,
                     "restore the variable-layer profile from its 3MF snapshot")) return 4;
        const auto restored = profile(0);
        if (!require(restored.first.is_custom && restored.second.size() == smoothed.second.size() &&
                     std::equal(restored.second.begin(), restored.second.end(), smoothed.second.begin(),
                         [](const auto &a, const auto &b) { return std::fabs(a.z-b.z) < 1e-5 && std::fabs(a.height-b.height) < 1e-5; }),
                     "3MF preserves the native variable-layer curve") ||
            !require(orca_session_set_layer_action(layers.get(), 0., ORCA_LAYER_CUSTOM, 1, "M117 invalid") != 0 &&
                     orca_session_set_layer_action(layers.get(), 0.5, ORCA_LAYER_CUSTOM, 1, "  ") != 0 &&
                     orca_session_set_layer_action(layers.get(), 0.5, ORCA_LAYER_FILAMENT, 99999, "") != 0 &&
                     orca_session_set_layer_action(layers.get(), 0.5, ORCA_LAYER_DELETE, 0, "") != 0,
                     "reject missing, blank and unavailable layer actions")) return 4;
        // Use separated stops within a variable-height print. The native tool
        // ordering code assigns each event to the nearest actual printed layer.
        const std::string actions = directory + "/layer-actions.3mf";
        auto events = [&] {
            const char *json = orca_session_layer_actions_json(layers.get());
            return json ? std::string(json) : std::string();
        };
        if (!require(orca_session_set_option(layers.get(), "machine_pause_gcode", "M117 ORCA_PAUSE_LOCAL") == 0 &&
                     orca_session_set_option(layers.get(), "template_custom_gcode", "M117 ORCA_TEMPLATE_LOCAL") == 0 &&
                     orca_session_set_layer_action(layers.get(), 2.4, ORCA_LAYER_TEMPLATE, 0, "") == 0 &&
                     orca_session_set_layer_action(layers.get(), 1.6, ORCA_LAYER_PAUSE, 0, "") == 0 &&
                     orca_session_set_layer_action(layers.get(), 0.8, ORCA_LAYER_CUSTOM, 0, "M117 REPLACED") == 0 &&
                     orca_session_set_layer_action(layers.get(), double(0.8f), ORCA_LAYER_CUSTOM, 0, "M117 ORCA_CUSTOM_LOCAL") == 0 &&
                     events().find("REPLACED") == std::string::npos &&
                     orca_session_snapshot(layers.get(), actions.c_str()) == 0 &&
                     orca_session_set_layer_action(layers.get(), 0.8, ORCA_LAYER_DELETE, 0, nullptr) == 0 &&
                     events().find("ORCA_CUSTOM_LOCAL") == std::string::npos &&
                     orca_session_restore_snapshot(layers.get(), actions.c_str()) == 0 &&
                     events().find("ORCA_CUSTOM_LOCAL") != std::string::npos,
                     "insert, replace, save, delete and restore layer actions") ||
            !require(orca_session_slice_to_gcode(layers.get(), (directory + "/variable-layers.gcode").c_str()) == 0,
                     "slice using the restored adaptive profile")) return 4;
        std::ifstream event_file(directory + "/variable-layers.gcode");
        const std::string emitted((std::istreambuf_iterator<char>(event_file)), std::istreambuf_iterator<char>());
        const auto custom = emitted.find("\nM117 ORCA_CUSTOM_LOCAL\n");
        const auto pause = emitted.find("\nM117 ORCA_PAUSE_LOCAL\n");
        const auto templ = emitted.find("\nM117 ORCA_TEMPLATE_LOCAL\n");
        if (!require(custom < pause && pause < templ && templ != std::string::npos,
                     "custom, pause and template commands occur in native layer order")) return 4;
        orca_preview_segment_t *moves = nullptr;
        size_t count = 0, total = 0;
        const int exported = orca_session_export_preview(layers.get(), &moves, &count, &total);
        std::unique_ptr<orca_preview_segment_t, decltype(&orca_free)> owned(moves, orca_free);
        bool variable_height = false;
        for (size_t i = 0; i < count; ++i)
            if (moves[i].move_type == 10 && moves[i].height > 0 && std::fabs(moves[i].height - 0.2f) > 0.01f)
                variable_height = true;
        if (!require(exported == 0 && moves && total == count && variable_height,
                     "processed toolpaths contain the actual variable bead heights")) return 4;
        const double invalid_stroke[] = {mid_z, std::numeric_limits<double>::quiet_NaN()};
        const auto interior = std::find_if(restored.second.begin(), restored.second.end(), [&](const auto &point) {
            return point.z > 1 && point.z < restored.first.object_height - 1;
        });
        if (!require(interior != restored.second.end() && orca_session_preview_metadata_json(layers.get()) &&
                     orca_session_brush_layer_profile(layers.get(), 0, ORCA_LAYER_BRUSH_THICKER, 2, invalid_stroke, 2) < 0 &&
                     orca_session_brush_layer_profile(layers.get(), 0, ORCA_LAYER_BRUSH_THINNER, 2, &base_z, 1) == 0 &&
                     orca_session_preview_metadata_json(layers.get()),
                     "invalid and no-op strokes retain the processed preview")) return 4;
        const auto direction = interior->height < (restored.first.min_height + restored.first.max_height) / 2
            ? ORCA_LAYER_BRUSH_THICKER : ORCA_LAYER_BRUSH_THINNER;
        if (!require(orca_session_brush_layer_profile(layers.get(), 0, direction, 2, &interior->z, 1) == 1 &&
                     !orca_session_preview_metadata_json(layers.get()), "a committed brush invalidates processed toolpaths")) return 4;
        char global[64]{};
        if (!require(orca_session_get_option(layers.get(), "layer_height", global, sizeof(global)) == 0 &&
                     std::fabs(std::strtod(global, nullptr) - 0.2) < 1e-6, "adaptive editing leaves global layer height unchanged")) return 4;
        std::printf("PASS: native adaptive/smooth/reset layers, limits, isolation, 3MF restore and actual sliced bead heights\n");

        if (!require(orca_session_edit_layer_profile(layers.get(), 0, 2, 0, 0, 0) == 0 &&
                     orca_session_set_option(layers.get(), "raft_layers", "1") == 0,
                     "raft fixture allows editing into the first layer's band")) return 4;
        const double raft_z = 0.35;
        if (!require(orca_session_brush_layer_profile(layers.get(), 0, ORCA_LAYER_BRUSH_THICKER, 2, &raft_z, 1) == 1,
                     "raft stroke can start its band at the first profile point")) return 4;
        const auto raft = profile(0);
        if (!require(raft.first.is_custom && !raft.second.empty() && raft.second.front().z == 0 &&
                     height_at(raft.second, raft_z) > 0.2,
                     "raft stroke retains the base and increases layer heights near it")) return 4;
        if (!require(orca_session_clear_model(layers.get()) == 0 &&
                     orca_session_add_primitive(layers.get(), 0, 5, 5, 5) == 0 && events() == "[]",
                     "an empty plate never inherits the previous plate's layer actions")) return 4;
        std::printf("PASS: native graphical layer brush actions, interpolation, undo, isolation, raft and preview invalidation\n");
        std::printf("PASS: custom G-code, printer pause and template layer events, replacement and plate isolation\n");
    }
    // All desktop primitives must be real, bed-placed engine objects.
    for (int kind = 0; kind < 6; ++kind) {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            shape(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = shape.get();
        float b[6]{};
        if (!require(orca_session_add_primitive(shape.get(), kind, 20, 8, 12) == 0, "add primitive") ||
            !require(orca_session_model_bounds(shape.get(), b, b+1, b+2, b+3, b+4, b+5) == 0,
                     "primitive bounds") ||
            !require(std::fabs(b[2]) < 0.01 && b[3] > b[0] && b[4] > b[1] && b[5] > b[2],
                     "primitive is a positive solid on the bed")) return 4;
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            shape(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = shape.get();
        float b[6]{};
        if (!require(orca_session_add_primitive(shape.get(), 0, 20, 10, 8) == 0, "scale fixture") ||
            !require(orca_session_translate_object(shape.get(), 0, 15, -7, 0) == 0, "off-center fixture") ||
            !require(orca_session_model_bounds(shape.get(), b, b+1, b+2, b+3, b+4, b+5) == 0, "initial off-center bounds")) return 4;
        const float center_x = (b[0]+b[3])*0.5f, center_y = (b[1]+b[4])*0.5f;
        if (!require(orca_session_scale_object_axes(shape.get(), 0, 2, 3, 0.5) == 0, "axis scale") ||
            !require(orca_session_model_bounds(shape.get(), b, b+1, b+2, b+3, b+4, b+5) == 0, "scaled bounds") ||
            !require(std::fabs(b[3]-b[0]-40) < 0.01 && std::fabs(b[4]-b[1]-30) < 0.01 &&
                     std::fabs(b[5]-4) < 0.01 && std::fabs((b[0]+b[3])*0.5-center_x) < 0.01 &&
                     std::fabs((b[1]+b[4])*0.5-center_y) < 0.01, "scaled dimensions and stable center") ||
            !require(orca_session_scale_object_axes(shape.get(), 0, -1, 1, 1) != 0, "reject negative scale")) return 4;
        orca_selection_info info{};
        for (int part : {-1, 0}) {
            if (!require(orca_session_selection_info(shape.get(), 0, 0, part, &info) == 0 &&
                         std::fabs(info.width_mm - 40.) < 0.01 && std::fabs(info.depth_mm - 30.) < 0.01 &&
                         std::fabs(info.height_mm - 4.) < 0.01 && std::fabs(info.volume_mm3 - 4800.) < 0.1 &&
                         info.triangles == 12 && info.open_edges == 0, "selection dimensions, volume and topology")) return 4;
        }
        if (!require(orca_session_selection_info(shape.get(), 0, 1, -1, &info) != 0 &&
                     orca_session_selection_info(shape.get(), 0, 0, 1, &info) != 0 &&
                     orca_session_selection_info(shape.get(), -1, 0, -1, &info) != 0,
                     "reject stale object, instance and solid part indices")) return 4;
        if (!require(orca_session_rotate_object_axis(shape.get(), 0, 0, 29) == 0 &&
                     orca_session_rotate_object_axis(shape.get(), 0, 1, 17) == 0 &&
                     orca_session_rotate_object_axis(shape.get(), 0, 2, 37) == 0 &&
                     orca_session_paint_fill(shape.get(), 0, 2, 1) > 0, "transformed painted face fixture")) return 4;
        const std::string face_snapshot = directory + "/lay-face-snapshot.3mf";
        if (!require(orca_session_model_bounds(shape.get(), b, b+1, b+2, b+3, b+4, b+5) == 0 &&
                     orca_session_snapshot(shape.get(), face_snapshot.c_str()) == 0, "snapshot before laying a face")) return 4;
        const std::array<float, 6> original_face_bounds{b[0], b[1], b[2], b[3], b[4], b[5]};
        float *positions = nullptr; uint32_t *indices = nullptr;
        size_t vertices = 0, index_count = 0;
        int painted_before = 0, painted_after = 0;
        if (!require(orca_session_export_object_mesh(shape.get(), 0, &positions, &vertices, &indices, &index_count) == 0 &&
                     vertices > 0 && index_count >= 3, "export transformed face pick") ||
            !require(orca_session_paint_stats(shape.get(), 0, 2, 1, &painted_before) == 0, "painted face count before lay")) return 4;
        std::array<double, 3> hit{}, u{}, v{}, normal{};
        for (int axis = 0; axis < 3; ++axis) {
            for (int vertex = 0; vertex < 3; ++vertex) hit[axis] += positions[3 * indices[vertex] + axis] / 3.0;
            u[axis] = positions[3 * indices[1] + axis] - positions[3 * indices[0] + axis];
            v[axis] = positions[3 * indices[2] + axis] - positions[3 * indices[0] + axis];
        }
        normal = {u[1]*v[2]-u[2]*v[1], u[2]*v[0]-u[0]*v[2], u[0]*v[1]-u[1]*v[0]};
        const double length = std::sqrt(normal[0]*normal[0] + normal[1]*normal[1] + normal[2]*normal[2]);
        double minimum = std::numeric_limits<double>::infinity(), maximum = -minimum;
        for (size_t vertex = 0; vertex < vertices; ++vertex) {
            double projection = 0;
            for (int axis = 0; axis < 3; ++axis) projection += positions[3 * vertex + axis] * normal[axis] / length;
            minimum = std::min(minimum, projection); maximum = std::max(maximum, projection);
        }
        orca_free(positions); orca_free(indices);
        if (!require(orca_session_lay_on_face(shape.get(), 0, float(hit[0]), float(hit[1]), float(hit[2])) == 0,
                     "native picked face with nonuniform scale and compound rotation") ||
            !require(orca_session_model_bounds(shape.get(), b, b+1, b+2, b+3, b+4, b+5) == 0 &&
                     std::fabs(b[2]) < 0.001 && std::fabs(b[5] - (maximum - minimum)) < 0.01,
                     "chosen face points down and drops to bed with correct thickness") ||
            !require(orca_session_paint_stats(shape.get(), 0, 2, 1, &painted_after) == 0 && painted_before == painted_after,
                     "lay on face preserves facet annotations")) return 4;
        const std::array<float, 6> before_failed_pick{b[0], b[1], b[2], b[3], b[4], b[5]};
        if (!require(orca_session_lay_on_face(shape.get(), 0, 100000, 100000, 100000) < 0 &&
                     orca_session_lay_on_face(shape.get(), 0, NAN, 0, 0) < 0,
                     "reject missed and non-finite face picks") ||
            !require(orca_session_model_bounds(shape.get(), b, b+1, b+2, b+3, b+4, b+5) == 0 &&
                     std::equal(before_failed_pick.begin(), before_failed_pick.end(), b),
                     "rejected face picks retain model bounds")) return 4;
        if (!require(orca_session_restore_snapshot(shape.get(), face_snapshot.c_str()) == 0 &&
                     orca_session_model_bounds(shape.get(), b, b+1, b+2, b+3, b+4, b+5) == 0,
                     "restore lay-on-face undo snapshot")) return 4;
        for (size_t axis = 0; axis < original_face_bounds.size(); ++axis)
            if (!require(std::fabs(b[axis] - original_face_bounds[axis]) < 0.001,
                         "face snapshot retains original world-space placement")) return 4;
        struct FaceCheck {
            std::vector<std::array<float, 3>> normals;
            bool rounded = true;
        } candidates;
        const auto collect = [](void *ctx, const float *normal, const float *xyz, size_t n) {
            auto &input = *static_cast<FaceCheck *>(ctx);
            input.normals.push_back({normal[0], normal[1], normal[2]});
            input.rounded &= n == 4 * 20;
            for (size_t j = 0; j < 3*n; ++j) input.rounded &= std::isfinite(xyz[j]);
        };
        if (!require(orca_session_set_object_instances(shape.get(), 0, 2) == 0, "second face target copy") ||
            !require(orca_session_visit_lay_faces(shape.get(), 0, 12, collect, &candidates) == 1 &&
                     candidates.rounded && candidates.normals.size() == 6, "export six transformed faces for second copy") ||
            !require(orca_session_visit_lay_faces(shape.get(), 0, 24, collect, &candidates) < 0 &&
                     candidates.normals.size() == 6, "reject stale rendered triangle")) return 4;
        std::array<float, 3> low{}, high{}, low_after{}, high_after{};
        const auto &pick = candidates.normals.front();
        if (!require(orca_session_object_instance_bounds(shape.get(), 0, 0, low.data(), high.data()) == 0 &&
                     orca_session_lay_on_copy_face(shape.get(), 0, -1, pick[0], pick[1], pick[2]) < 0 &&
                     orca_session_lay_on_copy_face(shape.get(), 0, 1, 0, 0, 0) < 0 &&
                     orca_session_lay_on_copy_face(shape.get(), 0, 1, pick[0], pick[1], pick[2]) == 0 &&
                     orca_session_object_instance_bounds(shape.get(), 0, 0, low_after.data(), high_after.data()) == 0 &&
                     low == low_after && high == high_after, "place exported face without moving first copy")) return 4;
        std::printf("PASS: native Lay on Face, transformed hit coordinates, bed contact and painting retention\n");
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            small(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = small.get();
        float b[6]{};
        if (!require(orca_session_add_primitive(small.get(), 0, 0.2f, 0.3f, 0.4f) == 0, "small primitive cube") ||
            !require(orca_session_model_bounds(small.get(), b, b+1, b+2, b+3, b+4, b+5) == 0, "small cube bounds") ||
            !require(std::fabs(b[3]-b[0]-0.2f) < 0.001f && std::fabs(b[4]-b[1]-0.3f) < 0.001f &&
                     std::fabs(b[5]-b[2]-0.4f) < 0.001f, "primitive dimensions are not clamped by legacy text plate limits")) return 4;
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            painted(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = painted.get();
        if (!require(orca_session_add_primitive(painted.get(), 0, 20, 20, 20) == 0 &&
                     orca_session_paint_fill(painted.get(), 0, 2, 1) > 0, "two-color Prepare fixture")) return 4;
        float *positions = nullptr;
        uint32_t *indices = nullptr;
        size_t vertices = 0, count = 0;
        if (!require(orca_session_export_object_mesh(painted.get(), 0, &positions, &vertices, &indices, &count) == 0 &&
                     count >= 3, "export paint hit location")) return 4;
        float hit[3]{}, point[3]{};
        constexpr float weights[] = {0.65f, 0.2f, 0.15f};
        for (int axis = 0; axis < 3; ++axis)
            for (int vertex = 0; vertex < 3; ++vertex) {
                const float component = positions[3 * indices[vertex] + axis];
                hit[axis] += component / 3.f;
                point[axis] += component * weights[vertex];
            }
        orca_free(positions); orca_free(indices);
        const auto paint_support = [&](int face, int tool, float offset = 0.f) {
            return orca_session_paint_surface(painted.get(), 0, face,
                point[0] + offset, point[1], point[2], point[0], point[1], point[2] + 80.f,
                0, 1, tool, 1.f, 30.f);
        };
        int marked = 0;
        if (!require(paint_support(0, 0) == 1 &&
                     orca_session_paint_stats(painted.get(), 0, 0, 1, &marked) == 0 && marked > 0,
                     "sphere marks a partial face away from its centroid") ||
            !require(orca_session_paint_clear(painted.get(), 0, 0) == 0 && paint_support(0, 3) == 1 &&
                     orca_session_paint_stats(painted.get(), 0, 0, 1, &marked) == 0 && marked == 2,
                     "smart fill stops at the edges of a cube side") ||
            !require(paint_support(int(count / 3), 2) < 0 && paint_support(0, 4, 100.f) < 0 &&
                     orca_session_paint_stats(painted.get(), 0, 0, 1, &marked) == 0 && marked == 2 &&
                     orca_session_paint_clear(painted.get(), 0, 0) == 0,
                     "stale screen picks leave the selected region unchanged")) return 4;
        if (!require(orca_session_paint_at(painted.get(), 0, hit[0], hit[1], hit[2], 2,
                     orca_max_paint_filaments(), 0.1f) > 0, "paint highest native filament state")) return 4;
        size_t total = 0;
        for (int state : {1, orca_max_paint_filaments(), -1, 2}) {
            positions = nullptr; indices = nullptr; vertices = 0; count = 0;
            const int result = orca_session_export_paint_mesh(painted.get(), 0, 2, state, &positions, &vertices, &indices, &count);
            orca_free(positions); orca_free(indices);
            if (!require(result == 0, "export individual filament regions")) return 4;
            if (state > 0 && state != 2) {
                if (!require(count > 0, "both painted colors survive independently")) return 4;
                total += count;
            } else if (state == -1) {
                if (!require(count == total, "individual colors partition combined paint topology")) return 4;
            } else if (!require(count == 0, "unused filament has no painted faces")) return 4;
        }
        std::printf("PASS: separate Prepare filament regions through highest native paint state\n");
    }
    for (const char *file : {"3DBenchy.drc", "calicat.drc", "OrcaCube_v2.drc", "OrcaPlug_v2.drc",
             "OrcaSliced.3mf", "OrcaBadge.3mf", "OrcaToleranceTest.drc", "ksr_fdmtest_v4.drc",
             "Voron_Design_Cube_v7.drc", "Stanford_Bunny.drc", "Orca_stringhell.drc"}) {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            handy(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = handy.get();
        const std::string path = std::string(argv[2]) + "/handy_models/" + file;
        char height[64]{};
        if (!require(orca_session_set_option(handy.get(), "layer_height", "0.16") == 0, "handy model settings fixture") ||
            !require(orca_session_add_model_geometry(handy.get(), path.c_str()) == 0, file) ||
            !require(orca_session_get_option(handy.get(), "layer_height", height, sizeof(height)) == 0 &&
                     std::fabs(std::strtof(height, nullptr) - 0.16f) < 0.001f, "handy model preserves settings") ||
            !require(orca_session_object_count(handy.get()) > 0, "handy model contains geometry")) return 4;
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            edited(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = edited.get();
        int facets = 0, edges = 0, parts = 0;
        float volume = 0;
        if (!require(orca_session_add_primitive(edited.get(), 1, 20, 20, 20) == 0, "simplify fixture") ||
            !require(orca_session_mesh_stats(edited.get(), 0, &facets, &edges, &parts, &volume) == 0, "initial cylinder facets")) return 4;
        if (!require(facets > 64, "cylinder exposes its actual topology count")) return 4;
        const int before = facets;
        const int paint_states[] = {2, 1, 3, 1};
        for (int kind = 0; kind < 4; ++kind)
            if (!require(orca_session_paint_fill(edited.get(), 0, kind, paint_states[kind]) > 0, "paint simplify fixture")) return 4;
        if (!require(orca_session_simplify_mesh(edited.get(), 0, 64) > 0, "simplify native mesh") ||
            !require(orca_session_mesh_stats(edited.get(), 0, &facets, &edges, &parts, &volume) == 0 && facets < before,
                     "simplify reduces the actual mesh")) return 4;
        auto surface_area = [](const float *positions, size_t vertices, const uint32_t *indices, size_t count) {
            double area = 0;
            for (size_t i = 0; i < count; i += 3) {
                if (i + 2 >= count || indices[i] >= vertices || indices[i+1] >= vertices || indices[i+2] >= vertices)
                    return -1.0;
                const float *a = positions + 3 * indices[i], *b = positions + 3 * indices[i+1], *c = positions + 3 * indices[i+2];
                const double ux = b[0]-a[0], uy = b[1]-a[1], uz = b[2]-a[2];
                const double vx = c[0]-a[0], vy = c[1]-a[1], vz = c[2]-a[2];
                const double x = uy*vz-uz*vy, y = uz*vx-ux*vz, z = ux*vy-uy*vx;
                const double triangle_area = 0.5 * std::sqrt(x*x+y*y+z*z);
                if (!std::isfinite(triangle_area)) return -1.0;
                area += triangle_area;
            }
            return area;
        };
        float *base_positions = nullptr;
        uint32_t *base_indices = nullptr;
        size_t base_vertices = 0, base_count = 0;
        if (!require(orca_session_export_object_mesh(edited.get(), 0, &base_positions, &base_vertices, &base_indices, &base_count) == 0,
                     "export simplified topology")) return 4;
        std::unique_ptr<float, decltype(&orca_free)> base_vertex_owner(base_positions, orca_free);
        std::unique_ptr<uint32_t, decltype(&orca_free)> base_index_owner(base_indices, orca_free);
        const double base_area = surface_area(base_positions, base_vertices, base_indices, base_count);
        if (!require(base_area > 0 && base_count / 3 == size_t(facets), "mesh statistics match actual exported topology")) return 4;
        for (int kind = 0; kind < 4; ++kind) {
            int painted = 0;
            const int stats = orca_session_paint_stats(edited.get(), 0, kind, paint_states[kind], &painted);
            std::printf("Simplify painting kind=%d before=%d after=%d painted=%d\n", kind, before, facets, painted);
            if (!require(stats == 0 && painted > 0, "simplify retains painting")) return 4;
            float *positions = nullptr;
            uint32_t *indices = nullptr;
            size_t vertices = 0, count = 0;
            if (!require(orca_session_export_paint_mesh(edited.get(), 0, kind, paint_states[kind], &positions, &vertices, &indices, &count) == 0,
                         "export remapped painting")) return 4;
            std::unique_ptr<float, decltype(&orca_free)> vertex_owner(positions, orca_free);
            std::unique_ptr<uint32_t, decltype(&orca_free)> index_owner(indices, orca_free);
            const double painted_area = surface_area(positions, vertices, indices, count);
            std::printf("Simplify painting area=%.4f mesh area=%.4f\n", painted_area, base_area);
            // Painting has its own sub-triangulation and can legitimately exceed
            // the base face count. Validate topology and coverage, not that count.
            if (!require(count / 3 == size_t(painted) && painted_area > 0 &&
                         std::fabs(painted_area - base_area) / base_area < 0.01,
                         "remapped full painting covers the simplified mesh")) return 4;
        }
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            edited(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = edited.get();
        if (!require(orca_session_add_primitive(edited.get(), 0, 20, 20, 20) == 0, "cut fixture") ||
            !require(orca_session_cut_object_plane(edited.get(), 0, 0, 0, 10, 0, 0, 1, 1, 1) == 2,
                     "plane cut retains two halves") ||
            !require(orca_session_object_count(edited.get()) == 2, "cut output object count")) return 4;
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            edited(orca_session_create(argv[2]), orca_session_destroy);
        auto *s = edited.get();
        diagnostic_session = s;
        const std::string undo = directory + "/angled-cut-undo.3mf";
        float low[3]{}, high[3]{};
        if (!require(s && orca_session_add_primitive(s, 0, 20, 20, 20) == 0 &&
                     orca_session_translate_object(s, 0, 14, 23, 0) == 0 &&
                     orca_session_set_object_instances(s, 0, 2) == 0 &&
                     orca_session_object_instance_bounds(s, 0, 0, low, high) == 0 &&
                     orca_session_paint_fill(s, 0, 0, 1) > 0 && orca_session_snapshot(s, undo.c_str()) == 0,
                     "painted and translated angled-cut fixture with a linked copy")) return 4;
        const float x = (low[0] + high[0]) * 0.5f + 5.f, y = (low[1] + high[1]) * 0.5f;
        const float z = (low[2] + high[2]) * 0.5f;
        if (!require(orca_session_cut_object_plane(s, 0, x, y, z, 0, 0, 0, 1, 1) < 0 &&
                     orca_session_cut_object_plane(s, 0, x, y, z, 1, 0, std::numeric_limits<float>::quiet_NaN(), 1, 1) < 0 &&
                     orca_session_cut_object_plane(s, 0, x + 100, y, z, 1, 0, 1, 1, 0) < 0 &&
                     orca_session_object_count(s) == 1 && orca_session_object_instance_count(s, 0) == 2,
                     "invalid planes leave the original and its instances intact") ||
            !require(orca_session_cut_object_plane(s, 0, x, y, z, 1, 0, 1, 1, 1) == 2,
                     "angled cut crosses the translated first copy")) return 4;
        const auto check_piece = [s](int index, float expected) {
            int open_edges = 0, painted = 0;
            float volume = 0;
            return orca_session_mesh_stats(s, index, nullptr, &open_edges, nullptr, &volume) == 0 &&
                open_edges == 0 && std::abs(volume - expected) < 1.f &&
                orca_session_object_instance_count(s, index) == 2 &&
                orca_session_paint_stats(s, index, 0, 1, &painted) == 0 && painted > 0;
        };
        // Normal (1,0,1) with an offset of 5 in X leaves an upper triangular
        // prism with 15 mm legs, and the rest of the cube as the lower half.
        if (!require(check_piece(0, 2250.f) && check_piece(1, 5750.f),
                     "angled pieces conserve volume, retain painting and keep both copies") ||
            !require(orca_session_restore_snapshot(s, undo.c_str()) == 0 && orca_session_object_count(s) == 1 &&
                     check_piece(0, 8000.f), "undo snapshot restores the intact painted object") ||
            !require(orca_session_cut_object_plane(s, 0, x, y, z, 1, 0, 1, 0, 1) == 1 && check_piece(0, 5750.f),
                     "keeping only the lower half follows the supplied normal")) return 4;
        std::puts("PASS: angled cut, half-space selection, linked instances, paint and undo");
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            edited(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = edited.get();
        if (!require(orca_session_add_primitive(edited.get(), 0, 20, 20, 20) == 0, "boolean A") ||
            !require(orca_session_add_primitive(edited.get(), 0, 20, 20, 20) == 1, "boolean B") ||
            !require(orca_session_rotate_object_z(edited.get(), 1, 15) == 0, "boolean rotated operand") ||
            !require(orca_session_translate_object(edited.get(), 1, 8, 0, 4) == 0, "boolean overlapping operand")) return 4;
        float before_bounds[6] = {}, after_bounds[6] = {};
        if (!require(orca_session_model_bounds(edited.get(), &before_bounds[0], &before_bounds[1], &before_bounds[2],
                                              &before_bounds[3], &before_bounds[4], &before_bounds[5]) == 0,
                     "boolean world bounds before union") ||
            !require(orca_session_mesh_boolean(edited.get(), 0, 1, 0, 1) == 0, "native mesh union") ||
            !require(orca_session_object_count(edited.get()) == 1, "boolean removes the chosen operand") ||
            !require(orca_session_model_bounds(edited.get(), &after_bounds[0], &after_bounds[1], &after_bounds[2],
                                              &after_bounds[3], &after_bounds[4], &after_bounds[5]) == 0,
                     "boolean world bounds after union")) return 4;
        for (int axis = 0; axis < 6; ++axis)
            if (!require(std::fabs(before_bounds[axis] - after_bounds[axis]) < 0.001f,
                         "union preserves the operands' world bounds")) return 4;
    }
    std::printf("PASS: native simplify, plane cut and overlapping mesh union\n");
    if (!test_simplify_detail(argv[2])) return 4;
    {
        // One STL volume, two disconnected solids at different heights. This
        // distinguishes native Parts (one object) from Objects (independent).
        const std::string path = directory + "/disconnected.stl";
        std::ofstream fixture(path);
        const std::array<std::array<float, 3>, 4> vertices{{{0,0,0}, {10,0,0}, {0,10,0}, {0,0,10}}};
        const int faces[4][3] = {{0,2,1}, {0,1,3}, {0,3,2}, {1,2,3}};
        fixture << "solid disconnected\n";
        for (int part = 0; part < 2; ++part)
            for (const auto &face : faces) {
                fixture << "facet normal 0 0 0\nouter loop\n";
                for (int vertex : face)
                    fixture << "vertex " << vertices[vertex][0] + part * 25 << ' '
                            << vertices[vertex][1] << ' ' << vertices[vertex][2] + part * 12 << '\n';
                fixture << "endloop\nendfacet\n";
            }
        fixture << "endsolid disconnected\n";
        fixture.close();
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            split(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = split.get();
        if (!require(orca_session_load_model(split.get(), path.c_str()) == 0 &&
                     orca_session_model_part_count(split.get(), 0) == 1, "single-volume disconnected fixture") ||
            !require(orca_session_scale_object_axes(split.get(), 0, 1.1f, 0.8f, 1.2f) == 0 &&
                     orca_session_rotate_object_z(split.get(), 0, 17) == 0 &&
                     orca_session_translate_object(split.get(), 0, 17, -9, 6) == 0 &&
                     orca_session_set_object_option(split.get(), 0, "layer_height", "0.12") == 0 &&
                     orca_session_paint_fill(split.get(), 0, 2, 1) > 0, "split preserves transforms/settings/painting")) return 4;
        float before[6]{}, after[6]{};
        if (!require(orca_session_model_bounds(split.get(), before, before+1, before+2, before+3, before+4, before+5) == 0,
                     "split initial bounds") ||
            !require(orca_session_split_model(split.get(), 0, 99, 0, 0) < 0 &&
                     orca_session_model_part_count(split.get(), 0) == 1, "invalid part does not alter model") ||
            !require(orca_session_split_model(split.get(), 0, 0, 0, 0) == 2 &&
                     orca_session_object_count(split.get()) == 1 && orca_session_model_part_count(split.get(), 0) == 2,
                     "Split to parts retains one object with two volumes") ||
            !require(orca_session_model_part_name(split.get(), 0, 1) != nullptr &&
                     orca_session_model_part_name(split.get(), 0, 2) == nullptr, "part-name query bounds") ||
            !require(orca_session_model_bounds(split.get(), after, after+1, after+2, after+3, after+4, after+5) == 0,
                     "split parts bounds")) return 4;
        for (int axis = 0; axis < 6; ++axis)
            if (!require(std::fabs(before[axis] - after[axis]) < 0.001f, "parts preserve world bounds")) return 4;
        char regional[64]{};
        if (!require(orca_session_set_override(split.get(), 0, 1, 1, "wall_loops", "8") == 0 &&
                     orca_session_get_override(split.get(), 0, 1, 0, "wall_loops", regional, sizeof(regional)) == -2 &&
                     orca_session_get_override(split.get(), 0, 1, 1, "wall_loops", regional, sizeof(regional)) == 0 &&
                     std::string(regional) == "8", "part overrides do not leak into a sibling part")) return 4;
        const std::string snapshot = directory + "/split-parts.3mf";
        if (!require(orca_session_snapshot(split.get(), snapshot.c_str()) == 0, "snapshot split parts") ||
            !require(orca_session_split_model(split.get(), 0, 0, 1, 0) == 2 &&
                     orca_session_object_count(split.get()) == 2, "Split to objects creates independent objects") ||
            !require(orca_session_model_bounds(split.get(), after, after+1, after+2, after+3, after+4, after+5) == 0,
                     "split objects bounds")) return 4;
        for (int axis = 0; axis < 6; ++axis)
            if (!require(std::fabs(before[axis] - after[axis]) < 0.001f, "objects preserve XY/Z when Drop is off")) return 4;
        for (int object = 0; object < 2; ++object) {
            char value[64]{};
            int painted = 0;
            if (!require(orca_session_get_object_option(split.get(), object, "layer_height", value, sizeof(value)) == 0 &&
                         std::string(value) == "0.12", "split objects preserve object overrides") ||
                !require(orca_session_paint_stats(split.get(), object, 2, 1, &painted) == 0 && painted > 0,
                         "split objects retain native paint annotations")) return 4;
        }
        if (!require(orca_session_restore_snapshot(split.get(), snapshot.c_str()) == 0 &&
                     orca_session_object_count(split.get()) == 1 && orca_session_model_part_count(split.get(), 0) == 2,
                     "split snapshot restores multipart object") ||
            !require(orca_session_transform_selection(split.get(), 0, -1, 2, ORCA_TRANSFORM_MOVE, 0, 2, 0, 0) != 0,
                     "missing part rejected")) return 4;
        orca_selection_info first{}, second{}, changed{}, sibling{};
        if (!require(orca_session_selection_info(split.get(), 0, 0, 0, &first) == 0 &&
                     orca_session_selection_info(split.get(), 0, 0, 1, &second) == 0 && second.volume_mm3 > 0. &&
                     orca_session_transform_selection(split.get(), 0, -1, 1, ORCA_TRANSFORM_SCALE, 0, 2, 3, 1) == 0 &&
                     orca_session_transform_selection(split.get(), 0, -1, 1, ORCA_TRANSFORM_ROTATE, 1, 90, 0, 0) == 0 &&
                     orca_session_transform_selection(split.get(), 0, -1, 1, ORCA_TRANSFORM_MOVE, 0, 10, 0, 2) == 0 &&
                     orca_session_selection_info(split.get(), 0, 0, 1, &changed) == 0 &&
                     orca_session_selection_info(split.get(), 0, 0, 0, &sibling) == 0 &&
                     std::abs(changed.volume_mm3 / second.volume_mm3 - 6.) < 0.001 &&
                     sibling.volume_mm3 == first.volume_mm3 && sibling.width_mm == first.width_mm &&
                     orca_session_get_override(split.get(), 0, 1, 1, "wall_loops", regional, sizeof(regional)) == 0 &&
                     std::string(regional) == "8", "local part transforms preserve sibling mesh and per-part overrides") ||
            !require(orca_session_restore_snapshot(split.get(), snapshot.c_str()) == 0 &&
                     orca_session_selection_info(split.get(), 0, 0, 1, &changed) == 0 &&
                     std::abs(second.volume_mm3 - changed.volume_mm3) < 0.001,
                     "snapshot restores the original part volume") ||
            !require(orca_session_split_model(split.get(), 0, 0, 1, 1) == 2 &&
                     orca_session_model_bounds(split.get(), after, after+1, after+2, after+3, after+4, after+5) == 0 &&
                     std::fabs(after[2]) < 0.001f, "optional split auto-drop places results on bed")) return 4;
        const int count = orca_session_object_count(split.get());
        if (!require(orca_session_split_model(split.get(), 0, 0, 1, 0) < 0 &&
                     orca_session_object_count(split.get()) == count, "unsplittable object leaves the original intact")) return 4;
        std::printf("PASS: native Split to parts/objects, world placement, overrides, painting, snapshot and failure recovery\n");
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            arrangement(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = arrangement.get();
        auto *plate = arrangement.get();
        using Bounds = std::array<float, 6>;
        auto bounds = [&](Bounds &b) {
            return orca_session_model_bounds(plate, &b[0], &b[1], &b[2], &b[3], &b[4], &b[5]) == 0;
        };
        auto same_bounds = [](const Bounds &a, const Bounds &b) {
            return std::equal(a.begin(), a.end(), b.begin(), [](float x, float y) { return std::abs(x - y) < 0.001f; });
        };
        const auto gap = [](const Bounds &b) {
            // The two 10 mm squares keep their orientation, so their combined
            // bounds give the separation between their closest edges.
            return std::hypot(std::max(0.f, b[3] - b[0] - 20), std::max(0.f, b[4] - b[1] - 20));
        };
        auto wall_gap = [&] {
            orca_preview_segment_t *moves = nullptr;
            size_t move_count = 0, total = 0;
            if (orca_session_export_preview(plate, &moves, &move_count, &total) != 0)
                return -1.f;
            std::unique_ptr<orca_preview_segment_t, decltype(&orca_free)> owner(moves, orca_free);
            Bounds wall{120, 100, 0, 0, 0, 0};
            for (size_t i = 0; i < move_count; ++i) {
                const auto &move = moves[i];
                if (move.move_type != 10 || std::string(orca_preview_role_name(move.role)) != "Outer wall")
                    continue;
                wall[0] = std::min({wall[0], move.start_x, move.end_x});
                wall[1] = std::min({wall[1], move.start_y, move.end_y});
                wall[3] = std::max({wall[3], move.start_x, move.end_x});
                wall[4] = std::max({wall[4], move.start_y, move.end_y});
            }
            return wall[3] > wall[0] && wall[4] > wall[1] ? gap(wall) : -1.f;
        };
        Bounds automatic{}, spaced{}, restored{};
        const std::string snapshot = directory + "/arranged.3mf";
        const std::string arranged_gcode = directory + "/arranged.gcode";
        if (!require(plate && orca_session_set_printable_area(plate, 120, 100, 200) == 0 &&
                     orca_session_add_primitive(plate, 0, 10, 10, 4) == 0 &&
                     orca_session_add_primitive(plate, 0, 10, 10, 4) == 1,
                     "create overlapping arrange fixtures") ||
            !require(orca_session_arrange_plate(plate, 0, 0, 0) == 0 && bounds(automatic),
                     "arrange with desktop automatic spacing") ||
            !require(orca_session_slice_to_gcode(plate, arranged_gcode.c_str()) == 0 &&
                     orca_session_last_slice_stats(plate, nullptr, nullptr, nullptr) == 0,
                     "slice the automatically arranged plate") ||
            !require(orca_session_arrange_plate(plate, 20, 0, 0) == 0 && bounds(spaced) &&
                     gap(spaced) >= 19.98f && gap(spaced) > gap(automatic) + 5 &&
                     spaced[0] >= 0 && spaced[1] >= 0 && spaced[3] <= 120 && spaced[4] <= 100 &&
                     orca_session_last_slice_stats(plate, nullptr, nullptr, nullptr) != 0,
                     "custom spacing changes the actual layout and invalidates the previous slice") ||
            !require(orca_session_snapshot(plate, snapshot.c_str()) == 0 &&
                     orca_session_clear_model(plate) == 0 &&
                     orca_session_restore_snapshot(plate, snapshot.c_str()) == 0 &&
                     orca_session_object_count(plate) == 2 && bounds(restored) && same_bounds(restored, spaced) &&
                     orca_session_slice_to_gcode(plate, arranged_gcode.c_str()) == 0 &&
                     std::abs(wall_gap() - gap(spaced)) < 1.f,
                     "saved custom spacing survives 3MF restore and reslices") ||
            !require(orca_session_arrange_plate(plate, std::numeric_limits<float>::quiet_NaN(), 0, 0) < 0 &&
                     bounds(restored) && same_bounds(restored, spaced) &&
                     orca_session_last_slice_stats(plate, nullptr, nullptr, nullptr) == 0,
                     "invalid spacing preserves placement and existing slice")) return 4;

        Bounds original{}, fitted{};
        if (!require(orca_session_clear_model(plate) == 0 &&
                     orca_session_set_printable_area(plate, 60, 125, 200) == 0 &&
                     orca_session_add_primitive(plate, 0, 90, 10, 4) == 0 &&
                     orca_session_translate_object(plate, 0, 0, 0, 3) == 0 && bounds(original),
                     "create sideways bar with raised Z") ||
            !require(orca_session_arrange_plate(plate, 0, 0, 0) < 0 &&
                     bounds(fitted) && same_bounds(fitted, original),
                     "an unplaceable object leaves the plate unchanged") ||
            !require(orca_session_arrange_plate(plate, 0, 1, 0) == 0 && bounds(fitted) &&
                     fitted[0] >= 0 && fitted[1] >= 0 && fitted[3] <= 60 && fitted[4] <= 125 &&
                     std::abs(fitted[2] - original[2]) < 0.001f && std::abs(fitted[5] - original[5]) < 0.001f,
                     "auto rotation fits the bar and preserves vertical placement") ||
            !require(orca_session_rotate_object_z(plate, 0, 20) == 0 &&
                     orca_session_arrange_plate(plate, 0, 0, 1) == 0 && bounds(fitted) &&
                     std::abs(fitted[3] - fitted[0] - 10) < 0.01f && std::abs(fitted[4] - fitted[1] - 90) < 0.01f,
                     "Y-axis alignment uses the dominant footprint axis") ||
            !require(orca_session_set_option(plate, "bed_exclude_area", "20x45,40x45,40x80,20x80") == 0 &&
                     orca_session_arrange_plate(plate, 0, 0, 0) == 0 && bounds(fitted) &&
                     (fitted[3] <= 20 || fitted[0] >= 40),
                     "arrangement respects the bed's excluded footprint")) return 4;
        std::printf("PASS: native Arrange spacing, rotation, Y alignment, exclusions, snapshot, slicing and rejection\n");
    }
    diagnostic_session = session.get();
    int scope = -1;
    if (!require(orca_session_option_presentation("layer_height", &scope) >= 0 && scope == 0, "process option ownership") ||
        !require(orca_session_option_presentation("filament_type", &scope) >= 0 && scope == 1, "filament option ownership") ||
        !require(orca_session_option_presentation("nozzle_diameter", &scope) >= 0 && scope == 2, "printer option ownership") ||
        !require(orca_session_option_presentation("missing_option", &scope) == -1, "unknown option is hidden"))
        return 4;
    if (!require(orca_session_set_option(session.get(), "post_process", "zmod-preprocess.py") == 0, "configure post-processing") ||
        !require(orca_session_post_process_count(session.get()) == 1, "post-processing command count") ||
        !require(std::string(orca_session_post_process_script(session.get(), 0)) == "zmod-preprocess.py", "desktop post-processing command") ||
        !require(orca_session_post_process_script(session.get(), 1) == nullptr, "post-processing command bounds") ||
        !require(orca_session_set_option(session.get(), "post_process", "") == 0, "disable post-processing"))
        return 4;
    std::ifstream nozzle_data(std::string(argv[2]) + "/info/nozzle_info.json");
    if (!require(nozzle_data.good(), "bundled nozzle data is available"))
        return 4;
    if (!require(orca_session_set_option(session.get(), "layer_height", "0.16") == 0, "set project layer height"))
        return 4;
    if (!require(orca_session_add_box(session.get(), "Smoke cube", 20, 20, 20) >= 0, "create cube") ||
        !require(orca_session_repair_mesh(session.get(), 0) == 0, "repair cube through current engine API") ||
        !require(orca_session_save_3mf(session.get(), project.c_str()) == 0, "save project") ||
        !require(orca_session_load_model(session.get(), project.c_str()) == 0, "import project"))
        return 4;
    char loaded_height[64]{};
    if (!require(orca_session_object_count(session.get()) == 1, "project retains its model") ||
        !require(orca_session_get_option(session.get(), "layer_height", loaded_height, sizeof(loaded_height)) == 0,
                 "read restored project setting") ||
        !require(std::fabs(std::strtof(loaded_height, nullptr) - 0.16f) < 0.0001f,
                 "project retains its layer height"))
        return 4;
    // A real Orca-format project uses the Bambu/Orca reader, unlike our legacy
    // store_3mf snapshot above. Model loading and project config need explicit flags.
    if (!require(orca_session_set_option(session.get(), "layer_height", "0.2") == 0, "reset layer height") ||
        !require(orca_session_load_model(session.get(), (directory + "/orca-project.3mf").c_str()) == 0,
                 "import Orca-format 3MF geometry") ||
        !require(orca_session_object_count(session.get()) == 1, "Orca project retains its object") ||
        !require(orca_session_get_option(session.get(), "layer_height", loaded_height, sizeof(loaded_height)) == 0,
                 "read Orca project settings") ||
        !require(std::fabs(std::strtof(loaded_height, nullptr) - 0.16f) < 0.0001f,
                 "Orca project restores layer height"))
        return 4;
    {
        const struct {
            const char *filename;
            bool is_orca;
        } archives[] = {
            {"orca-snapshot-project.3mf", true},
            {"prusa-project.3mf", false},
            {"slic3r-no-application.3mf", false},
        };
        const struct {
            decltype(&orca_session_load_model) load;
            bool append;
            bool include_settings;
        } imports[] = {
            {orca_session_load_model, false, true},
            {orca_session_add_model, true, true},
            {orca_session_add_model_geometry, true, false},
        };
        for (const auto &archive : archives) {
            const std::string path = directory + "/" + archive.filename;
            for (const auto &mode : imports) {
                std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
                    sample(orca_session_create(argv[2]), orca_session_destroy);
                diagnostic_session = sample.get();
                if (!sample) return 3;
                if (!require(orca_session_set_option(sample.get(), "layer_height", "0.21") == 0 &&
                             orca_session_set_option(sample.get(), "wall_loops", "3") == 0 &&
                             orca_session_add_primitive(sample.get(), 0, 5, 5, 5) == 0,
                             "prepare existing plate and settings for Slic3r 3MF import") ||
                    !require(mode.load(sample.get(), path.c_str()) == 0, archive.filename)) return 4;

                const bool restored = archive.is_orca && mode.include_settings;
                const int first_imported = mode.append ? 1 : 0;
                const int object_count = first_imported + (restored ? 1 : 2);
                if (!require(orca_session_object_count(sample.get()) == object_count,
                             "Slic3r import replaces or adds objects with the requested instance grouping")) return 4;
                for (int object = first_imported; object < object_count; ++object) {
                    char walls[64]{};
                    const int result = orca_session_get_object_option(sample.get(), object, "wall_loops", walls, sizeof(walls));
                    if (!require(orca_session_object_instance_count(sample.get(), object) == (restored ? 2 : 1),
                                 "Slic3r import creates the expected instances for each object") ||
                        !require(restored ? result == 0 && std::string(walls) == "5" : result == -2,
                                 "Slic3r import applies object settings only for Orca project restoration")) return 4;
                }
                char height[64]{}, walls[64]{};
                if (!require(orca_session_get_option(sample.get(), "layer_height", height, sizeof(height)) == 0 &&
                             std::fabs(std::strtod(height, nullptr) - (restored ? 0.09 : 0.21)) < 1e-6 &&
                             orca_session_get_option(sample.get(), "wall_loops", walls, sizeof(walls)) == 0 &&
                             std::string(walls) == (restored ? "9" : "3"),
                             "Slic3r import applies global settings only for Orca project restoration")) return 4;
            }
        }
        std::printf("PASS: native Orca project restoration, foreign Slic3r imports and geometry-only additions\n");
    }
    diagnostic_session = session.get();
    float before[6]{}, after[6]{};
    if (!require(orca_session_model_bounds(session.get(), &before[0], &before[1], &before[2], &before[3], &before[4], &before[5]) == 0, "read pre-rotation bounds") ||
        !require(orca_session_rotate_object_axis(session.get(), 0, 2, 90) == 0, "rotate imported object around Z") ||
        !require(orca_session_model_bounds(session.get(), &after[0], &after[1], &after[2], &after[3], &after[4], &after[5]) == 0, "read rotated bounds") ||
        !require(std::fabs(before[0] + before[3] - after[0] - after[3]) < 0.001f &&
                 std::fabs(before[1] + before[4] - after[1] - after[4]) < 0.001f, "rotation preserves the visible object center") ||
        !require(orca_session_rotate_object_axis(session.get(), 0, 2, -90) == 0, "restore object rotation"))
        return 4;
    const char *options[][2] = {
        {"use_relative_e_distances", "1"}, {"layer_change_gcode", "G92 E0"},
        {"layer_height", "0.2"}, {"wall_loops", "2"},
        {"sparse_infill_density", "15%"}, {"filament_diameter", "1.75"},
        {"nozzle_diameter", "0.4"}, {"printable_area", "0x0,220x0,220x220,0x220"},
        {"printable_height", "250"},
        // A stale 2-filament matrix with four active filaments reproduced the
        // mobile G-code export failure. Preserve its custom 100 mm³ pair.
        {"filament_colour", "#FF0000;#00FF00;#0000FF;#FFFFFF"},
        {"filament_diameter", "1.75,1.75,1.75,1.75"},
        {"flush_volumes_matrix", "0,100,100,0"},
        {"printhost_apikey", "smoke-private-api-key"},
        {"flashforge_serial_number", "smoke-private-serial"}
    };
    for (const auto &option : options)
        if (!require(orca_session_set_option(session.get(), option[0], option[1]) == 0, option[0]))
            return 5;
    if (!require(orca_session_export_sliced_3mf(session.get(), output.c_str(), sliced_3mf.c_str()) != 0,
                 "sliced 3MF requires a completed local slice") ||
        !require(orca_session_slice_to_gcode(session.get(), output.c_str()) == 0, "slice"))
        return 6;
    if (!test_model_clipboard(directory, argv[2], output))
        return 6;
    char flush[2048]{};
    if (!require(orca_session_get_option(session.get(), "flush_volumes_matrix", flush, sizeof(flush)) == 0,
                 "read repaired flush matrix")) return 6;
    int separators = 0;
    for (const char *p = flush; *p; ++p) if (*p == ',') ++separators;
    if (!require(separators == 15, "flush matrix matches four filaments") ||
        !require(std::string(flush).find("0,100,") == 0, "preserve existing custom purge volume")) return 6;
    {
        std::ofstream post_processed(output, std::ios::binary | std::ios::app);
        if (!require(bool(post_processed << "\n; Host post-processing output\n"), "simulate a host post-processing edit"))
            return 7;
    }
    std::ifstream stream(output, std::ios::binary);
    const std::string gcode((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());
    if (!require(gcode.find(";TYPE:") != std::string::npos, "export contains toolpaths"))
        return 7;
    orca_preview_segment_t *segments = nullptr;
    size_t count = 0, total = 0;
    if (!require(orca_session_export_preview(session.get(), &segments, &count, &total) == 0,
                 "export processed preview"))
        return 8;
    std::unique_ptr<orca_preview_segment_t, decltype(&orca_free)> preview(segments, orca_free);
    if (!require(count > 0 && total == count, "preview preserves every processed move"))
        return 9;
    float max_z = 0.f;
    bool has_height = false;
    bool has_metrics = false;
    bool has_configured_color = false;
    unsigned int previous_gcode_id = 0;
    for (size_t i = 0; i < count; ++i) {
        if (!require(std::isfinite(segments[i].end_z), "finite preview coordinates"))
            return 10;
        if (!require(segments[i].gcode_id >= previous_gcode_id, "preview keeps G-code order")) return 10;
        previous_gcode_id = segments[i].gcode_id;
        if (!segments[i].travel && segments[i].height > 0) {
            has_height = true;
            if (segments[i].extruder_id == 0 && segments[i].color_rgba == 0xff0000ff)
                has_configured_color = true;
            if (segments[i].volumetric_flow > 0 && segments[i].actual_speed > 0 &&
                segments[i].layer_duration > 0 && segments[i].move_type == 10) has_metrics = true;
        }
        if (!segments[i].travel && segments[i].end_z > max_z)
            max_z = segments[i].end_z;
    }
    if (!require(has_metrics, "preview includes desktop speed, flow and layer time") || !require(has_height, "preview includes processed bead height") || !require(max_z > 19.f, "preview reaches the top of the cube"))
        return 11;
    if (!require(has_configured_color, "freshly sliced toolpaths use the configured red filament")) return 11;
    {
        const std::string color_setting = "; filament_colour = #FF0000";
        auto translucent_code = gcode;
        const auto color_position = translucent_code.find(color_setting);
        const auto wall_position = translucent_code.find(";TYPE:Outer wall");
        if (!require(color_position != std::string::npos && wall_position != std::string::npos &&
                     wall_position < color_position, "translucent preview fixture has real Orca toolpaths and embedded colors"))
            return 11;
        translucent_code.insert(color_position + color_setting.size(), "80");
        translucent_code.insert(wall_position, ";PAUSE_PRINT\n");
        const auto path = directory + "/translucent-preview.gcode";
        { std::ofstream fixture(path); fixture << translucent_code; }
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)> viewer(
            orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = viewer.get();
        if (!require(viewer && orca_session_load_gcode(viewer.get(), path.c_str()) == 0,
                     "open a G-code preview with a translucent filament and a pause")) return 11;
        const char *metadata = orca_session_preview_metadata_json(viewer.get());
        const std::string json = metadata ? metadata : "";
        if (!require(json.find("\"translucent_tool_palette\":[" + std::to_string(0xff000080u)) != std::string::npos &&
                     json.find("\"opaque_filament_layers\":[") != std::string::npos,
                     "preview retains the original tool alpha and the desktop's pause-layer exclusion")) return 11;
        const orca_preview_segment_t *moves = nullptr;
        size_t count = 0, total = 0;
        std::unique_ptr<orca_preview_buffer_t, decltype(&orca_preview_buffer_destroy)> translucent(
            orca_session_take_preview(viewer.get(), &moves, &count, &total), orca_preview_buffer_destroy);
        if (!require(translucent && moves && count > 0 &&
                     std::any_of(moves, moves + count, [](const orca_preview_segment_t &move) {
                         return !move.travel && move.color_rgba == 0xff000080u;
                     }), "imported extrusion color retains its original alpha byte")) return 11;
        diagnostic_session = session.get();
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            text(orca_session_create(argv[2]), orca_session_destroy);
        if (!text) return 3;
        diagnostic_session = text.get();
        constexpr float font_height = 12.f, thickness = 1.8f;
        if (!require(orca_session_set_option(text.get(), "printable_area", "10x20,250x20,250x240,10x240") == 0 &&
                     orca_session_load_gcode(text.get(), output.c_str()) == 0 &&
                     orca_session_last_slice_stats(text.get(), nullptr, nullptr, nullptr) == 0,
                     "text fixture starts with a shifted bed and an open preview")) return 11;
        if (!require(orca_session_add_text(text.get(), " \t\n ", font_height, thickness) < 0 &&
                     orca_session_add_text(text.get(), "O", std::numeric_limits<float>::infinity(), thickness) < 0 &&
                     orca_session_add_text(text.get(), "O", font_height, 0) < 0 &&
                     orca_session_add_text(text.get(), "\xFF", font_height, thickness) < 0 &&
                     orca_session_add_text(text.get(), u8"O\U0001F600", font_height, thickness) < 0 &&
                     orca_session_object_count(text.get()) == 0 &&
                     orca_session_last_slice_stats(text.get(), nullptr, nullptr, nullptr) == 0,
                     "invalid dimensions, blank text and unsupported UTF-8 preserve the preview")) return 11;
        if (!require(orca_session_add_text(text.get(), "O O", font_height, thickness) == 0 &&
                     orca_session_object_count(text.get()) == 1 &&
                     orca_session_last_slice_stats(text.get(), nullptr, nullptr, nullptr) != 0 &&
                     orca_session_preview_metadata_json(text.get()) == nullptr,
                     "adding text creates one object and clears stale preview and statistics")) return 11;
        auto read_text_bounds = [&](std::array<float, 6> &bounds) {
            float *b = bounds.data();
            return orca_session_model_bounds(text.get(), b, b+1, b+2, b+3, b+4, b+5) == 0;
        };
        std::array<float, 6> spaced{}, current{};
        if (!require(read_text_bounds(spaced) && std::fabs((spaced[0] + spaced[3]) * 0.5f - 130.f) < 0.002f &&
                     std::fabs((spaced[1] + spaced[4]) * 0.5f - 130.f) < 0.002f &&
                     std::fabs(spaced[2]) < 0.002f && std::fabs(spaced[5] - thickness) < 0.002f,
                     "text is centered on the configured bed at the requested thickness")) return 11;
        auto has_two_counters = [&]() {
            int facets = 0, open_edges = 0, parts = 0;
            float volume = 0;
            if (orca_session_mesh_stats(text.get(), 0, &facets, &open_edges, &parts, &volume) != 0 ||
                facets <= 0 || open_edges != 0 || parts != 2 || volume <= 0) return false;
            float *positions = nullptr;
            uint32_t *indices = nullptr;
            size_t vertices = 0, index_count = 0;
            const int code = orca_session_export_object_mesh(text.get(), 0, &positions, &vertices, &indices, &index_count);
            orca_free(positions);
            orca_free(indices);
            // A closed triangulated O has Euler characteristic zero because of its counter (through-hole).
            return code == 0 && index_count == size_t(facets) * 3 && vertices * 2 == size_t(facets);
        };
        const std::string snapshot = directory + "/embossed-text.3mf";
        if (!require(has_two_counters(), "each O is a real closed ring with a through-hole") ||
            !require(orca_session_snapshot(text.get(), snapshot.c_str()) == 0 &&
                     orca_session_clear_model(text.get()) == 0 &&
                     orca_session_add_text(text.get(), "OO", font_height, thickness) == 0 && read_text_bounds(current) &&
                     current[3] - current[0] < spaced[3] - spaced[0] - 0.5f,
                     "an internal space increases the glyph spacing") ||
            !require(orca_session_clear_model(text.get()) == 0 &&
                     orca_session_add_text(text.get(), "O O", font_height * 0.5f, thickness) == 0 && read_text_bounds(current) &&
                     std::fabs((current[3] - current[0]) * 2 - (spaced[3] - spaced[0])) < 0.05f,
                     "font height scales the letter outlines") ||
            !require(orca_session_add_text(text.get(), u8"\uD55C", font_height, thickness) == 1,
                     "bundled font accepts supported non-ASCII text") ||
            !require(orca_session_restore_snapshot(text.get(), snapshot.c_str()) == 0 &&
                     orca_session_object_count(text.get()) == 1 && has_two_counters(),
                     "3MF snapshots preserve the text mesh and its counters")) return 11;
        if (!require(orca_session_set_option(text.get(), "use_relative_e_distances", "1") == 0 &&
                     orca_session_set_option(text.get(), "layer_change_gcode", "G92 E0") == 0 &&
                     orca_session_slice_to_gcode(text.get(), (directory + "/embossed-text.gcode").c_str()) == 0 &&
                     orca_session_last_slice_stats(text.get(), nullptr, nullptr, nullptr) == 0,
                     "restored text slices through the normal G-code export")) return 11;
        std::printf("PASS: native extruded 3D text, spacing, counters, font scaling, bed placement, history and slicing\n");
    }
    {
        // An 8 × 8 grayscale PNG with offset bands at four different heights.
        constexpr uint8_t height_map[] = {
            0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d,
            0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x08,
            0x08, 0x00, 0x00, 0x00, 0x00, 0xe1, 0x64, 0xe1, 0x57, 0x00, 0x00, 0x00,
            0x23, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0x60, 0x60, 0x30, 0x30,
            0xd8, 0xb2, 0xe5, 0xff, 0x7f, 0x06, 0x38, 0x03, 0x9d, 0xcf, 0xc0, 0x00,
            0xa1, 0x0c, 0x0c, 0x10, 0x0c, 0x08, 0xb5, 0x65, 0x0b, 0x9c, 0x01, 0x00,
            0x3f, 0x44, 0x1e, 0x31, 0xc0, 0x87, 0x6b, 0x9e, 0x00, 0x00, 0x00, 0x00,
            0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
        };
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            textured(orca_session_create(argv[2]), orca_session_destroy);
        if (!textured) return 3;
        diagnostic_session = textured.get();
        int base_faces = 0, neighbor_faces = 0;
        float base_volume = 0;
        const std::string before_texture = directory + "/texture-before.3mf";
        const std::string baked_texture = directory + "/texture-baked.3mf";
        if (!require(orca_session_add_primitive(textured.get(), 0, 12, 12, 12) == 0 &&
                     orca_session_add_primitive(textured.get(), 0, 4, 4, 4) == 1 &&
                     orca_session_translate_object(textured.get(), 1, 35, 0, 0) == 0 &&
                     orca_session_set_override(textured.get(), 0, 1, 0, "wall_loops", "3") == 0 &&
                     orca_session_paint_fill(textured.get(), 0, 0, 1) > 0 &&
                     orca_session_mesh_stats(textured.get(), 0, &base_faces, nullptr, nullptr, &base_volume) == 0 &&
                     orca_session_mesh_stats(textured.get(), 1, &neighbor_faces, nullptr, nullptr, nullptr) == 0 &&
                     orca_session_snapshot(textured.get(), before_texture.c_str()) == 0 &&
                     orca_session_load_gcode(textured.get(), output.c_str()) == 0,
                     "texture fixture has a painted part, part override, neighbor and prior preview")) return 11;
        constexpr float depth = 0.6f, tile_size = 6.f, refinement = 0.6f;
        if (!require(orca_session_bake_texture_displacement(textured.get(), 0, 0, height_map, 7, depth, tile_size, refinement, 0, 0) < 0 &&
                     orca_session_bake_texture_displacement(textured.get(), 0, 1, height_map, sizeof(height_map), depth, tile_size, refinement, 0, 0) < 0 &&
                     orca_session_bake_texture_displacement(textured.get(), 0, 0, height_map, sizeof(height_map), depth, tile_size, -1.f, 0, 0) < 0 &&
                     orca_session_preview_metadata_json(textured.get()) != nullptr,
                     "invalid texture requests retain the previous preview")) return 11;
        if (!require(orca_session_bake_texture_displacement(textured.get(), 0, 0, height_map, sizeof(height_map), depth, tile_size, refinement, 0, 0) == 0 &&
                     orca_session_preview_metadata_json(textured.get()) == nullptr,
                     "native texture bake commits geometry and invalidates stale preview")) return 11;
        int baked_faces = 0, baked_open_edges = 0, unchanged_neighbor = 0, painted = 0;
        float baked_volume = 0, baked_min_z = 0;
        char part_walls[64]{};
        if (!require(orca_session_mesh_stats(textured.get(), 0, &baked_faces, &baked_open_edges, nullptr, &baked_volume) == 0 &&
                     baked_faces > base_faces && baked_open_edges == 0 && baked_volume > base_volume + 1.f &&
                     orca_session_model_bounds(textured.get(), nullptr, nullptr, &baked_min_z, nullptr, nullptr, nullptr) == 0 &&
                     std::fabs(baked_min_z) < 0.002f,
                     "texture adds closed tessellated relief to the part") ||
            !require(orca_session_mesh_stats(textured.get(), 1, &unchanged_neighbor, nullptr, nullptr, nullptr) == 0 &&
                     unchanged_neighbor == neighbor_faces &&
                     orca_session_paint_stats(textured.get(), 0, 0, 1, &painted) == 0 && painted > 0 &&
                     orca_session_get_override(textured.get(), 0, 1, 0, "wall_loops", part_walls, sizeof(part_walls)) == 0 &&
                     std::string(part_walls) == "3",
                     "texture preserves the neighbor, existing facet paint and part settings")) return 11;
        int restored_faces = 0;
        if (!require(orca_session_snapshot(textured.get(), baked_texture.c_str()) == 0 &&
                     orca_session_restore_snapshot(textured.get(), before_texture.c_str()) == 0 &&
                     orca_session_mesh_stats(textured.get(), 0, &restored_faces, nullptr, nullptr, nullptr) == 0 &&
                     restored_faces == base_faces,
                     "texture Undo snapshot restores the original tessellation") ||
            !require(orca_session_restore_snapshot(textured.get(), baked_texture.c_str()) == 0 &&
                     orca_session_mesh_stats(textured.get(), 0, &restored_faces, nullptr, nullptr, nullptr) == 0 &&
                     restored_faces == baked_faces,
                     "project retains baked texture triangles") ||
            !require(orca_session_set_option(textured.get(), "use_relative_e_distances", "1") == 0 &&
                     orca_session_set_option(textured.get(), "layer_change_gcode", "G92 E0") == 0 &&
                     orca_session_slice_to_gcode(textured.get(), (directory + "/texture-baked.gcode").c_str()) == 0 &&
                     orca_session_preview_metadata_json(textured.get()) != nullptr,
                     "restored texture geometry slices and rebuilds the preview")) return 11;
        std::printf("PASS: native texture displacement, tessellation, preserved edits, 3MF and slicing\n");
    }
    diagnostic_session = session.get();
    {
        orca_preview_segment_t *retained = nullptr;
        size_t retained_count = 0, retained_total = 0;
        if (!require(orca_session_split_model(session.get(), 0, 0, 1, 0) < 0,
                     "connected cube cannot be split") ||
            !require(orca_session_lay_on_face(session.get(), 0, 100000, 100000, 100000) < 0,
                     "failed face pick on an already sliced model") ||
            !require(orca_session_set_object_option(session.get(), 0, "wall_loops", "invalid") != 0 &&
                     orca_session_set_object_option(session.get(), 0, "nozzle_diameter", "0.8") != 0,
                     "reject invalid/global-only override on an already sliced model") ||
            !require(orca_session_edit_layer_profile(session.get(), 0, 0, std::numeric_limits<float>::quiet_NaN(), 0, 0) != 0,
                     "reject bad adaptive input on an already sliced model") ||
            !require(orca_session_set_option(session.get(), "wall_loops", "invalid") != 0,
                     "reject invalid global setting without replacing the slice") ||
            !require(orca_session_export_preview(session.get(), &retained, &retained_count, &retained_total) == 0 &&
                     retained_count == count && retained_total == total,
                     "unsuccessful staged split/face picks preserve the sliced preview")) {
            orca_free(retained);
            return 11;
        }
        orca_free(retained);
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            viewer(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = viewer.get();
        if (!require(orca_session_add_primitive(viewer.get(), 0, 5, 5, 5) == 0, "G-code viewer preserves plate fixture") ||
            !require(orca_session_set_option(viewer.get(), "layer_height", "0.16") == 0, "G-code viewer profile fixture") ||
            !require(orca_session_load_gcode(viewer.get(), output.c_str()) == 0, "open existing G-code") ||
            !require(orca_session_export_sliced_3mf(viewer.get(), output.c_str(), sliced_3mf.c_str()) != 0,
                     "a standalone G-code preview cannot be exported as a locally sliced plate") ||
            !require(orca_session_object_count(viewer.get()) == 1, "G-code opening keeps the prepare model")) return 11;
        char height[64] = {};
        if (!require(orca_session_get_option(viewer.get(), "layer_height", height, sizeof(height)) == 0 &&
                     std::fabs(std::strtof(height, nullptr) - 0.16f) < 0.001f,
                     "G-code embedded settings do not overwrite the selected presets")) return 11;
        orca_preview_segment_t *opened = nullptr;
        size_t opened_count = 0, opened_total = 0;
        if (!require(orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) == 0 && opened_count > 0,
                     "opened G-code has processed toolpaths")) return 11;
        orca_free(opened);
        const char *metadata = orca_session_preview_metadata_json(viewer.get());
        const std::string preview_metadata = metadata ? metadata : "";
        if (!require(preview_metadata.find("\"plate_centers\":[{") != std::string::npos,
                     "preview includes native accumulated plate mass centers")) return 11;
        if (!require(preview_metadata.find("bed_width") != std::string::npos &&
                     preview_metadata.find("filament_densities") != std::string::npos,
                     "preview metadata uses the file's bed and materials") ||
            !require(preview_metadata.find("\"belt\":") == std::string::npos,
                     "Cartesian preview omits the belt frame despite embedded default belt settings") ||
            !require(preview_metadata.find("translucent_tool_palette") == std::string::npos &&
                     preview_metadata.find("opaque_filament_layers") == std::string::npos,
                     "opaque jobs omit the translucency metadata")) return 11;
        if (!require(preview_metadata.find("\"material_type\":\"") != std::string::npos &&
                     preview_metadata.find("\"color\":\"#FF0000\"") != std::string::npos,
                     "opened preview retains the file's filament material and color for printer mapping")) return 11;
        if (!require(preview_metadata.find("\"total_seconds\":") != std::string::npos &&
                     preview_metadata.find("\"prepare_seconds\":") != std::string::npos &&
                     preview_metadata.find("\"model_filament\":") != std::string::npos &&
                     preview_metadata.find("\"cost\":") != std::string::npos &&
                     preview_metadata.find("\"name\":\"Outer wall\"") != std::string::npos &&
                     preview_metadata.find("\"distance_mm\":") != std::string::npos,
                     "preview metadata exposes the desktop line-type and total estimates")) return 11;
        const std::string invalid_gcode = directory + "/invalid-preview.gcode";
        { std::ofstream bad(invalid_gcode); bad << "M117 No extrusion\nG1 X10 Y10\n"; }
        if (!require(orca_session_load_gcode(viewer.get(), invalid_gcode.c_str()) != 0, "reject G-code without extrusion")) return 11;
        opened = nullptr;
        size_t retained_count = 0, retained_total = 0;
        if (!require(orca_session_export_preview(viewer.get(), &opened, &retained_count, &retained_total) == 0 &&
                     retained_count == opened_count && orca_session_object_count(viewer.get()) == 1,
                     "failed G-code open preserves preview and prepare model")) return 11;
        orca_free(opened);
        std::ifstream after_open(output);
        const std::string untouched((std::istreambuf_iterator<char>(after_open)), std::istreambuf_iterator<char>());
        if (!require(untouched == gcode, "G-code viewer never rewrites the opened file")) return 11;
        const orca_preview_segment_t *taken = nullptr;
        size_t taken_count = 0, taken_total = 0;
        if (!require(!orca_session_take_preview(nullptr, &taken, &taken_count, &taken_total) &&
                     !taken && taken_count == 0 && taken_total == 0 &&
                     !orca_session_take_preview(viewer.get(), nullptr, &taken_count, &taken_total),
                     "invalid transfer arguments leave the valid session cache untouched")) return 11;
        std::unique_ptr<orca_preview_buffer_t, decltype(&orca_preview_buffer_destroy)> owner(
            orca_session_take_preview(viewer.get(), &taken, &taken_count, &taken_total), orca_preview_buffer_destroy);
        if (!require(owner && taken && taken_count == retained_count && taken_total == retained_total,
                     "ownership transfer retains every processed move without sampling")) return 11;
        const float first_endpoint = taken[0].end_x, last_endpoint = taken[taken_count - 1].end_z;
        const auto *owned_records = taken;
        const size_t owned_count = taken_count;
        opened = nullptr; opened_count = 0; opened_total = 0;
        float taken_seconds = 0, taken_volume = 0; int taken_layers = 0;
        if (!require(orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) != 0 &&
                     !opened && opened_count == 0 && opened_total == 0,
                     "transferred records cannot be exported again as an empty success") ||
            !require(orca_session_last_slice_stats(viewer.get(), &taken_seconds, &taken_volume, &taken_layers) == 0 &&
                     taken_seconds > 0 && orca_session_preview_metadata_json(viewer.get()),
                     "ownership transfer preserves statistics and file metadata") ||
            !require(!orca_session_take_preview(viewer.get(), &taken, &opened_count, &opened_total) &&
                     !taken && opened_count == 0 && opened_total == 0,
                     "second transfer fails with cleared outputs")) return 11;
        if (!require(orca_session_load_gcode(viewer.get(), output.c_str()) == 0,
                     "reload repopulates session records after transfer") ||
            !require(orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) == 0 &&
                     opened && opened_count == taken_count && opened_total == taken_total,
                     "copying export remains available after reload")) return 11;
        orca_free(opened);
        for (int action = 0; action < 2; ++action) {
            if (!require(orca_session_load_gcode(viewer.get(), output.c_str()) == 0,
                         "reload preview before object setting edit/reset")) return 11;
            const int edited = action == 0
                ? orca_session_set_object_option(viewer.get(), 0, "wall_loops", "4")
                : orca_session_erase_object_option(viewer.get(), 0, "wall_loops");
            opened = nullptr; opened_count = 0; opened_total = 0;
            float seconds = 0, volume = 0; int layers = 0;
            const bool cleared = edited == 0 &&
                orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) != 0 &&
                orca_session_last_slice_stats(viewer.get(), &seconds, &volume, &layers) != 0;
            orca_free(opened);
            if (!require(cleared, "object setting edit and reset invalidate previous toolpaths and statistics")) return 11;
        }
        if (!require(orca_session_load_gcode(viewer.get(), output.c_str()) == 0 &&
                     orca_session_set_option(viewer.get(), "layer_height", "invalid") != 0 &&
                     orca_session_get_option(viewer.get(), "layer_height", height, sizeof(height)) == 0 &&
                     std::fabs(std::strtof(height, nullptr) - 0.16f) < 0.001f,
                     "invalid global edit preserves the old configuration")) return 11;
        const std::string invalid_config = directory + "/invalid-global-edit.ini";
        { std::ofstream config(invalid_config); config << "layer_height = 0.23\nwall_loops = invalid\n"; }
        if (!require(orca_session_load_config(viewer.get(), invalid_config.c_str()) != 0 &&
                     orca_session_get_option(viewer.get(), "layer_height", height, sizeof(height)) == 0 &&
                     std::fabs(std::strtof(height, nullptr) - 0.16f) < 0.001f,
                     "partially parsed config failure preserves old values")) return 11;
        opened = nullptr; opened_count = 0; opened_total = 0;
        const bool preserved = orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) == 0 &&
            opened_count == retained_count;
        orca_free(opened);
        if (!require(preserved, "invalid global edit preserves processed paths") ||
            !require(orca_session_set_option(viewer.get(), "layer_height", "0.18") == 0,
                     "accept new global process height")) return 11;
        opened = nullptr; opened_count = 0; opened_total = 0;
        const bool invalidated = orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) != 0 &&
            orca_session_last_slice_stats(viewer.get(), &taken_seconds, &taken_volume, &taken_layers) != 0;
        orca_free(opened);
        if (!require(invalidated, "successful global edit invalidates old toolpaths and statistics before reslicing")) return 11;
        const std::string valid_config = directory + "/valid-global-edit.ini";
        { std::ofstream config(valid_config); config << "layer_height = 0.19\n"; }
        if (!require(orca_session_load_gcode(viewer.get(), output.c_str()) == 0 &&
                     orca_session_load_config(viewer.get(), valid_config.c_str()) == 0,
                     "load valid global configuration over an existing preview")) return 11;
        opened = nullptr; opened_count = 0; opened_total = 0;
        const bool imported_invalidated = orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) != 0 &&
            orca_session_last_slice_stats(viewer.get(), &taken_seconds, &taken_volume, &taken_layers) != 0;
        orca_free(opened);
        if (!require(imported_invalidated, "successful config import invalidates prior paths and statistics")) return 11;
        if (!require(orca_session_load_gcode(viewer.get(), output.c_str()) == 0 &&
                     orca_session_set_object_instances(viewer.get(), 0, -1) < 0 &&
                     orca_session_set_object_instances(viewer.get(), 0, 1) == 0,
                     "invalid and unchanged copy counts preserve a loaded preview")) return 11;
        opened = nullptr; opened_count = 0; opened_total = 0;
        const bool copies_preserved = orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) == 0 &&
            opened_count == retained_count;
        orca_free(opened);
        if (!require(copies_preserved && orca_session_set_object_instances(viewer.get(), 0, 2) == 0,
                     "valid copy edit follows preserved preview")) return 11;
        opened = nullptr; opened_count = 0; opened_total = 0;
        const bool copies_invalidated = orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) != 0 &&
            orca_session_last_slice_stats(viewer.get(), &taken_seconds, &taken_volume, &taken_layers) != 0;
        orca_free(opened);
        if (!require(copies_invalidated, "accepted copy edit invalidates old toolpaths/statistics")) return 11;
        for (int action : {0, 1}) {
            if (!require(orca_session_load_gcode(viewer.get(), output.c_str()) == 0,
                         "load preview before shared paint mutation")) return 11;
            const int edited = action == 0 ? orca_session_paint_fill(viewer.get(), 0, 2, 1) :
                orca_session_paint_clear(viewer.get(), 0, 2);
            if (!require(action == 0 ? edited > 0 : edited == 0, "accept shared fill/clear paint")) return 11;
            opened = nullptr; opened_count = 0; opened_total = 0;
            const bool paint_invalidated = orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) != 0 &&
                orca_session_last_slice_stats(viewer.get(), &taken_seconds, &taken_volume, &taken_layers) != 0;
            orca_free(opened);
            if (!require(paint_invalidated, "accepted painting invalidates old toolpaths/statistics")) return 11;
        }
        if (!require(orca_session_load_gcode(viewer.get(), output.c_str()) == 0 &&
                     orca_session_paint_clear(viewer.get(), 0, 2) == 0 &&
                     orca_session_paint_fill(viewer.get(), 0, 2, orca_max_paint_filaments() + 1) < 0,
                     "empty clear and invalid color leave the previous preview intact")) return 11;
        opened = nullptr; opened_count = 0; opened_total = 0;
        const bool paint_preserved = orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) == 0 &&
            opened_count == retained_count;
        orca_free(opened);
        if (!require(paint_preserved, "unchanged/rejected painting preserves processed paths")) return 11;
        for (int action : {0, 1, 2}) {
            if (!require(orca_session_load_gcode(viewer.get(), output.c_str()) == 0 &&
                         orca_session_duplicate_object(viewer.get(), 99) < 0 &&
                         orca_session_delete_object(viewer.get(), 99) < 0,
                         "invalid duplicate/delete leave an existing preview unchanged")) return 11;
            opened = nullptr; opened_count = 0; opened_total = 0;
            const bool edit_preserved = orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) == 0 &&
                opened_count == retained_count &&
                orca_session_last_slice_stats(viewer.get(), &taken_seconds, &taken_volume, &taken_layers) == 0;
            orca_free(opened);
            if (!require(edit_preserved, "rejected model edit preserves paths and statistics")) return 11;
            const int edited = action == 0 ? orca_session_duplicate_object(viewer.get(), 0) :
                action == 1 ? orca_session_delete_object(viewer.get(), 0) : orca_session_clear_model(viewer.get());
            opened = nullptr; opened_count = 0; opened_total = 0;
            const bool edit_invalidated = edited >= 0 &&
                orca_session_export_preview(viewer.get(), &opened, &opened_count, &opened_total) != 0 &&
                orca_session_last_slice_stats(viewer.get(), &taken_seconds, &taken_volume, &taken_layers) != 0;
            orca_free(opened);
            if (!require(edit_invalidated, "successful duplicate/delete/clear invalidate paths and statistics")) return 11;
        }
        diagnostic_session = session.get();
        viewer.reset();
        if (!require(owned_records[0].end_x == first_endpoint && owned_records[owned_count - 1].end_z == last_endpoint,
                     "owned records survive later session edits, reloads and destruction")) return 11;
        orca_preview_buffer_destroy(nullptr);
        std::printf("PASS: standalone G-code preview, file metadata, preserved model/presets/source and failed-open recovery\n");
        std::printf("PASS: independent processed-preview buffer ownership and retained metadata/statistics\n");
    }
    diagnostic_session = session.get();
    // A reader failure must leave the existing model/config/preview usable.
    const std::string broken = directory + "/broken.3mf";
    { std::ofstream invalid(broken); invalid << "not a 3MF archive"; }
    if (!require(orca_session_load_model(session.get(), broken.c_str()) != 0, "reject invalid 3MF") ||
        !require(orca_session_object_count(session.get()) == 1, "failed import preserves the previous model"))
        return 11;
    double meters = 0., grams = 0., cost = 0.;
    if (!require(orca_session_last_slice_totals(session.get(), &meters, &grams, &cost) == 0 &&
                 meters > 0. && grams > 0. && cost >= 0. &&
                 orca_session_last_slice_totals(nullptr, &meters, &grams, &cost) != 0,
                 "plate totals include material for the preserved slice"))
        return 11;
    float previous_time = 0.f, previous_filament = 0.f;
    int previous_layers = 0;
    if (!require(orca_session_last_slice_stats(session.get(), &previous_time, &previous_filament, &previous_layers) == 0,
                 "failed import preserves valid slice statistics"))
        return 11;
    {
        const orca_preview_segment_t *taken = nullptr;
        size_t taken_count = 0, taken_total = 0;
        std::unique_ptr<orca_preview_buffer_t, decltype(&orca_preview_buffer_destroy)> owner(
            orca_session_take_preview(session.get(), &taken, &taken_count, &taken_total), orca_preview_buffer_destroy);
        if (!require(owner && taken_count > 0 && taken_count == taken_total, "transfer the local slice preview") ||
            !require(orca_session_export_sliced_3mf(session.get(), broken.c_str(), sliced_3mf.c_str()) != 0,
                     "reject an unrelated file as the current slice") ||
            !require(orca_session_export_sliced_3mf(session.get(), output.c_str(), output.c_str()) != 0,
                     "keep the source G-code intact if named as the destination") ||
            !require(orca_session_export_sliced_3mf(session.get(), output.c_str(), sliced_3mf.c_str()) == 0,
                     "export sliced 3MF after preview ownership transfer") ||
            !require(orca_session_export_sliced_3mf(session.get(), output.c_str(), sliced_3mf.c_str()) == 0,
                     "repeat export from the same finalized source")) return 11;

        mz_zip_archive archive{};
        if (!require(mz_zip_reader_init_file(&archive, sliced_3mf.c_str(), 0), "open the sliced 3MF archive")) return 11;
        const auto member = [&archive](const char *path) {
            size_t size = 0;
            std::unique_ptr<void, decltype(&mz_free)> bytes(mz_zip_reader_extract_file_to_heap(&archive, path, &size, 0), mz_free);
            return bytes ? std::string(static_cast<const char *>(bytes.get()), size) : std::string();
        };
        const std::string packed_gcode = member("Metadata/plate_1.gcode");
        const std::string md5 = member("Metadata/plate_1.gcode.md5");
        const std::string project_settings = member("Metadata/project_settings.config");
        const std::string slice_info = member("Metadata/slice_info.config");
        const std::string statistics = member("Metadata/plate_1.statistics.json");
        const std::string rels = member("Metadata/_rels/model_settings.config.rels");
        const std::string model = member("3D/3dmodel.model");
        const auto png_dimensions = [](const std::string &value, unsigned int expected) {
            if (value.size() < 24 || value.compare(0, 8, "\x89PNG\r\n\x1a\n") != 0 ||
                value.compare(12, 4, "IHDR") != 0)
                return false;
            const auto dimension = [&](size_t start) {
                unsigned int result = 0;
                for (size_t i = start; i < start + 4; ++i)
                    result = (result << 8) | static_cast<unsigned char>(value[i]);
                return result;
            };
            return dimension(16) == expected && dimension(20) == expected;
        };
        const std::string thumbnail = member("Metadata/plate_1.png");
        const std::string unlit = member("Metadata/plate_no_light_1.png");
        const std::string top = member("Metadata/top_1.png");
        const std::string pick = member("Metadata/pick_1.png");
        const std::string bounds = member("Metadata/plate_1.json");
        const std::string settings = member("Metadata/model_settings.config");
        const std::string cover_rels = member("_rels/.rels");
        const auto bbox = bounds.find("\"bbox_all\":[");
        double x0 = 0., y0 = 0., x1 = 0., y1 = 0.;
        const bool visual_metadata =
            png_dimensions(thumbnail, 256) && png_dimensions(unlit, 256) && thumbnail != unlit &&
            png_dimensions(top, 256) && png_dimensions(pick, 256) &&
            png_dimensions(member("Metadata/plate_1_small.png"), 128) &&
            settings.find("Metadata/plate_1.json") != std::string::npos &&
            settings.find("Metadata/pick_1.png") != std::string::npos &&
            cover_rels.find("/Metadata/plate_1_small.png") != std::string::npos &&
            bounds.find("\"bbox_objects\":[") != std::string::npos &&
            bounds.find("\"first_layer_time\":") != std::string::npos && bbox != std::string::npos &&
            std::sscanf(bounds.c_str() + bbox, "\"bbox_all\":[%lf,%lf,%lf,%lf", &x0, &y0, &x1, &y1) == 4 &&
            x1 > x0 && y1 > y0;
        mz_zip_reader_end(&archive);
        if (!require(visual_metadata, "real model thumbnails, small cover, pick map and sliced first-layer bounds") ||
            !require(packed_gcode == gcode && packed_gcode.find("; Host post-processing output") != std::string::npos,
                     "pack the actual post-processed G-code bytes") ||
            !require(md5.size() == 32 && md5.find_first_not_of("0123456789ABCDEF") == std::string::npos &&
                     rels.find("/Metadata/plate_1.gcode") != std::string::npos,
                     "write the desktop G-code checksum and relationship") ||
            !require(project_settings.find("\"layer_height\"") != std::string::npos &&
                     slice_info.find("<filament ") != std::string::npos && slice_info.find("#FF0000") != std::string::npos &&
                     !statistics.empty(), "include project settings, filament use and slice statistics") ||
            !require(packed_gcode.find("smoke-private-") == std::string::npos &&
                     project_settings.find("smoke-private-") == std::string::npos,
                     "keep printer credentials out of both the project settings and G-code") ||
            !require(model.find("<build") != std::string::npos && model.find("<item ") == std::string::npos,
                     "write the desktop sliced plate format with an empty model build")) return 11;
        using Record = std::unique_ptr<orca_plate_export_t, decltype(&orca_sliced_plate_release)>;
        Record first(orca_session_retain_sliced_plate(session.get(), 0), orca_sliced_plate_release);
        Record third(orca_session_retain_sliced_plate(session.get(), 2), orca_sliced_plate_release);
        const orca_plate_export_t *ordered[] = {first.get(), third.get()};
        const orca_plate_export_t *duplicates[] = {third.get(), third.get()};
        const auto all_path = directory + "/all.gcode.3mf";
        int ids[2] = {};
        if (!require(first && third &&
                     orca_session_export_sliced_plates(session.get(), duplicates, 2, all_path.c_str()) != 0 &&
                     orca_session_export_sliced_plates(session.get(), ordered, 2, output.c_str()) != 0,
                     "reject duplicate plate numbers and overwriting G-code") ||
            !require(orca_session_export_sliced_plates(session.get(), ordered, 2, all_path.c_str()) == 0 &&
                     orca_session_export_sliced_plates(session.get(), ordered, 2, all_path.c_str()) == 0 &&
                     orca_sliced_3mf_read(all_path.c_str(), ids, 2) == 2 && ids[0] == 1 && ids[1] == 3,
                     "repeat sliced plate export without renumbering empty slots")) return 11;
        archive = {};
        if (!require(mz_zip_reader_init_file(&archive, all_path.c_str(), 0), "open multi-plate slice")) return 11;
        const auto aggregate_bounds = bounds.substr(bbox, bounds.find(']', bbox) - bbox + 1);
        const bool all_match = member("Metadata/plate_1.gcode") == gcode && member("Metadata/plate_3.gcode") == gcode &&
            member("Metadata/plate_3.gcode.md5") == md5 && member("Metadata/plate_3.statistics.json") == statistics &&
            member("Metadata/_rels/model_settings.config.rels").find("/Metadata/plate_3.gcode") != std::string::npos &&
            member("Metadata/project_settings.config").find("smoke-private-") == std::string::npos &&
            member("Metadata/plate_3.png") == thumbnail && member("Metadata/plate_no_light_3.png") == unlit &&
            member("Metadata/top_3.png") == top && member("Metadata/pick_3.png") == pick &&
            member("Metadata/plate_3.json").find(aggregate_bounds) != std::string::npos &&
            member("Metadata/plate_2.png").empty() &&
            member("Metadata/plate_2.json").empty();
        mz_zip_reader_end(&archive);
        if (!require(all_match, "all plate bytes, checksums, statistics and sparse visual metadata")) return 11;
        const orca_plate_export_t *only_third[] = {third.get()};
        const auto third_path = directory + "/third.gcode.3mf";
        archive = {};
        if (!require(orca_session_export_sliced_plates(session.get(), only_third, 1, third_path.c_str()) == 0 &&
                     mz_zip_reader_init_file(&archive, third_path.c_str(), 0),
                     "export a retained slice when the first two plate slots are empty")) return 11;
        const bool sparse_cover = member("_rels/.rels").find("/Metadata/plate_3_small.png") != std::string::npos &&
            png_dimensions(member("Metadata/plate_3_small.png"), 128) && member("Metadata/plate_1.png").empty();
        mz_zip_reader_end(&archive);
        if (!require(sparse_cover, "the archive cover points to the first exported plate's real ID")) return 11;
        std::printf("PASS: sliced 3MF contains the finalized G-code and native plate metadata\n");
    }
    // A failed next slice must invalidate the prior successful statistics/preview.
    if (!require(orca_session_set_option(session.get(), "layer_height", "5") == 0, "set invalid layer height") ||
        !require(orca_session_slice_to_gcode(session.get(), (directory + "/invalid.gcode").c_str()) != 0,
                 "reject layer height above nozzle diameter"))
        return 12;
    orca_preview_segment_t *stale = nullptr;
    size_t stale_count = 0, stale_total = 0;
    if (!require(orca_session_export_preview(session.get(), &stale, &stale_count, &stale_total) != 0 &&
                 orca_session_export_sliced_3mf(session.get(), output.c_str(), sliced_3mf.c_str()) != 0,
                 "failed slice cannot export stale preview or sliced 3MF")) {
        orca_free(stale);
        return 13;
    }
    if (!require(orca_session_set_option(session.get(), "layer_height", "0.2") == 0, "restore valid layer height"))
        return 14;
    orca_session_set_progress_callback(session.get(), [](int percent, const char *, void *user) {
        if (percent >= 15)
            orca_session_cancel_slice(static_cast<orca_session_t *>(user));
    }, session.get());
    const int cancelled = orca_session_slice_to_gcode(session.get(), (directory + "/cancelled.gcode").c_str());
    orca_session_set_progress_callback(session.get(), nullptr, nullptr);
    if (!require(cancelled == -7, "cancel active slice"))
        return 15;
    const std::string recovered_gcode = directory + "/recovered.gcode";
    if (!require(orca_session_slice_to_gcode(session.get(), recovered_gcode.c_str()) == 0,
                 "slice again after cancellation"))
        return 16;
    if (!require(orca_session_translate_object(session.get(), 0, 1, 0, 0) == 0 &&
                 orca_session_export_sliced_3mf(session.get(), recovered_gcode.c_str(), sliced_3mf.c_str()) != 0 &&
                 orca_session_translate_object(session.get(), 0, -1, 0, 0) == 0,
                 "moving a model invalidates the locally sliced plate export")) return 16;
    {
        // Open a belt stream with a mirrored X, swapped Y/Z, a decoupled
        // machine tilt, and an origin reset, using the file's own settings.
        const auto config_start = gcode.find("; CONFIG_BLOCK_START");
        const auto config_end = gcode.find("; CONFIG_BLOCK_END", config_start);
        if (!require(config_end != std::string::npos, "belt fixture requires the native configuration block")) return 16;
        const std::string belt_path = directory + "/belt-preview.gcode";
        std::ofstream file(belt_path);
        file << "; generated by OrcaSlicer 2.5.1\n; belt_slice_rotation_angle = 45\n"
                "G90\nM83\nG1 Z18 F1200\nG92 Z0\n"
                ";LAYER_CHANGE\n; Z_HEIGHT:0.2\n;HEIGHT:0.2\n;WIDTH:0.45\n"
                "G1 X10 Y10 Z12 F1200\n;TYPE:Outer wall\nG1 X20 E1 F1200\n";
        file << gcode.substr(config_start, config_end - config_start)
             << "; belt_printer = 1\n; belt_slice_rotation = x\n; belt_slice_rotation_angle = 45\n"
                "; belt_frame_tilt_decouple = 1\n; belt_frame_tilt_angle = 30\n"
                "; gcode_remap_x = rev_x\n; gcode_remap_y = pos_z\n; gcode_remap_z = pos_y\n"
                "; CONFIG_BLOCK_END\n";
        file.close();
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            belt(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = belt.get();
        if (!require(belt && orca_session_load_gcode(belt.get(), belt_path.c_str()) == 0,
                     "reopen the belt preview on a default printer")) return 16;
        const char *json = orca_session_preview_metadata_json(belt.get());
        const std::string metadata = json ? json : "";
        const std::string key = "\"machine_to_designed\":[";
        const auto matrix = metadata.find(key);
        if (!require(matrix != std::string::npos && metadata.find("\"layer_heights\":{\"0\":") != std::string::npos,
                     "belt preview exposes the loaded file's inverse and layer labels")) return 16;
        const double expected[] = {-1, 0, 0, 220, 0, -std::sqrt(0.75), 1, -18, 0, 0.5, 0, 0};
        const char *entry = metadata.c_str() + matrix + key.size();
        for (double target : expected) {
            char *end = nullptr;
            const double value = std::strtod(entry, &end);
            if (!require(end != entry && std::abs(value - target) < 0.001 && (*end == ',' || *end == ']'),
                         "file's machine-to-designed matrix undoes remap, tilt and Z origin")) return 16;
            entry = end + 1;
        }
        orca_preview_segment_t *moves = nullptr;
        size_t count = 0, total = 0;
        if (!require(orca_session_export_preview(belt.get(), &moves, &count, &total) == 0 && count > 0,
                     "belt metadata leaves the recorded machine paths available")) return 16;
        std::unique_ptr<orca_preview_segment_t, decltype(&orca_free)> owned(moves, orca_free);
        if (!require(std::any_of(moves, moves + count, [](const auto &move) {
                return move.move_type == 10 && std::abs(move.end_x - 20) < 0.001 && std::abs(move.end_z - 30) < 0.001;
            }), "belt preview keeps raw G92-shifted machine coordinates")) return 16;
        std::printf("PASS: standalone belt preview retains both coordinate frames and source layer metadata\n");
        diagnostic_session = session.get();
    }
    {
        // Reopen the same interpreted motion with and without its own IMEX metadata.
        const auto config_end = gcode.find("; CONFIG_BLOCK_END");
        if (!require(config_end != std::string::npos, "IMEX fixture requires the native configuration block")) return 16;
        const std::string imex_path = directory + "/imex-preview.gcode";
        std::ofstream file(imex_path);
        file << gcode.substr(0, config_end)
             << "; is_imex = 1\n; imex_firmware_managed_zones = 0\n"
                "; imex_gantry_count = 1\n; imex_tools_per_gantry = 2\n; imex_tool_layout = front-left\n"
                "; imex_mode_names = Primary;Mirror\n; imex_mode_active_tools = \"\";0:P,1:M\n"
                "; imex_parallel_mode = Mirror\n; imex_nozzle_clearance_x = 8\n; imex_nozzle_clearance_y = 6\n"
                "; printable_area = 0x0,200x0,200x200,0x200\n"
                "; nozzle_diameter = 0.4,0.4\n; physical_extruder_map = 0,1\n"
                "; filament_colour = #26A69A;#FF0000\n; imex_head_filament_map = 1:1\n"
             << gcode.substr(config_end);
        file.close();
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            imex(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = imex.get();
        if (!require(imex && orca_session_load_gcode(imex.get(), imex_path.c_str()) == 0,
                     "reopen IMEX toolpaths on a default printer")) return 16;
        const char *raw_metadata = orca_session_preview_metadata_json(imex.get());
        const std::string metadata = raw_metadata ? raw_metadata : "";
        if (!require(metadata.find("\"imex\":") != std::string::npos &&
                     metadata.find("\"filament_color\":\"#26A69A\",\"mirror_x\":true") != std::string::npos &&
                     metadata.find("\"physical_head\":1,\"x_term\":200.0") != std::string::npos,
                     "embedded IMEX mode, bed and per-head color map control the carriage preview")) return 16;
        if (!require(orca_session_load_gcode(imex.get(), output.c_str()) == 0,
                     "reopen ordinary toolpaths after an IMEX job")) return 16;
        const char *ordinary = orca_session_preview_metadata_json(imex.get());
        if (!require(ordinary && std::strstr(ordinary, "\"imex\":") == nullptr,
                     "ordinary G-code clears stale IMEX carriage metadata")) return 16;
        std::printf("PASS: standalone IMEX preview uses the file's gantry, mirror motion and head colors\n");
        diagnostic_session = session.get();
    }
    {
        const std::string supported_gcode = directory + "/support-preview.gcode";
        const std::string prefix = "; generated by OrcaSlicer 2.5.1\nG90\nM83\nG92 E0\n"
                                   ";LAYER_CHANGE\n;Z:0.2\n;HEIGHT:0.2\n;WIDTH:0.45\nG1 Z0.2 F1200\n"
                                   "T1\n;TYPE:Support\nG1 X10 Y10 F6000\n";
        // Place the padding comment's CR and LF in different GCodeReader chunks.
        constexpr size_t chunk_size = 65536 * 10;
        const auto support_source_line = static_cast<unsigned>(std::count(prefix.begin(), prefix.end(), '\n')) + 2;
        std::ofstream fixture(supported_gcode, std::ios::binary);
        fixture << prefix << ';' << std::string(chunk_size - prefix.size() - 2, ' ') << "\r\n"
                   "G1 X20 E1 F1200\n"
                   ";TYPE:Support interface\nG1 Y20 E1 F1200\n"
                   "T0\n;TYPE:Outer wall\nG1 X10 E1 F1200\n"
                   ";LAYER_CHANGE\n;Z:0.4\nG1 Z0.4 F1200\n"
                   ";COLOR_CHANGE,T1,#264BBC\nG1 X20 E1 F1200\n"
                   ";COLOR_CHANGE,T0,#CC3344\nG1 X30 E1 F1200\n"
                   "T1\n;TYPE:Support\nG1 Y30 E1 F1200\n"
                   "T0\n;TYPE:Outer wall\nG1 X40 E1 F1200\n";
        // Dense layer changes must not overwrite older colors or base filament slots.
        for (int i = 0; i < 256; ++i)
            fixture << ";COLOR_CHANGE,T1,#AABBCC\n";
        fixture << "T1\n;TYPE:Support\nG1 Y40 E1 F1200\n";
        // An Orca-produced file requires its embedded configuration block.
        const auto config_start = gcode.find("; CONFIG_BLOCK_START");
        if (!require(config_start != std::string::npos, "real export contains embedded configuration")) return 16;
        fixture << gcode.substr(config_start);
        fixture.close();
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            supported(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = supported.get();
        if (!require(orca_session_load_gcode(supported.get(), supported_gcode.c_str()) == 0, "open support toolpath fixture")) return 16;
        orca_preview_segment_t *paths = nullptr;
        size_t count = 0, total = 0;
        if (!require(orca_session_export_preview(supported.get(), &paths, &count, &total) == 0, "export support paths")) return 16;
        bool support = false, interface = false, support_source_matches = false;
        bool interface_color_matches = false;
        std::vector<unsigned int> support_colors, wall_colors;
        for (size_t i = 0; i < count; ++i) {
            const auto &path = paths[i];
            const std::string role = orca_preview_role_name(path.role);
            if (path.move_type == 10 && !path.travel) {
                support |= role == "Support";
                interface |= role == "Support interface";
                support_source_matches |= role == "Support" && path.gcode_id == support_source_line;
                if (role == "Support" && path.extruder_id == 1) support_colors.push_back(path.color_rgba);
                interface_color_matches |= role == "Support interface" && path.extruder_id == 1 && path.color_rgba == 0x00ff00ff;
                if (role == "Outer wall" && path.extruder_id == 0) wall_colors.push_back(path.color_rgba);
            }
        }
        orca_free(paths);
        if (!require(support && interface, "support and interface remain physical extrusion paths")) return 16;
        if (!require(support_source_matches, "support extrusion keeps its source line after a split CRLF")) return 16;
        if (!require(interface_color_matches, "support interface retains the embedded green color") ||
            !require(support_colors == std::vector<unsigned int>{0x00ff00ff, 0x264bbcff, 0xaabbccff},
                     "support takes its pending layer color when selected and retains earlier colors") ||
            !require(wall_colors == std::vector<unsigned int>{0xff0000ff, 0xff0000ff, 0xcc3344ff, 0xcc3344ff},
                     "an inactive slot's color change leaves the model slot alone")) return 16;
        std::puts("PASS: support paths and layer color changes retained by native preview");
    }
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            dense(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = dense.get();
        if (!require(orca_session_add_primitive(dense.get(), 1, 20, 20, 20) == 0, "dense preview cylinder") ||
            !require(orca_session_set_option(dense.get(), "use_relative_e_distances", "1") == 0, "dense fixture extrusion mode") ||
            !require(orca_session_set_option(dense.get(), "layer_change_gcode", "G92 E0") == 0, "dense fixture layer reset") ||
            !require(orca_session_set_option(dense.get(), "min_layer_height", "0.04") == 0, "dense fixture layer limit") ||
            !require(orca_session_set_option(dense.get(), "resolution", "0.001") == 0, "retain dense fixture curve detail") ||
            !require(orca_session_set_option(dense.get(), "layer_height", "0.05") == 0, "fine preview layers") ||
            !require(orca_session_slice_to_gcode(dense.get(), (directory + "/dense-preview.gcode").c_str()) == 0,
                     "slice complete dense preview")) return 16;
        orca_preview_segment_t *full = nullptr;
        size_t full_count = 0, full_total = 0;
        if (!require(orca_session_export_preview(dense.get(), &full, &full_count, &full_total) == 0,
                     "export dense preview")) return 16;
        std::unique_ptr<orca_preview_segment_t, decltype(&orca_free)> full_preview(full, orca_free);
        if (!require(full_count > 60000 && full_count == full_total, "dense preview keeps every move beyond old sampling limit")) return 16;
        std::printf("PASS: full dense preview contains %zu moves without sampling\n", full_count);
    }
    diagnostic_session = session.get();
    const std::string data_dir = directory + "/preset-catalog";
    if (!require(orca_session_set_data_dir(session.get(), data_dir.c_str()) == 0, "set preset data directory") ||
        !require(orca_session_load_all_presets(session.get()) == 0, "load official preset catalog") ||
        !require(orca_session_import_preset_catalog(session.get(), (directory + "/mobile-presets.orca_bundle").c_str()) == 2,
                 "import native printer and filament bundle") ||
        !require(orca_session_select_printer(session.get(), "iOS imported printer") == 0, "select imported printer") ||
        !require(orca_session_select_filament(session.get(), "iOS imported PLA") == 0, "select imported filament") ||
        !require(orca_session_import_cloud_presets(session.get(), (directory + "/cloud-presets.json").c_str(), "fixture-owner") == 3,
                 "import all cloud preset types") ||
        !require(orca_session_select_printer(session.get(), "iOS cloud printer") == 0, "select cloud printer") ||
        !require(orca_session_select_filament(session.get(), "iOS cloud PLA") == 0, "select cloud filament") ||
        !require(orca_session_select_process(session.get(), "iOS cloud process") == 0, "select cloud process") ||
        !require(orca_session_export_user_profiles(session.get(), (directory + "/user-profile-export.json").c_str()) >= 5,
                 "export local and cloud profiles for sync"))
        return 16;
    if (!require(orca_session_preset_origin(session.get(), 2, "iOS cloud printer") == 2, "cloud printer ownership") ||
        !require(orca_session_preset_origin(session.get(), 1, "iOS cloud PLA") == 2, "cloud filament ownership") ||
        !require(orca_session_preset_origin(session.get(), 0, "iOS cloud process") == 2, "cloud process ownership") ||
        !require(orca_session_preset_origin(session.get(), 2, "iOS imported printer") == 1, "local printer ownership")) return 16;
    const char *native_variants = orca_session_printer_variants_json(session.get());
    const std::string variants = native_variants ? native_variants : "";
    if (!require(variants.find(R"("modelID":"Flashforge AD5X")") != std::string::npos &&
                 variants.find(R"("presetName":"Flashforge AD5X 0.4 nozzle")") != std::string::npos &&
                 variants.find(R"("presetName":"Flashforge AD5X 0.6 nozzle")") != std::string::npos &&
                 variants.find("iOS cloud printer") == std::string::npos &&
                 variants.find("iOS imported printer") == std::string::npos,
                 "setup exposes registered vendor variants and excludes personal and cloud presets") ||
        !require(std::string(orca_session_selected_printer(session.get())) == "iOS cloud printer",
                 "reading wizard variants preserves the selected cloud printer"))
        return 16;
    if (!require(orca_session_set_option(session.get(), "layer_height", "0.16") == 0 &&
                 orca_session_save_user_process(session.get(), "Existing Legacy Process") == 0,
                 "create a local process with a future cloud name collision")) return 16;
    const int recovered = orca_session_import_cloud_presets(session.get(),
        (directory + "/cloud-presets-recovery.json").c_str(), "fixture-owner");
    const std::string recovery_diagnostic = orca_session_last_error(session.get());
    if (!require(recovered == 2 && recovery_diagnostic.find("Could not import 5 of the cloud presets.") != std::string::npos,
                 "only valid cloud presets are imported and partial failures are diagnosed") ||
        !require(orca_session_preset_origin(session.get(), 0, "iOS foreign owner process") == 0 &&
                 !std::filesystem::exists(data_dir + "/user/default/process/base/iOS foreign owner process.json") &&
                 !std::filesystem::exists(data_dir + "/user/default/process/iOS foreign owner process.json"),
                 "cloud owner mismatch cannot register a profile") ||
        !require(orca_session_preset_origin(session.get(), 0, "Existing Legacy Process") == 1 &&
                 !std::filesystem::exists(data_dir + "/user/default/process/base/Existing Legacy Process.json") &&
                 !std::filesystem::exists(data_dir + "/user/default/process/Existing Legacy Process.json"),
                 "a pull cannot give an unrelated legacy file a cloud identity") ||
        !require(orca_session_preset_origin(session.get(), 2, "iOS imported printer") == 1,
                 "the cloud conflict preserves the original local printer") ||
        !require(orca_session_preset_origin(session.get(), 0, "iOS recovered child process") == 2 &&
                 orca_session_preset_origin(session.get(), 0, "iOS recovered base process") == 2 &&
                 orca_session_select_process(session.get(), "iOS recovered child process") == 0 &&
                 orca_session_select_process(session.get(), "iOS cloud process") == 0,
                 "valid cloud presets are selectable with children resolved after their parents")) return 16;
    if (!require(orca_session_apply_presets(session.get()) == 0 &&
                 orca_session_set_option(session.get(), "printable_height", "217") == 0 &&
                 orca_session_set_option(session.get(), "printhost_apikey", "preset-test-private-key") == 0 &&
                 orca_session_save_user_printer(session.get(), "iOS cloud printer") == 0 &&
                 orca_session_preset_origin(session.get(), 2, "iOS cloud printer") == 2,
                 "save changes to a cloud printer under its existing identity") ||
        !require(orca_session_save_user_printer(session.get(), "iOS imported printer") != 0 &&
                 orca_session_save_user_printer(session.get(), "../invalid") != 0 &&
                 std::string(orca_session_selected_printer(session.get())) == "iOS cloud printer",
                 "invalid or occupied save names preserve the active printer") ||
        !require(orca_session_save_user_printer(session.get(), "Saved Mobile Printer") == 0 &&
                 orca_session_preset_origin(session.get(), 2, "Saved Mobile Printer") == 1 &&
                 std::string(orca_session_selected_printer(session.get())) == "Saved Mobile Printer" &&
                 std::string(orca_session_selected_process(session.get())) == "iOS cloud process" &&
                 std::string(orca_session_selected_filament(session.get())) == "iOS cloud PLA",
                 "printer Save As makes a local preset and keeps other selections") ||
        !require(orca_session_export_user_profiles(session.get(), (directory + "/saved-user-profiles.json").c_str()) >= 6,
                 "saved printer is available for Orca Cloud upload")) return 17;
    {
        std::ifstream file(data_dir + "/user/default/machine/base/Saved Mobile Printer.json");
        const std::string saved((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());
        std::ifstream profiles(directory + "/saved-user-profiles.json");
        const std::string exported((std::istreambuf_iterator<char>(profiles)), std::istreambuf_iterator<char>());
        if (!require(saved.find("\"printable_height\": \"217\"") != std::string::npos &&
                     saved.find("\"layer_height\"") == std::string::npos &&
                     saved.find("\"nozzle_temperature\"") == std::string::npos &&
                     saved.find("printhost_apikey") == std::string::npos &&
                     exported.find("Saved Mobile Printer") != std::string::npos &&
                     exported.find("00000000-0000-4000-8000-000000000001") != std::string::npos &&
                     exported.find("preset-test-private-key") == std::string::npos,
                     "native printer save is scoped and the synchronized record omits credentials")) return 17;
    }
    // A filament snapshot must never overwrite process settings, including after
    // recreating the session and reading old on-disk user presets.
    if (!require(orca_session_set_option(session.get(), "layer_height", "0.12") == 0 &&
                 orca_session_set_option(session.get(), "post_process", "zmod-preprocess.py") == 0 &&
                 orca_session_save_user_process(session.get(), "Mobile+ Fine") == 0, "save process with sanitized name") ||
        !require(std::string(orca_session_selected_process(session.get())) == "Mobile_ Fine", "canonical saved process name") ||
        !require(orca_session_set_option(session.get(), "post_process", "") == 0 &&
                 orca_session_set_option(session.get(), "layer_height", "0.28") == 0 &&
                 orca_session_set_option(session.get(), "nozzle_temperature", "235") == 0 &&
                 orca_session_save_user_filament(session.get(), "Mobile+ PLA") == 0, "save filament independently")) return 17;
    {
        const std::filesystem::path root(data_dir + "/user_presets");
        const auto blocked_process = root / "process" / "Unavailable Process.json";
        const auto blocked_filament = root / "filament" / "Unavailable Filament.json";
        // A directory at the final filename causes a deterministic I/O refusal,
        // even when the integration runner can bypass file permission checks.
        std::filesystem::create_directory(blocked_process);
        std::filesystem::create_directory(blocked_filament);
        const std::string selected_process = orca_session_selected_process(session.get());
        const std::string selected_filament = orca_session_selected_filament(session.get());
        const int processes = orca_session_user_process_count(session.get());
        const int filaments = orca_session_user_filament_count(session.get());
        if (!require(orca_session_save_user_process(session.get(), "Unavailable Process") < 0 &&
                     std::string(orca_session_last_error(session.get())).find("Could not write user preset") != std::string::npos &&
                     selected_process == orca_session_selected_process(session.get()) &&
                     processes == orca_session_user_process_count(session.get()),
                     "an unwritable process target reports failure and preserves the selection") ||
            !require(orca_session_save_user_filament(session.get(), "Unavailable Filament") < 0 &&
                     std::string(orca_session_last_error(session.get())).find("Could not write user preset") != std::string::npos &&
                     selected_filament == orca_session_selected_filament(session.get()) &&
                     filaments == orca_session_user_filament_count(session.get()),
                     "an unwritable filament target reports failure and preserves the selection")) return 17;
        std::filesystem::remove(blocked_process);
        std::filesystem::remove(blocked_filament);
    }
    if (!require(orca_session_export_config(session.get(),
                 (data_dir + "/user_presets/filament/Legacy Full Filament.json").c_str()) == 0,
                 "write legacy full-snapshot filament fixture")) return 17;
    const std::string preset_zip = directory + "/user-preset-backup.zip";
    const int backed_up = orca_session_export_preset_bundle(session.get(), preset_zip.c_str());
    if (!require(backed_up >= 9, "portable backup includes native and legacy user presets")) return 17;
    const std::string uploaded_printer = directory + "/uploaded-printer.json";
    {
        std::ofstream output(uploaded_printer);
        output << R"([{"id":"00000000-0000-4000-8000-000000000004","updated_time":43,"adopt_local":true,
                        "content":{"name":"Saved Mobile Printer","type":"printer","version":"2.5.1",
                                   "printable_height":"217","printer_settings_id":"Saved Mobile Printer"}},
                       {"id":"00000000-0000-4000-8000-000000000005","updated_time":43,"adopt_local":true,
                        "content":{"name":"Existing Legacy Process","type":"print","version":"2.5.1",
                                   "layer_height":"0.16","print_settings_id":"Existing Legacy Process"}}])";
    }
    if (!require(orca_session_import_cloud_presets(session.get(), uploaded_printer.c_str(), "fixture-owner") == 2 &&
                 orca_session_preset_origin(session.get(), 2, "Saved Mobile Printer") == 2 &&
                 orca_session_preset_origin(session.get(), 0, "Existing Legacy Process") == 2,
                 "confirmed uploads adopt the native printer and legacy process into the cloud catalog")) return 17;
    {
        std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
            variants(orca_session_create(argv[2]), orca_session_destroy);
        diagnostic_session = variants.get();
        if (!require(orca_session_set_data_dir(variants.get(), data_dir.c_str()) == 0 &&
                     orca_session_set_option(variants.get(), "filament_type", "PLA") == 0 &&
                     orca_session_set_option(variants.get(), "filament_extruder_variant", "Direct Drive Standard;Direct Drive High Flow") == 0 &&
                     orca_session_set_option(variants.get(), "nozzle_temperature", "220,230") == 0 &&
                     orca_session_save_user_filament(variants.get(), "Variant Slot") == 0,
                     "single material with two nozzle variants")) return 17;
    }
    const std::string other_owner_presets = directory + "/second-owner-fixture.json";
    {
        std::ofstream output(other_owner_presets);
        output << R"([{"id":"00000000-0000-4000-8000-000000000006","updated_time":44,
                        "content":{"name":"iOS second account process","type":"process","version":"2.5.1",
                                   "layer_height":"0.27","print_settings_id":"iOS second account process"}}])";
    }
    diagnostic_session = session.get();
    if (!require(orca_session_import_cloud_presets(session.get(), other_owner_presets.c_str(), "another-fixture-owner") == 1,
                 "seed a second offline account in the shared desktop catalog")) return 17;
    const std::string inherited_local = directory + "/local-cloud-descendant.json";
    const std::string adopt_inherited_local = directory + "/adopt-local-cloud-descendant.json";
    {
        std::ofstream output(inherited_local);
        output << R"({"name":"iOS inherited local process","type":"process","version":"2.5.1",
                      "inherits":"iOS cloud process","layer_height":"0.26",
                      "print_settings_id":"iOS inherited local process"})";
    }
    {
        std::ofstream output(adopt_inherited_local);
        output << R"([{"id":"00000000-0000-4000-8000-000000000007","updated_time":45,"adopt_local":true,
                        "content":{"name":"iOS inherited local process","type":"process","version":"2.5.1",
                                   "layer_height":"0.29","print_settings_id":"iOS inherited local process"}}])";
    }
    if (!require(orca_session_import_preset_catalog(session.get(), inherited_local.c_str()) == 1 &&
                 orca_session_preset_origin(session.get(), 0, "iOS inherited local process") == 1,
                 "seed a pre-scope local process with a Cloud-owned inherited parent")) return 17;
    std::unique_ptr<orca_session_t, decltype(&orca_session_destroy)>
        reopened(orca_session_create(argv[2]), orca_session_destroy);
    diagnostic_session = reopened.get();
    auto has_named_preset = [&](int (*count)(orca_session_t *), const char *(*name)(orca_session_t *, int),
                                std::string_view sought) {
        for (int i = 0; i < count(reopened.get()); ++i) {
            const char *entry = name(reopened.get(), i);
            if (entry && entry == sought) return true;
        }
        return false;
    };
    auto read_preset_fixture = [](const std::filesystem::path &file) {
        std::ifstream input(file, std::ios::binary);
        return std::string(std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>());
    };
    const auto cloud_process_dir = std::filesystem::path(data_dir) / "user/default/process";
    auto cloud_process_file = cloud_process_dir / "iOS cloud process.json";
    if (!std::filesystem::exists(cloud_process_file))
        cloud_process_file = cloud_process_dir / "base/iOS cloud process.json";
    const std::string original_cloud_process = read_preset_fixture(cloud_process_file);
    const auto inherited_local_file = cloud_process_dir / "iOS inherited local process.json";
    const std::string original_inherited_local = read_preset_fixture(inherited_local_file);
    const std::filesystem::path conflict_import = std::filesystem::path(directory) / "iOS cloud process.json";
    const std::string scoped_export = directory + "/scoped-profiles.json";
    // Simulate a filesystem alias even on case-sensitive fixture volumes.
    const auto cloud_alias = cloud_process_file.parent_path() / "Existing Alias.json";
    const auto alias_import = std::filesystem::path(directory) / "existing-alias-import.json";
    {
        std::ofstream input(alias_import);
        input << R"({"name":"Existing Alias","type":"process","version":"2.5.1","inherits":"",
                     "print_settings_id":"Existing Alias","layer_height":"0.41"})";
    }
    {
        std::ofstream input(conflict_import);
        input << R"({"name":"iOS cloud process","type":"process","version":"2.5.1","inherits":"",
                     "print_settings_id":"iOS cloud process","layer_height":"0.41"})";
    }
    if (!require(!original_cloud_process.empty(), "Cloud comparison fixture contains the original preset") ||
        !require(original_inherited_local.find("iOS cloud process") != std::string::npos,
                 "the persisted local process still references its Cloud-owned parent") ||
        !require(orca_session_set_catalog_owner(reopened.get(), "") == 0 &&
                 orca_session_set_data_dir(reopened.get(), data_dir.c_str()) == 0 &&
                 orca_session_load_all_presets(reopened.get()) == 0 &&
                 !has_named_preset(orca_session_printer_count, orca_session_printer_name, "iOS cloud printer") &&
                 !has_named_preset(orca_session_process_count, orca_session_process_name, "iOS cloud process") &&
                 !has_named_preset(orca_session_filament_count, orca_session_filament_name, "iOS cloud PLA") &&
                 !has_named_preset(orca_session_user_process_count, orca_session_user_process_name, "Existing Legacy Process") &&
                 has_named_preset(orca_session_user_process_count, orca_session_user_process_name, "Mobile_ Fine") &&
                 orca_session_select_process(reopened.get(), "Mobile_ Fine") == 0,
                 "cold signed-out catalog keeps local choices and hides previously cached cloud presets and shadows") ||
        !require(orca_session_export_user_profiles(reopened.get(), scoped_export.c_str()) > 0 &&
                 read_preset_fixture(scoped_export).find("fixture-owner") == std::string::npos &&
                 read_preset_fixture(scoped_export).find("Existing Legacy Process") == std::string::npos &&
                 read_preset_fixture(scoped_export).find("iOS inherited local process") == std::string::npos,
                 "signed-out export excludes cloud presets, dependent local presets and legacy shadows") ||
        !require(orca_session_set_catalog_owner(reopened.get(), "fixture-owner") == 0 &&
                 std::string_view(orca_session_selected_process(reopened.get())) == "Mobile_ Fine" &&
                 orca_session_select_printer(reopened.get(), "iOS cloud printer") == 0 &&
                 orca_session_select_process(reopened.get(), "iOS cloud process") == 0 &&
                 orca_session_select_filament(reopened.get(), "iOS cloud PLA") == 0 &&
                 !has_named_preset(orca_session_process_count, orca_session_process_name, "iOS second account process") &&
                 orca_session_apply_presets(reopened.get()) == 0 &&
                 orca_session_set_option(reopened.get(), "layer_height", "0.18") == 0 &&
                 orca_session_export_user_profiles(reopened.get(), scoped_export.c_str()) > 0 &&
                 read_preset_fixture(scoped_export).find("fixture-owner") != std::string::npos &&
                 read_preset_fixture(scoped_export).find("iOS inherited local process") != std::string::npos,
                 "matching offline account reuses owned presets and preserves authorized existing selections")) return 17;
    std::filesystem::create_hard_link(cloud_process_file, cloud_alias);
    char scoped_value[256]{};
    if (!require(orca_session_set_catalog_owner(reopened.get(), "another-fixture-owner") == 0 &&
                 has_named_preset(orca_session_process_count, orca_session_process_name, "iOS second account process") &&
                 std::string_view(orca_session_selected_printer(reopened.get())).empty() &&
                 std::string_view(orca_session_selected_process(reopened.get())).empty() &&
                 std::string_view(orca_session_selected_filament(reopened.get())).empty() &&
                 std::string_view(orca_session_filament_slot_name(reopened.get(), 0)).empty() &&
                 orca_session_get_option(reopened.get(), "layer_height", scoped_value, sizeof(scoped_value)) == 0 &&
                 std::string_view(scoped_value) == "0.18",
                 "switching owners detaches cached names while preserving the open project's config") ||
        !require(orca_session_preset_origin(reopened.get(), 0, "iOS cloud process") == -1 &&
                 orca_session_select_printer(reopened.get(), "iOS cloud printer") < 0 &&
                 orca_session_select_process(reopened.get(), "iOS cloud process") < 0 &&
                 orca_session_select_process(reopened.get(), "Existing Legacy Process") < 0 &&
                 orca_session_select_filament(reopened.get(), "iOS cloud PLA") < 0 &&
                 orca_session_set_filament_slot(reopened.get(), 0, "iOS cloud PLA") < 0,
                 "other accounts cannot resolve foreign presets by name or choose them for a project slot") ||
        !require(orca_session_save_user_printer(reopened.get(), "iOS cloud printer") < 0 &&
                 orca_session_save_user_process(reopened.get(), "iOS cloud process") < 0 &&
                 orca_session_save_user_filament(reopened.get(), "iOS cloud PLA") < 0 &&
                 orca_session_import_user_preset(reopened.get(), conflict_import.c_str(), 0) < 0 &&
                 orca_session_import_preset_catalog(reopened.get(), conflict_import.c_str()) < 0 &&
                 orca_session_import_preset_catalog(reopened.get(), alias_import.c_str()) < 0 &&
                 orca_session_import_cloud_presets(reopened.get(), (directory + "/cloud-presets.json").c_str(), "fixture-owner") < 0 &&
                 read_preset_fixture(cloud_process_file) == original_cloud_process,
                 "foreign names refuse save, direct import and Cloud import without altering cached files") ||
        !require(orca_session_preset_origin(reopened.get(), 0, "iOS inherited local process") == -1 &&
                 orca_session_export_user_profiles(reopened.get(), scoped_export.c_str()) > 0 &&
                 read_preset_fixture(scoped_export).find("iOS inherited local process") == std::string::npos &&
                 orca_session_import_cloud_presets(reopened.get(), adopt_inherited_local.c_str(), "another-fixture-owner") < 0 &&
                 read_preset_fixture(inherited_local_file) == original_inherited_local,
                 "Cloud adoption cannot claim or export a local process by omitting its foreign inherited parent") ||
        !require(orca_session_set_catalog_owner(reopened.get(), nullptr) == 0 &&
                 orca_session_preset_origin(reopened.get(), 0, "iOS inherited local process") == 1 &&
                 orca_session_preset_origin(reopened.get(), 2, "Saved Mobile Printer") == 2 &&
                 orca_session_select_printer(reopened.get(), "Saved Mobile Printer") == 0 &&
                 orca_session_select_process(reopened.get(), "Mobile_ Fine") == 0 &&
                 orca_session_select_filament(reopened.get(), "Legacy Full Filament") == 0 &&
                 orca_session_apply_presets(reopened.get()) == 0, "restore saved printer, process and filament in fresh session")) return 17;
    std::filesystem::remove(cloud_alias);
    char restored_value[4096] = {};
    if (!require(orca_session_get_option(reopened.get(), "printable_height", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == "217", "saved printer height survives a fresh session") ||
        !require(orca_session_post_process_count(reopened.get()) == 1 &&
                 std::string(orca_session_post_process_script(reopened.get(), 0)) == "zmod-preprocess.py",
                 "Zmod command survives a fresh session and filament restore") ||
        !require(orca_session_get_option(reopened.get(), "layer_height", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == "0.12", "filament restore preserves process height") ||
        !require(orca_session_get_option(reopened.get(), "nozzle_temperature", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == "235", "process restore preserves filament temperature") ||
        !require(orca_session_add_project_filament(reopened.get()) == 0, "add project filament using native sizing") ||
        !require(orca_session_get_option(reopened.get(), "layer_height", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == "0.12", "adding filament preserves process edits")) return 17;
    const int mix_ids[] = {1, 2}, mix_ratios[] = {40, 60}, bad_ratios[] = {40, 40};
    if (!require(orca_session_add_mixed_filament(reopened.get(), mix_ids, bad_ratios, 2, 0, 0, 0) != 0,
                 "reject invalid mixed ratios") ||
        !require(orca_session_add_mixed_filament(reopened.get(), mix_ids, mix_ratios, 2, 1, 0, 1) == 0,
                 "native mixed filament with per-part gradient") ||
        !require(orca_session_get_option(reopened.get(), "filament_mixed_components", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value).find("1,2") != std::string::npos, "mixed physical component metadata") ||
        !require(orca_session_get_option(reopened.get(), "filament_mixed_gradient_range", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value).find("0.9000,0.1000") != std::string::npos, "desktop linear gradient metadata")) return 17;
    {
        auto swatch = [&](const char *range, const char *curve) {
            const char *json = orca_mixed_filament_swatch_json("#E02331;#3975D0", mix_ratios, 2, range, curve);
            return json ? std::string(json) : std::string{};
        };
        const std::string fixed = swatch(nullptr, nullptr);
        const std::string linear = swatch("0.9,0.1", "");
        const std::string custom = swatch("0.9,0.1", "0,0.9|0.5,0.8|1,0.1");
        const char *ramps = orca_session_filament_gradient_swatches_json(reopened.get());
        if (!require(std::count(fixed.begin(), fixed.end(), '#') == 1, "fixed mix shows one native pigment color") ||
            !require(std::count(linear.begin(), linear.end(), '#') == 64 && swatch("0.1,0.9", "") != linear,
                     "gradient swatches display 64 native colors and reverse with endpoints") ||
            !require(custom != linear && custom == swatch("0.1,0.9", "0,0.9|0.5,0.8|1,0.1"),
                     "the native custom curve controls the swatch rather than the linear range") ||
            !require(ramps && std::string(ramps).find("[[],[],[") == 0 &&
                     std::count(ramps, ramps + std::char_traits<char>::length(ramps), '#') == 64,
                     "project swatches keep physical slots empty and sample the gradient mix")) return 17;
    }
    diagnostic_session = reopened.get();
    const char *mix_info = orca_session_mixed_filament_json(reopened.get(), 2);
    if (!require(mix_info != nullptr, "read existing mixed slot")) return 17;
    const std::string mix_before = mix_info;
    const std::string mix_profile = orca_session_filament_slot_name(reopened.get(), 2);
    const int edited_ratios[] = {30, 70};
    if (!require(orca_session_update_mixed_filament(reopened.get(), 2, bad_ratios, 2, -1, 0) != 0,
                 "reject an invalid ratio edit") ||
        !require(orca_session_update_mixed_filament(reopened.get(), 0, edited_ratios, 2, -1, 0) != 0,
                 "reject editing a physical slot as mixed")) return 17;
    mix_info = orca_session_mixed_filament_json(reopened.get(), 2);
    if (!require(mix_info && std::string(mix_info) == mix_before, "failed mix edits preserve metadata") ||
        !require(orca_session_update_mixed_filament(reopened.get(), 2, edited_ratios, 2, 2, 0) == 0,
                 "edit proportions and reverse a linear gradient") ||
        !require(orca_session_get_option(reopened.get(), "filament_mixed_sublayer_ratios", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value).find("0.3000,0.7000") != std::string::npos, "updated native ratios") ||
        !require(orca_session_get_option(reopened.get(), "filament_mixed_gradient_range", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value).find("0.1000,0.9000") != std::string::npos, "updated native gradient") ||
        !require(std::string(orca_session_filament_slot_name(reopened.get(), 2)) == mix_profile,
                 "mix edit preserves preset identity") ||
        !require(orca_session_get_option(reopened.get(), "layer_height", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == "0.12", "mix edit preserves process settings")) return 17;
    if (!require(orca_session_set_option(reopened.get(), "filament_mixed_gradient_curve", "\"\";\"\";\"0,0.1|0.5,0.5|1,0.9\"") == 0,
                 "import custom gradient fixture")) return 17;
    orca_session_get_option(reopened.get(), "filament_mixed_gradient_curve", restored_value, sizeof(restored_value));
    const std::string imported_curve = restored_value;
    if (!require(orca_session_update_mixed_filament(reopened.get(), 2, mix_ratios, 2, -1, 1) == 0,
                 "change ratios while retaining an imported curve") ||
        !require(orca_session_get_option(reopened.get(), "filament_mixed_gradient_curve", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == imported_curve, "ratio edit does not replace imported curve") ||
        !require(orca_session_set_option(reopened.get(), "filament_mixed_sublayer_ratios", "\"\";\"\";\"0.3333,0.6667\"") == 0,
                 "import precise ratios")) return 17;
    orca_session_get_option(reopened.get(), "filament_mixed_sublayer_ratios", restored_value, sizeof(restored_value));
    const std::string imported_ratios = restored_value;
    if (!require(orca_session_update_mixed_filament(reopened.get(), 2, nullptr, 0, -1, 1) == 0,
                 "preserve exact imported mix without changing fields") ||
        !require(orca_session_get_option(reopened.get(), "filament_mixed_gradient_curve", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == imported_curve, "custom gradient remains byte-identical") ||
        !require(orca_session_get_option(reopened.get(), "filament_mixed_sublayer_ratios", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == imported_ratios, "untouched precise ratios remain byte-identical") ||
        !require(orca_session_update_mixed_filament(reopened.get(), 2, mix_ratios, 2, 1, 1) == 0,
                 "restore initial mix for subsequent profile regression cases")) return 17;
    {
        double gradient_min = 0, gradient_max = 1;
        orca_mixed_gradient_limits(&gradient_min, &gradient_max);
        if (!require(gradient_min > 0 && gradient_max < 1 && gradient_min < gradient_max,
                     "native gradient editor bounds keep both filaments flowing") ||
            !require(orca_session_set_option(reopened.get(), "filament_mixed_gradient_curve", "\"\";\"\";\"0,0.2|0.5,0.6|1,0.8\"") == 0,
                     "gradient control curve fixture")) return 17;
        orca_session_get_option(reopened.get(), "filament_mixed_gradient_curve", restored_value, sizeof(restored_value));
        const std::string gradient_curve_before = restored_value;
        if (!require(orca_session_edit_mixed_gradient(reopened.get(), 2, nullptr, 0, nullptr, 0, 0,
                         "0.2345,0.7654", "0,0.2|0.5,0.6|1,0.8", 0) == 0,
                     "disable custom gradient while retaining exact range and curve") ||
            !require(orca_session_get_option(reopened.get(), "filament_mixed_gradient_curve", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) == gradient_curve_before, "disabled gradient retains curve bytes") ||
            !require(orca_session_edit_mixed_gradient(reopened.get(), 2, nullptr, 0, nullptr, 0, 1,
                         "0.2345,0.7654", "0,0.2|0.5,0.6|1,0.8", 1) == 0,
                     "re-enable imported gradient and per-part mode")) return 17;
        const char *gradient_info = orca_session_mixed_filament_json(reopened.get(), 2);
        if (!require(gradient_info != nullptr, "read updated gradient")) return 17;
        const std::string gradient_info_before = gradient_info;
        if (!require(orca_session_edit_mixed_gradient(reopened.get(), 2, nullptr, 0, nullptr, 0, 1,
                         "0,1", "", 0) != 0 &&
                     orca_session_edit_mixed_gradient(reopened.get(), 2, nullptr, 0, nullptr, 0, 1,
                         "nan,0.8", "", 0) != 0, "reject degenerate and non-finite endpoint edits")) return 17;
        gradient_info = orca_session_mixed_filament_json(reopened.get(), 2);
        if (!require(gradient_info && std::string(gradient_info) == gradient_info_before,
                     "invalid gradient edits preserve previous metadata") ||
            !require(orca_session_edit_mixed_gradient(reopened.get(), 2, nullptr, 0, nullptr, 0, 1,
                         "0.25,0.75", "", 0) == 0,
                     "explicit linear selection clears imported curve") ||
            !require(orca_session_get_option(reopened.get(), "filament_mixed_gradient_range", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value).find("0.25,0.75") != std::string::npos,
                     "custom linear endpoints reach native project metadata") ||
            !require(orca_session_update_mixed_filament(reopened.get(), 2, mix_ratios, 2, 1, 1) == 0,
                     "restore legacy default gradient fixture")) return 17;
    }
    std::printf("PASS: existing mix edits, invalid-edit isolation, preset/process identity and imported curve preservation\n");
    std::printf("PASS: native mixed filament ratios, validation and gradient metadata\n");
    diagnostic_session = reopened.get();
    if (!require(orca_session_set_option(reopened.get(), "nozzle_temperature", "245,211,240") == 0 &&
                 orca_session_save_user_filament(reopened.get(), "Slot Target") == 0 &&
                 orca_session_select_filament(reopened.get(), "Legacy Full Filament") == 0 &&
                 orca_session_set_option(reopened.get(), "nozzle_temperature", "235,211,240") == 0 &&
                 orca_session_set_option(reopened.get(), "layer_height", "0.13") == 0,
                 "slot assignment fixture and unsaved process edit")) return 17;
    char colors_before[4096]{};
    orca_session_get_option(reopened.get(), "filament_colour", colors_before, sizeof(colors_before));
    if (!require(orca_session_set_filament_slot(reopened.get(), 1, "Slot Target") == 0,
                 "assign personal profile to second physical slot") ||
        !require(std::string(orca_session_selected_filament(reopened.get())) == "Legacy Full Filament" &&
                 std::string(orca_session_filament_slot_name(reopened.get(), 1)) == "Slot Target",
                 "second-slot assignment does not steal first-slot selection") ||
        !require(orca_session_get_option(reopened.get(), "nozzle_temperature", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == "235,245,240", "only the selected physical slot changes") ||
        !require(orca_session_get_option(reopened.get(), "layer_height", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == "0.13", "slot assignment preserves unsaved process edits") ||
        !require(orca_session_get_option(reopened.get(), "filament_colour", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == colors_before, "slot assignment preserves project colors") ||
        !require(orca_session_set_filament_slot(reopened.get(), 1, "missing profile") < 0 &&
                 orca_session_set_filament_slot(reopened.get(), 99, "Slot Target") < 0 &&
                 orca_session_set_filament_slot(reopened.get(), 2, "Slot Target") < 0,
                 "reject missing profiles, invalid slots and direct mixed-slot assignment")) return 17;
    if (!require(orca_session_set_option(reopened.get(), "nozzle_temperature", "235,213,240") == 0 &&
                 orca_session_set_filament_slot(reopened.get(), 0, "Slot Target") == 0,
                 "assign first physical slot and its derived mix") ||
        !require(orca_session_get_option(reopened.get(), "nozzle_temperature", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == "245,213,245", "update dependent mix while retaining other slot edits") ||
        !require(orca_session_set_filament_slot(reopened.get(), 1, "Variant Slot") == 0 &&
                 orca_session_get_option(reopened.get(), "nozzle_temperature", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == "245,220,230,245", "material assignment retains both nozzle variants") ||
        !require(orca_session_set_filament_slot(reopened.get(), 1, "Slot Target") == 0 &&
                 orca_session_get_option(reopened.get(), "nozzle_temperature", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == "245,245,245", "variant removal keeps other filament values aligned") ||
        !require(orca_session_get_option(reopened.get(), "filament_mixed_gradient_range", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value).find("0.9000,0.1000") != std::string::npos, "preset changes retain mixing metadata")) return 17;
    std::printf("PASS: per-slot personal materials, process/color isolation, dependent mixes and nozzle-variant alignment\n");
    {
        // The first component owns the virtual slot's material/nozzle variants.
        // Keep unsaved physical temperatures while changing that inheritance.
        diagnostic_session = reopened.get();
        const int reordered[] = {2, 1};
        if (!require(orca_session_set_filament_slot(reopened.get(), 1, "Variant Slot") == 0 &&
                     orca_session_set_option(reopened.get(), "nozzle_temperature", "246,221,231,247") == 0 &&
                     orca_session_replace_mixed_components(reopened.get(), 2, reordered, 2, nullptr, 0, -1, 0) == 0,
                     "replace first mixed component without reassigning physical slots") ||
            !require(orca_session_get_option(reopened.get(), "nozzle_temperature", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) == "246,221,231,220,230", "new virtual variants preserve physical edits") ||
            !require(std::string(orca_session_filament_slot_name(reopened.get(), 2)) == "Variant Slot" &&
                     std::string(orca_session_selected_filament(reopened.get())) == "Slot Target", "virtual inheritance keeps first selection") ||
            !require(orca_session_get_option(reopened.get(), "filament_mixed_sublayer_ratios", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value).find("0.4000,0.6000") != std::string::npos, "component reordering preserves exact proportions") ||
            !require(orca_session_get_option(reopened.get(), "layer_height", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) == "0.13", "component reordering preserves process edits")) return 17;
    }
    {
        // Reuse the already loaded catalog, rather than allocate a third one.
        diagnostic_session = session.get();
        if (!require(orca_session_set_option(session.get(), "filament_colour", "#FF0000;#00FF00;#0000FF;#FFFFFF") == 0 &&
                     orca_session_add_project_filament(session.get()) == 0 &&
                     orca_session_add_mixed_filament(session.get(), mix_ids, mix_ratios, 2, 0, 0, 0) == 0,
                     "component transition fixture with five physical slots") ||
            !require(orca_session_clear_model(session.get()) == 0 &&
                     orca_session_add_primitive(session.get(), 0, 10, 10, 10) == 0 &&
                     orca_session_set_object_option(session.get(), 0, "extruder", "6") == 0 &&
                     orca_session_paint_fill(session.get(), 0, 2, 6) >= 0, "assign object and facets to stable mixed slot")) return 17;
        int mixed_paint_before = 0, mixed_paint_after = 0;
        if (!require(orca_session_paint_stats(session.get(), 0, 2, 6, &mixed_paint_before) == 0 && mixed_paint_before > 0,
                     "mixed slot has painted facets")) return 17;
        const char *info = orca_session_mixed_filament_json(session.get(), 5);
        if (!require(info != nullptr, "read component transition fixture")) return 17;
        const std::string original_mix = info;
        const int duplicates[] = {1, 1}, virtual_component[] = {1, 6}, unknown[] = {1, 7};
        const int three_components[] = {3, 1, 2}, three_weights[] = {20, 30, 50};
        if (!require(orca_session_replace_mixed_components(session.get(), 5, duplicates, 2, mix_ratios, 2, -1, 0) != 0 &&
                     orca_session_replace_mixed_components(session.get(), 5, virtual_component, 2, mix_ratios, 2, -1, 0) != 0 &&
                     orca_session_replace_mixed_components(session.get(), 5, unknown, 2, mix_ratios, 2, -1, 0) != 0 &&
                     orca_session_replace_mixed_components(session.get(), 5, three_components, 3, three_weights, 3, 1, 0) != 0,
                     "reject duplicate/virtual/missing components and three-way gradients")) return 17;
        info = orca_session_mixed_filament_json(session.get(), 5);
        if (!require(info && std::string(info) == original_mix, "failed replacements preserve mix metadata") ||
            !require(orca_session_replace_mixed_components(session.get(), 5, three_components, 3, three_weights, 3, 0, 0) == 0 &&
                     orca_session_replace_mixed_components(session.get(), 5, mix_ids, 2, mix_ratios, 2, 1, 1) == 0,
                     "replace two-to-three and three-to-two components without adding slots") ||
            !require(orca_session_get_option(session.get(), "filament_is_mixed", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) == "0,0,0,0,0,1", "mixed slot index remains stable") ||
            !require(orca_session_get_object_option(session.get(), 0, "extruder", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) == "6", "component replacement keeps object assignment") ||
            !require(orca_session_paint_stats(session.get(), 0, 2, 6, &mixed_paint_after) == 0 && mixed_paint_after == mixed_paint_before,
                     "component replacement keeps painted facet IDs")) return 17;
        orca_session_get_option(session.get(), "filament_colour", restored_value, sizeof(restored_value));
        const std::string original_colors = restored_value;
        info = orca_session_mixed_filament_json(session.get(), 5);
        if (!require(info != nullptr, "read mix before physical recolor")) return 17;
        const std::string metadata_before_recolor = info;
        const char *new_colors = "#C0392B;#2980B9;#0000FF;#FFFFFF;#AAAAAA;#FFFFFF";
        if (!require(orca_session_set_option(session.get(), "filament_multi_colour", original_colors.c_str()) == 0 &&
                     orca_session_set_option(session.get(), "filament_colour", new_colors) == 0 &&
                     orca_session_get_option(session.get(), "filament_colour", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) != new_colors, "physical recolor refreshes the stale virtual swatch")) return 17;
        const std::string recolored = restored_value;
        if (!require(orca_session_get_option(session.get(), "filament_multi_colour", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) == recolored, "single and multi-color project fields stay aligned") ||
            !require(orca_session_update_mixed_filament(session.get(), 5, mix_ratios, 2, -1, 1) == 0 &&
                     orca_session_get_option(session.get(), "filament_colour", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) == recolored, "physical recolor agrees with native ratio-edit blending")) return 17;
        info = orca_session_mixed_filament_json(session.get(), 5);
        if (!require(info && std::string(info) == metadata_before_recolor,
                     "recolor preserves mixed proportions, endpoints, curves and mode") ||
            !require(orca_session_paint_stats(session.get(), 0, 2, 6, &mixed_paint_after) == 0 && mixed_paint_after == mixed_paint_before,
                     "physical recolor preserves painted assignments")) return 17;
        const std::string color_snapshot = directory + "/mixed-recolor.3mf";
        const char *broken_components = "\"\";\"\";\"\";\"\";\"\";\"1,99\"";
        const char *broken_colors = "#00FF00;#00FF00;#0000FF;#FFFFFF;#AAAAAA;#ABCDEF";
        if (!require(orca_session_snapshot(session.get(), color_snapshot.c_str()) == 0 &&
                     orca_session_set_option(session.get(), "filament_mixed_components", broken_components) == 0 &&
                     orca_session_set_option(session.get(), "filament_colour", broken_colors) == 0 &&
                     orca_session_get_option(session.get(), "filament_colour", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) == broken_colors, "broken imported mix does not block physical color edits") ||
            !require(orca_session_get_option(session.get(), "filament_mixed_components", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value).find("1,99") != std::string::npos, "recolor does not rewrite broken component metadata") ||
            !require(orca_session_restore_snapshot(session.get(), color_snapshot.c_str()) == 0 &&
                     orca_session_get_option(session.get(), "filament_colour", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) == recolored, "3MF restores recomputed project colors") ||
            !require(orca_session_get_option(session.get(), "filament_multi_colour", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) == recolored, "3MF restores matching multi-color metadata") ||
            !require(orca_session_set_option(session.get(), "filament_colour", original_colors.c_str()) == 0,
                     "restore original physical swatches")) return 17;
        std::printf("PASS: physical recolor updates native blends and multi-color fields, retains paint/mix metadata and round-trips through 3MF\n");
    }
    {
        const int gradient_components[] = {1, 2}, gradient_weights[] = {40, 60};
        if (!require(orca_session_add_mixed_gradient(session.get(), gradient_components, gradient_weights, 2,
                         1, "0.2,0.8", "", 1) == 0, "create mix with custom linear endpoints")) return 17;
        const char *created_gradient = orca_session_mixed_filament_json(session.get(), 6);
        if (!require(created_gradient && std::string(created_gradient).find("\"range\":\"0.2,0.8\"") != std::string::npos,
                     "new mix preserves chosen gradient range")) return 17;
        orca_session_get_option(session.get(), "filament_is_mixed", restored_value, sizeof(restored_value));
        const std::string flags_before_invalid = restored_value;
        if (!require(orca_session_add_mixed_gradient(session.get(), gradient_components, gradient_weights, 2,
                         1, "0,1", "", 0) != 0, "invalid gradient rejected before adding a slot") ||
            !require(orca_session_get_option(session.get(), "filament_is_mixed", restored_value, sizeof(restored_value)) == 0 &&
                     std::string(restored_value) == flags_before_invalid, "failed gradient creation preserves slot count")) return 17;
    }
    std::printf("PASS: custom gradient endpoints, retained curves, mode transitions and invalid-creation isolation\n");
    std::printf("PASS: component replacement, virtual variants, rejected references, count transitions and painting identity\n");
    diagnostic_session = reopened.get();
    if (!require(orca_session_import_preset_catalog(reopened.get(), preset_zip.c_str()) == backed_up &&
                 orca_session_select_printer(reopened.get(), "Saved Mobile Printer") == 0 &&
                 orca_session_select_process(reopened.get(), "Mobile_ Fine") == 0 &&
                 orca_session_select_filament(reopened.get(), "Mobile_ PLA") == 0 &&
                 orca_session_apply_presets(reopened.get()) == 0 &&
                 orca_session_get_option(reopened.get(), "printable_height", restored_value, sizeof(restored_value)) == 0 &&
                 std::string(restored_value) == "217", "reimport exported printer, process and filament settings")) return 17;
    std::printf("PASS: independent printer/process/filament persistence and portable preset ZIP\n");
    std::printf("PASS: primitives, centered axis scaling, flush matrix repair and processed preview height\n");
    std::printf("PASS: native preset bundle, cloud printer/filament catalog, selection and profile export\n");
    std::printf("PASS: 3MF import, slicing, G-code export, processed preview, validation, cancellation and recovery\n");
    return 0;
}
