/**
 * OrcaSlicer iOS C ABI — wraps official libslic3r (not a reimplementation).
 *
 * Uses:
 *   Slic3r::Model::read_from_file
 *   Slic3r::DynamicPrintConfig / PrintConfig::full_print_config
 *   Slic3r::Print::apply / process / export_gcode
 *
 * Source: https://github.com/OrcaSlicer/OrcaSlicer
 * License: AGPL-3.0
 */

#include "orca_slice_c_api.h"
#include "SlicedPlateThumbnail.hpp"
#include "orca_layer_plugin.h"
#include "libslic3r/ClipperUtils.hpp"
#include "libslic3r/Layer.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <exception>
#include <fstream>
#include <initializer_list>
#include <iterator>
#include <map>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <streambuf>
#include <system_error>
#include <nlohmann/json.hpp>
#include <memory>
#include <mutex>
#include <set>
#include <unordered_map>
#include <tbb/task_arena.h>
#include <atomic>
#include <string>
#include <utility>

#include "libslic3r/BeltTransform.hpp"
#include "libslic3r/BoundingBox.hpp"
#include "libslic3r/Color.hpp"
#include "libslic3r/Config.hpp"
#include "libslic3r/Emboss.hpp"
#include "libslic3r/ExclusionVolumeGeometry.hpp"
#include "libslic3r/ExPolygon.hpp"
#include "libslic3r/FilamentMixer.hpp"
#include "libslic3r/Flow.hpp"
#include "libslic3r/IMEXHelpers.hpp"
#include "libslic3r/PublishSettings.hpp"
#include "libslic3r/IMEXZones.hpp"
#include "libslic3r/format.hpp"
#include "libslic3r/LayOnFace.hpp"
#include "libslic3r/LocalesUtils.hpp"
#include "libslic3r/Model.hpp"
#include "libslic3r/NSVGUtils.hpp"
#include "libslic3r/ObjectID.hpp"
#include "libslic3r/I18N.hpp"
#include "libslic3r/Print.hpp"
#include "libslic3r/PrintBase.hpp"
#include "libslic3r/PrintConfig.hpp"
#include "libslic3r/PNGReadWrite.hpp"
#include "libslic3r/Slicing.hpp"
#include "libslic3r/TextConfiguration.hpp"
#include "libslic3r/Tesselate.hpp"
#include "libslic3r/TextureDisplacement.hpp"
#include "libslic3r/GCode/GCodeProcessor.hpp"
#include "libslic3r/GCode/GCodeStatistics.hpp"
#include "libslic3r/ExtrusionEntity.hpp"
#include "libslic3r/TriangleMesh.hpp"
#include "libslic3r/TriangleMeshSlicer.hpp"
#include "libslic3r/Utils.hpp"
#include "libslic3r/Format/3mf.hpp"
#include "libslic3r/Format/DRC.hpp"
#include "libslic3r/Format/ModelExport.hpp"
#include "libslic3r/Format/STL.hpp"
#include "libslic3r/Format/ProjectStrategy.hpp"
#include "libslic3r/Format/bbs_3mf.hpp"
#include "libslic3r/Format/Published3MF.hpp"
#include "libslic3r/miniz_extension.hpp"
// Generated into build dir as libslic3r_version.h (include path via libslic3r target)
#include "libslic3r_version.h"
#include "libslic3r/PresetBundle.hpp"
#include "libslic3r/InstanceLock.hpp"
#include "libslic3r/Preset.hpp"
#include "libslic3r/AppConfig.hpp"
#include "libslic3r/ModelArrange.hpp"
#include "libslic3r/Arrange.hpp"
#include "libslic3r/Orient.hpp"
#include "libslic3r/calib.hpp"
#include "libslic3r/CutUtils.hpp"
#include "libslic3r/MeshBoolean.hpp"
#include "libslic3r/MeshRepair.hpp"
#include "libslic3r/Geometry.hpp"
#include "libslic3r/TriangleSelector.hpp"
#include "libslic3r/AABBTreeIndirect.hpp"
#include "libslic3r/BrimEarsPoint.hpp"
#include "libslic3r/QuadricEdgeCollapse.hpp"

#include <cstdlib>
#include <cstring>
#include <cstdio>
#include <cctype>
#include <vector>
#include <cmath>
#include <functional>
#include <algorithm>
#include <limits>
#include <tuple>
#include <boost/filesystem.hpp>
#include <boost/nowide/convert.hpp>

using namespace Slic3r;
namespace fs = boost::filesystem;

struct orca_preview_buffer {
    std::vector<orca_preview_segment_t> segments;
};

struct SlicedPlateExport {
    DynamicPrintConfig config;
    PlateData plate;
};

struct ModelClipboard {
    Model model;
    ObjectID part_source{0};
};

struct orca_session {
    std::unique_ptr<ModelClipboard> model_clipboard;
    std::string resources_path;
    std::string data_dir_path;
    std::string last_error;
    std::mutex active_print_mutex;
    std::shared_ptr<Print> active_print;
    std::atomic<bool> cancel_requested{false};
    Model       model;
    DynamicPrintConfig config;
    std::unique_ptr<SlicedPlateExport> sliced_plate;
    bool        has_model{false};
    bool        has_config{false};
    orca_progress_fn progress_fn{nullptr};
    void *      progress_user{nullptr};
    // Last slice stats (from GCodeProcessorResult)
    bool        has_slice_stats{false};
    std::vector<orca_preview_segment_t> preview_segments;
    size_t preview_total_segments{0};
    std::string preview_metadata;
    float       last_time_sec{0.f};
    double      last_total_meters{0.};
    double      last_total_grams{0.};
    double      last_total_cost{0.};
    float       last_initial_layer_time_sec{0.f};
    float       last_filament_mm3{0.f};
    float       last_support_mm3{0.f};
    float       last_wipe_tower_mm3{0.f};
    int         last_layers{0};
    // Filament by extrusion role: name, meters, grams
    std::vector<std::string> role_names;
    std::vector<float>       role_meters;
    std::vector<float>       role_grams;

    // Official calibration (applied at slice via Print::set_calib_params)
    Calib_Params calib_params;

    // Assembly explode baselines (instance XY before explode)
    bool explode_saved{false};
    std::vector<Vec3d> explode_origin_offsets;

    // Official system preset catalog
    std::unique_ptr<PresetBundle> preset_bundle;
    std::vector<LegacyUserFilamentPreset> filament_migration_preview;
    std::string filament_migration_json;
    bool        presets_loaded{false};
    std::vector<std::string> printer_names;
    std::vector<std::string> process_names;
    std::vector<std::string> filament_names;
    std::vector<std::string> printer_vendors; // parallel to printer_names
    std::string printer_variants_json;
    std::string cover_path_cache;
    std::string bed_texture_cache;
    std::string selected_printer_cache;
    std::string selected_process_cache;
    std::string publication_json;
    std::string opened_plates_json;
    std::string import_notice;
    std::string selected_filament_cache;

    // Settings browser caches (keys / enum lists valid until next refresh)
    std::vector<std::string> option_keys_cache;
    std::vector<std::string> enum_values_cache;
    std::vector<std::string> enum_labels_cache;
    std::string enum_lookup_key;

    void set_error(const std::string &e) { last_error = e; }
    void clear_error() { last_error.clear(); }
    void report_progress(int pct, const char *msg) {
        if (progress_fn)
            progress_fn(pct, msg, progress_user);
    }

    bool filter_compatible_only{true};
    bool active_process_from_user{false};
    bool active_filament_from_user{false};
    std::vector<std::string> user_process_names;
    std::vector<std::string> user_filament_names;

    std::optional<std::string> catalog_owner;
    std::array<std::set<std::string>, 3> owner_hidden;
    std::array<bool, 3> detached_preset{};
    std::vector<std::string> scoped_user_process_names;
    std::vector<std::string> scoped_user_filament_names;

    bool allows_catalog_preset(const PresetCollection &collection, const Preset *preset) const {
        if (!catalog_owner)
            return true;
        // Project-embedded settings belong to the opened document. Account
        // metadata on a cached preset or its inherited base is different.
        for (size_t depth = 0; preset && !preset->is_system && !preset->is_default && !preset->is_project_embedded; ++depth) {
            if ((!preset->user_id.empty() && preset->user_id != *catalog_owner) || depth >= 128)
                return false;
            preset = collection.get_preset_parent(*preset);
        }
        return true;
    }

    bool allows_catalog_name(const PresetCollection &collection, const std::string &name) const {
        return !catalog_owner || allows_catalog_preset(collection, collection.find_preset(name, false));
    }

    void update_catalog_owner_visibility() {
        if (!preset_bundle)
            return;
        auto &bundle = *preset_bundle;
        std::array<PresetCollection *, 3> collections{&bundle.prints, &bundle.filaments, &bundle.printers};
        for (size_t i = 0; i < collections.size(); ++i) {
            auto &collection = *collections[i];
            auto &hidden = owner_hidden[i];
            if (!catalog_owner && hidden.empty())
                continue;
            for (Preset &preset : collection) {
                if (!allows_catalog_preset(collection, &preset)) {
                    if (preset.is_visible)
                        hidden.insert(preset.name);
                    preset.is_visible = false;
                } else if (hidden.erase(preset.name)) {
                    preset.is_visible = true;
                }
            }
            if (!catalog_owner)
                continue;

            // Keep the project's effective config. Only detach catalog
            // selections that would otherwise reselect a foreign profile.
            bool *legacy = i == 0 ? &active_process_from_user : i == 1 ? &active_filament_from_user : nullptr;
            if (legacy && *legacy && !allows_catalog_name(collection,
                i == 0 ? selected_process_cache : selected_filament_cache)) {
                *legacy = false;
                detached_preset[i] = true;
            }
            if (!allows_catalog_preset(collection, &collection.get_selected_preset())) {
                if (!legacy || !*legacy)
                    detached_preset[i] = true;
                const size_t fallback = collection.first_visible_idx();
                // The desktop fallback can return a hidden first non-default
                // preset when the library has no visible entry.
                const bool allowed = fallback < collection.size() &&
                    allows_catalog_preset(collection, &collection.preset(fallback));
                collection.select_preset(allowed ? fallback : 0);
            }
        }
        if (catalog_owner) {
            // PresetBundle resolves per-slot names even when they are hidden.
            // Replace denied catalog references, retaining the project's
            // material values until a permitted preset is explicitly applied.
            for (std::string &name : bundle.filament_presets)
                if (!allows_catalog_name(bundle.filaments, name))
                    name = bundle.filaments.get_selected_preset_name();
        } else {
            detached_preset.fill(false);
        }
    }

    // Assembly explode: per-object per-instance baseline offsets (world mm)
    bool has_explode_baseline{false};
    std::vector<std::vector<Vec3d>> explode_baseline_offsets;
    float explode_factor_current{0.f};

    void refresh_name_caches() {
        printer_names.clear();
        process_names.clear();
        filament_names.clear();
        printer_vendors.clear();
        if (!preset_bundle)
            return;
        update_catalog_owner_visibility();
        scoped_user_process_names.clear();
        scoped_user_filament_names.clear();
        for (const Preset &p : preset_bundle->printers) {
            if (p.is_default || !allows_catalog_preset(preset_bundle->printers, &p))
                continue;
            printer_names.push_back(p.name);
            if (p.vendor)
                printer_vendors.push_back(p.vendor->name);
            else
                printer_vendors.push_back("");
        }
        // Process / filament: after printer select, only list compatible presets
        // (official is_compatible flag set by PresetBundle::update_compatible).
        for (const Preset &p : preset_bundle->prints) {
            if (p.is_default || !allows_catalog_preset(preset_bundle->prints, &p))
                continue;
            if (filter_compatible_only && !p.is_compatible)
                continue;
            process_names.push_back(p.name);
        }
        for (const Preset &p : preset_bundle->filaments) {
            if (p.is_default || !allows_catalog_preset(preset_bundle->filaments, &p))
                continue;
            if (filter_compatible_only && !p.is_compatible)
                continue;
            filament_names.push_back(p.name);
        }
        // Append user-saved process / filament presets (always listed)
        for (const std::string &u : user_process_names) {
            if (!allows_catalog_name(preset_bundle->prints, u)) continue;
            scoped_user_process_names.push_back(u);
            if (std::find(process_names.begin(), process_names.end(), u) == process_names.end())
                process_names.push_back(u);
        }
        for (const std::string &u : user_filament_names) {
            if (!allows_catalog_name(preset_bundle->filaments, u)) continue;
            scoped_user_filament_names.push_back(u);
            if (std::find(filament_names.begin(), filament_names.end(), u) == filament_names.end())
                filament_names.push_back(u);
        }
        std::sort(printer_names.begin(), printer_names.end());
        // Keep vendors aligned after sort — rebuild vendors map
        std::vector<std::string> vendors_sorted;
        vendors_sorted.reserve(printer_names.size());
        for (const std::string &n : printer_names) {
            const Preset *pp = preset_bundle->printers.find_preset(n);
            if (pp && pp->vendor)
                vendors_sorted.push_back(pp->vendor->name);
            else
                vendors_sorted.push_back("");
        }
        printer_vendors = std::move(vendors_sorted);
        std::sort(process_names.begin(), process_names.end());
        std::sort(filament_names.begin(), filament_names.end());
        sync_selected_caches();
    }

    fs::path user_process_dir() const {
        return fs::path(data_dir_path.empty() ? "." : data_dir_path) / "user_presets" / "process";
    }

    fs::path user_filament_dir() const {
        return fs::path(data_dir_path.empty() ? "." : data_dir_path) / "user_presets" / "filament";
    }

    static std::string sanitize_preset_name(const char *name) {
        std::string safe;
        if (!name)
            return safe;
        for (const char *p = name; *p; ++p) {
            char c = *p;
            if (std::isalnum((unsigned char)c) || c == ' ' || c == '-' || c == '_' || c == '.')
                safe.push_back(c);
            else
                safe.push_back('_');
        }
        return safe;
    }

    static void scan_user_preset_dir(const fs::path &dir, std::vector<std::string> &out) {
        out.clear();
        try {
            if (!fs::exists(dir))
                return;
            for (fs::directory_iterator it(dir), end; it != end; ++it) {
                if (!fs::is_regular_file(it->path()))
                    continue;
                if (it->path().extension() != ".json")
                    continue;
                out.push_back(it->path().stem().string());
            }
            std::sort(out.begin(), out.end());
        } catch (...) {
        }
    }

    void scan_user_process_presets() {
        scan_user_preset_dir(user_process_dir(), user_process_names);
    }

    void scan_user_filament_presets() {
        scan_user_preset_dir(user_filament_dir(), user_filament_names);
    }

    void sync_selected_caches() {
        selected_printer_cache.clear();
        if (!active_process_from_user) selected_process_cache.clear();
        if (!active_filament_from_user) selected_filament_cache.clear();
        if (!preset_bundle)
            return;
        try {
            if (!detached_preset[2]) selected_printer_cache = preset_bundle->printers.get_selected_preset().name;
            if (!detached_preset[0] && !active_process_from_user) selected_process_cache = preset_bundle->prints.get_selected_preset().name;
            if (!detached_preset[1] && !active_filament_from_user) selected_filament_cache = preset_bundle->filaments.get_selected_preset().name;
        } catch (...) {
        }
    }

    /** Resolve cover / bed art under profiles/{vendor}/… with several name variants. */
    bool resolve_profile_image(const std::string &vendor, const std::string &model,
                               const std::string &suffix, std::string &out) const {
        if (resources_path.empty() || vendor.empty() || model.empty())
            return false;
        const std::string candidates[] = {
            model + suffix,
            model + "_cover.png",
            model + ".png",
        };
        for (const std::string &file : candidates) {
            fs::path p = fs::path(resources_path) / "profiles" / vendor / file;
            if (fs::exists(p)) {
                out = p.string();
                return true;
            }
        }
        return false;
    }
};

static void invalidate_object_slice(orca_session_t *s)
{
    s->sliced_plate.reset();
    s->has_slice_stats = false;
    s->preview_segments.clear();
    s->preview_metadata.clear();
    s->preview_total_segments = 0;
    s->role_names.clear();
    s->role_meters.clear();
    s->role_grams.clear();
}

static void ensure_default_config(orca_session *s)
{
    if (s->has_config)
        return;
    // Official defaults from libslic3r (API lives on DynamicPrintAndCLIConfig)
    s->config = DynamicPrintAndCLIConfig::full_print_config();
    s->has_config = true;
}

static nlohmann::json capture_belt_preview(const GCodeProcessorResult &result, const PrintConfig &config,
                                            const Print *print)
{
    if (!config.belt_printer.value || !std::isfinite(result.belt_tilt_angle) || result.belt_tilt_angle <= 0.f)
        return nullptr;

    Transform3d inverse = BeltTransformPipeline::build_gcode_back_transform(config);
    inverse.translate(Vec3d(0., 0., -double(result.belt_z_origin)));
    if (!inverse.matrix().allFinite())
        return nullptr;

    // Match GCodeViewer's min-corner translation when sliced model shells are
    // available. A stand-alone file uses its own affine map with no shell anchor.
    if (print && !inverse.matrix().isApprox(Transform3d::Identity().matrix())) {
        BoundingBoxf3 model;
        for (const PrintObject *object : print->objects())
            for (const ModelInstance *instance : object->model_object()->instances)
                model.merge(object->model_object()->instance_bounding_box(*instance));

        if (model.defined) {
            BoundingBoxf3 full, clipped;
            size_t count = 0, kept = 0;
            auto accumulate = [&](bool body_only) {
                for (const auto &move : result.moves) {
                    if (move.type != EMoveType::Extrude || move.layer_id < 1)
                        continue;
                    const auto role = move.extrusion_role;
                    if (body_only && (role == erSupportMaterial || role == erSupportMaterialInterface ||
                        role == erSupportTransition || role == erSkirt || role == erBrim || role == erWipeTower))
                        continue;
                    const Vec3d point = inverse * move.position.cast<double>();
                    full.merge(point);
                    ++count;
                    if (point.y() >= model.min.y() - 10. && point.y() <= model.max.y() + 10.) {
                        clipped.merge(point);
                        ++kept;
                    }
                }
            };
            accumulate(true);
            if (count == 0)
                accumulate(false);
            if (full.defined)
                inverse.pretranslate(model.min - (clipped.defined && kept >= (count + 1) / 2 ? clipped : full).min);
        }
    }

    auto rows = nlohmann::json::array();
    for (int row = 0; row < 3; ++row)
        for (int column = 0; column < 4; ++column)
            rows.push_back(inverse.matrix()(row, column));

    // The display height is a slicer annotation, independent of either
    // render frame's Z coordinate. Some older files have only layer IDs.
    auto heights = nlohmann::json::object();
    std::optional<unsigned int> last_layer;
    for (const auto &move : result.moves)
        if (move.layer_id != last_layer && move.type == EMoveType::Extrude &&
            move.extrusion_role != erCustom && std::isfinite(move.print_z) && move.print_z != 0.f) {
            heights[std::to_string(move.layer_id)] = move.print_z;
            last_layer = move.layer_id;
        }
    return {{"machine_to_designed", std::move(rows)}, {"layer_heights", std::move(heights)}};
}

static nlohmann::json capture_imex_preview(const DynamicPrintConfig &config, const Pointfs &bed,
                                          const std::string &mode, const std::string &head_map,
                                          const ConfigOptionInts &pem, float z_offset)
{
    if (!imex_cfg_bool(config, "is_imex"))
        return nullptr;

    // Embedded G-code settings have not passed the printer profile editor's validation.
    auto valid_grid_size = [&](const char *key, int count) {
        const auto *definition = config.def()->get(key);
        return definition && count >= definition->min && count <= definition->max;
    };
    const int gantries = imex_cfg_int(config, "imex_gantry_count");
    const int tools_per_gantry = imex_cfg_int(config, "imex_tools_per_gantry");
    if (!valid_grid_size("imex_gantry_count", gantries) || !valid_grid_size("imex_tools_per_gantry", tools_per_gantry))
        return nullptr;
    const int head_count = gantries * tools_per_gantry;
    ImexMarkerPlan plan;
    if (!bed.empty() && std::all_of(bed.begin(), bed.end(), [](const Vec2d &p) { return p.allFinite(); })) {
        const BoundingBoxf bounds = get_extents(bed);
        if ((bounds.max.array() > bounds.min.array()).all())
            plan = resolve_imex_marker_plan(config, mode, bounds);
    }
    const auto plate_map = parse_imex_head_filament_map(head_map);
    const auto *colors = config.option<ConfigOptionStrings>("filament_colour");
    auto carriages = nlohmann::json::array();
    auto append = [&](int head, bool mirror_x, bool mirror_y, float x_term, float y_term,
                      float box_offset_x, float box_offset_y) {
        if (head < 0 || head >= head_count || !std::isfinite(x_term) || !std::isfinite(y_term))
            return;
        auto &carriage = carriages.emplace_back(nlohmann::json{
            {"physical_head", head}, {"mirror_x", mirror_x}, {"mirror_y", mirror_y},
            {"x_term", x_term}, {"y_term", y_term},
            {"box_offset_x", std::isfinite(box_offset_x) ? box_offset_x : 0.f},
            {"box_offset_y", std::isfinite(box_offset_y) ? box_offset_y : 0.f}});
        const int index = resolve_filament_for_head(plate_map, pem, head);
        ColorRGB color;
        if (colors && index >= 0 && size_t(index) < colors->values.size() &&
            decode_color(colors->values[index], color))
            carriage["filament_color"] = encode_color(color);
    };
    if (!plan.carriages.empty() && plan.pri_head >= 0 && plan.pri_head < head_count) {
        append(plan.pri_head, false, false, 0.f, 0.f, plan.pri_box_offset_x, plan.pri_box_offset_y);
        for (const auto &carriage : plan.carriages)
            append(carriage.phys_head, carriage.mirror_x, carriage.mirror_y, carriage.x_term, carriage.y_term,
                   carriage.box_offset_x, carriage.box_offset_y);
    }
    return {{"width", std::isfinite(plan.box_wx) ? plan.box_wx : 0.f},
            {"depth", std::isfinite(plan.box_wy) ? plan.box_wy : 0.f},
            {"z_offset", std::isfinite(z_offset) ? z_offset : 0.f}, {"carriages", std::move(carriages)}};
}

// Sliced and opened G-code use the same interpreted motion/statistics contract.
static void capture_processed_gcode(orca_session_t *s, const GCodeProcessorResult &result,
                                    std::optional<double> slice_cost, nlohmann::json belt, nlohmann::json imex)
{
    constexpr size_t normal_mode = static_cast<size_t>(PrintEstimatedStatistics::ETimeMode::Normal);
    const auto &stats = result.print_statistics;
    const auto &time_mode = stats.modes[normal_mode];
    struct MoveStats {
        float time = 0.f;
        float distance = 0.f;
        size_t count = 0;
    };
    std::array<MoveStats, static_cast<size_t>(EMoveType::Count)> move_stats{};
    std::array<float, erCount> role_times{};
    std::array<bool, erCount> role_present{};
    float vertex_time = 0.f;
    constexpr uint32_t fallback_color = 0x009688ff;
    const auto &palette = result.color_print_colors.empty() ? result.extruder_colors : result.color_print_colors;
    const auto pack_palette = [](const std::vector<std::string> &palette, uint32_t fallback) {
        std::vector<uint32_t> colors(palette.size(), fallback);
        const auto color_byte = [](float channel) { return uint32_t(std::lround(channel * 255.f)); };
        for (size_t i = 0; i < colors.size(); ++i) {
            ColorRGBA color;
            if (decode_color(palette[i], color))
                colors[i] = (color_byte(color.r()) << 24) | (color_byte(color.g()) << 16) |
                            (color_byte(color.b()) << 8) | color_byte(color.a());
        }
        return colors;
    };
    const auto is_translucent = [](uint32_t color) { return (color & 255) < 255; };
    const auto colors = pack_palette(palette, fallback_color);
    const bool option_layers_matter = std::any_of(colors.begin(), colors.end(), is_translucent);
    const auto original_tools = result.color_print_colors.empty() ? std::vector<uint32_t>{} :
        pack_palette(result.extruder_colors, fallback_color);
    const auto &tool_colors = result.color_print_colors.empty() ? colors : original_tools;
    // Preserve the desktop processor's complete motion and event stream.
    // SceneKit batches these into shared-material geometry on the Swift side;
    // dropping moves here leaves holes and can erase whole fine-detail layers.
    std::unordered_map<unsigned int, float> layer_times;
    std::unordered_map<unsigned int, size_t> ambiguous_color_layers;
    std::vector<unsigned int> pending_options;
    bool tool_changed = false;
    for (const auto &move : result.moves) {
        layer_times[move.layer_id] += move.time[normal_mode];
        if (!option_layers_matter)
            continue;
        // Match libvgcode Layers::update_colorprint_options: a pause or
        // custom-code event around a known tool change does not hide the color.
        if (move.type == EMoveType::Tool_change) {
            for (unsigned int layer : pending_options)
                --ambiguous_color_layers[layer];
            pending_options.clear();
            tool_changed = true;
        } else if (move.type == EMoveType::Extrude) {
            pending_options.clear();
            tool_changed = false;
        } else if (!tool_changed && (move.type == EMoveType::Pause_Print || move.type == EMoveType::Custom_GCode)) {
            ++ambiguous_color_layers[move.layer_id];
            pending_options.push_back(move.layer_id);
        }
    }
    s->preview_segments.reserve(result.moves.size());
    Vec3f previous_position = Vec3f::Zero();
    if (!result.moves.empty())
        previous_position = result.moves.front().position;
    for (size_t i = 1; i < result.moves.size(); ++i) {
        const auto &move = result.moves[i];
        vertex_time += move.time[normal_mode];
        const bool extrusion = move.type == EMoveType::Extrude;
        // libvgcode includes speed-analysis vertices when adding extrusion
        // and travel time. The desktop legend counts physical moves only.
        if (extrusion) {
            role_present[move.extrusion_role] = true;
            role_times[move.extrusion_role] += move.time[normal_mode];
        }
        auto &move_stat = move_stats[static_cast<size_t>(move.type)];
        if (move.type == EMoveType::Travel || !move.internal_only)
            move_stat.time += move.time[normal_mode];
        // Internal speed-analysis points are not physical endpoints.
        if (move.internal_only)
            continue;
        ++move_stat.count;
        move_stat.distance += (move.type == EMoveType::Retract || move.type == EMoveType::Unretract) ?
            std::fabs(move.delta_extruder) : move.travel_dist;
        const Vec3f start = previous_position;
        if (move.type == EMoveType::Extrude || move.type == EMoveType::Travel || move.type == EMoveType::Wipe)
            previous_position = move.position;
        if (move.type == EMoveType::Noop)
            continue;
        const auto &end = move.position;
        const uint32_t rgba = move.cp_color_id < colors.size() ? colors[move.cp_color_id] : fallback_color;
        s->preview_segments.push_back({start.x(), start.y(), start.z(),
            end.x(), end.y(), end.z(), extrusion ? move.width : 0.f,
            move.feedrate * 60.f, int(move.extrusion_role), extrusion ? 0 : 1,
            extrusion ? move.height : 0.f, move.actual_feedrate,
            move.volumetric_rate(), move.actual_volumetric_rate(),
            move.fan_speed, move.temperature, move.pressure_advance,
            move.acceleration, move.jerk, layer_times[move.layer_id],
            int(move.extruder_id), int(move.cp_color_id), int(move.type),
            move.layer_id, move.gcode_id, rgba});
    }
    s->preview_total_segments = s->preview_segments.size();
    // Capture official GCodeProcessor statistics for UI
    const double total_time = time_mode.time > 0. ? time_mode.time : vertex_time;
    s->last_time_sec = total_time;
    s->last_initial_layer_time_sec = result.initial_layer_time;
    double vol = 0.0;
    for (const auto &kv : result.print_statistics.model_volumes_per_extruder)
        vol += kv.second;
    s->last_filament_mm3 = float(vol);
    double support_vol = 0.0;
    for (const auto &kv : result.print_statistics.support_volumes_per_extruder)
        support_vol += kv.second;
    s->last_support_mm3 = float(support_vol);
    double wipe_vol = 0.0;
    for (const auto &kv : result.print_statistics.wipe_tower_volumes_per_extruder)
        wipe_vol += kv.second;
    s->last_wipe_tower_mm3 = float(wipe_vol);
    // Filament usage by extrusion role (meters + grams)
    s->role_names.clear();
    s->role_meters.clear();
    s->role_grams.clear();
    for (const auto &kv : result.print_statistics.used_filaments_per_role) {
        std::string name = ExtrusionEntity::role_to_string(kv.first);
        s->role_names.push_back(name);
        s->role_meters.push_back(float(kv.second.first));
        s->role_grams.push_back(float(kv.second.second));
    }
    std::set<unsigned int> layers;
    for (const auto &move : result.moves)
        if (move.type == EMoveType::Extrude && move.extrusion_role != erCustom)
            layers.insert(move.layer_id);
    s->last_layers = int(layers.size());

    nlohmann::json roles = nlohmann::json::array();
    for (size_t id = 0; id < role_present.size(); ++id) {
        if (!role_present[id])
            continue;
        const auto role = static_cast<ExtrusionRole>(id);
        auto usage = stats.used_filaments_per_role.find(role);
        const auto [meters, grams] = usage == stats.used_filaments_per_role.end() ? std::pair{0., 0.} : usage->second;
        roles.push_back({{"name", ExtrusionEntity::role_to_string(role)}, {"seconds", role_times[id]},
                         {"filament", {{"meters", meters}, {"grams", grams}}}});
    }
    auto &travel = move_stats[static_cast<size_t>(EMoveType::Travel)];
    travel.distance = stats.total_travel_distance;
    travel.count = stats.total_travel_moves;
    auto &seams = move_stats[static_cast<size_t>(EMoveType::Seam)];
    if (const float distance = stats.total_seam_gap_distance + stats.total_seam_scarf_distance; distance > 0.f)
        seams.distance = distance;
    move_stats[static_cast<size_t>(EMoveType::Tool_change)].time =
        stats.total_filament_load_time + stats.total_filament_unload_time + stats.total_tool_change_time;
    nlohmann::json move_rows = nlohmann::json::array();
    for (size_t id = 1; id < static_cast<size_t>(EMoveType::Extrude); ++id) {
        const auto &move = move_stats[id];
        if (move.count || move.time > 0.f)
            move_rows.push_back({{"id", id}, {"seconds", move.time}, {"distance_mm", move.distance}, {"count", move.count}});
    }

    auto volume_at = [](const auto &volumes, size_t id) {
        const auto it = volumes.find(id);
        return it == volumes.end() ? 0. : it->second;
    };
    double total_meters = 0., total_grams = 0., model_meters = 0., model_grams = 0., cost = 0.;
    nlohmann::json filaments = nlohmann::json::array();
    for (const auto &[id, volume] : stats.total_volumes_per_extruder) {
        if (id >= result.filament_diameters.size() || id >= result.filament_densities.size())
            continue;
        const double diameter = result.filament_diameters[id];
        const double meters_per_mm3 = diameter > 0. ? 0.001 / (PI * sqr(0.5 * diameter)) : 0.;
        const double grams_per_mm3 = result.filament_densities[id] * 0.001;
        auto amount = [&](double vol) -> nlohmann::json {
            return {{"meters", vol * meters_per_mm3}, {"grams", vol * grams_per_mm3}};
        };
        const double support = volume_at(stats.support_volumes_per_extruder, id);
        const double tower = volume_at(stats.wipe_tower_volumes_per_extruder, id);
        const double flushed = volume_at(stats.flush_per_filament, id);
        const double model = std::max(0., volume - support - tower - flushed);
        total_meters += volume * meters_per_mm3;
        total_grams += volume * grams_per_mm3;
        model_meters += model * meters_per_mm3;
        model_grams += model * grams_per_mm3;
        if (id < result.filament_costs.size())
            cost += volume * grams_per_mm3 * result.filament_costs[id] * 0.001;
        auto &filament = filaments.emplace_back(nlohmann::json{
            {"id", id}, {"model", amount(model)}, {"support", amount(support)},
            {"flushed", amount(flushed)}, {"tower", amount(tower)}, {"total", amount(volume)}});
        if (id < result.filament_types.size())
            filament["material_type"] = result.filament_types[id];
        if (id < result.extruder_colors.size())
            filament["color"] = result.extruder_colors[id];
    }
    nlohmann::json metadata = {{"filament_densities", result.filament_densities}};
    if (std::any_of(tool_colors.begin(), tool_colors.end(), is_translucent))
        metadata["translucent_tool_palette"] = tool_colors;
    std::vector<unsigned int> opaque_filament_layers;
    for (const auto &[layer, options] : ambiguous_color_layers)
        if (options != 0)
            opaque_filament_layers.push_back(layer);
    if (!opaque_filament_layers.empty()) {
        std::sort(opaque_filament_layers.begin(), opaque_filament_layers.end());
        metadata["opaque_filament_layers"] = std::move(opaque_filament_layers);
    }

    if (!belt.is_null())
        metadata["belt"] = std::move(belt);
    if (!imex.is_null())
        metadata["imex"] = std::move(imex);
    // Batch slices release the session before the next plate. Expose the same
    // totals without re-decoding per-layer metadata or retaining the preview.
    s->last_total_meters = total_meters;
    s->last_total_grams = total_grams;
    s->last_total_cost = slice_cost.value_or(cost);
    metadata["statistics"] = {
        {"total_seconds", total_time}, {"prepare_seconds", time_mode.prepare_time},
        {"total_filament", {{"meters", total_meters}, {"grams", total_grams}}},
        {"model_filament", {{"meters", model_meters}, {"grams", model_grams}}},
        {"cost", s->last_total_cost}, {"roles", std::move(roles)}, {"moves", std::move(move_rows)},
        {"filaments", std::move(filaments)}, {"filament_changes", stats.total_filament_changes},
        {"tool_changes", stats.total_extruder_changes}
    };
    // Desktop Preview uses the native accumulated extrusion moments. These
    // include supports, brim and raft, and use the center of each bead.
    auto &centers = metadata["plate_centers"] = nlohmann::json::array();
    const auto &history = result.plate_mass.printed_up_to_layer;
    for (size_t index = 0; index < history.size(); ++index) {
        const auto &sum = history[index];
        if (!(sum.mass > 0.) || !std::isfinite(sum.mass))
            continue;
        const Vec3d center = sum.moment / sum.mass;
        if (center.allFinite())
            centers.push_back({{"layer", index + 1}, {"grams", 0.001 * sum.mass},
                               {"x", center.x()}, {"y", center.y()}, {"z", center.z()}});
    }
    if (!result.printable_area.empty()) {
        double min_x = result.printable_area.front().x(), max_x = min_x;
        double min_y = result.printable_area.front().y(), max_y = min_y;
        for (const auto &point : result.printable_area) {
            min_x = std::min(min_x, point.x()); max_x = std::max(max_x, point.x());
            min_y = std::min(min_y, point.y()); max_y = std::max(max_y, point.y());
        }
        metadata["bed_width"] = max_x - min_x;
        metadata["bed_depth"] = max_y - min_y;
    }
    s->preview_metadata = metadata.dump();
}

namespace {
// A short-lived view of the object currently being sliced. Polygon handles
// are indices into the current region's results, never addresses in Python.
struct BundledLayerView {
    Print &print;
    PrintObject &object;
    Layer *layer = nullptr;
    LayerRegion *region = nullptr;
    ExPolygons offsets;
    std::vector<SurfaceType> types;
    std::exception_ptr error;

    double fuzzy_min_step;
    // Limit work before the unmodified Python sampler enters a long vertex
    // loop. The budget also bounds the number of Python objects per ring.
    static constexpr size_t max_ring_points = 262144;

    BundledLayerView(Print &print, PrintObject &object, double fuzzy_min_step) :
        print(print), object(object), fuzzy_min_step(fuzzy_min_step) {}

    ExPolygon &polygon(int64_t surface)
    {
        if (!region || surface < 0)
            throw std::out_of_range("No layer surface selected");
        return region->slices.surfaces.at(size_t(surface)).expolygon;
    }

    int64_t read(int64_t surface, int64_t ring, int64_t *xy, size_t capacity)
    {
        if (print.canceled()) throw CanceledException();
        auto &ex = polygon(surface);
        if (ring < 0) return -1;
        const auto &points = ring == 0 ? ex.contour.points : ex.holes.at(size_t(ring - 1)).points;
        if (points.size() > max_ring_points)
            throw std::runtime_error("A slice ring exceeds the fuzzy plugin's point limit");
        if (!xy) {
            double perimeter = 0;
            if (points.size() >= 3) {
                Vec2d previous = points.back().cast<double>();
                for (const auto &point : points) {
                    const Vec2d next = point.cast<double>();
                    perimeter += (next - previous).norm();
                    previous = next;
                }
            }
            if (!std::isfinite(perimeter) || perimeter > fuzzy_min_step * max_ring_points)
                throw std::runtime_error("Increase fuzzy point distance for this slice ring");
        } else {
            if (capacity != 2 * points.size()) return -1;
            for (const auto &point : points) {
                *xy++ = int64_t(point.x());
                *xy++ = int64_t(point.y());
            }
        }
        return int64_t(2 * points.size());
    }

    static Polygon replacement_ring(const int64_t *xy, size_t count, bool hole)
    {
        if (count < 6 || count % 2 || count / 2 > max_ring_points)
            throw std::runtime_error("Invalid fuzzy slice ring");
        Polygon ring;
        ring.points.reserve(count / 2);
        for (size_t i = 0; i < count; i += 2) {
            const auto fits_coordinate = [](int64_t v) {
                return v >= std::numeric_limits<coord_t>::min() && v <= std::numeric_limits<coord_t>::max();
            };
            if (!fits_coordinate(xy[i]) || !fits_coordinate(xy[i + 1]))
                throw std::runtime_error("Fuzzy slice coordinate out of range");
            ring.points.emplace_back(coord_t(xy[i]), coord_t(xy[i + 1]));
        }
        if (!std::isfinite(ring.area()) || ring.area() == 0)
            throw std::runtime_error("Fuzzy slice collapsed a contour");
        if (hole)
            ring.make_clockwise();
        else if (!ring.is_counter_clockwise())
            throw std::runtime_error("Fuzzy slice reversed a contour; reduce thickness");
        return ring;
    }

    static int64_t read_ring(void *ctx, int64_t surface, int64_t ring, int64_t *xy, size_t capacity) noexcept
    {
        auto &view = *static_cast<BundledLayerView *>(ctx);
        try {
            if (view.error) return -1;
            return view.read(surface, ring, xy, capacity);
        } catch (...) {
            view.error = std::current_exception();
            return -1;
        }
    }

    int64_t call(const std::string &op, int64_t index, int64_t value, const int64_t *ids, size_t count)
    {
        if (op == "cancelled") return print.canceled();
        if (print.canceled()) throw CanceledException();
        if (op == "layers") return int64_t(object.layer_count());
        if (op == "layer" && index >= 0 && size_t(index) < object.layer_count()) {
            layer = object.get_layer(int(index));
            region = nullptr;
            return int64_t(layer->regions().size());
        }
        if (!layer) return -1;
        if (op == "merge") {
            // Same postcondition as PluginHostSlicing.cpp's Layer.make_slices().
            layer->make_slices();
            layer->lslices_bboxes.clear();
            layer->lslices_bboxes.reserve(layer->lslices.size());
            for (const ExPolygon &island : layer->lslices)
                layer->lslices_bboxes.emplace_back(get_extents(island));
            return 0;
        }
        if (op == "region" && index >= 0 && size_t(index) < layer->regions().size()) {
            region = layer->regions()[size_t(index)];
            offsets.clear();
            types.clear();
            return int64_t(region->slices.surfaces.size());
        }
        if (!region) return -1;
        if (op == "hole_count")
            return int64_t(polygon(index).holes.size());
        if (op == "contour" && ids) {
            polygon(index).contour = replacement_ring(ids, count, false);
            return 0;
        }
        if (op == "holes" && ids && count) {
            auto &target = polygon(index).holes;
            if (ids[0] < 0 || size_t(ids[0]) != target.size()) return -1;
            Polygons holes;
            holes.reserve(target.size());
            size_t next = 1;
            for (size_t i = 0; i < target.size(); ++i) {
                if (next >= count || ids[next] < 0 || size_t(ids[next]) > count - next - 1) return -1;
                const size_t size = size_t(ids[next++]);
                holes.emplace_back(replacement_ring(ids + next, size, true));
                next += size;
            }
            if (next != count) return -1;
            target = std::move(holes);
            return 0;
        }
        if (op == "type" || op == "offset") {
            const auto &surface = region->slices.surfaces.at(size_t(index));
            if (op == "type") return int64_t(surface.surface_type);
            if (value >= 0 || value < -int64_t(scale_(10.0))) return -1;
            auto result = offset_ex(surface.expolygon, float(value));
            for (auto &polygon : result) {
                offsets.emplace_back(std::move(polygon));
                types.push_back(surface.surface_type);
            }
            return int64_t(offsets.size());
        }
        if ((op == "set" || op == "append") && ids && count && count <= offsets.size()) {
            ExPolygons polygons;
            polygons.reserve(count);
            for (size_t i = 0; i < count; ++i) {
                if (int64_t(types.at(size_t(ids[i]))) != index) return -1;
                auto &polygon = offsets.at(size_t(ids[i]));
                if (polygon.contour.empty()) return -1;
                polygons.emplace_back(std::move(polygon));
            }
            const auto type = types.at(size_t(ids[0]));
            if (op == "set") region->slices.set(std::move(polygons), type);
            else region->slices.append(std::move(polygons), type);
            return 0;
        }
        return -1;
    }

    static int64_t invoke(void *ctx, const char *op, int64_t index, int64_t value,
                          const int64_t *ids, size_t count) noexcept
    {
        auto &view = *static_cast<BundledLayerView *>(ctx);
        try {
            if (view.error || !op) return -1;
            return view.call(op, index, value, ids, count);
        } catch (...) {
            // Never unwind through CPython. Rethrow back inside Print::process.
            view.error = std::current_exception();
            return -1;
        }
    }
};
} // namespace

namespace {
// Desktop applies each primitive in order with the native integer rounding.
// Validate intermediate bounds before using the same ExPolygon methods.
static double twistify_layer_z(void *ctx, int64_t index) noexcept
{
    const auto &view = *static_cast<BundledLayerView *>(ctx);
    if (index < 0 || size_t(index) >= view.object.layer_count())
        return std::numeric_limits<double>::quiet_NaN();
    return view.object.get_layer(int(index))->print_z;
}

static int twistify_transform(void *ctx, int64_t surface, const orca_twistify_operation *ops, size_t count) noexcept
{
    auto &view = *static_cast<BundledLayerView *>(ctx);
    try {
        if (view.error || !ops || count == 0 || count > ORCA_TWISTIFY_MAX_OPERATIONS) return -1;
        if (view.print.canceled()) throw CanceledException();
        ExPolygon &original = view.polygon(surface);
        ExPolygon edited = original;
        // Leave room for native integer subtraction, rounding and Clipper operations.
        const double limit = std::min(double(std::numeric_limits<coord_t>::max()) / 4., 0x1p50);
        const auto fits = [limit](double x, double y) {
            return std::abs(x) <= limit && std::abs(y) <= limit;
        };
        for (size_t i = 0; i < count; ++i) {
            const auto &op = ops[i];
            if (!std::isfinite(op.x) || !std::isfinite(op.y))
                throw std::invalid_argument("Twistify requires finite geometry operations");
            BoundingBox box = get_extents(edited.contour);
            for (const Polygon &hole : edited.holes) box.merge(get_extents(hole));
            if (!box.defined || !fits(double(box.min.x()), double(box.min.y())) ||
                !fits(double(box.max.x()), double(box.max.y())))
                throw std::runtime_error("Twistify slice coordinates exceed the geometry limit");

            switch (op.step) {
            case ORCA_TWISTIFY_ROTATE: {
                const double cx = double(op.center_x), cy = double(op.center_y);
                const double c = std::cos(op.x), s = std::sin(op.x);
                if (!fits(cx, cy)) throw std::runtime_error("Twistify object center exceeds the geometry limit");
                for (coord_t x : {box.min.x(), box.max.x()})
                    for (coord_t y : {box.min.y(), box.max.y()}) {
                        const double dx = double(x) - cx, dy = double(y) - cy;
                        if (!fits(cx + c * dx - s * dy, cy + c * dy + s * dx))
                            throw std::runtime_error("Twistify rotation exceeds the geometry limit");
                    }
                edited.rotate(op.x, Point(coord_t(op.center_x), coord_t(op.center_y)));
                break;
            }
            case ORCA_TWISTIFY_TRANSLATE:
                if (!fits(op.x, op.y) ||
                    !fits(double(box.min.x()) + op.x, double(box.min.y()) + op.y) ||
                    !fits(double(box.max.x()) + op.x, double(box.max.y()) + op.y))
                    throw std::runtime_error("Twistify translation exceeds the geometry limit");
                edited.translate(op.x, op.y);
                break;
            case ORCA_TWISTIFY_SCALE:
                if (op.x <= 0. || !fits(double(box.min.x()) * op.x, double(box.min.y()) * op.x) ||
                    !fits(double(box.max.x()) * op.x, double(box.max.y()) * op.x))
                    throw std::runtime_error("Twistify taper exceeds the geometry limit");
                edited.scale(op.x);
                break;
            default:
                return -1;
            }
        }
        if (!edited.is_valid() || std::any_of(edited.holes.begin(), edited.holes.end(),
                                              [](const Polygon &hole) { return hole.area() == 0.; }))
            throw std::runtime_error("Twistify collapsed a slice contour or hole");
        original = std::move(edited);
        return 0;
    } catch (...) {
        view.error = std::current_exception();
        return -1;
    }
}
} // namespace

extern "C" {

orca_session_t *orca_session_create(const char *resources_path)
{
    try {
        // The desktop bootstrap sets this before any model is created. The mobile
        // host must do the same: 3MF backup/extraction cannot write to filesystem root.
        if (temporary_dir().empty()) {
            const fs::path temporary = fs::temp_directory_path() / "OrcaSlicer";
            fs::create_directories(temporary);
            set_temporary_dir(temporary.string());
        }
        auto *s = new orca_session();
        if (resources_path && *resources_path)
            s->resources_path = resources_path;
        // Point libslic3r at bundled resources (profiles, nozzle_info.json, …)
        if (!s->resources_path.empty()) {
            set_resources_dir(s->resources_path);
            set_var_dir(s->resources_path);
        }
        s->config = DynamicPrintAndCLIConfig::full_print_config();
        s->has_config = true;
        return s;
    } catch (const std::exception &ex) {
        (void) ex;
        return nullptr;
    } catch (...) {
        return nullptr;
    }
}

void orca_session_destroy(orca_session_t *s)
{
    delete s;
}

static void bed_center_xy(orca_session_t *s, double &bed_cx, double &bed_cy);

// Use the desktop SVG gizmo's filled and stroked outlines. Each path may
// contain holes, and overlapping paths must form one watertight extrusion.
static void import_svg_solid(orca_session_t *s, Model &incoming, const char *path)
{
    EmbossShape shape;
    shape.projection.depth = 10.;
    shape.projection.use_surface = false;
    EmbossShape::SvgFile svg;
    svg.path = path;
    const NSVGimage *image = init_image(svg);
    if (!image || !image->shapes)
        throw std::runtime_error(_u8L("The SVG contains no vector paths"));

    // NanoSVG returns mm. Reject invalid values before converting to scaled
    // integer coordinates, including subsequent centering and stroke offsets.
    const double limit = static_cast<double>(std::numeric_limits<coord_t>::max()) * SCALING_FACTOR / 4.;
    for (const NSVGshape *item = image->shapes; item; item = item->next) {
        if (!(item->flags & NSVG_FLAGS_VISIBLE)) continue;
        if (!std::isfinite(item->strokeWidth) || std::abs(item->strokeWidth) > limit)
            throw std::runtime_error(_u8L("Invalid SVG stroke width"));
        for (const NSVGpath *curve = item->paths; curve; curve = curve->next) {
            for (int i = 0; i < curve->npts; ++i)
                for (int axis = 0; axis < 2; ++axis) {
                    const float value = curve->pts[2 * i + axis];
                    if (!std::isfinite(value) || std::abs(value) > limit)
                        throw std::runtime_error(_u8L("SVG coordinates exceed the printable range"));
                }
        }
    }

    // GLGizmoSVG uses squared tolerance in scaled units.
    const double tolerance = 0.1 / SCALING_FACTOR;
    shape.shapes_with_ids = create_shape_with_ids(*image, NSVGLineParams(tolerance * tolerance));
    if (shape.shapes_with_ids.empty())
        throw std::runtime_error(_u8L("The SVG has no visible fills or strokes"));
    const auto paths = union_with_delta(shape, Emboss::UNION_DELTA, Emboss::UNION_MAX_ITERATIN);
    if (paths.empty())
        throw std::runtime_error(_u8L("The SVG has no printable outlines"));
    const Emboss::ProjectScale projection(std::make_unique<Emboss::ProjectZ>(shape.projection.depth / shape.scale), shape.scale);
    TriangleMesh mesh(Emboss::polygons2model(paths, projection));
    const float volume = mesh.volume();
    if (mesh.empty() || !std::isfinite(volume) || volume == 0 || mesh.stats().open_edges != 0)
        throw std::runtime_error(_u8L("The SVG could not be made into a closed solid"));
    if (volume < 0) mesh.flip_triangles();

    const std::string name = fs::path(path).filename().string();
    ModelObject *object = incoming.add_object(name.c_str(), path, std::move(mesh));
    shape.svg_file = std::move(svg);
    object->volumes.front()->emboss_shape = std::move(shape);
    auto *instance = object->add_instance();
    const BoundingBoxf3 bounds = object->instance_bounding_box(0);
    double cx, cy;
    bed_center_xy(s, cx, cy);
    instance->set_offset(Vec3d(cx - bounds.center().x(), cy - bounds.center().y(), -bounds.min.z()));
    object->invalidate_bounding_box();
}

static bool is_printer_connection_option(const std::string &key);

// Desktop PartPlateList uses a square grid and an inter-plate gap of
// one fifth of a plate. Its integer plate dimensions are the configured
// bed extents, also covering the axes shown by Bed3D.
static Vec2d desktop_plate_stride(const DynamicPrintConfig &file_config, const DynamicPrintConfig &config,
                                 bool legacy_origins)
{
    const auto *area = file_config.option<ConfigOptionPoints>("printable_area");
    if (!area || area->values.size() < 3)
        throw std::runtime_error("Multi-plate project has no printable area");
    BoundingBoxf bounds;
    for (const Vec2d &point : area->values) {
        if (!point.allFinite())
            throw std::runtime_error("Multi-plate project has an invalid printable area");
        bounds.merge(point);
    }
    const Vec2d size = bounds.size();
    const double height = config.opt_float("printable_height");
    if (!(size.x() >= 1 && size.y() >= 1) || !std::isfinite(height) || height < 0 ||
        std::max({size.x(), size.y(), height}) > std::numeric_limits<int>::max() / 2.)
        throw std::runtime_error("Multi-plate project has invalid bed dimensions");
    const Vec2d axes = Vec2d::Constant(0.1f * static_cast<float>(std::max({size.x(), size.y(), height})));
    const Vec2d extent = bounds.max.cwiseMax(axes) - bounds.min.cwiseMin(axes);
    if (!extent.allFinite() || extent.maxCoeff() > std::numeric_limits<int>::max() / 2.)
        throw std::runtime_error("Multi-plate project has invalid bed coordinates");
    // The desktop loader temporarily adds the 1.25 mm axes-tip radius
    // to integer bed dimensions when migrating files before 1.5.9.
    const int legacy_margin = legacy_origins ? 1 : 0;
    return Vec2d(std::trunc(extent.x()) + legacy_margin, std::trunc(extent.y()) + legacy_margin) * 1.2;
}

static void rebase_plate_instances(ModelObject &object, const std::vector<int> &owners,
                                   int plate, const Vec3d &origin)
{
    for (size_t index = owners.size(); index-- > 0;)
        if (owners[index] != plate)
            object.delete_instance(index);
    object.translate_instances(-origin);
    object.invalidate_bounding_box();
}

static DynamicPrintConfig config_for_opened_plate(const DynamicPrintConfig &project,
                                                  const PlateData &plate)
{
    DynamicPrintConfig config(project);
    config.apply(plate.config);
    for (const char *key : {"wipe_tower_x", "wipe_tower_y"}) {
        auto *values = config.option<ConfigOptionFloats>(key);
        if (values && !values->values.empty()) {
            const double position = values->get_at(plate.plate_index);
            values->values.assign(1, position);
        }
    }
    return config;
}

static int open_multiple_project_plates(orca_session_t *s, Model &incoming, const PlateDataPtrs &plates,
                                        DynamicPrintConfig &project_config, const DynamicPrintConfig &file_config,
                                        const char *staging_dir, bool legacy_origins)
{
    if (plates.size() > 36)
        throw std::runtime_error("Multi-plate project exceeds the 36-plate limit");
    if (!staging_dir || !*staging_dir)
        throw std::runtime_error("Multi-plate project requires a staging directory");
    const fs::path staging = fs::absolute(staging_dir).lexically_normal();
    if (!fs::is_directory(fs::symlink_status(staging)) || !fs::is_empty(staging))
        throw std::runtime_error("Multi-plate staging directory must be a new empty directory");

    // Work from the archive's exact object/copy membership, never from its
    // display position. A copy may intentionally overhang or sit off its bed.
    std::vector<std::vector<int>> membership;
    membership.reserve(incoming.objects.size());
    for (const ModelObject *object : incoming.objects)
        membership.emplace_back(object->instances.size(), -1);

    int active = -1;
    auto plate_info = nlohmann::json::array();
    for (size_t index = 0; index < plates.size(); ++index) {
        const PlateData &plate = *plates[index];
        if (plate.plate_index != int(index) || plate.invalid_instance_membership ||
            plate.objects_and_instances.size() != plate.obj_inst_map.size())
            throw std::runtime_error("Multi-plate project has invalid plate membership");
        for (const auto &[object, copy] : plate.objects_and_instances) {
            if (object < 0 || size_t(object) >= membership.size() || copy < 0 ||
                size_t(copy) >= membership[object].size() || membership[object][copy] != -1)
                throw std::runtime_error("Multi-plate project assigns an instance more than once or references an invalid copy");
            membership[object][copy] = int(index);
        }
        const bool occupied = !plate.objects_and_instances.empty();
        if (occupied && active < 0)
            active = int(index);
        plate_info.push_back({{"name", plate.plate_name}, {"occupied", occupied}});
    }
    if (active < 0 || std::any_of(membership.begin(), membership.end(), [](const auto &owners) {
            return owners.empty() || std::find(owners.begin(), owners.end(), -1) != owners.end();
        }))
        throw std::runtime_error("Multi-plate project has instances without a plate assignment");

    const bool needs_stride = std::any_of(plates.begin() + 1, plates.end(), [](const PlateData *plate) {
        return !plate->objects_and_instances.empty();
    });
    const Vec2d stride = needs_stride ? desktop_plate_stride(file_config, project_config, legacy_origins) : Vec2d::Zero();
    const int columns = int(std::ceil(std::sqrt(double(plates.size()))));
    const auto plate_origin = [&](int index) {
        return Vec3d((index % columns) * stride.x(), -(index / columns) * stride.y(), 0.0);
    };

    std::string opened = nlohmann::json{{"active", active}, {"plates", std::move(plate_info)}}.dump();
    DynamicPrintConfig active_config = config_for_opened_plate(project_config, *plates[active]);
    std::vector<fs::path> written;
    written.reserve(plates.size() - 1);
    ScopeGuard rollback([&written] {
        for (const fs::path &file : written) {
            boost::system::error_code ignored;
            fs::remove(file, ignored);
        }
    });

    for (size_t index = 0; index < plates.size(); ++index) {
        const PlateData &plate = *plates[index];
        if (int(index) == active || plate.objects_and_instances.empty())
            continue;
        Model snapshot;
        for (const auto &[id, material] : incoming.materials)
            snapshot.add_material(id, *material);
        const Vec3d origin = plate_origin(int(index));
        for (size_t object = 0; object < membership.size(); ++object) {
            const auto &owners = membership[object];
            if (std::find(owners.begin(), owners.end(), int(index)) == owners.end())
                continue;
            // ModelVolume shares its immutable mesh with the source. Only the
            // object metadata and instance transformations are copied here.
            ModelObject *copy = snapshot.add_object(*incoming.objects[object]);
            rebase_plate_instances(*copy, owners, int(index), origin);
        }
        auto events = incoming.plates_custom_gcodes.find(int(index));
        if (events != incoming.plates_custom_gcodes.end())
            snapshot.plates_custom_gcodes.emplace(0, std::move(events->second));

        DynamicPrintConfig config = config_for_opened_plate(project_config, plate);
        fs::path file = staging / (std::to_string(index) + ".3mf");
        if (fs::exists(fs::symlink_status(file)))
            throw std::runtime_error("A project snapshot already exists in the staging directory");
        written.push_back(file);
        if (!store_3mf_filtered(file.string().c_str(), &snapshot, &config, false, nullptr, true,
                                is_printer_connection_option) ||
            !fs::is_regular_file(file) || fs::file_size(file) == 0)
            throw std::runtime_error("Could not write an inactive project plate");
    }

    // Keep the active plate's original model metadata and mesh ownership.
    auto events = incoming.plates_custom_gcodes.extract(active);
    incoming.plates_custom_gcodes.clear();
    if (!events.empty()) {
        events.key() = 0;
        incoming.plates_custom_gcodes.insert(std::move(events));
    }
    incoming.curr_plate_index = 0;
    const Vec3d origin = plate_origin(active);
    for (size_t object = membership.size(); object-- > 0;) {
        const auto &owners = membership[object];
        if (std::find(owners.begin(), owners.end(), active) == owners.end())
            incoming.delete_object(object);
        else
            rebase_plate_instances(*incoming.objects[object], owners, active, origin);
    }

    // All validation, serialization and file writes completed before this
    // commit. Subsequent reads see either the previous session or this plate.
    s->model = std::move(incoming);
    s->config = std::move(active_config);
    s->opened_plates_json = std::move(opened);
    s->has_model = true;
    s->has_config = true;
    s->explode_saved = false;
    s->explode_origin_offsets.clear();
    s->has_explode_baseline = false;
    s->explode_baseline_offsets.clear();
    invalidate_object_slice(s);
    written.clear();
    return 0;
}

// A published 3MF carries only an overlay. The author must never replace the
// receiver's local/cloud presets or install a post-processor via this path.
static bool allow_published_value(const std::string &key)
{
    return !is_printer_connection_option(key) && key != "post_process" &&
           key.find("gcode") == std::string::npos && key != "printable_area" &&
           key != "printer_technology" && key != "enable_filament_dynamic_map";
}

static std::string apply_published_project(orca_session_t &session, Model &model,
                                           DynamicPrintConfig &current, Semver version)
{
    PublishedConfig selection;
    DynamicPrintConfig payload;
    ConfigSubstitutionContext substitutions(ForwardCompatibilitySubstitutionRule::EnableSilent);
    read_published_3mf_metadata(model, selection, payload, substitutions);
    for (const char *key : {ORCA_PUBLISHED_TAG, ORCA_PUBLISHED_KEYS_TAG, ORCA_PUBLISHED_MATERIAL_TAG,
                            ORCA_PUBLISHED_CONFIG_TAG, ORCA_PUBLISHED_LAYOUT_TAG})
        model.model_info->metadata_items.erase(key);
    if (payload.empty())
        return "Published model opened without settings. The settings payload is missing or unreadable.";

    // Honor scalar process overrides even during recovery with no vendor
    // bundle. Ignore geometry/identity fields present only for validation.
    const auto &process = Preset::print_options();
    DynamicPrintConfig overlay;
    for (const auto &key : selection.published_keys) {
        const auto *value = payload.option(key);
        if (value && !value->is_vector() && !publish_structural_keys().count(key) &&
            allow_published_value(key) && std::find(process.begin(), process.end(), key) != process.end())
            overlay.set_key_value(key, value->clone());
    }
    if (!session.preset_bundle || !session.presets_loaded) {
        current.apply(overlay);
        return "Published model opened with compatible process values only. Printer presets are unavailable.";
    }

    // Use the desktop matching, variant collapse and virtual filament
    // relocation rules in an isolated bundle. Only copy the resulting changes
    // onto this session, retaining any unrelated manual overrides.
    const auto *colors = payload.option<ConfigOptionStrings>("filament_colour");
    if (!colors || colors->values.empty() || colors->size() > 255 ||
        std::any_of(selection.material_keys.begin(), selection.material_keys.end(),
                    [colors](const PublishedMaterialEntry &e) { return e.slot < 0 || size_t(e.slot) >= colors->size(); })) {
        current.apply(overlay);
        return "Published process values opened. The filament layout is unavailable or invalid.";
    }
    DynamicPrintConfig config;
    config.apply(static_cast<const ConfigBase &>(FullPrintConfig::defaults()));
    config.apply(payload);
    Preset::normalize(config);
    PresetBundle receiver(*session.preset_bundle);
    const DynamicPrintConfig before = receiver.full_config(true);
    receiver.load_config_model("Published.3mf", std::move(config), version, &selection);
    const DynamicPrintConfig after = receiver.full_config(true);
    for (const auto &key : before.diff(after)) {
        if (!allow_published_value(key))
            continue;
        const auto *value = after.option(key);
        if (!value) continue;
        const auto *next = dynamic_cast<const ConfigOptionVectorBase *>(value);
        const auto *prior = dynamic_cast<const ConfigOptionVectorBase *>(before.option(key));
        const auto *local = dynamic_cast<const ConfigOptionVectorBase *>(current.option(key));
        if (next && prior && local && next->size() == prior->size() && next->size() == local->size()) {
            auto previous = prior->vserialize();
            auto incoming = next->vserialize();
            if (previous.size() == next->size() && incoming.size() == next->size()) {
                auto *merged = dynamic_cast<ConfigOptionVectorBase *>(local->clone());
                overlay.set_key_value(key, merged);
                for (size_t i = 0; i < next->size(); ++i)
                    if (previous[i] != incoming[i]) merged->set_at(next, i, i);
                continue;
            }
        }
        overlay.set_key_value(key, value->clone());
    }
    if (!selection.mixed_slot_relocations.empty())
        remap_model_filament_slots(model, selection.mixed_slot_relocations);
    current.apply(overlay);
    return "Published project opened with compatible settings. Review materials before slicing. Custom G-code and scripts were excluded.";
}

static int load_model_impl(orca_session_t *s, const char *path, bool append, bool include_settings = true,
                           bool restore_placement = false, bool open_project = false, const char *staging_dir = nullptr)
{
    if (!s || !path)
        return -1;
    s->clear_error();
    try {
        if (fs::is_regular_file(path) && fs::file_size(path) == 0) {
            s->set_error("The selected file contains 0 bytes. Finish downloading it in Files before importing.");
            return -3;
        }
        DynamicPrintConfig  file_config;
        ConfigSubstitutionContext substitutions(ForwardCompatibilitySubstitutionRule::EnableSilent);
        Model incoming;
        struct ProjectOutputs {
            PlateDataPtrs plates;
            std::vector<Preset*> presets;
            ~ProjectOutputs() {
                release_PlateData_list(plates);
                for (Preset *preset : presets)
                    delete preset;
            }
        } outputs;
        std::string extension = fs::path(path).extension().string();
        std::transform(extension.begin(), extension.end(), extension.begin(),
            [](unsigned char c) { return char(std::tolower(c)); });
        bool slic3r_archive = false;
        bool legacy_plate_origins = false;
        Semver file_version;
        if (extension == ".3mf") {
            mz_zip_archive archive{};
            if (open_zip_reader(&archive, path)) {
                // store_3mf (used by project saves and undo) writes this format.
                // read_from_file routes every 3MF through the Orca/Bambu reader,
                // which does not load the Slic3r model/config entries correctly.
                slic3r_archive = mz_zip_reader_locate_file(&archive,
                    "Metadata/Slic3r_PE_model.config", nullptr, 0) >= 0;
                close_zip_reader(&archive);
            }
        }
        if (extension == ".step" || extension == ".stp") {
            // Match desktop AppConfig defaults. Keep one solid part per CAD
            // component, including its name, rather than flattening to STL.
            incoming = Model::read_from_step(path, LoadStrategy::AddDefaultInstances,
                                             nullptr, nullptr, nullptr, 0.003, 0.5, false);
        } else if (extension == ".svg") {
            import_svg_solid(s, incoming, path);
        } else if (slic3r_archive) {
            const bool loaded = include_settings
                ? restore_3mf(path, file_config, substitutions, &incoming)
                : load_3mf(path, file_config, substitutions, &incoming, true);
            if (!loaded) {
                s->set_error("Unable to read Slic3r 3MF");
                return -3;
            }
            incoming.add_default_instances();
            for (ModelObject *object : incoming.objects)
                object->input_file = path;
        } else if (extension == ".3mf") {
            // The Orca reader requires explicit geometry/config flags and valid
            // output storage. Its auxiliary outputs are owned by the caller.
            bool is_bambu = false;
            incoming = Model::read_from_file(std::string(path), &file_config,
                &substitutions, LoadStrategy::AddDefaultInstances | LoadStrategy::LoadModel | (include_settings ? LoadStrategy::LoadConfig : LoadStrategy::AddDefaultInstances),
                &outputs.plates, &outputs.presets, &is_bambu, &file_version);
            legacy_plate_origins = is_bambu && file_version != Semver::zero() && file_version < Semver(1, 5, 9);
        } else {
            incoming = Model::read_from_file(std::string(path), &file_config,
                &substitutions, LoadStrategy::AddDefaultInstances);
        }
        if (incoming.objects.empty()) {
            s->set_error("Model has no objects after load");
            return -2;
        }
        DynamicPrintConfig next_config = s->has_config ? s->config : DynamicPrintAndCLIConfig::full_print_config();
        s->import_notice.clear();
        if (include_settings && extension == ".3mf" && !slic3r_archive && incoming.model_info &&
            incoming.model_info->metadata_items.count(ORCA_PUBLISHED_TAG) &&
            is_published_3mf_flag(incoming.model_info->metadata_items.at(ORCA_PUBLISHED_TAG))) {
            s->import_notice = apply_published_project(*s, incoming, next_config, file_version);
        } else if (include_settings) {
            next_config.apply(file_config);
        }
        if (open_project && outputs.plates.size() > 1)
            return open_multiple_project_plates(s, incoming, outputs.plates, next_config, file_config,
                                                staging_dir, legacy_plate_origins);

        if (!append && !restore_placement)
            for (ModelObject *object : incoming.objects)
                if (object)
                    object->ensure_on_bed();

        s->sliced_plate.reset();
        if (!append) {
            s->model = std::move(incoming);
        } else {
            // Add objects onto existing plate (official Model::add_object)
            for (ModelObject *obj : incoming.objects) {
                if (!obj)
                    continue;
                ModelObject *added = s->model.add_object(*obj);
                if (added) {
                    for (ModelInstance *inst : added->instances) {
                        if (inst)
                            inst->set_offset(inst->get_offset() + Vec3d(12.0, 12.0, 0.0));
                    }
                    added->invalidate_bounding_box();
                    added->ensure_on_bed();
                }
            }
        }
        // Undo must restore the original Z, including raised/sunk objects.
        // New file imports retain their existing automatic bed placement.
        if (append && !restore_placement)
            for (ModelObject *obj : s->model.objects) {
                if (obj)
                    obj->ensure_on_bed();
            }
        s->has_model = !s->model.objects.empty();
        s->config = std::move(next_config);
        s->has_config = true;
        s->opened_plates_json.clear();
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("load_model: ") + ex.what());
        return -3;
    } catch (...) {
        s->set_error("load_model: unknown error");
        return -3;
    }
}

int orca_session_add_model_geometry(orca_session_t *s, const char *path)
{
    return load_model_impl(s, path, true, false);
}

int orca_session_load_model(orca_session_t *s, const char *path)
{
    return load_model_impl(s, path, false);
}

int orca_session_open_project(orca_session_t *s, const char *path, const char *staging_dir)
{
    return load_model_impl(s, path, false, true, false, true, staging_dir);
}

const char *orca_session_import_notice(orca_session_t *s)
{
    return s && !s->import_notice.empty() ? s->import_notice.c_str() : nullptr;
}

const char *orca_session_opened_plates_json(orca_session_t *s)
{
    return s && !s->opened_plates_json.empty() ? s->opened_plates_json.c_str() : nullptr;
}

int orca_session_add_model(orca_session_t *s, const char *path)
{
    return load_model_impl(s, path, true);
}


int orca_session_load_config(orca_session_t *s, const char *config_path)
{
    if (!s || !config_path)
        return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        DynamicPrintConfig config = s->config;
        std::string path(config_path);
        ConfigSubstitutions subs;
        if (path.size() >= 5 &&
            (path.compare(path.size() - 5, 5, ".json") == 0 ||
             path.compare(path.size() - 5, 5, ".JSON") == 0)) {
            std::map<std::string, std::string> key_values;
            std::string reason;
            ConfigSubstitutionContext ctx(ForwardCompatibilitySubstitutionRule::Enable);
            int rc = config.load_from_json(path, ctx, true, key_values, reason);
            if (rc != 0) {
                s->set_error(reason.empty() ? "load_from_json failed" : reason);
                return -2;
            }
        } else {
            // .ini / gcode-style config
            subs = config.load_from_ini(path, ForwardCompatibilitySubstitutionRule::Enable);
            (void) subs;
        }
        s->config = std::move(config);
        s->has_config = true;
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("load_config: ") + ex.what());
        return -3;
    } catch (...) {
        s->set_error("load_config: unknown error");
        return -3;
    }
}

// Desktop refreshes virtual swatches when a physical color changes. Keep the
// original component/ratio/curve text, and leave broken imported mixes alone so
// a color edit cannot silently repair or discard their metadata.
static void refresh_mixed_filament_colors(DynamicPrintConfig &config)
{
    auto *colors = config.option<ConfigOptionStrings>("filament_colour");
    auto *multi = config.option<ConfigOptionStrings>("filament_multi_colour");
    const auto *flags = config.option<ConfigOptionBools>("filament_is_mixed");
    const auto *components = config.option<ConfigOptionStrings>("filament_mixed_components");
    const auto *ratios = config.option<ConfigOptionStrings>("filament_mixed_sublayer_ratios");
    const auto *types = config.option<ConfigOptionStrings>("filament_type");
    if (!colors || !flags || !components || !ratios) return;
    for (size_t slot = 0; slot < flags->size() && slot < colors->size(); ++slot) {
        if (!flags->values[slot] || slot >= components->size() || slot >= ratios->size()) continue;
        const auto ids = parse_mixed_components(components->values[slot]);
        if (ids.size() < 2 || ids.size() > 3) continue;
        std::set<unsigned> seen;
        std::vector<std::string> hex;
        for (unsigned id : ids) {
            if (id == 0 || id > colors->size() || id > flags->size() || flags->values[id - 1] || !seen.insert(id).second ||
                (types && !types->empty() && types->get_at(id - 1) != types->get_at(ids.front() - 1))) break;
            hex.push_back(colors->values[id - 1]);
        }
        if (hex.size() != ids.size()) continue;
        std::vector<int> weights;
        for (double ratio : parse_mixed_ratios(ratios->values[slot], ids.size())) {
            if (!std::isfinite(ratio) || ratio <= 0 || ratio > 1) break;
            weights.push_back(int(std::lround(ratio * 1000000)));
        }
        if (weights.size() != ids.size()) continue;
        colors->values[slot] = blend_color_multi(hex, weights);
        if (multi && slot < multi->size()) multi->values[slot] = colors->values[slot];
    }
}

int orca_session_set_option(orca_session_t *s, const char *key, const char *value)
{
    if (!s || !key || !value)
        return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        DynamicPrintConfig updated = s->config;
        updated.set_deserialize_strict(key, value);
        if (std::strcmp(key, "filament_colour") == 0) {
            const auto &old = s->config.option<ConfigOptionStrings>(key)->values;
            const auto &colors = updated.option<ConfigOptionStrings>(key)->values;
            auto *multi = updated.option<ConfigOptionStrings>("filament_multi_colour");
            if (multi) {
                for (size_t i = 0; i < colors.size() && i < multi->size(); ++i)
                    if (i >= old.size() || colors[i] != old[i]) multi->values[i] = colors[i];
            }
            refresh_mixed_filament_colors(updated);
            if (s->preset_bundle) {
                DynamicPrintConfig project = s->preset_bundle->project_config;
                project.apply_only(updated, {"filament_colour", "filament_multi_colour"}, true);
                s->preset_bundle->project_config = std::move(project);
            }
        }
        s->config = std::move(updated);
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("set_option: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("set_option: unknown error");
        return -2;
    }
}

void orca_session_set_progress_callback(
    orca_session_t *s, orca_progress_fn fn, void *user)
{
    if (!s)
        return;
    s->progress_fn = fn;
    s->progress_user = user;
}

// Desktop Plater resizes project flush data when filament/nozzle counts change.
// The headless host must perform the same step, including for imported projects.
static void normalize_flush_config(DynamicPrintConfig &config)
{
    const size_t filaments = config.option<ConfigOptionStrings>("filament_colour")->values.size();
    const size_t nozzles = config.option<ConfigOptionFloats>("nozzle_diameter")->values.size();
    if (filaments == 0 || nozzles == 0)
        throw std::runtime_error("Printer must have a nozzle and filament");
    const auto *matrix = config.option<ConfigOptionFloats>("flush_volumes_matrix");
    const auto *multipliers = config.option<ConfigOptionFloats>("flush_multiplier");
    if (matrix->values.size() != filaments * filaments * nozzles || multipliers->values.size() != nozzles) {
        PresetBundle staged;
        staged.printers.get_edited_preset().config.apply(config);
        staged.project_config.apply_only(config, {"flush_volumes_matrix", "flush_volumes_vector", "flush_multiplier"});
        auto &old_multipliers = staged.project_config.option<ConfigOptionFloats>("flush_multiplier")->values;
        if (old_multipliers.empty()) old_multipliers.push_back(1.);
        staged.filament_presets.resize(filaments);
        staged.update_multi_material_filament_presets();
        config.apply_only(staged.project_config, {"flush_volumes_matrix", "flush_volumes_vector", "flush_multiplier"});
    }
    // Fast purge also has one multiplier per physical nozzle.
    config.option<ConfigOptionFloats>("flush_multiplier_fast")->values.resize(nozzles, 1.);
}

static std::shared_ptr<const SlicedPlateVisuals> capture_sliced_visuals(
    const Print &print, const GCodeProcessorResult &result, const PlateData &plate)
{
    auto visuals = std::make_shared<SlicedPlateVisuals>();
    auto &first_layer = visuals->first_layer;
    const auto &config = print.config();
    const Vec3d origin = print.get_plate_origin();
    first_layer.is_seq_print = config.print_sequence.value == PrintSequence::ByObject;
    const auto first_extruder = print.get_tool_ordering().first_extruder();
    if (first_extruder <= static_cast<unsigned int>(std::numeric_limits<int>::max())) {
        first_layer.first_extruder = int(first_extruder);
        if (!config.nozzle_diameter.values.empty())
            first_layer.nozzle_diameter = float(config.nozzle_diameter.get_at(first_extruder));
    }
    first_layer.bed_type = bed_type_to_gcode_string(config.curr_bed_type.value);
    first_layer.first_layer_time = result.initial_layer_time;
    for (const auto &filament : plate.slice_filaments_info) {
        first_layer.filament_ids.push_back(filament.id);
        first_layer.filament_colors.push_back(filament.color);
    }

    // The desktop box uses the sliced object footprint, including its brim and
    // translated instances. Model bounding boxes would miss those details.
    BoundingBoxf first_layer_bounds;
    auto add_box = [&](BBoxData data, const BoundingBoxBase<Vec2d> &box) {
        first_layer_bounds.merge(box);
        data.bbox = {box.min.x(), box.min.y(), box.max.x(), box.max.y()};
        first_layer.bbox_objs.push_back(std::move(data));
    };
    for (auto *object : print.objects()) {
        BBoxData data{};
        const auto bounds = object->get_first_layer_bbox(data.area, data.layer_height, data.name);
        if (bounds.defined) {
            data.area *= SCALING_FACTOR * SCALING_FACTOR;
            data.id = int(object->id().id);
            add_box(std::move(data), unscaled(bounds));
        }
    }
    if (const auto corners = print.first_layer_wipe_tower_corners(); !corners.empty()) {
        auto bounds = unscaled(get_extents(corners));
        bounds.translate(-Vec2d(origin.x(), origin.y()));
        BBoxData data{};
        data.name = "wipe_tower";
        data.id = 1000;
        data.layer_height = float(config.initial_layer_print_height.value);
        data.area = float(bounds.size().x() * bounds.size().y());
        visuals->wipe_tower = first_layer.bbox_objs.size();
        add_box(std::move(data), bounds);
    }
    if (first_layer_bounds.defined)
        first_layer.bbox_all = {first_layer_bounds.min.x(), first_layer_bounds.min.y(),
                                first_layer_bounds.max.x(), first_layer_bounds.max.y()};

    // Use the same model-part filtering and packed instance IDs as the desktop
    // thumbnails. Keep only transforms and mesh references during the render.
    struct Part {
        const indexed_triangle_set *mesh;
        Transform3d transform;
        SlicedPlateThumbnail::Pixel color;
        unsigned int instance_id;
    };
    const Vec3d eye = Vec3d(1., -1., 1.).normalized();
    const Vec3d right = Vec3d::UnitZ().cross(eye).normalized();
    Transform3d iso_view = Transform3d::Identity();
    iso_view.linear().row(0) = right.transpose();
    iso_view.linear().row(1) = eye.cross(right).transpose();
    iso_view.linear().row(2) = eye.transpose();
    BoundingBoxf3 iso_bounds, model_bounds;
    std::vector<Part> parts;
    for (const auto *object : print.objects()) {
        for (const auto *volume : object->model_object()->volumes) {
            if (!volume->is_model_part() || volume->mesh().empty())
                continue;
            ColorRGB color(0.22f, 0.68f, 0.65f);
            const int filament = volume->extruder_id() - 1;
            if (filament >= 0 && size_t(filament) < config.filament_colour.values.size())
                decode_color(config.filament_colour.values[filament], color);
            const auto local_bounds = volume->mesh().bounding_box();
            for (const auto &instance : object->instances()) {
                Transform3d transform = instance.model_instance->get_matrix() * volume->get_matrix();
                transform.translation() -= origin;
                iso_bounds.merge(local_bounds.transformed(iso_view * transform));
                model_bounds.merge(local_bounds.transformed(transform));
                parts.push_back({&volume->mesh().its, transform,
                    {color.r_uchar(), color.g_uchar(), color.b_uchar(), 255},
                    static_cast<unsigned int>(instance.model_instance->id().id)});
            }
        }
    }
    if (parts.empty())
        return visuals;

    const auto bed = get_extents(config.printable_area.values);
    const bool use_bed = bed.defined && bed.size().minCoeff() > 0. &&
                         bed.min.allFinite() && bed.max.allFinite();
    const Vec2d top_center = use_bed ? bed.center() : Vec2d(model_bounds.center().head<2>());
    const double top_span = use_bed ? bed.size().maxCoeff() : model_bounds.size().head<2>().maxCoeff();
    const double iso_span = iso_bounds.size().head<2>().maxCoeff();
    if (!(top_span > 0.) || !(iso_span > 0.) || !std::isfinite(top_span) || !std::isfinite(iso_span))
        return visuals;
    const double pixels = SlicedPlateThumbnail::resolution;
    const auto project = [pixels](Transform3d view, const Vec2d &center, double span, double fill) {
        const double scale = pixels * fill / span;
        view.linear() *= scale;
        view.translation() = Vec3d(pixels / 2. - scale * center.x(), pixels / 2. - scale * center.y(), 0.);
        return view;
    };
    const auto iso = project(iso_view, iso_bounds.center().head<2>(), iso_span, 0.88);
    const auto top = project(Transform3d::Identity(), top_center, top_span, use_bed ? 1. : 0.88);
    SlicedPlateThumbnail cover(visuals->cover, visuals->unlit, false);
    SlicedPlateThumbnail overhead(visuals->top, visuals->pick, true);
    for (const auto &part : parts) {
        const auto part_iso = (iso * part.transform).cast<float>();
        const auto part_top = (top * part.transform).cast<float>();
        size_t faces = 0;
        for (const auto &face : part.mesh->indices) {
            if ((faces++ & 8191) == 0 && print.canceled())
                throw CanceledException();
            const auto &vertices = part.mesh->vertices;
            const std::array<Vec3f, 3> points{vertices[face[0]], vertices[face[1]], vertices[face[2]]};
            cover.triangle({part_iso * points[0], part_iso * points[1], part_iso * points[2]},
                           part.color, part.instance_id);
            overhead.triangle({part_top * points[0], part_top * points[1], part_top * points[2]},
                              part.color, part.instance_id);
        }
    }
    cover.discard_if_empty();
    overhead.discard_if_empty();
    return visuals;
}

static std::unique_ptr<SlicedPlateExport> capture_sliced_plate(
    const orca_session_t &session, const Print &print, GCodeProcessorResult &result, const fs::path &path)
{
    auto sliced = std::make_unique<SlicedPlateExport>();
    sliced->config = print.full_print_config();
    auto &config = sliced->config;
    auto &plate = sliced->plate;
    plate.plate_index = 0;
    plate.gcode_file = fs::absolute(path).lexically_normal().string();
    plate.is_sliced_valid = true;
    plate.toolpath_outside = result.toolpath_outside;
    plate.is_support_used = print.is_support_used();
    plate.is_label_object_enabled = result.label_object_enabled;
    plate.timelapse_warning_code = result.timelapse_warning_code;
    plate.gcode_prediction = std::to_string(static_cast<int>(
        result.print_statistics.modes[static_cast<size_t>(PrintEstimatedStatistics::ETimeMode::Normal)].time));
    plate.first_layer_time = std::to_string(result.initial_layer_time);
    if (print.print_statistics().total_weight > 0.) {
        CNumericLocalesSetter locale;
        char weight[64];
        std::snprintf(weight, sizeof(weight), "%.2f", print.print_statistics().total_weight);
        plate.gcode_weight = weight;
    }
    plate.limit_filament_maps = result.limit_filament_maps;
    plate.layer_filaments = result.layer_filaments;
    plate.filament_change_sequence = result.filament_change_sequence;
    plate.nozzle_change_sequence = result.nozzle_change_sequence;
    plate.optimal_assignment = result.optimal_assignment;
    plate.parse_filament_info(&result);
    plate.statistics = gcode_statistics_json(result);
    plate.nozzle_diameters = config.opt_serialize("nozzle_diameter");
    plate.config.apply_only(config, {"curr_bed_type", "print_sequence", "first_layer_print_sequence",
        "other_layers_print_sequence", "other_layers_print_sequence_nums", "spiral_mode", "skirt_start_angle",
        "filament_map_mode", "filament_map", "filament_volume_map",
        "imex_parallel_mode", "imex_head_filament_map"}, true);

    const std::string &printer_model = config.opt_string("printer_model");
    if (session.preset_bundle)
        for (const auto &vendor : session.preset_bundle->vendors)
            for (const auto &model : vendor.second.models)
                if (model.name == printer_model)
                    plate.printer_model_id = model.model_id;

    const auto *ids = config.option<ConfigOptionStrings>("filament_ids");
    const auto *colors = config.option<ConfigOptionStrings>("filament_colour");
    for (auto &filament : plate.slice_filaments_info) {
        std::string display_type;
        filament.type = config.get_filament_type(display_type, filament.id);
        filament.filament_id = ids && !ids->values.empty() ? ids->get_at(filament.id) : "";
        filament.color = colors && !colors->values.empty() ? colors->get_at(filament.id) : "#FFFFFF";
    }
    const auto &print_config = print.config();
    for (unsigned int id : result.used_mixed_filaments) {
        PlateMixedFilamentInfo mixed;
        mixed.id = int(id) + 1;
        mixed.type = print_config.filament_type.get_at(id);
        mixed.color = print_config.filament_colour.get_at(id);
        mixed.components = print_config.filament_mixed_components.get_at(id);
        plate.mixed_filaments_info.push_back(std::move(mixed));
    }

    // Match the source model's indices and only list instances that were sliced.
    for (size_t object_index = 0; object_index < print.model().objects.size(); ++object_index) {
        const ModelObject &object = *print.model().objects[object_index];
        for (size_t instance_index = 0; instance_index < object.instances.size(); ++instance_index)
            if (object.instances[instance_index]->is_printable())
                plate.objects_and_instances.emplace_back(int(object_index), int(instance_index));
    }
    plate.sliced_visuals = capture_sliced_visuals(print, result, plate);
    return sliced;
}

static void validate_pressure_advance_printer(const DynamicPrintConfig &config, CalibMode mode);
static void prepare_pa_pattern_layer_gcode(Model &model, const DynamicPrintConfig &config,
                                         const Calib_Params &params, bool is_bambu);

int orca_session_slice_to_gcode(orca_session_t *s, const char *gcode_out_path)
{
    return orca_session_slice_with_inset(s, gcode_out_path, nullptr, 0.0, nullptr);
}

int orca_session_slice_with_inset(orca_session_t *s, const char *gcode_out_path, const char *library,
                                  double mm, orca_inset_runner runner)
{
    return orca_session_slice_with_layer_plugins(s, gcode_out_path, library, mm, runner, nullptr, nullptr);
}

int orca_session_slice_with_layer_plugins(orca_session_t *s, const char *gcode_out_path, const char *library,
    double inset_mm, orca_inset_runner inset, const orca_fuzzy_settings_t *fuzzy_settings, orca_fuzzy_runner fuzzy)
{
    return orca_session_slice_with_layer_plugins_v2(s, gcode_out_path, library, inset_mm, inset, fuzzy_settings, fuzzy,
                                                  nullptr, nullptr);
}

int orca_session_slice_with_layer_plugins_v2(orca_session_t *s, const char *gcode_out_path, const char *library,
    double inset_mm, orca_inset_runner inset, const orca_fuzzy_settings_t *fuzzy_settings, orca_fuzzy_runner fuzzy,
    const orca_twistify_settings_t *twistify_settings, orca_twistify_runner twistify)
{
    if (!s || !gcode_out_path)
        return -1;
    try {
        auto running = std::make_shared<Print>();
        {
            std::lock_guard<std::mutex> lock(s->active_print_mutex);
            if (s->active_print)
                return -8;
            s->cancel_requested = false;
            s->active_print = running;
        }
        // Keep cancellation's shared Print alive, and unregister on every exit.
        struct ActivePrintGuard {
            orca_session_t *session;
            ~ActivePrintGuard() {
                std::lock_guard<std::mutex> lock(session->active_print_mutex);
                session->active_print.reset();
            }
        } guard{s};
        s->clear_error();
        invalidate_object_slice(s);
        if (!s->has_model) {
            s->set_error("No model loaded");
            return -2;
        }
        ensure_default_config(s);
        normalize_flush_config(s->config);
        s->report_progress(5, "Applying config");
        Print &print = *running;
        // Host credentials belong to the connection, never to the print job.
        DynamicPrintConfig job_config = s->config;
        for (const auto &key : job_config.keys())
            if (is_printer_connection_option(key))
                job_config.erase(key);
        // Pattern moves are generated from the current handle positions, but
        // belong to this print only. Keep snapshots and the editable model clean.
        std::optional<Model> pattern;
        const auto mode = s->calib_params.mode;
        if (mode == CalibMode::Calib_PA_Line || mode == CalibMode::Calib_PA_Tower || mode == CalibMode::Calib_PA_Pattern)
            validate_pressure_advance_printer(job_config, mode);
        if (mode == CalibMode::Calib_PA_Pattern) {
            pattern.emplace(s->model);
            prepare_pa_pattern_layer_gcode(*pattern, job_config, s->calib_params,
                                           s->preset_bundle && s->preset_bundle->is_bbl_vendor());
        }
        auto status = print.apply(pattern ? *pattern : s->model, job_config);
        (void) status;
        if (print.empty()) {
            s->set_error("Print empty after apply — objects outside bed or invalid");
            return -3;
        }

        // Official calibration path (temp tower / PA / flow / retraction, …)
        if (s->calib_params.mode != CalibMode::Calib_None) {
            print.set_calib_params(s->calib_params);
            s->report_progress(12, "Calibration mode active");
        }

        const auto validation = print.validate();
        if (!validation.string.empty()) {
            s->set_error(validation.string);
            return -6;
        }

        // Forward the engine's actual phases rather than freezing at 15%.
        print.set_status_callback([s](const PrintBase::SlicingStatus &status) {
            if (status.percent >= 0)
                s->report_progress(15 + std::clamp(status.percent, 0, 100) * 70 / 100,
                                   status.text.c_str());
        });
        s->report_progress(15, "Slicing (Print::process)");
        if (s->cancel_requested)
            print.cancel();
        if (print.canceled())
            throw CanceledException();
        if (inset || fuzzy || twistify || library || inset_mm != 0.0 || fuzzy_settings || twistify_settings) {
            if (!library || !*library || (!inset && !fuzzy && !twistify))
                throw std::invalid_argument("Missing bundled layer plugin resources");
            if ((inset && (!std::isfinite(inset_mm) || inset_mm < 0.01 || inset_mm > 10.0)) ||
                (!inset && inset_mm != 0.0))
                throw std::invalid_argument("Inset Every Slice: invalid inset distance");
            if (bool(fuzzy) != bool(fuzzy_settings))
                throw std::invalid_argument("Fuzzy Slices: missing plugin settings");
            const orca_fuzzy_settings_t settings = fuzzy_settings ? *fuzzy_settings : orca_fuzzy_settings_t{};
            if (fuzzy && (!(settings.thickness_mm >= 0.01 && settings.thickness_mm <= 1.0) ||
                !(settings.point_distance_mm >= 0.1 && settings.point_distance_mm <= 10.0) ||
                (settings.fuzz_holes != 0 && settings.fuzz_holes != 1) ||
                (settings.skip_first_layer != 0 && settings.skip_first_layer != 1)))
                throw std::invalid_argument("Fuzzy Slices: invalid thickness, point distance or ring options");

            if (bool(twistify) != bool(twistify_settings) ||
                (twistify && !orca_twistify_settings_valid(twistify_settings)))
                throw std::invalid_argument("Twistify: settings outside the supported ranges");
            const orca_twistify_settings_t twist = twistify_settings ? *twistify_settings : orca_twistify_settings_t{};

            print.set_job_pipeline_hook([=](Print &job, const PrintObject *object, SlicingPipelineStepPlugin step) {
                if (step != SlicingPipelineStepPlugin::posSlice || !object) return;
                BundledLayerView view(job, *const_cast<PrintObject *>(object), 0.75 * settings.point_distance_mm / SCALING_FACTOR);
                orca_layer_plugin api{&view, SCALING_FACTOR, &BundledLayerView::invoke, &BundledLayerView::read_ring};
                char error[512]{};
                auto check = [&](const char *name, int rc) {
                    if (view.error) std::rethrow_exception(view.error);
                    if (job.canceled()) throw CanceledException();
                    if (rc != 0)
                        throw std::runtime_error(std::string(name) + ": " + (error[0] ? error : "plugin failed"));
                };
                if (inset) check("Inset Every Slice", inset(library, inset_mm, &api, error, sizeof(error)));
                if (fuzzy) check("Fuzzy Slices", fuzzy(library, &settings, &api, error, sizeof(error)));
                if (twistify) {
                    const auto bounds = object->bounding_box();
                    const orca_twistify_view twist_view{&api,
                        {bounds.min.x(), bounds.min.y(), bounds.max.x(), bounds.max.y()},
                        &twistify_layer_z, &twistify_transform};
                    check("Twistify", twistify(library, &twist, &twist_view, error, sizeof(error)));
                }
            });
        }
        print.process();
        if (print.canceled())
            throw CanceledException();

        s->report_progress(85, "Exporting G-code");
        GCodeProcessorResult result;
        std::string out = print.export_gcode(std::string(gcode_out_path), &result, nullptr);
        if (out.empty()) {
            s->set_error("export_gcode returned empty path");
            return -4;
        }
        nlohmann::json imex;
        if (print.config().is_imex.value && !print.config().belt_printer.value) {
            const auto &object_config = print.objects().front()->config();
            imex = capture_imex_preview(job_config, print.config().printable_area.values,
                object_config.imex_parallel_mode.value, object_config.imex_head_filament_map.value,
                effective_physical_extruder_map(&print.config().physical_extruder_map,
                    int(print.config().nozzle_diameter.values.size())), float(print.config().z_offset.value));
        }
        capture_processed_gcode(s, result, print.print_statistics().total_cost,
                                capture_belt_preview(result, print.config(), &print), std::move(imex));
        auto sliced_plate = capture_sliced_plate(*s, print, result, out);
        if (s->cancel_requested)
            throw CanceledException();
        s->sliced_plate = std::move(sliced_plate);
        s->has_slice_stats = true;
        s->report_progress(100, "Done");
        return 0;
    } catch (const CanceledException &) {
        s->set_error("Slice cancelled");
        s->report_progress(0, "Cancelled");
        return -7;
    } catch (const std::exception &ex) {
        s->set_error(std::string("slice: ") + ex.what());
        return -5;
    } catch (...) {
        s->set_error("slice: unknown error");
        return -5;
    }
}

// Preserve lightweight label metadata for the desktop slice-info writer. The
// slice worker, full meshes and toolpath buffers can all be released immediately.
struct orca_plate_export {
    struct Label { std::string name; size_t identify_id; };
    SlicedPlateExport sliced;
    std::vector<Label> labels;
};

orca_plate_export_t *orca_session_retain_sliced_plate(orca_session_t *s, int index)
{
    if (!s || !s->has_slice_stats || !s->sliced_plate || index < 0 || index == std::numeric_limits<int>::max())
        return nullptr;
    try {
        auto record = std::make_unique<orca_plate_export>();
        record->sliced.config = s->sliced_plate->config;
        auto &plate = record->sliced.plate;
        plate = s->sliced_plate->plate;
        plate.plate_index = index;
        for (const auto &[object_index, instance_index] : plate.objects_and_instances) {
            const ModelObject *object = s->model.objects.at(object_index);
            if (!object) return nullptr;
            const ModelInstance *instance = object->instances.at(instance_index);
            if (!instance) return nullptr;
            record->labels.push_back({object->name, instance->id().id});
        }
        return record.release();
    } catch (...) {
        return nullptr;
    }
}

void orca_sliced_plate_release(orca_plate_export_t *record)
{
    delete record;
}

int orca_session_export_sliced_plates(orca_session_t *s, const orca_plate_export_t *const *records,
                                      int count, const char *output_path)
{
    if (!s || !records || count < 1 || !output_path || !*output_path)
        return -1;
    s->clear_error();
    try {
        const auto destination = fs::absolute(output_path).lexically_normal();
        Model labels;
        std::vector<PlateData> plates;
        plates.reserve(size_t(count));
        DynamicPrintConfig config;
        StoreParams params;
        params.path = destination.string();
        params.model = &labels;
        params.config = &config;
        params.strategy = SaveStrategy::Silence | SaveStrategy::SplitModel | SaveStrategy::WithGcode
            | SaveStrategy::SkipModel | SaveStrategy::WithStatistics | SaveStrategy::Zip64 | SaveStrategy::UseLoadedId;
        for (int i = 0; i < count; ++i) {
            const auto *record = records[i];
            if (!record || (i && record->sliced.plate.plate_index <= plates.back().plate_index)) {
                s->set_error(_u8L("Select each sliced plate once, in ascending order"));
                return -2;
            }
            const auto &snapshot = record->sliced;
            if (i == 0) {
                config = snapshot.config;
            } else {
                // There is one machine and one extruder layout per desktop archive.
                for (const auto *key : {"printer_model", "printer_variant", "gcode_flavor", "nozzle_diameter",
                                         "extruder_type", "nozzle_volume_type", "extruder_max_nozzle_count"}) {
                    const auto *a = config.option(key);
                    const auto *b = snapshot.config.option(key);
                    if ((a == nullptr) != (b == nullptr) || (a && a->serialize() != b->serialize())) {
                        s->set_error(_u8L("These plates use different printer configurations. Export their G-code separately."));
                        return -2;
                    }
                }
            }
            const auto &source = snapshot.plate.gcode_file;
            boost::system::error_code ignored;
            if (!fs::is_regular_file(source) ||
                std::ifstream(source, std::ios::binary).peek() == std::char_traits<char>::eof() ||
                fs::equivalent(source, destination, ignored) || fs::equivalent(source, destination.string() + ".tmp", ignored)) {
                s->set_error(_u8L("A sliced plate is unavailable or has the same path as the export"));
                return -3;
            }
            // The writer rewrites gcode_file in place. Keep the retained record reusable.
            auto &plate = plates.emplace_back(snapshot.plate);
            int previous = -1;
            ModelObject *object = nullptr;
            for (size_t j = 0; j < plate.objects_and_instances.size(); ++j) {
                auto &entry = plate.objects_and_instances[j];
                const auto &label = record->labels.at(j);
                if (!object || entry.first != previous) {
                    previous = entry.first;
                    object = labels.add_object();
                    object->name = label.name;
                }
                entry = {int(labels.objects.size()) - 1, int(object->instances.size())};
                object->add_instance()->loaded_id = label.identify_id;
            }
            params.plate_data_list.push_back(&plate);
        }
        // The desktop writer stages each compressed plate in memory. Serialize
        // that parallel_for on mobile so concurrent plates cannot multiply its peak.
        tbb::task_arena writer(1);
        if (!writer.execute([&params] { return store_bbs_3mf(params); })) {
            s->set_error(_u8L("Could not write the sliced plates"));
            return -4;
        }
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("export_sliced_plates: ") + ex.what());
        return -4;
    } catch (...) {
        s->set_error(_u8L("Could not write the sliced plates"));
        return -4;
    }
}

int orca_session_export_sliced_3mf(orca_session_t *s, const char *gcode_path, const char *output_path)
{
    if (!s || !gcode_path || !*gcode_path || !output_path || !*output_path)
        return -1;
    s->clear_error();
    if (!s->has_slice_stats || !s->sliced_plate) {
        s->set_error(_u8L("Slice the current plate before exporting a sliced 3MF"));
        return -2;
    }
    try {
        const auto source = fs::absolute(gcode_path).lexically_normal();
        const auto destination = fs::absolute(output_path).lexically_normal();
        if (source.string() != s->sliced_plate->plate.gcode_file ||
            !fs::is_regular_file(source) || std::ifstream(source.string(), std::ios::binary).peek() == std::char_traits<char>::eof()) {
            s->set_error(_u8L("The current slice's G-code file is unavailable"));
            return -3;
        }
        boost::system::error_code ignored;
        if (fs::equivalent(source, destination, ignored) || fs::equivalent(source, destination.string() + ".tmp", ignored)) {
            s->set_error(_u8L("Choose a different destination for the sliced 3MF"));
            return -3;
        }

        // The desktop writer changes gcode_file to the entry name while packing.
        PlateData plate = s->sliced_plate->plate;
        StoreParams params;
        params.path = destination.string();
        params.model = &s->model;
        params.config = &s->sliced_plate->config;
        params.plate_data_list.push_back(&plate);
        params.export_plate_idx = plate.plate_index;
        params.strategy = SaveStrategy::Silence | SaveStrategy::SplitModel | SaveStrategy::WithGcode
            | SaveStrategy::SkipModel | SaveStrategy::WithStatistics | SaveStrategy::Zip64;
        if (!store_bbs_3mf(params)) {
            s->set_error(_u8L("Could not write the sliced 3MF archive"));
            return -4;
        }
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("export_sliced_3mf: ") + ex.what());
        return -4;
    } catch (...) {
        s->set_error("export_sliced_3mf: unknown error");
        return -4;
    }
}

int orca_session_load_gcode(orca_session_t *s, const char *path)
{
    if (!s || !path) return -1;
    s->clear_error();
    try {
        GCodeProcessor processor;
        processor.process_file(path);
        const auto &result = processor.get_result();
        if (std::none_of(result.moves.begin(), result.moves.end(), [](const auto &move) {
                return move.type == EMoveType::Extrude && move.width > 0 && move.height > 0;
            })) {
            s->set_error("G-code contains no printable extrusion paths");
            return -2;
        }
        // Parsing/allocation failures must leave the existing plate, presets and
        // preview untouched. Only preview results are committed after success.
        orca_session_t staged;
        nlohmann::json belt;
        if (result.belt_tilt_angle > 0.f) {
            FullPrintConfig config;
            config.apply(processor.export_config_for_render(), true);
            belt = capture_belt_preview(result, config, nullptr);
        }
        nlohmann::json imex;
        const auto &embedded_imex = processor.imex_render_config();
        if (belt.is_null() && embedded_imex.has("is_imex")) {
            DynamicPrintConfig config;
            config.apply(embedded_imex, true);
            const auto *mode = config.option<ConfigOptionString>("imex_parallel_mode");
            const auto *head_map = config.option<ConfigOptionString>("imex_head_filament_map");
            const auto *nozzles = config.option<ConfigOptionFloats>("nozzle_diameter");
            const auto pem = effective_physical_extruder_map(config.option<ConfigOptionInts>("physical_extruder_map"),
                                                           nozzles ? int(nozzles->values.size()) : 0);
            imex = capture_imex_preview(config, result.printable_area, mode ? mode->value : std::string(),
                head_map ? head_map->value : std::string(), pem, result.z_offset);
        }
        capture_processed_gcode(&staged, result, std::nullopt, std::move(belt), std::move(imex));
        s->preview_segments = std::move(staged.preview_segments);
        s->preview_total_segments = staged.preview_total_segments;
        s->preview_metadata = std::move(staged.preview_metadata);
        s->last_time_sec = staged.last_time_sec;
        s->last_total_meters = staged.last_total_meters;
        s->last_total_grams = staged.last_total_grams;
        s->last_total_cost = staged.last_total_cost;
        s->last_initial_layer_time_sec = staged.last_initial_layer_time_sec;
        s->last_filament_mm3 = staged.last_filament_mm3;
        s->last_support_mm3 = staged.last_support_mm3;
        s->last_wipe_tower_mm3 = staged.last_wipe_tower_mm3;
        s->last_layers = staged.last_layers;
        s->role_names = std::move(staged.role_names);
        s->role_meters = std::move(staged.role_meters);
        s->role_grams = std::move(staged.role_grams);
        s->sliced_plate.reset();
        s->has_slice_stats = true;
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("load_gcode: ") + ex.what());
        return -3;
    }
}

const char *orca_session_layer_actions_json(orca_session_t *s)
{
    static thread_local std::string result;
    if (!s || !s->has_model) return nullptr;
    try {
        nlohmann::json entries = nlohmann::json::array();
        const auto &events = s->model.plates_custom_gcodes;
        const auto it = events.find(s->model.curr_plate_index);
        if (it != events.end()) {
            for (const auto &code : it->second.gcodes)
                entries.push_back({{"z", code.print_z}, {"kind", int(code.type)}, {"filament", code.extruder},
                                   {"text", code.extra}});
        }
        result = entries.dump();
        return result.c_str();
    } catch (...) {
        s->set_error("Unable to read custom layer actions");
        return nullptr;
    }
}

int orca_session_set_layer_action(orca_session_t *s, double z, orca_layer_action_t action, int filament, const char *text)
{
    if (!s || !s->has_model) return -1;
    s->clear_error();
    const auto reject = [&](const char *why) { s->set_error(why); return -1; };
    if (!std::isfinite(z) || z <= 0.) return reject("Choose a printed layer");
    try {
        ensure_default_config(s);
        const auto &config = s->config;
        if (action != ORCA_LAYER_DELETE && config.has("print_sequence") && config.opt_serialize("print_sequence") == "by object")
            return reject("Choose By layer as the print sequence to insert a layer action");

        auto info = s->model.get_curr_plate_custom_gcodes();
        auto &items = info.gcodes;
        // The viewport stores Float, whereas desktop 3MF heights use double.
        const auto match = [z](const CustomGCode::Item &code) { return std::abs(code.print_z - z) < 0.0001; };
        const auto old = std::find_if(items.begin(), items.end(), match);
        if (action == ORCA_LAYER_DELETE) {
            if (old == items.end()) return reject("No action at this layer");
            items.erase(old);
        } else {
            CustomGCode::Item item{z, CustomGCode::Unknown, 1, "", ""};
            switch (action) {
            case ORCA_LAYER_PAUSE:
            case ORCA_LAYER_TEMPLATE: {
                const bool pause = action == ORCA_LAYER_PAUSE;
                const char *key = pause ? "machine_pause_gcode" : "template_custom_gcode";
                if (!config.has(key) || config.opt_string(key).find_first_not_of(" \r\n\t") == std::string::npos)
                    return reject(pause ? "Configure pause G-code in the printer preset first" :
                                          "Configure template custom G-code in the printer preset first");
                item.type = pause ? CustomGCode::PausePrint : CustomGCode::Template;
                break;
            }
            case ORCA_LAYER_FILAMENT: {
                const auto *colors = config.option<ConfigOptionStrings>("filament_colour");
                const auto *mixed = config.option<ConfigOptionBools>("filament_is_mixed");
                if (!colors || colors->size() < 2 || filament < 1 || size_t(filament) > colors->size() ||
                    (mixed && mixed->size() >= size_t(filament) && mixed->values[size_t(filament - 1)]))
                    return reject("Choose an available physical filament");
                item.type = CustomGCode::ToolChange;
                item.extruder = filament;
                item.color = colors->values[size_t(filament - 1)];
                break;
            }
            case ORCA_LAYER_CUSTOM:
                if (!text || std::strlen(text) > 65536 || std::strspn(text, " \t\r\n") == std::strlen(text))
                    return reject("Enter custom G-code up to 64 KiB");
                item.type = CustomGCode::Custom;
                item.extra = text;
                if (std::any_of(item.extra.begin(), item.extra.end(), [](unsigned char c) {
                    return c < 32 && c != '\r' && c != '\n' && c != '\t';
                })) return reject("Remove control characters from custom G-code");
                break;
            default:
                return reject("Unknown layer action");
            }
            if (old != items.end()) *old = std::move(item);
            else items.push_back(std::move(item));
        }
        std::stable_sort(items.begin(), items.end());
        info.mode = CustomGCode::Undef;
        CustomGCode::check_mode_for_custom_gcode_per_print_z(info);
        auto &events = s->model.plates_custom_gcodes;
        if (items.empty()) events.erase(s->model.curr_plate_index);
        else events.insert_or_assign(s->model.curr_plate_index, std::move(info));
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -2;
    } catch (...) {
        return reject("Could not edit the layer action");
    }
}

const char *orca_session_preview_metadata_json(orca_session_t *s)
{
    return s && s->has_slice_stats ? s->preview_metadata.c_str() : nullptr;
}

void orca_session_cancel_slice(orca_session_t *s)
{
    if (!s)
        return;
    std::lock_guard<std::mutex> lock(s->active_print_mutex);
    if (s->active_print) {
        s->cancel_requested = true;
        s->active_print->cancel();
    }
}

int orca_session_export_preview(orca_session_t *s, orca_preview_segment_t **segments,
                                size_t *count, size_t *total_count)
{
    if (!s || !segments || !count || !total_count)
        return -1;
    *segments = nullptr;
    *count = 0;
    *total_count = 0;
    if (!s->has_slice_stats)
        return -2;
    if (s->preview_segments.empty())
        return s->preview_total_segments > 0 ? -4 : 0; // Explicitly transferred, not an empty job.
    const size_t bytes = s->preview_segments.size() * sizeof(orca_preview_segment_t);
    auto *copy = static_cast<orca_preview_segment_t *>(std::malloc(bytes));
    if (!copy)
        return -3;
    std::memcpy(copy, s->preview_segments.data(), bytes);
    *segments = copy;
    *count = s->preview_segments.size();
    *total_count = s->preview_total_segments;
    return 0;
}

orca_preview_buffer_t *orca_session_take_preview(orca_session_t *s,
    const orca_preview_segment_t **data, size_t *count, size_t *total_count)
{
    if (data) *data = nullptr;
    if (count) *count = 0;
    if (total_count) *total_count = 0;
    if (!s || !data || !count || !total_count || !s->has_slice_stats || s->preview_segments.empty())
        return nullptr;
    try {
        // Allocate the small owner before touching the session. Moving its
        // vector avoids both a full export copy and a retained native cache.
        auto buffer = std::make_unique<orca_preview_buffer>();
        buffer->segments.swap(s->preview_segments);
        *data = buffer->segments.data();
        *count = buffer->segments.size();
        *total_count = s->preview_total_segments;
        return buffer.release();
    } catch (...) { return nullptr; }
}

void orca_preview_buffer_destroy(orca_preview_buffer_t *buffer)
{
    delete buffer;
}

const char *orca_preview_role_name(int role)
{
    if (role < 0 || role >= int(erCount))
        return "Unknown";
    thread_local std::string label;
    label = ExtrusionEntity::role_to_string(static_cast<ExtrusionRole>(role));
    return label.c_str();
}

int orca_session_model_bounds(
    orca_session_t *s,
    float *min_x, float *min_y, float *min_z,
    float *max_x, float *max_y, float *max_z)
{
    if (!s || !s->has_model)
        return -1;
    try {
        BoundingBoxf3 bb = s->model.bounding_box_exact();
        if (min_x) *min_x = float(bb.min.x());
        if (min_y) *min_y = float(bb.min.y());
        if (min_z) *min_z = float(bb.min.z());
        if (max_x) *max_x = float(bb.max.x());
        if (max_y) *max_y = float(bb.max.y());
        if (max_z) *max_z = float(bb.max.z());
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("bounds: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("bounds: unknown error");
        return -2;
    }
}

// Write the final world-space buffers directly. Building Model::mesh() first
// makes several full-size temporary meshes for the same part and its copies.
static int export_render_buffers(orca_session_t *s, int object_index, float **out_positions,
                                 size_t *out_vertex_count, uint32_t **out_indices, size_t *out_index_count)
{
    const bool all = object_index < 0;
    const size_t first = all ? 0 : size_t(object_index);
    const size_t last = all ? s->model.objects.size() : first + 1;
    const auto for_each_part = [&](const auto &visit) {
        for (size_t i = first; i < last; ++i) {
            const auto *object = s->model.objects[i];
            if (!object) continue;
            for (const auto *instance : object->instances) {
                if (!instance) continue;
                for (const auto *volume : object->volumes)
                    if (volume && volume->is_model_part())
                        visit(*volume, *instance);
            }
        }
    };
    size_t vertices = 0, indices = 0;
    for_each_part([&](const ModelVolume &part, const ModelInstance &) {
        const auto &mesh = part.mesh().its;
        if (mesh.vertices.size() > std::numeric_limits<uint32_t>::max() - vertices ||
            mesh.indices.size() > (std::numeric_limits<size_t>::max() / sizeof(uint32_t) - indices) / 3)
            throw std::length_error("mesh exceeds viewport index capacity");
        vertices += mesh.vertices.size();
        indices += mesh.indices.size() * 3;
    });
    if (!vertices || !indices) {
        s->set_error("Mesh empty");
        return all ? -3 : -4;
    }
    if (vertices > std::numeric_limits<size_t>::max() / (3 * sizeof(float)))
        throw std::length_error("mesh exceeds viewport vertex capacity");
    std::unique_ptr<float[], decltype(&std::free)> pos(
        static_cast<float *>(std::malloc(vertices * 3 * sizeof(float))), &std::free);
    std::unique_ptr<uint32_t[], decltype(&std::free)> idx(
        static_cast<uint32_t *>(std::malloc(indices * sizeof(uint32_t))), &std::free);
    if (!pos || !idx) {
        s->set_error("out of memory");
        return all ? -4 : -5;
    }
    size_t base = 0, cursor = 0;
    for_each_part([&](const ModelVolume &part, const ModelInstance &instance) {
        const auto &mesh = part.mesh().its;
        const Transform3d local = part.get_matrix(), world = instance.get_matrix();
        size_t offset = base * 3;
        for (const auto &vertex : mesh.vertices) {
            // Preserve the float rounding between the two its_transform calls
            // made by ModelObject::raw_mesh() and ModelInstance::transform_mesh().
            const Vec3f placed = (local * vertex.cast<double>()).cast<float>();
            const Vec3f point = (world * placed.cast<double>()).cast<float>();
            pos[offset++] = point.x();
            pos[offset++] = point.y();
            pos[offset++] = point.z();
        }
        for (const auto &face : mesh.indices) {
            for (int k = 0; k < 3; ++k) {
                if (size_t(face[k]) >= mesh.vertices.size())
                    throw std::out_of_range("invalid model triangle");
                idx[cursor++] = uint32_t(base + size_t(face[k]));
            }
        }
        base += mesh.vertices.size();
    });
    *out_positions = pos.release();
    *out_vertex_count = vertices;
    *out_indices = idx.release();
    *out_index_count = indices;
    return 0;
}

int orca_session_export_mesh(
    orca_session_t *s,
    float **out_positions,
    size_t *out_vertex_count,
    uint32_t **out_indices,
    size_t *out_index_count)
{
    if (!s || !out_positions || !out_vertex_count || !out_indices || !out_index_count)
        return -1;
    *out_positions = nullptr;
    *out_indices = nullptr;
    *out_vertex_count = 0;
    *out_index_count = 0;
    if (!s->has_model) {
        s->set_error("No model loaded");
        return -2;
    }
    try {
        return export_render_buffers(s, -1, out_positions, out_vertex_count, out_indices, out_index_count);
    } catch (const std::exception &ex) {
        s->set_error(std::string("export_mesh: ") + ex.what());
        return -5;
    } catch (...) {
        s->set_error("export_mesh: unknown error");
        return -5;
    }
}

void orca_free(void *p)
{
    std::free(p);
}

int orca_session_object_count(orca_session_t *s)
{
    if (!s || !s->has_model)
        return 0;
    return int(s->model.objects.size());
}

const char *orca_session_object_name(orca_session_t *s, int index)
{
    if (!s || !s->has_model || index < 0 || index >= int(s->model.objects.size()))
        return nullptr;
    ModelObject *obj = s->model.objects[size_t(index)];
    if (!obj)
        return nullptr;
    // lifetime: session-owned string field
    return obj->name.c_str();
}

int orca_session_get_option(
    orca_session_t *s, const char *key, char *buf, size_t buf_len)
{
    if (!s || !key || !buf || buf_len == 0)
        return -1;
    buf[0] = '\0';
    try {
        ensure_default_config(s);
        const ConfigOption *opt = s->config.option(key);
        if (!opt) {
            s->set_error(std::string("unknown option: ") + key);
            return -2;
        }
        std::string val = opt->serialize();
        if (val.size() >= buf_len) {
            s->set_error("buffer too small");
            return -3;
        }
        std::memcpy(buf, val.c_str(), val.size() + 1);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("get_option: ") + ex.what());
        return -4;
    } catch (...) {
        s->set_error("get_option: unknown error");
        return -4;
    }
}

static void refresh_option_keys_cache(orca_session_t *s)
{
    ensure_default_config(s);
    s->option_keys_cache = s->config.keys();
    std::sort(s->option_keys_cache.begin(), s->option_keys_cache.end());
}

static int map_option_type(ConfigOptionType t)
{
    // UI kinds: 0=bool 1=int 2=float 3=percent 4=string 5=enum 6=other
    switch (t) {
    case coBool:
    case coBools:
        return 0;
    case coInt:
    case coInts:
        return 1;
    case coFloat:
    case coFloats:
    case coPoint:
    case coPoints:
    case coPoint3:
        return 2;
    case coPercent:
    case coPercents:
    case coFloatOrPercent:
    case coFloatsOrPercents:
        return 3;
    case coString:
    case coStrings:
        return 4;
    case coEnum:
    case coEnums:
        return 5;
    default:
        return 6;
    }
}

static const ConfigOptionDef *lookup_option_def(const char *key)
{
    if (!key || !*key)
        return nullptr;
    return print_config_def.get(std::string(key));
}

static void load_enum_lists(orca_session_t *s, const char *key)
{
    if (!s || !key)
        return;
    if (s->enum_lookup_key == key && !s->enum_values_cache.empty())
        return;
    s->enum_lookup_key = key;
    s->enum_values_cache.clear();
    s->enum_labels_cache.clear();
    const ConfigOptionDef *def = lookup_option_def(key);
    if (!def)
        return;
    // Prefer explicit enum_values (serialize keys). Labels optional.
    if (!def->enum_values.empty()) {
        s->enum_values_cache = def->enum_values;
        if (def->enum_labels.size() == def->enum_values.size())
            s->enum_labels_cache = def->enum_labels;
        else
            s->enum_labels_cache = def->enum_values;
        return;
    }
    // Fallback: enum_keys_map (value string → int)
    if (def->enum_keys_map) {
        std::vector<std::pair<int, std::string>> ordered;
        ordered.reserve(def->enum_keys_map->size());
        for (const auto &kv : *def->enum_keys_map)
            ordered.emplace_back(kv.second, kv.first);
        std::sort(ordered.begin(), ordered.end());
        for (const auto &p : ordered) {
            s->enum_values_cache.push_back(p.second);
            s->enum_labels_cache.push_back(p.second);
        }
    }
}

int orca_session_option_count(orca_session_t *s)
{
    if (!s)
        return 0;
    try {
        refresh_option_keys_cache(s);
        return (int)s->option_keys_cache.size();
    } catch (...) {
        return 0;
    }
}

const char *orca_session_option_key(orca_session_t *s, int index)
{
    if (!s || index < 0)
        return nullptr;
    if (s->option_keys_cache.empty()) {
        try {
            refresh_option_keys_cache(s);
        } catch (...) {
            return nullptr;
        }
    }
    if (index >= (int)s->option_keys_cache.size())
        return nullptr;
    return s->option_keys_cache[(size_t)index].c_str();
}

static void copy_str_buf(char *buf, size_t len, const std::string &src)
{
    if (!buf || len == 0)
        return;
    if (src.size() >= len) {
        std::memcpy(buf, src.c_str(), len - 1);
        buf[len - 1] = '\0';
    } else {
        std::memcpy(buf, src.c_str(), src.size() + 1);
    }
}

int orca_session_option_info(
    orca_session_t *s,
    const char *key,
    int *type_out,
    char *label_buf, size_t label_len,
    char *category_buf, size_t category_len,
    char *sidetext_buf, size_t sidetext_len)
{
    if (!s || !key)
        return -1;
    try {
        ensure_default_config(s);
        const ConfigOptionDef *def = lookup_option_def(key);
        int type = 6;
        std::string label = key;
        std::string category;
        std::string sidetext;
        if (def) {
            type = map_option_type(def->type);
            if (!def->label.empty())
                label = def->label;
            else if (!def->full_label.empty())
                label = def->full_label;
            category = def->category;
            sidetext = def->sidetext;
            // Open enum-style float/int combos still expose enum_values
            if (type != 5 && !def->enum_values.empty())
                type = 5;
        } else {
            // Infer from live option if def missing
            if (const ConfigOption *opt = s->config.option(key))
                type = map_option_type(opt->type());
        }
        if (type_out)
            *type_out = type;
        copy_str_buf(label_buf, label_len, label);
        copy_str_buf(category_buf, category_len, category);
        copy_str_buf(sidetext_buf, sidetext_len, sidetext);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("option_info: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("option_info: unknown error");
        return -2;
    }
}

const char *orca_option_tooltip(const char *key)
{
    const ConfigOptionDef *def = lookup_option_def(key);
    return def && !def->tooltip.empty() ? def->tooltip.c_str() : nullptr;
}

int orca_session_post_process_count(orca_session_t *s)
{
    if (!s) return 0;
    const auto *scripts = s->config.option<ConfigOptionStrings>("post_process");
    return scripts ? static_cast<int>(scripts->values.size()) : 0;
}

const char *orca_session_post_process_script(orca_session_t *s, int index)
{
    if (!s || index < 0) return nullptr;
    const auto *scripts = s->config.option<ConfigOptionStrings>("post_process");
    return scripts && static_cast<size_t>(index) < scripts->values.size() ? scripts->values[index].c_str() : nullptr;
}

int orca_session_option_presentation(const char *key, int *scope_out)
{
    if (scope_out) *scope_out = -1;
    if (!key) return -1;
    const ConfigOptionDef *def = lookup_option_def(key);
    if (!def || def->readonly || (def->label.empty() && def->full_label.empty())) return -1;
    // Use desktop preset ownership, rather than guessing scope from key prefixes.
    const std::vector<std::string> *scopes[] = {
        &Preset::print_options(), &Preset::filament_options(), &Preset::printer_options()
    };
    for (int scope = 0; scope < 3; ++scope) {
        if (std::find(scopes[scope]->begin(), scopes[scope]->end(), key) != scopes[scope]->end()) {
            if (scope_out) *scope_out = scope;
            return static_cast<int>(def->mode);
        }
    }
    return -1;
}

int orca_session_option_enum_count(orca_session_t *s, const char *key)
{
    if (!s || !key)
        return 0;
    try {
        load_enum_lists(s, key);
        return (int)s->enum_values_cache.size();
    } catch (...) {
        return 0;
    }
}

const char *orca_session_option_enum_value(orca_session_t *s, const char *key, int index)
{
    if (!s || !key || index < 0)
        return nullptr;
    try {
        load_enum_lists(s, key);
        if (index >= (int)s->enum_values_cache.size())
            return nullptr;
        return s->enum_values_cache[(size_t)index].c_str();
    } catch (...) {
        return nullptr;
    }
}

const char *orca_session_option_enum_label(orca_session_t *s, const char *key, int index)
{
    if (!s || !key || index < 0)
        return nullptr;
    try {
        load_enum_lists(s, key);
        if (index >= (int)s->enum_labels_cache.size()) {
            // Fall back to value string
            if (index < (int)s->enum_values_cache.size())
                return s->enum_values_cache[(size_t)index].c_str();
            return nullptr;
        }
        return s->enum_labels_cache[(size_t)index].c_str();
    } catch (...) {
        return nullptr;
    }
}

int orca_session_center_on_bed(orca_session_t *s)
{
    if (!s || !s->has_model)
        return -1;
    try {
        ensure_default_config(s);
        // printable_area is a Points polygon; compute center from config if present
        BoundingBoxf3 bb = s->model.bounding_box_exact();
        Vec3d center = bb.center();
        double bed_cx = 110.0, bed_cy = 110.0;
        if (const ConfigOptionPoints *pa = s->config.option<ConfigOptionPoints>("printable_area")) {
            if (!pa->values.empty()) {
                BoundingBoxf bedbb;
                for (const Vec2d &p : pa->values)
                    bedbb.merge(Vec2d(p.x(), p.y()));
                bed_cx = (bedbb.min.x() + bedbb.max.x()) * 0.5;
                bed_cy = (bedbb.min.y() + bedbb.max.y()) * 0.5;
            }
        }
        Vec3d shift(bed_cx - center.x(), bed_cy - center.y(), 0.0);
        s->sliced_plate.reset();
        for (ModelObject *obj : s->model.objects) {
            if (!obj) continue;
            for (ModelInstance *inst : obj->instances) {
                if (!inst) continue;
                inst->set_offset(inst->get_offset() + shift);
            }
            obj->invalidate_bounding_box();
            obj->ensure_on_bed();
        }
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("center_on_bed: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("center_on_bed: unknown error");
        return -2;
    }
}

static void for_each_object(orca_session_t *s, int index, const std::function<void(ModelObject *)> &fn)
{
    if (index < 0) {
        s->sliced_plate.reset();
        for (ModelObject *obj : s->model.objects)
            if (obj) fn(obj);
    } else if (index < int(s->model.objects.size())) {
        if (ModelObject *obj = s->model.objects[size_t(index)]) {
            s->sliced_plate.reset();
            fn(obj);
        }
    }
}

int orca_session_translate_object(
    orca_session_t *s, int index, float dx, float dy, float dz)
{
    if (!s || !s->has_model)
        return -1;
    try {
        const Vec3d delta(dx, dy, dz);
        int touched = 0;
        for_each_object(s, index, [&](ModelObject *obj) {
            if (obj->instances.empty()) {
                // Ensure at least one instance so offset can stick
                obj->add_instance();
            }
            for (ModelInstance *inst : obj->instances) {
                if (!inst) continue;
                inst->set_offset(inst->get_offset() + delta);
                ++touched;
            }
            obj->invalidate_bounding_box();
            // Do NOT ensure_on_bed here — it can shift XY in surprising ways after a free move
        });
        if (touched == 0) {
            s->set_error("translate: no instances updated");
            return -3;
        }
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("translate: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("translate: unknown error");
        return -2;
    }
}

int orca_session_rotate_object_z(orca_session_t *s, int index, float degrees)
{
    return orca_session_rotate_object_axis(s, index, 2, degrees);
}

int orca_session_rotate_object_axis(
    orca_session_t *s, int index, int axis, float degrees)
{
    if (!s || !s->has_model || axis < 0 || axis > 2)
        return -1;
    try {
        const double rad = double(degrees) * M_PI / 180.0;
        const Axis ax = axis == 0 ? X : (axis == 1 ? Y : Z);
        for_each_object(s, index, [&](ModelObject *obj) {
            for (ModelInstance *inst : obj->instances) {
                if (!inst) continue;
                // Instance origins need not coincide with the visible mesh
                // center (notably for 3MF). Keep the object under the finger.
                const Vec3d center = obj->instance_bounding_box(*inst).center();
                inst->set_rotation(ax, inst->get_rotation(ax) + rad);
                obj->invalidate_bounding_box();
                const Vec3d rotated_center = obj->instance_bounding_box(*inst).center();
                inst->set_offset(inst->get_offset() + center - rotated_center);
            }
            obj->invalidate_bounding_box();
            obj->ensure_on_bed();
        });
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("rotate_axis: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("rotate_axis: unknown error");
        return -2;
    }
}

int orca_session_mirror_object(orca_session_t *s, int index, int axis)
{
    if (!s || !s->has_model || axis < 0 || axis > 2)
        return -1;
    try {
        const Axis ax = axis == 0 ? X : (axis == 1 ? Y : Z);
        for_each_object(s, index, [&](ModelObject *obj) {
            for (ModelInstance *inst : obj->instances) {
                if (!inst) continue;
                // Flip mirror sign on axis
                Vec3d m = inst->get_mirror();
                m[ax] = -m[ax];
                inst->set_mirror(m);
            }
            obj->invalidate_bounding_box();
            obj->ensure_on_bed();
        });
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("mirror: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("mirror: unknown error");
        return -2;
    }
}

int orca_session_scale_object(orca_session_t *s, int index, float factor)
{
    return orca_session_scale_object_axes(s, index, factor, factor, factor);
}

int orca_session_scale_object_axes(orca_session_t *s, int index, float x, float y, float z)
{
    if (!s || !s->has_model || !std::isfinite(x) || !std::isfinite(y) || !std::isfinite(z) ||
        x <= 0.f || y <= 0.f || z <= 0.f || index < -1 || index >= int(s->model.objects.size()))
        return -1;
    try {
        const Vec3d group_center = s->model.bounding_box_exact().center();
        for_each_object(s, index, [&](ModelObject *obj) {
            for (ModelInstance *inst : obj->instances) {
                if (!inst) continue;
                const Vec3d center = obj->instance_bounding_box(*inst).center();
                inst->set_scaling_factor(inst->get_scaling_factor().cwiseProduct(Vec3d(x, y, z)));
                obj->invalidate_bounding_box();
                const Vec3d scaled_center = obj->instance_bounding_box(*inst).center();
                const Vec3d desired_center = index < 0 ? group_center +
                    (center - group_center).cwiseProduct(Vec3d(x, y, z)) : center;
                inst->set_offset(inst->get_offset() + desired_center - scaled_center);
            }
            obj->invalidate_bounding_box();
            obj->ensure_on_bed();
        });
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("scale: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("scale: unknown error");
        return -2;
    }
}

int orca_session_scale_to_fit(orca_session_t *s, int index, float margin_mm)
{
    if (!s || !s->has_model)
        return -1;
    try {
        ensure_default_config(s);
        float bed_w = 220.f, bed_d = 220.f, bed_h = 250.f;
        orca_session_bed_size(s, &bed_w, &bed_d, &bed_h);
        const double margin = std::max(0.0, double(margin_mm));
        const double usable_w = std::max(1.0, double(bed_w) - 2.0 * margin);
        const double usable_d = std::max(1.0, double(bed_d) - 2.0 * margin);
        const double usable_h = std::max(1.0, double(bed_h) - margin);

        for_each_object(s, index, [&](ModelObject *obj) {
            if (obj->instances.empty())
                return;
            BoundingBoxf3 bb = obj->instance_bounding_box(0);
            const double sx = bb.size().x();
            const double sy = bb.size().y();
            const double sz = bb.size().z();
            if (sx < 1e-6 || sy < 1e-6 || sz < 1e-6)
                return;
            double f = std::min({usable_w / sx, usable_d / sy, usable_h / sz, 1e6});
            if (f >= 0.999 && f <= 1.001)
                return; // already fits; still allow slight shrink only
            if (f > 1.0)
                f = 1.0; // only shrink to fit (do not auto-enlarge)
            for (ModelInstance *inst : obj->instances) {
                if (!inst) continue;
                Vec3d sc = inst->get_scaling_factor();
                inst->set_scaling_factor(sc * f);
            }
            obj->invalidate_bounding_box();
            obj->ensure_on_bed();
        });
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("scale_to_fit: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("scale_to_fit: unknown error");
        return -2;
    }
}

int orca_session_orient_object(orca_session_t *s, int index)
{
    if (!s || !s->has_model)
        return -1;
    try {
        for_each_object(s, index, [&](ModelObject *obj) {
            // Official auto-orient (Slic3r::orientation)
            for (ModelInstance *inst : obj->instances) {
                if (inst)
                    orientation::orient(inst);
            }
            try {
                orientation::orient(obj);
            } catch (...) {
            }
            obj->invalidate_bounding_box();
            obj->ensure_on_bed();
        });
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("orient: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("orient: unknown error");
        return -2;
    }
}

int orca_session_visit_lay_faces(orca_session_t *s, int object_index, int mesh_triangle,
    orca_lay_face_visitor visit, void *context)
{
    if (!s || !s->has_model || !visit || mesh_triangle < 0 || object_index < 0 ||
        size_t(object_index) >= s->model.objects.size()) return -1;
    try {
        const ModelObject *object = s->model.objects[size_t(object_index)];
        if (!object) return -1;
        // Match export_render_buffers: each copy emits all model-part triangles in order.
        size_t per_copy = 0;
        for (const auto *part : object->volumes)
            if (part && part->is_model_part()) per_copy += part->mesh().its.indices.size();
        if (per_copy == 0) return -1;
        size_t ordinal = size_t(mesh_triangle) / per_copy;
        for (size_t i = 0; i < object->instances.size(); ++i) {
            const auto *instance = object->instances[i];
            if (!instance) continue;
            if (ordinal != 0) { --ordinal; continue; }
            const Transform3d matrix = instance->get_matrix_no_offset();
            auto planes = lay_on_face_planes(*object, matrix);
            const size_t count = std::min<size_t>(254, planes.size());
            // Ten rounding passes emit 20 vertices per corner. Reserve three corners for
            // each smaller target before spending the rest on larger faces, up to 32k vertices.
            size_t corner_budget = 1600;
            for (size_t j = 0; j < count; ++j) {
                auto &plane = planes[j];
                auto &outline = plane.outline;
                if (outline.size() < 3) continue;
                const size_t limit = corner_budget - 3 * (count - j - 1);
                if (outline.size() > limit) {
                    Pointf3s sampled;
                    sampled.reserve(limit);
                    for (size_t k = 0; k < limit; ++k)
                        sampled.emplace_back(outline[k * outline.size() / limit]);
                    outline = std::move(sampled);
                }
                corner_budget -= outline.size();
                prepare_lay_face_polygon(outline);
                const Transform3d to_world = instance->get_transformation().get_offset_matrix() * plane.to_plane_frame.inverse();
                const Vec3f normal = plane.normal.cast<float>();
                std::vector<float> points;
                points.reserve(3 * outline.size());
                for (const Vec3d &vertex : outline) {
                    const Vec3f world = (to_world * vertex).cast<float>();
                    points.insert(points.end(), world.data(), world.data() + 3);
                }
                visit(context, normal.data(), points.data(), outline.size());
            }
            return int(i);
        }
    } catch (const std::exception &e) { s->set_error(e.what()); }
      catch (...) { s->set_error("Could not read candidate faces"); }
    return -1;
}

static int lay_on_picked_face(orca_session_t *s, int object_index, int copy, float x, float y, float z)
{
    if (!s) return -1;
    s->clear_error();
    if (!s->has_model || object_index < 0 || size_t(object_index) >= s->model.objects.size() ||
        !std::isfinite(x) || !std::isfinite(y) || !std::isfinite(z)) {
        s->set_error("Select a valid object face"); return -2;
    }
    try {
        // Stage the same native operation as desktop. Failed hull/pick/rotation
        // work must not invalidate a usable slice or partly transform a model.
        Model staged = s->model;
        ModelObject *object = staged.objects[size_t(object_index)];
        if (!object) { s->set_error("The selected object is unavailable"); return -2; }
        const Vec3d pick(x, y, z);
        for (size_t i = 0; i < object->instances.size(); ++i) {
            if (copy >= 0 && size_t(copy) != i) continue;
            const ModelInstance *instance = object->instances[i];
            if (!instance) continue;
            const Transform3d matrix = instance->get_matrix_no_offset();
            const auto planes = lay_on_face_planes(*object, matrix);
            int plane;
            if (copy >= 0) {
                // Desktop rotates by the selected hull normal. Matching the emitted normal
                // distinguishes the two sides of parts thinner than the point-pick tolerance.
                const auto face = std::find_if(planes.begin(), planes.end(), [&](const LayOnFacePlane &candidate) {
                    return (candidate.normal - pick).squaredNorm() < 1e-12;
                });
                if (face == planes.end()) break;
                plane = int(face - planes.begin());
            } else {
                const Vec3d local = instance->get_matrix().inverse() * pick;
                plane = find_plane_at_point(planes, matrix, local, 0.01);
                if (plane < 0) continue;
            }
            lay_on_face(*object, i, planes[size_t(plane)].normal);
            s->model = std::move(staged);
            invalidate_object_slice(s);
            s->has_explode_baseline = false; s->explode_baseline_offsets.clear();
            s->explode_factor_current = 0; s->explode_saved = false; s->explode_origin_offsets.clear();
            return 0;
        }
        s->set_error("Tap a flat outer face large enough to rest on the bed");
        return -3;
    } catch (const std::exception &ex) {
        s->set_error(std::string("lay_on_face: ") + ex.what()); return -4;
    } catch (...) { s->set_error("lay_on_face: unknown error"); return -4; }
}

int orca_session_lay_on_face(orca_session_t *s, int object_index, float x, float y, float z)
{
    return lay_on_picked_face(s, object_index, -1, x, y, z);
}

int orca_session_lay_on_copy_face(orca_session_t *s, int object_index, int copy, float nx, float ny, float nz)
{
    return copy < 0 ? -1 : lay_on_picked_face(s, object_index, copy, nx, ny, nz);
}

int orca_session_extruder_count(orca_session_t *s)
{
    if (!s)
        return 1;
    try {
        ensure_default_config(s);
        if (const ConfigOptionFloats *nd = s->config.option<ConfigOptionFloats>("nozzle_diameter")) {
            if (!nd->values.empty())
                return int(nd->values.size());
        }
        if (s->preset_bundle) {
            int n = s->preset_bundle->get_printer_extruder_count();
            if (n > 0)
                return n;
        }
        return 1;
    } catch (...) {
        return 1;
    }
}

const char *orca_session_filament_slot_name(orca_session_t *s, int slot)
{
    static thread_local std::string empty;
    empty.clear();
    if (!s || !s->preset_bundle || slot < 0)
        return empty.c_str();
    try {
        if (slot == 0 && s->detached_preset[1])
            return empty.c_str();
        if (slot == 0 && s->active_filament_from_user) {
            empty = s->selected_filament_cache;
            return empty.c_str();
        }
        const auto &fps = s->preset_bundle->filament_presets;
        if (size_t(slot) >= fps.size())
            return empty.c_str();
        if (s->allows_catalog_name(s->preset_bundle->filaments, fps[size_t(slot)]))
            empty = fps[size_t(slot)];
        return empty.c_str();
    } catch (...) {
        return empty.c_str();
    }
}

static int append_project_filament(orca_session_t *s, const std::string &color, bool mixed, size_t source_slot = 0)
{
    if (!s || !s->preset_bundle) return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        const auto old = s->config;
        const size_t count = old.option<ConfigOptionStrings>("filament_colour")->values.size();
        if (count >= (mixed ? size_t(EnforcerBlockerType::ExtruderMax) : MAXIMUM_EXTRUDER_NUMBER)) {
            s->set_error("The native desktop filament slot limit has been reached");
            return -2;
        }
        auto &bundle = *s->preset_bundle;
        bundle.project_config.apply_only(old, bundle.project_config.keys(), true);
        if (!mixed && bundle.num_mixed_filaments() != 0) {
            s->set_error("Add physical filaments before creating mixed filaments");
            return -2;
        }
        bundle.set_num_filaments(unsigned(count + 1), color);
        if (mixed) bundle.filament_presets.back() = bundle.filament_presets.at(source_slot);
        auto updated = bundle.full_config(true);
        updated.apply_only(old, Preset::print_options(), true);
        // Preserve edited values in existing slots; the new slot receives the
        // selected native preset defaults, as on desktop.
        for (const auto &key : Preset::filament_options()) {
            const auto *source = old.option(key);
            auto *target = updated.option(key);
            if (!source || !target) continue;
            const auto *from = dynamic_cast<const ConfigOptionVectorBase *>(source);
            auto *to = dynamic_cast<ConfigOptionVectorBase *>(target);
            if (from && to && from->size() > 0) {
                for (size_t slot = 0; slot < std::min(count, to->size()); ++slot)
                    to->set_at(from, slot, std::min(slot, from->size() - 1));
            } else if (!from) updated.set_key_value(key, source->clone());
        }
        // Project slot colors, mixing metadata and resized purge data take
        // precedence over older process/material snapshots.
        updated.apply_only(bundle.project_config, bundle.project_config.keys(), true);
        s->config = std::move(updated);
        s->has_config = true;
        s->sliced_plate.reset();
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("add_project_filament: ") + ex.what());
        return -3;
    }
}

int orca_max_project_filaments(void) { return int(MAXIMUM_EXTRUDER_NUMBER); }
int orca_max_paint_filaments(void) { return int(EnforcerBlockerType::ExtruderMax); }

int orca_session_add_project_filament(orca_session_t *s)
{
    return append_project_filament(s, "#FFFFFF", false);
}

struct MixedGradientEdit {
    bool enabled;
    const char *range;
    const char *curve;
    bool per_part;
};

static void write_mixed_gradient(DynamicPrintConfig &config, size_t index, const MixedGradientEdit &edit)
{
    config.option<ConfigOptionBools>("filament_mixed_gradient")->values.at(index) = edit.enabled;
    config.option<ConfigOptionStrings>("filament_mixed_gradient_range")->values.at(index) = edit.range;
    config.option<ConfigOptionStrings>("filament_mixed_gradient_curve")->values.at(index) = edit.curve;
    config.option<ConfigOptionBools>("filament_mixed_gradient_per_part")->values.at(index) = edit.enabled && edit.per_part;
}

void orca_mixed_gradient_limits(double *minimum, double *maximum)
{
    if (minimum) *minimum = kGradientMinRatio;
    if (maximum) *maximum = kGradientMaxRatio;
}

const char *orca_gradient_curve_json(const char *encoded)
{
    static thread_local std::string result;
    if (!encoded) return nullptr;
    try {
        const auto curve = parse_gradient_curve(encoded);
        if (curve.empty()) return nullptr;
        nlohmann::json points = nlohmann::json::array(), samples = nlohmann::json::array();
        for (const auto &point : curve.points)
            points.push_back({{"x", point.x}, {"y", point.y},
                {"incoming", std::isfinite(point.m_in) ? nlohmann::json(point.m_in) : nlohmann::json(nullptr)},
                {"outgoing", std::isfinite(point.m_out) ? nlohmann::json(point.m_out) : nlohmann::json(nullptr)}});
        for (int i = 0; i <= 128; ++i) samples.push_back(sample_gradient_curve(curve, double(i) / 128));
        result = nlohmann::json({{"points", points}, {"samples", samples}}).dump();
        return result.c_str();
    } catch (const std::exception &) { return nullptr; }
}

const char *orca_gradient_curve_encode(const orca_gradient_anchor_t *anchors, size_t count)
{
    static thread_local std::string result;
    if (!anchors || count < 2) return nullptr;
    try {
        GradientCurve curve;
        for (size_t i = 0; i < count; ++i) {
            const auto &point = anchors[i];
            if (!std::isfinite(point.x) || !std::isfinite(point.y) || point.x < 0 || point.x > 1 ||
                point.y < kGradientMinRatio || point.y > kGradientMaxRatio ||
                std::isinf(point.m_in) || std::isinf(point.m_out) || (i > 0 && point.x <= anchors[i - 1].x))
                return nullptr;
            // Native serialization rounds to four decimal places. Reject points
            // that would collapse onto a neighbour on the next project load.
            if (i > 0 && std::round(point.x * 10000) <= std::round(anchors[i - 1].x * 10000)) return nullptr;
            curve.points.push_back({point.x, point.y, point.m_in, point.m_out});
        }
        result = serialize_gradient_curve(curve);
        return result.c_str();
    } catch (const std::exception &) { return nullptr; }
}

double orca_gradient_curve_sample(const char *encoded, double position)
{
    if (!encoded || !std::isfinite(position)) return std::numeric_limits<double>::quiet_NaN();
    try {
        const auto curve = parse_gradient_curve(encoded);
        return curve.empty() ? std::numeric_limits<double>::quiet_NaN() : sample_gradient_curve(curve, position);
    } catch (const std::exception &) { return std::numeric_limits<double>::quiet_NaN(); }
}

static int add_mixed_filament(orca_session_t *s, const int *components, const int *ratios,
                             size_t count, int gradient, int reverse, int per_part,
                             const MixedGradientEdit *gradient_edit)
{
    if (!s || !s->preset_bundle || !components || !ratios) return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        if ((count != 2 && count != 3) || (gradient && count != 2))
            throw std::runtime_error("Choose two or three physical filaments; gradients require two");
        const auto &colors = s->config.option<ConfigOptionStrings>("filament_colour")->values;
        const auto *flags = s->config.option<ConfigOptionBools>("filament_is_mixed");
        const auto *types = s->config.option<ConfigOptionStrings>("filament_type");
        std::vector<unsigned int> ids;
        std::vector<int> weights;
        std::vector<std::string> hex;
        std::set<int> seen;
        int sum = 0;
        for (size_t i = 0; i < count; ++i) {
            const int slot = components[i] - 1;
            if (slot < 0 || size_t(slot) >= colors.size() || !seen.insert(slot).second ||
                (flags && size_t(slot) < flags->values.size() && flags->values[slot]))
                throw std::runtime_error("Mixed filaments need distinct physical components");
            if (ratios[i] <= 0 || ratios[i] >= 100) throw std::runtime_error("Each ratio must be between 1 and 99 percent");
            if (types && !types->values.empty() && types->get_at(slot) != types->get_at(components[0] - 1))
                throw std::runtime_error("Mixed filaments must use the same material type");
            ids.push_back(unsigned(components[i])); weights.push_back(ratios[i]);
            hex.push_back(colors[slot]); sum += ratios[i];
        }
        if (sum != 100) throw std::runtime_error("Mixed filament ratios must total 100 percent");
        if (gradient_edit) {
            // Validate supplied gradient data before append_project_filament
            // changes the slot count. Component references were checked above.
            std::vector<unsigned char> mixed_flags(count + 1, 0), gradient_flags(count + 1, 0);
            std::vector<std::string> comp_fields(count + 1), ratio_fields(count + 1), ranges(count + 1), curves(count + 1);
            mixed_flags.back() = 1; gradient_flags.back() = gradient_edit->enabled;
            comp_fields.back() = count == 2 ? "1,2" : "1,2,3";
            ratio_fields.back() = format_mixed_ratios(weights);
            ranges.back() = gradient_edit->range; curves.back() = gradient_edit->curve;
            const auto errors = validate_mixed_filament_params(mixed_flags, comp_fields, ratio_fields, gradient_flags, ranges, curves);
            if (!errors.empty()) throw std::runtime_error(errors.begin()->second);
        }
        const size_t index = colors.size();
        const std::string blended = blend_color_multi(hex, weights);
        const int result = append_project_filament(s, blended, true, ids.front() - 1);
        if (result != 0) return result;
        // Same project fields and serialization used by desktop's MixedFilamentDialog.
        auto &project = s->preset_bundle->project_config;
        project.option<ConfigOptionBools>("filament_is_mixed")->values[index] = true;
        project.option<ConfigOptionStrings>("filament_mixed_components")->values[index] = format_mixed_components(ids);
        project.option<ConfigOptionStrings>("filament_mixed_sublayer_ratios")->values[index] = format_mixed_ratios(weights);
        const MixedGradientEdit legacy{gradient != 0, gradient ? (reverse ? "0.1000,0.9000" : "0.9000,0.1000") : "", "", gradient && per_part};
        write_mixed_gradient(project, index, gradient_edit ? *gradient_edit : legacy);
        s->config.apply_only(project, project.keys(), true);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("mixed filament: ") + ex.what());
        return -3;
    }
}

int orca_session_add_mixed_filament(orca_session_t *s, const int *components, const int *ratios,
                                    size_t count, int gradient, int reverse, int per_part)
{
    return add_mixed_filament(s, components, ratios, count, gradient, reverse, per_part, nullptr);
}

int orca_session_add_mixed_gradient(orca_session_t *s, const int *components, const int *ratios,
                                   size_t count, int enabled, const char *range, const char *curve, int per_part)
{
    if (!range || !curve) return -1;
    const MixedGradientEdit edit{enabled != 0, range, curve, per_part != 0};
    return add_mixed_filament(s, components, ratios, count, enabled, 0, per_part, &edit);
}

static void validate_mobile_mixes(const DynamicPrintConfig &config)
{
    for (const char *key : {"filament_is_mixed", "filament_mixed_components", "filament_mixed_sublayer_ratios",
                           "filament_mixed_gradient", "filament_mixed_gradient_range", "filament_mixed_gradient_curve",
                           "filament_mixed_gradient_per_part", "filament_colour"})
        if (!config.has(key)) throw std::runtime_error("Missing mixed filament metadata");
    const auto errors = validate_mixed_filament_params(
        config.option<ConfigOptionBools>("filament_is_mixed")->values,
        config.option<ConfigOptionStrings>("filament_mixed_components")->values,
        config.option<ConfigOptionStrings>("filament_mixed_sublayer_ratios")->values,
        config.option<ConfigOptionBools>("filament_mixed_gradient")->values,
        config.option<ConfigOptionStrings>("filament_mixed_gradient_range")->values,
        config.option<ConfigOptionStrings>("filament_mixed_gradient_curve")->values);
    if (!errors.empty()) throw std::runtime_error(errors.begin()->second);
}

const char *orca_session_mixed_filament_json(orca_session_t *s, int slot)
{
    static thread_local std::string result;
    if (!s) return nullptr;
    s->clear_error();
    try {
        ensure_default_config(s);
        validate_mobile_mixes(s->config);
        const auto &flags = s->config.option<ConfigOptionBools>("filament_is_mixed")->values;
        if (slot < 0 || size_t(slot) >= flags.size() || !flags[size_t(slot)])
            throw std::runtime_error("Choose an existing mixed filament");
        const auto &config = s->config;
        const auto components = parse_mixed_components(config.option<ConfigOptionStrings>("filament_mixed_components")->values.at(size_t(slot)));
        nlohmann::json info = {
            {"components", components},
            {"ratios", parse_mixed_ratios(config.option<ConfigOptionStrings>("filament_mixed_sublayer_ratios")->values.at(size_t(slot)), components.size())},
            {"gradient", config.option<ConfigOptionBools>("filament_mixed_gradient")->values.at(size_t(slot)) != 0},
            {"range", config.option<ConfigOptionStrings>("filament_mixed_gradient_range")->values.at(size_t(slot))},
            {"curve", config.option<ConfigOptionStrings>("filament_mixed_gradient_curve")->values.at(size_t(slot))},
            {"perPart", config.option<ConfigOptionBools>("filament_mixed_gradient_per_part")->values.at(size_t(slot)) != 0}
        };
        result = info.dump();
        return result.c_str();
    } catch (const std::exception &ex) {
        s->set_error(std::string("mixed filament: ") + ex.what());
        return nullptr;
    }
}

const char *orca_session_filament_gradient_swatches_json(orca_session_t *s)
{
    static thread_local std::string result;
    if (!s)
        return nullptr;
    try {
        ensure_default_config(s);
        const auto &cfg = s->config;
        const auto *colors = cfg.option<ConfigOptionStrings>("filament_colour");
        const auto *flags = cfg.option<ConfigOptionBools>("filament_is_mixed");
        const auto *gradients = cfg.option<ConfigOptionBools>("filament_mixed_gradient");
        const auto *components = cfg.option<ConfigOptionStrings>("filament_mixed_components");
        const auto *range = cfg.option<ConfigOptionStrings>("filament_mixed_gradient_range");
        const auto *curve = cfg.option<ConfigOptionStrings>("filament_mixed_gradient_curve");
        std::vector<std::vector<std::string>> ramps(colors ? colors->size() : 0);
        if (colors && flags && gradients && components) {
            const size_t count = std::min({ramps.size(), flags->size(), gradients->size(), components->size()});
            for (size_t slot = 0; slot < count; ++slot) {
                if (!flags->values[slot] || !gradients->values[slot])
                    continue;
                const auto ids = parse_mixed_components(components->values[slot]);
                if (ids.size() != 2 || ids.front() == ids.back())
                    continue;
                std::vector<std::string> rgb;
                for (const unsigned id : ids) {
                    ColorRGBA color;
                    if (id == 0 || id > colors->size() || id > flags->size() || flags->values[id - 1] ||
                        !decode_color(colors->values[id - 1], color))
                        break;
                    rgb.push_back(encode_color(to_rgb(color)));
                }
                if (rgb.size() != 2)
                    continue;
                const auto shape = resolve_mixed_gradient_curve(
                    curve && slot < curve->size() ? curve->values[slot] : std::string{},
                    range && slot < range->size() ? range->values[slot] : std::string{});
                ramps[slot] = sample_mixed_gradient_colors(rgb[0], rgb[1], shape, 64);
            }
        }
        result = nlohmann::json(ramps).dump();
        return result.c_str();
    } catch (...) {
        return nullptr;
    }
}

const char *orca_mixed_filament_swatch_json(const char *colors, const int *weights, size_t count,
                                           const char *range, const char *curve)
{
    static thread_local std::string result;
    if (!colors || !weights || count < 2 || count > 3 || (range && count != 2))
        return nullptr;
    try {
        std::istringstream encoded(colors);
        std::vector<std::string> rgb;
        for (std::string value; std::getline(encoded, value, ';');) {
            ColorRGBA color;
            if (rgb.size() == count || !decode_color(value, color))
                return nullptr;
            rgb.push_back(encode_color(to_rgb(color)));
        }
        if (rgb.size() != count || std::any_of(weights, weights + count, [](int weight) { return weight <= 0 || weight > 1000000; }))
            return nullptr;
        const std::vector<std::string> swatch = range
            ? sample_mixed_gradient_colors(rgb[0], rgb[1], resolve_mixed_gradient_curve(curve ? curve : "", range), 64)
            : std::vector<std::string>{blend_color_multi(rgb, std::vector<int>(weights, weights + count))};
        result = nlohmann::json(swatch).dump();
        return result.c_str();
    } catch (...) {
        return nullptr;
    }
}

static int assign_project_filament_material(orca_session_t *s, int slot, const char *name,
                                           const DynamicPrintConfig *project_override, bool allow_mixed);

static int edit_mixed_filament(orca_session_t *s, int slot, const int *components, size_t component_count,
                              const int *ratios, size_t count, int gradient_mode, int per_part,
                              const MixedGradientEdit *gradient_edit = nullptr)
{
    if (!s || !s->preset_bundle || (count != 0 && !ratios)) return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        const auto &old = s->config;
        validate_mobile_mixes(old);
        const auto *flags = old.option<ConfigOptionBools>("filament_is_mixed");
        if (!flags || slot < 0 || size_t(slot) >= flags->size() || !flags->values[size_t(slot)])
            throw std::runtime_error("Choose an existing mixed filament");
        const size_t index = size_t(slot);
        const auto previous_ids = parse_mixed_components(old.option<ConfigOptionStrings>("filament_mixed_components")->values.at(index));
        auto ids = previous_ids;
        if (components) {
            if (component_count != 2 && component_count != 3)
                throw std::runtime_error("Choose two or three physical components");
            ids.clear();
            for (size_t i = 0; i < component_count; ++i) {
                if (components[i] < 1) throw std::runtime_error("Choose physical component filaments");
                ids.push_back(unsigned(components[i]));
            }
        }
        if (ids.size() != previous_ids.size() && count == 0)
            throw std::runtime_error("Choose proportions for every component");
        if ((ids.size() != 2 && ids.size() != 3) || (count != 0 && count != ids.size()) ||
            gradient_mode < -1 || gradient_mode > 2 || ((gradient_mode > 0 || (gradient_edit && gradient_edit->enabled)) && ids.size() != 2))
            throw std::runtime_error("Unsupported mixed filament components or gradient mode");
        DynamicPrintConfig updated = old;
        std::vector<std::string> colors;
        std::set<unsigned> seen;
        for (unsigned id : ids) {
            if (id < 1 || id > flags->size() || flags->values[id - 1] || !seen.insert(id).second)
                throw std::runtime_error("Mixed filaments need distinct physical components");
            const auto *types = old.option<ConfigOptionStrings>("filament_type");
            if (types && !types->empty() && types->get_at(id - 1) != types->get_at(ids.front() - 1))
                throw std::runtime_error("Mixed filaments must use the same material type");
            colors.push_back(old.option<ConfigOptionStrings>("filament_colour")->values.at(id - 1));
        }
        updated.option<ConfigOptionStrings>("filament_mixed_components")->values.at(index) = format_mixed_components(ids);
        if (count != 0) {
            std::vector<int> weights;
            int sum = 0;
            for (size_t i = 0; i < count; ++i) {
                if (ratios[i] < 1 || ratios[i] > 99)
                    throw std::runtime_error("Choose positive percentages for all components");
                weights.push_back(ratios[i]); sum += ratios[i];
            }
            if (sum != 100) throw std::runtime_error("Mixed filament ratios must total 100 percent");
            updated.option<ConfigOptionStrings>("filament_mixed_sublayer_ratios")->values.at(index) = format_mixed_ratios(weights);
        }
        if (gradient_edit) { write_mixed_gradient(updated, index, *gradient_edit); }
        else if (gradient_mode >= 0) {
            const MixedGradientEdit legacy{gradient_mode != 0,
                gradient_mode == 0 ? "" : gradient_mode == 2 ? "0.1000,0.9000" : "0.9000,0.1000", "", gradient_mode > 0 && per_part};
            write_mixed_gradient(updated, index, legacy);
        }
        validate_mobile_mixes(updated);
        if (count != 0 || ids != previous_ids) {
            std::vector<int> weights;
            for (double ratio : parse_mixed_ratios(updated.option<ConfigOptionStrings>("filament_mixed_sublayer_ratios")->values.at(index), ids.size()))
                weights.push_back(int(std::lround(ratio * 1000000)));
            updated.option<ConfigOptionStrings>("filament_colour")->values.at(index) = blend_color_multi(colors, weights);
            if (auto *multi = updated.option<ConfigOptionStrings>("filament_multi_colour"); multi && index < multi->size())
                multi->values[index] = updated.option<ConfigOptionStrings>("filament_colour")->values[index];
        }
        if (ids.front() != previous_ids.front()) {
            // Reuse native variant composition, changing only the virtual slot.
            // Never reassign the physical source and discard its unsaved edits.
            const std::string name = orca_session_filament_slot_name(s, int(ids.front() - 1));
            if (name.empty()) throw std::runtime_error("The component has no material profile");
            return assign_project_filament_material(s, slot, name.c_str(), &updated, true);
        }
        // Commit only after validation; slot IDs, facet painting and other
        // material/printer/process settings stay in the original configuration.
        DynamicPrintConfig project = s->preset_bundle->project_config;
        project.apply_only(updated, project.keys(), true);
        s->preset_bundle->project_config = std::move(project);
        s->config = std::move(updated);
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("mixed filament: ") + ex.what());
        return -3;
    }
}

int orca_session_update_mixed_filament(orca_session_t *s, int slot, const int *ratios,
                                      size_t count, int gradient_mode, int per_part)
{
    return edit_mixed_filament(s, slot, nullptr, 0, ratios, count, gradient_mode, per_part);
}

int orca_session_replace_mixed_components(orca_session_t *s, int slot, const int *components,
                                        size_t component_count, const int *ratios, size_t ratio_count,
                                        int gradient_mode, int per_part)
{
    if (!components) return -1;
    return edit_mixed_filament(s, slot, components, component_count, ratios, ratio_count, gradient_mode, per_part);
}

int orca_session_edit_mixed_gradient(orca_session_t *s, int slot, const int *components, size_t component_count,
                                    const int *ratios, size_t ratio_count, int enabled,
                                    const char *range, const char *curve, int per_part)
{
    if (!range || !curve || (!components && component_count != 0)) return -1;
    const MixedGradientEdit edit{enabled != 0, range, curve, per_part != 0};
    return edit_mixed_filament(s, slot, components, component_count, ratios, ratio_count, -1, per_part, &edit);
}

static void normalize_first_filament(DynamicPrintConfig &config, const DynamicPrintConfig &source)
{
    // Older mobile saves could contain vectors for the whole project. A
    // material profile represents its first filament, with that filament's
    // nozzle variants; never treat the other slots as additional variants.
    const auto *diameters = source.option<ConfigOptionFloats>("filament_diameter");
    const size_t slots = diameters ? std::max(size_t(1), diameters->size()) : 1;
    const auto *variants = source.option<ConfigOptionStrings>("filament_extruder_variant");
    const auto *self = source.option<ConfigOptionInts>("filament_self_index");
    std::vector<size_t> first_variants;
    if (self && variants && self->size() == variants->size()) {
        for (size_t i = 0; i < self->size(); ++i) if (self->values[i] == 1) first_variants.push_back(i);
    } else {
        if (variants && variants->size() % slots != 0)
            throw std::runtime_error("Legacy filament profile has ambiguous nozzle variants");
        const size_t count = variants ? std::max(size_t(1), variants->size() / slots) : 1;
        for (size_t i = 0; i < count; ++i) first_variants.push_back(i);
    }
    if (first_variants.empty()) throw std::runtime_error("Filament profile has no first-filament nozzle variant");
    for (const auto &key : Preset::filament_options()) {
        if (key == "compatible_printers" || key == "compatible_prints") continue;
        auto *values = dynamic_cast<ConfigOptionVectorBase *>(config.option(key));
        if (!values || values->empty()) continue;
        const bool variant = key == "filament_extruder_variant" || filament_options_with_variant.count(key);
        if (filament_dev_options.count(key) && slots == 1) continue;
        if (filament_dev_options.count(key) && values->size() != slots)
            throw std::runtime_error("Legacy filament device settings cannot be assigned to one slot");
        std::unique_ptr<ConfigOption> original(values->clone());
        const size_t count = variant ? first_variants.size() : 1;
        values->resize(count);
        for (size_t i = 0; i < count; ++i) {
            const auto *from = static_cast<const ConfigOptionVectorBase *>(original.get());
            values->set_at(from, i, variant && from->size() != slots ? std::min(first_variants[i], from->size() - 1) : 0);
        }
    }
}

static Preset slot_filament_preset(orca_session_t *s, const std::string &name)
{
    auto &collection = s->preset_bundle->filaments;
    if (!s->allows_catalog_name(collection, name))
        throw std::runtime_error("Filament preset is unavailable in this account.");
    if (std::find(s->user_filament_names.begin(), s->user_filament_names.end(), name) == s->user_filament_names.end()) {
        const Preset *preset = collection.find_preset(name, false);
        if (!preset) throw std::runtime_error("Filament preset not found: " + name);
        return *preset;
    }
    const fs::path path = s->user_filament_dir() / (name + ".json");
    DynamicPrintConfig loaded;
    std::map<std::string, std::string> values;
    std::string reason;
    ConfigSubstitutionContext substitutions(ForwardCompatibilitySubstitutionRule::Enable);
    if (loaded.load_from_json(path.string(), substitutions, true, values, reason) != 0)
        throw std::runtime_error(reason.empty() ? "Cannot read filament preset" : reason);
    Preset preset(Preset::TYPE_FILAMENT, name, false);
    preset.config = collection.default_preset().config;
    preset.config.apply_only(loaded, Preset::filament_options(), true);
    normalize_first_filament(preset.config, loaded);
    preset.config.option<ConfigOptionStrings>("filament_settings_id", true)->values = {name};
    preset.file = path.string();
    preset.loaded = true;
    return preset;
}

static int assign_project_filament_material(orca_session_t *s, int slot, const char *filament_name,
                                           const DynamicPrintConfig *project_override, bool allow_mixed)
{
    if (!s || !s->preset_bundle || !filament_name) return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        const DynamicPrintConfig old = project_override ? *project_override : s->config;
        const auto *colors = old.option<ConfigOptionStrings>("filament_colour");
        const auto *mixed = old.option<ConfigOptionBools>("filament_is_mixed");
        if (!colors || slot < 0 || size_t(slot) >= colors->values.size() ||
            (!allow_mixed && mixed && size_t(slot) < mixed->size() && mixed->values[size_t(slot)]))
            throw std::runtime_error("Choose an existing physical filament slot");
        auto &bundle = *s->preset_bundle;
        const size_t count = colors->size();
        std::vector<Preset> materials;
        for (size_t i = 0; i < count; ++i) {
            const std::string name = i == 0 && s->active_filament_from_user ? s->selected_filament_cache :
                i < bundle.filament_presets.size() ? bundle.filament_presets[i] : bundle.filaments.get_selected_preset_name();
            materials.emplace_back(slot_filament_preset(s, name));
        }
        const std::vector<Preset> previous = materials;
        materials[size_t(slot)] = slot_filament_preset(s, filament_name);
        std::set<size_t> changed{size_t(slot)};
        const auto *components = old.option<ConfigOptionStrings>("filament_mixed_components");
        for (size_t i = 0; mixed && components && i < count && i < mixed->size() && i < components->size(); ++i) {
            if (!mixed->values[i]) continue;
            const auto ids = parse_mixed_components(components->values[i]);
            std::string type;
            for (unsigned id : ids) {
                if (id == 0 || id > count) throw std::runtime_error("Mixed filament has an invalid component");
                const auto *material_type = materials[id - 1].config.option<ConfigOptionStrings>("filament_type");
                const std::string current = material_type && !material_type->empty() ? material_type->values.front() : "";
                if (!type.empty() && current != type) throw std::runtime_error("Mixed filament components must use the same material type");
                type = current;
            }
            if (!ids.empty() && ids.front() == unsigned(slot + 1)) {
                materials[i] = materials[size_t(slot)];
                changed.insert(i);
            }
        }
        Preset printer = bundle.printers.get_edited_preset(), process = bundle.prints.get_edited_preset();
        DynamicPrintConfig project = bundle.project_config;
        project.apply_only(old, project.keys(), true);
        // Compose only a few selected presets, not a copy of the full catalog.
        // Retain native variant IDs/strings; slicing resolves them for the printer.
        DynamicPrintConfig updated = PresetBundle::construct_full_config(printer, process, project, materials, false, std::nullopt);
        const auto &ids = updated.option<ConfigOptionInts>("filament_self_index")->values;
        const auto &variants = updated.option<ConfigOptionStrings>("filament_extruder_variant")->values;
        std::vector<int> per_slot;
        for (size_t i = 0; i < count; ++i) per_slot.push_back(int(i + 1));
        const auto *old_ids = old.option<ConfigOptionInts>("filament_self_index");
        const auto *old_variants = old.option<ConfigOptionStrings>("filament_extruder_variant");
        const auto old_map = old_ids && old_variants && old_ids->size() == old_variants->size() &&
            !old_ids->empty() && *std::max_element(old_ids->values.begin(), old_ids->values.end()) == int(count) ?
            map_variant_indices(variants, ids, old_variants->values, old_ids->values) :
            map_variant_indices(variants, ids, {}, per_slot);
        const auto slot_map = map_variant_indices(variants, ids, {}, per_slot);
        for (const auto &key : Preset::filament_options()) {
            if (key == "filament_extruder_variant" || key == "filament_settings_id") continue;
            const auto *from = dynamic_cast<const ConfigOptionVectorBase *>(old.option(key));
            auto *to = dynamic_cast<ConfigOptionVectorBase *>(updated.option(key));
            if (!from || !to) {
                if (slot != 0 && old.option(key)) updated.set_key_value(key, old.option(key)->clone());
                continue;
            }
            if (from->empty() && !filament_dev_options.count(key)) continue;
            if (filament_dev_options.count(key)) {
                // Device options have variable-length chunks per filament.
                std::vector<size_t> lengths;
                size_t total = 0;
                for (size_t i = 0; i < count; ++i) {
                    const auto &cfg = previous[i].config;
                    const auto *part = dynamic_cast<const ConfigOptionVectorBase *>(cfg.option(key));
                    size_t length = 0;
                    if (from->size() == 1 || from->size() == count) length = 1;
                    else if (!from->empty() && part) length = part->size();
                    lengths.push_back(length);
                    total += lengths.back();
                }
                if (total != from->size() && from->size() != 1)
                    throw std::runtime_error("Cannot map existing filament device settings: " + key);
                to->clear();
                size_t offset = 0, target = 0;
                for (size_t i = 0; i < count; ++i) {
                    const auto *part = dynamic_cast<const ConfigOptionVectorBase *>(materials[i].config.option(key));
                    const size_t length = changed.count(i) ? (part ? part->size() : 0) : lengths[i];
                    for (size_t j = 0; j < length; ++j)
                        to->set_at(changed.count(i) ? part : from, target++, changed.count(i) ? j : std::min(offset + j, from->size() - 1));
                    offset += lengths[i];
                }
            } else if (filament_options_with_variant.count(key) && to->size() == ids.size()) {
                const auto &mapping = from->size() == count || from->size() == 1 ? slot_map : old_map;
                for (size_t i = 0; i < ids.size(); ++i)
                    if (ids[i] > 0 && !changed.count(size_t(ids[i] - 1)) && mapping[i] >= 0)
                        to->set_at(from, i, std::min(size_t(mapping[i]), from->size() - 1));
            } else if (to->size() == count) {
                for (size_t i = 0; i < count; ++i)
                    if (!changed.count(i)) to->set_at(from, i, std::min(i, from->size() - 1));
            }
        }
        updated.apply_only(old, Preset::print_options(), true);
        updated.apply_only(old, Preset::printer_options(), true);
        updated.apply_only(project, project.keys(), true);
        // Register legacy personal profiles with the native collection so later
        // full_config calls can resolve these slot names too.
        for (const auto &material : materials)
            if (std::find(s->user_filament_names.begin(), s->user_filament_names.end(), material.name) != s->user_filament_names.end())
                bundle.filaments.load_preset(material.file, material.name, material.config, false);
        bundle.project_config = std::move(project);
        bundle.set_num_filaments(unsigned(count), colors->values.back());
        for (size_t i = 0; i < count; ++i) bundle.set_filament_preset(i, materials[i].name);
        if (slot == 0) {
            bundle.filaments.select_preset_by_name(filament_name, true);
            s->detached_preset[1] = false;
            s->selected_filament_cache = filament_name;
            s->active_filament_from_user = std::find(s->user_filament_names.begin(), s->user_filament_names.end(), filament_name) != s->user_filament_names.end();
        }
        s->config = std::move(updated);
        s->has_config = true;
        invalidate_object_slice(s);
        s->preview_metadata.clear();
        s->role_names.clear();
        s->role_meters.clear();
        s->role_grams.clear();
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("set_filament_slot: ") + ex.what());
        return -3;
    }
}

int orca_session_set_filament_slot(orca_session_t *s, int slot, const char *filament_name)
{
    return assign_project_filament_material(s, slot, filament_name, nullptr, false);
}

int orca_session_arrange(orca_session_t *s)
{
    if (!s || !s->has_model)
        return -1;
    try {
        ensure_default_config(s);
        s->sliced_plate.reset();
        s->model.add_default_instances();

        // Official libnest2d path (same family as desktop arrange_objects)
        Points bedpts = get_bed_shape(s->config);
        if (bedpts.size() < 3) {
            // Fallback 220² bed if printable_area missing
            bedpts = {
                Point(scaled(0.), scaled(0.)),
                Point(scaled(220.), scaled(0.)),
                Point(scaled(220.), scaled(220.)),
                Point(scaled(0.), scaled(220.))
            };
        }
        BoundingBox bedbb = get_extents(bedpts);
        arrangement::ArrangeParams params;
        // min_obj_distance is scaled; 6mm gap between objects is reasonable mobile default
        params.min_obj_distance = scaled(6.);
        params.accuracy = 0.65f;
        params.parallel = true;

        // Soft virtual-bed callback: do not throw if some items need a second plate
        auto vfn = [](arrangement::ArrangePolygon &ap) {
            if (ap.bed_idx == arrangement::UNARRANGED)
                ap.bed_idx = 0;
        };
        bool ok = arrange_objects(s->model, bedbb, params, vfn);
        if (!ok)
            s->set_error("arrange: some objects may not fit a single plate");
        for (ModelObject *obj : s->model.objects) {
            if (!obj) continue;
            obj->invalidate_bounding_box();
            obj->ensure_on_bed();
        }
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("arrange: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("arrange: unknown error");
        return -2;
    }
}

static arrangement::ArrangePolygons plate_arrange_obstacles(const DynamicPrintConfig &config)
{
    arrangement::ArrangePolygons fixed;
    for (const BedExcludeRegion &region : get_bed_excluded_regions(config)) {
        if (region.polygon.size() < 3 || region.polygon.area() == 0 ||
            (region.has_z_range && region.z_max <= region.z_min + EPSILON))
            continue;
        arrangement::ArrangePolygon blocker;
        blocker.poly.contour = bed_exclusion_arrange_polygon(region.polygon);
        blocker.bed_idx = 0;
        blocker.is_virt_object = true;
        blocker.is_bed_exclusion = region.is_collision_volume();
        blocker.z_min = region.z_min;
        blocker.z_max = region.z_max;
        blocker.has_z_range = region.has_z_range;
        fixed.push_back(std::move(blocker));
    }
    return fixed;
}

static arrangement::ArrangeParams plate_arrange_params(const DynamicPrintConfig &config, float spacing_mm,
                                                        bool allow_rotation, bool align_to_y)
{
    PrintConfig print;
    print.apply(config, true);
    arrangement::ArrangeParams params;
    params.min_obj_distance = scaled(double(spacing_mm));
    params.allow_rotations = allow_rotation;
    params.align_to_y_axis = !allow_rotation && align_to_y;
    params.align_center = print.best_object_pos.value;
    params.printable_height = print.printable_height.value;
    params.is_seq_print = print.print_sequence == PrintSequence::ByObject;
    params.nozzle_height = print.nozzle_height.value;
    params.clearance_radius = print.extruder_clearance_radius.value;
    params.clearance_height_to_rod = print.extruder_clearance_height_to_rod.value;
    params.clearance_height_to_lid = print.extruder_clearance_height_to_lid.value;
    params.clearance_dist_to_rod = print.extruder_clearance_dist_to_rod.value;
    if (params.is_seq_print)
        params.bed_shrink_x = params.bed_shrink_y = BED_SHRINK_SEQ_PRINT;
    if (print.belt_printer.value) {
        const BeltRotationAxis axis = print.belt_slice_rotation.value;
        const double angle = print.belt_slice_rotation_angle.value;
        const bool tilted = (axis == BeltRotationAxis::X || axis == BeltRotationAxis::Y) && std::abs(angle) > EPSILON;
        params.is_belt = true;
        params.belt_axis = axis == BeltRotationAxis::Y ? 0 : 1;
        params.belt_reversed = tilted && ((axis == BeltRotationAxis::Y) != (angle < 0.));
        params.belt_tilt_slope = tilted ? float(1. / std::tan(Geometry::deg2rad(std::clamp(std::abs(angle), 5., 90.)))) : 0.f;
    }
    return params;
}

static int arrange_plate_model(orca_session_t *s, Model &model, float spacing_mm, bool allow_rotation, bool align_to_y)
{
    if (!s)
        return -1;
    s->clear_error();
    if (!s->has_model || !std::isfinite(spacing_mm) || spacing_mm < 0 || spacing_mm > 100) {
        s->set_error(_u8L("Arrange needs a model and spacing between 0 and 100 mm."));
        return -1;
    }
    try {
        ensure_default_config(s);
        const DynamicPrintConfig &config = s->config;
        if (get_bed_shape(config).size() < 3) {
            s->set_error(_u8L("Arrange needs a valid printable area."));
            return -1;
        }
        arrangement::ArrangePolygons items;
        for (ModelObject *object : model.objects) {
            const ConfigOption *purge_prism = object->config.option("belt_purge_tower_object");
            if (purge_prism && purge_prism->getBool())
                continue;
            for (ModelInstance *instance : object->instances) {
                if (!instance->printable)
                    continue;
                auto item = get_instance_arrange_poly(instance, config);
                if (item.poly.contour.size() < 3 || item.poly.contour.area() == 0) {
                    s->set_error(_u8L("A printable object has no valid footprint."));
                    return -1;
                }
                item.itemid = int(items.size());
                items.push_back(std::move(item));
            }
        }
        if (items.empty()) {
            s->set_error(_u8L("There are no printable objects to arrange."));
            return -1;
        }
        auto fixed = plate_arrange_obstacles(config);
        auto params = plate_arrange_params(config, spacing_mm, allow_rotation, align_to_y);

        arrangement::update_arrange_items(items, fixed, &config, params);
        arrangement::arrange(items, fixed, arrangement::get_shrink_bedpts(&config, params), params);
        if (std::any_of(items.begin(), items.end(), [](const auto &item) { return item.bed_idx != 0; })) {
            s->set_error(_u8L("Some objects cannot fit on this plate. Reduce spacing or enable auto rotation and try again."));
            return -3;
        }

        for (auto &item : items)
            item.apply();
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("arrange: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error(_u8L("Unable to arrange objects on the plate."));
        return -2;
    }
}

int orca_session_arrange_plate(orca_session_t *s, float spacing_mm, int allow_rotation, int align_to_y)
{
    if (!s) return -1;
    const int rc = arrange_plate_model(s, s->model, spacing_mm, allow_rotation != 0, align_to_y != 0);
    if (rc == 0) {
        s->has_explode_baseline = false;
        s->explode_baseline_offsets.clear();
        s->explode_factor_current = 0.f;
        s->explode_saved = false;
        s->explode_origin_offsets.clear();
        invalidate_object_slice(s);
    }
    return rc;
}

int orca_session_delete_object(orca_session_t *s, int index)
{
    if (!s || !s->has_model || index < 0 || index >= int(s->model.objects.size()))
        return -1;
    try {
        s->model.delete_object(size_t(index));
        if (s->model.objects.empty()) {
            s->model.plates_custom_gcodes.clear();
            s->model.curr_plate_index = 0;
            s->has_model = false;
        }
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("delete_object: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("delete_object: unknown error");
        return -2;
    }
}

int orca_session_clear_model(orca_session_t *s)
{
    if (!s)
        return -1;
    try {
        s->model.clear_objects();
        s->model.plates_custom_gcodes.clear();
        s->model.curr_plate_index = 0;
        s->has_model = false;
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("clear_model: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("clear_model: unknown error");
        return -2;
    }
}

// Use the same physical nozzle grouping and top-cap triangulation as the
// desktop full-volume preview. The mobile plate has no desktop origin offset.
const char *orca_session_collision_volume_preview_json(orca_session_t *s)
{
    static thread_local std::string result;
    if (!s || !s->has_config)
        return nullptr;
    try {
        std::vector<float> positions, footprint, colors;
        std::vector<uint32_t> indices;
        const DynamicPrintConfig &config = s->config;
        if (has_bed_exclude_volumes(config)) {
            const auto groups = get_bed_excluded_regions_by_extruder(config);
            const auto mode = active_bed_exclude_volume_mode(config);
            const bool shared = mode == BedExcludeVolumeMode::Shared;
            const bool colored = !shared && groups.size() > 1;
            constexpr size_t fallback_count = 6;
            const std::array<ColorRGBA, fallback_count> fallback = {{
                {.18f, .52f, .95f, .92f}, {.95f, .35f, .22f, .92f}, {.25f, .72f, .38f, .92f},
                {.72f, .34f, .88f, .92f}, {.95f, .68f, .16f, .92f}, {.18f, .76f, .78f, .92f}
            }};
            const auto *nozzle_colors = config.option<ConfigOptionStrings>("extruder_colour");
            const auto *filament_colors = config.option<ConfigOptionStrings>("filament_colour");
            const auto *map = config.option<ConfigOptionInts>("filament_map");
            const auto *map_mode = config.option<ConfigOptionEnum<FilamentMapMode>>("filament_map_mode");
            const bool is_bambu = s->preset_bundle && s->preset_bundle->is_bbl_vendor();
            const std::vector<int> configured_map = map ? map->values : std::vector<int>{};
            const auto mapping = map_mode ? map_mode->value : FilamentMapMode::fmmAutoForFlush;
            std::vector<std::string> mapped_colors(groups.size());
            if (colored && filament_colors) {
                for (size_t i = 0; i < filament_colors->size(); ++i) {
                    // iOS has no resolved desktop plate-level automatic grouping.
                    const int nozzle = bed_exclusion_extruder_for_filament(
                        i, configured_map, mapping, is_bambu, false, groups.size());
                    if (nozzle >= 0 && size_t(nozzle) < groups.size() && mapped_colors[nozzle].empty())
                        mapped_colors[nozzle] = filament_colors->values[i];
                }
            }
            for (size_t nozzle = 0; nozzle < groups.size() && (!shared || nozzle == 0); ++nozzle) {
                ColorRGBA color{.60f, .60f, .60f, .70f};
                if (colored) {
                    color = fallback[nozzle % fallback_count];
                    ColorRGBA decoded;
                    if (decode_color(mapped_colors[nozzle], decoded) ||
                        (nozzle_colors && nozzle < nozzle_colors->size() && decode_color(nozzle_colors->values[nozzle], decoded))) {
                        color = decoded;
                        color.a(.92f);
                    }
                }
                for (const auto &region : groups[nozzle]) {
                    const float low = float(region.has_z_range ? region.z_min : 0.0);
                    const float high = float(region.z_max);
                    if (!region.is_collision_volume() || !std::isfinite(low) || !std::isfinite(high) ||
                        high <= low || region.polygon.points.size() < 3)
                        continue;
                    auto polygon = region.polygon;
                    polygon.make_counter_clockwise();
                    const auto base = uint32_t(positions.size() / 3);
                    const auto count = uint32_t(polygon.points.size());
                    for (const Point &point : polygon.points) {
                        const float x = unscale<float>(point.x()), y = unscale<float>(point.y());
                        positions.insert(positions.end(), {x, y, low, x, y, high});
                    }
                    for (uint32_t i = 0; i < count; ++i) {
                        const uint32_t a = base + 2 * i, b = base + 2 * ((i + 1) % count);
                        indices.insert(indices.end(), {a, b, b + 1, a, b + 1, a + 1});
                        const size_t first = 3 * size_t(a), second = 3 * size_t(b);
                        footprint.insert(footprint.end(), {
                            positions[first], positions[first + 1], .026f,
                            positions[second], positions[second + 1], .026f});
                        colors.insert(colors.end(), {color.r(), color.g(), color.b(), color.a(),
                                                     color.r(), color.g(), color.b(), color.a()});
                    }
                    for (const Vec2f &vertex : triangulate_expolygon_2f(ExPolygon(std::move(polygon)), NORMALS_UP)) {
                        indices.push_back(uint32_t(positions.size() / 3));
                        positions.insert(positions.end(), {vertex.x(), vertex.y(), high});
                    }
                }
            }
        }
        result = nlohmann::json{
            {"positions", std::move(positions)}, {"indices", std::move(indices)},
            {"footprint", std::move(footprint)}, {"colors", std::move(colors)}
        }.dump();
        return result.c_str();
    } catch (...) {
        return nullptr;
    }
}

int orca_session_bed_size(orca_session_t *s, float *width, float *depth, float *height)
{
    if (!s)
        return -1;
    try {
        ensure_default_config(s);
        float w = 220.f, d = 220.f, h = 250.f;
        if (const ConfigOptionPoints *pa = s->config.option<ConfigOptionPoints>("printable_area")) {
            if (!pa->values.empty()) {
                BoundingBoxf bedbb;
                for (const Vec2d &p : pa->values)
                    bedbb.merge(Vec2d(p.x(), p.y()));
                w = float(bedbb.max.x() - bedbb.min.x());
                d = float(bedbb.max.y() - bedbb.min.y());
            }
        }
        if (const ConfigOptionFloat *ph = s->config.option<ConfigOptionFloat>("printable_height")) {
            h = float(ph->value);
        }
        if (width) *width = w;
        if (depth) *depth = d;
        if (height) *height = h;
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("bed_size: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("bed_size: unknown error");
        return -2;
    }
}

int orca_session_set_printable_area(
    orca_session_t *s, float width, float depth, float height)
{
    if (!s || width <= 0.f || depth <= 0.f || height <= 0.f)
        return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        // Rectangular bed polygon: SW, SE, NE, NW (same convention as CLI / Swift setBedSize)
        char area[128];
        std::snprintf(area, sizeof(area), "0x0,%.6gx0,%.6gx%.6g,0x%.6g",
                      double(width), double(width), double(depth), double(depth));
        s->sliced_plate.reset();
        s->config.set_deserialize_strict("printable_area", area);
        char hbuf[64];
        std::snprintf(hbuf, sizeof(hbuf), "%.6g", double(height));
        s->config.set_deserialize_strict("printable_height", hbuf);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("set_printable_area: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("set_printable_area: unknown error");
        return -2;
    }
}

int orca_session_model_info(
    orca_session_t *s, int *object_count, float *volume_mm3)
{
    if (!s)
        return -1;
    if (!s->has_model || s->model.objects.empty()) {
        if (object_count) *object_count = 0;
        if (volume_mm3) *volume_mm3 = 0.f;
        s->set_error("No model loaded");
        return -1;
    }
    try {
        if (object_count)
            *object_count = int(s->model.objects.size());
        if (volume_mm3) {
            // Volume scales by the absolute determinant. Count each solid
            // copy, including mirrored instances, without rematerializing it.
            double vol = 0.0;
            for (const ModelObject *obj : s->model.objects) {
                if (!obj) continue;
                double local = 0.0;
                for (const ModelVolume *part : obj->volumes) {
                    if (!part || !part->is_model_part()) continue;
                    const auto &mesh = part->mesh();
                    const double raw = mesh.stats().volume > 0 ? mesh.stats().volume : std::abs(its_volume(mesh.its));
                    local += raw * std::abs(part->get_matrix().linear().determinant());
                }
                for (const ModelInstance *instance : obj->instances)
                    if (instance) vol += local * std::abs(instance->get_matrix().linear().determinant());
            }
            *volume_mm3 = float(vol);
        }
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("model_info: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("model_info: unknown error");
        return -2;
    }
}

int orca_session_duplicate_object(orca_session_t *s, int index)
{
    if (!s || !s->has_model || index < 0 || index >= int(s->model.objects.size()))
        return -1;
    try {
        ModelObject *src = s->model.objects[size_t(index)];
        if (!src)
            return -2;
        ModelObject *dup = s->model.add_object(*src);
        if (!dup)
            return -3;
        // Nudge clone so it is visible next to original
        for (ModelInstance *inst : dup->instances) {
            if (!inst) continue;
            inst->set_offset(inst->get_offset() + Vec3d(15.0, 0.0, 0.0));
        }
        dup->invalidate_bounding_box();
        dup->ensure_on_bed();
        invalidate_object_slice(s);
        return int(s->model.objects.size()) - 1;
    } catch (const std::exception &ex) {
        s->set_error(std::string("duplicate: ") + ex.what());
        return -4;
    } catch (...) {
        s->set_error("duplicate: unknown error");
        return -4;
    }
}

int orca_session_object_volume_count(orca_session_t *s, int index)
{
    if (!s || !s->has_model || index < 0 || index >= int(s->model.objects.size()))
        return -1;
    const ModelObject *object = s->model.objects[size_t(index)];
    return object ? int(object->volumes.size()) : -1;
}

int orca_session_object_instance_count(orca_session_t *s, int index)
{
    if (!s || !s->has_model || index < 0 || index >= int(s->model.objects.size()))
        return -1;
    const ModelObject *object = s->model.objects[size_t(index)];
    return object ? int(object->instances.size()) : -1;
}

int orca_session_set_object_instances(orca_session_t *s, int index, int count)
{
    if (!s)
        return -1;
    s->clear_error();
    if (!s->has_model || index < 0 || index >= int(s->model.objects.size()) || count < 0 || count > 1000) {
        s->set_error(_u8L("Choose an object and a copy count between 0 and 1000."));
        return -2;
    }
    try {
        const ModelObject *source = s->model.objects[size_t(index)];
        if (!source || source->instances.empty()) {
            s->set_error(_u8L("The selected object has no instances to copy."));
            return -2;
        }
        if (size_t(count) == source->instances.size())
            return 0;
        // Stage the model as with split/3MF edits: allocation failure must not
        // leave a partially increased copy count or disturb processed preview.
        Model staged = s->model;
        ModelObject *object = staged.objects[size_t(index)];
        if (count == 0) {
            staged.delete_object(size_t(index));
            if (staged.objects.empty()) {
                staged.plates_custom_gcodes.clear();
                staged.curr_plate_index = 0;
            }
        } else {
            float width = 0, depth = 0, height = 0;
            const double spacing = orca_session_bed_size(s, &width, &depth, &height) == 0 &&
                std::isfinite(width) && std::isfinite(depth) && width > 0 && depth > 0 ?
                0.05 * std::max(width, depth) : 15.0;
            const ModelInstance *last = object->instances.back();
            const size_t initial_count = object->instances.size();
            for (size_t i = initial_count; i < size_t(count); ++i) {
                const double offset = spacing * double(i - initial_count + 1);
                object->add_instance(last->get_offset() + Vec3d(offset, offset, 0),
                    last->get_scaling_factor(), last->get_rotation(), last->get_mirror());
            }
            while (object->instances.size() > size_t(count))
                object->delete_last_instance();
            object->invalidate_bounding_box();
        }
        s->model = std::move(staged);
        s->has_model = !s->model.objects.empty();
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("set_object_instances: ") + ex.what());
        return -3;
    } catch (...) {
        s->set_error("set_object_instances: unknown error");
        return -3;
    }
}

static BoundingBoxf3 solid_instance_bounds(const ModelObject &object, size_t instance_index)
{
    BoundingBoxf3 bounds;
    const Transform3d instance = object.instances[instance_index]->get_matrix();
    for (const ModelVolume *volume : object.volumes) {
        if (volume && volume->is_model_part() && !volume->mesh().empty())
            bounds.merge(volume->mesh().bounding_box().transformed(instance * volume->get_matrix()));
    }
    return bounds;
}

int orca_session_object_instance_bounds(
    orca_session_t *s, int object_index, int instance_index, float *out_min_xyz, float *out_max_xyz)
{
    if (!s || !s->has_model || !out_min_xyz || !out_max_xyz || object_index < 0 ||
        size_t(object_index) >= s->model.objects.size() || instance_index < 0)
        return -1;
    const ModelObject *object = s->model.objects[size_t(object_index)];
    if (!object || size_t(instance_index) >= object->instances.size() || !object->instances[size_t(instance_index)])
        return -1;
    const BoundingBoxf3 bounds = solid_instance_bounds(*object, size_t(instance_index));
    if (!bounds.defined)
        return -2;
    const Vec3f min = bounds.min.cast<float>(), max = bounds.max.cast<float>();
    if (!min.allFinite() || !max.allFinite())
        return -2;
    std::copy_n(min.data(), 3, out_min_xyz);
    std::copy_n(max.data(), 3, out_max_xyz);
    return 0;
}

int orca_session_object_instance_center(
    orca_session_t *s, int object_index, int instance_index, float *out_center_xyz)
{
    if (!out_center_xyz)
        return -1;
    float min[3], max[3];
    const int rc = orca_session_object_instance_bounds(s, object_index, instance_index, min, max);
    if (rc != 0)
        return rc;
    for (size_t i = 0; i < 3; ++i)
        out_center_xyz[i] = float(0.5 * (double(min[i]) + double(max[i])));
    return 0;
}

int orca_session_export_object_mesh(
    orca_session_t *s,
    int index,
    float **out_positions,
    size_t *out_vertex_count,
    uint32_t **out_indices,
    size_t *out_index_count)
{
    if (!s || !out_positions || !out_vertex_count || !out_indices || !out_index_count)
        return -1;
    *out_positions = nullptr;
    *out_indices = nullptr;
    *out_vertex_count = 0;
    *out_index_count = 0;
    if (!s->has_model || index < 0 || index >= int(s->model.objects.size())) {
        s->set_error("bad object index");
        return -2;
    }
    try {
        ModelObject *obj = s->model.objects[size_t(index)];
        if (!obj) {
            s->set_error("null object");
            return -3;
        }
        return export_render_buffers(s, index, out_positions, out_vertex_count, out_indices, out_index_count);
    } catch (const std::exception &ex) {
        s->set_error(std::string("export_object_mesh: ") + ex.what());
        return -6;
    } catch (...) {
        s->set_error("export_object_mesh: unknown error");
        return -6;
    }
}

static bool is_assembly_part(const ModelVolume *volume)
{
    return volume && volume->is_model_part() && !volume->mesh().empty();
}

int orca_session_assembly_count(orca_session_t *s)
{
    if (!s) return -1;
    if (!s->has_model) return 0;
    size_t total = 0;
    for (const ModelObject *object : s->model.objects) {
        if (!object) continue;
        const size_t parts = std::count_if(object->volumes.begin(), object->volumes.end(), is_assembly_part);
        const size_t copies = std::count_if(object->instances.begin(), object->instances.end(),
                                           [](const ModelInstance *instance) { return instance != nullptr; });
        if (copies != 0 && parts > (size_t(std::numeric_limits<int>::max()) - total) / copies) return -1;
        total += parts * copies;
    }
    return int(total);
}

struct AssemblyPart {
    ModelInstance *instance;
    const ModelVolume *volume;
    int object_index;
    int part_ordinal;
    int instance_index;
};

static std::optional<AssemblyPart> find_assembly_part(const Model &model, size_t remaining)
{
    for (size_t object_idx = 0; object_idx < model.objects.size(); ++object_idx) {
        const ModelObject *object = model.objects[object_idx];
        if (!object) continue;
        const size_t parts = std::count_if(object->volumes.begin(), object->volumes.end(), is_assembly_part);
        if (parts == 0) continue;
        for (size_t instance_idx = 0; instance_idx < object->instances.size(); ++instance_idx) {
            ModelInstance *instance = object->instances[instance_idx];
            if (!instance) continue;
            if (remaining >= parts) {
                remaining -= parts;
                continue;
            }
            int part_ordinal = -1;
            for (const ModelVolume *volume : object->volumes) {
                if (!volume || !volume->is_model_part()) continue;
                ++part_ordinal;
                if (!is_assembly_part(volume)) continue;
                if (remaining == 0)
                    return AssemblyPart{instance, volume, int(object_idx), part_ordinal, int(instance_idx)};
                --remaining;
            }
        }
    }
    return std::nullopt;
}

int orca_session_export_assembly_part(orca_session_t *s, int part_index,
    float **out_positions, size_t *out_vertex_count, uint32_t **out_indices, size_t *out_index_count,
    float *out_explode_xyz, int *out_object_index, int *out_volume_index, int *out_instance_index)
{
    if (!out_positions || !out_vertex_count || !out_indices || !out_index_count) return -1;
    *out_positions = nullptr;
    *out_vertex_count = 0;
    *out_indices = nullptr;
    *out_index_count = 0;
    if (out_explode_xyz) std::fill_n(out_explode_xyz, 3, 0.f);
    if (out_object_index) *out_object_index = -1;
    if (out_volume_index) *out_volume_index = -1;
    if (out_instance_index) *out_instance_index = -1;
    if (!s || !s->has_model || part_index < 0) return -1;
    s->clear_error();

    try {
        const auto part = find_assembly_part(s->model, size_t(part_index));
        if (!part) {
            s->set_error(_u8L("Assembly part is unavailable"));
            return -2;
        }
        ModelInstance *instance = part->instance;
        const ModelVolume *volume = part->volume;
        const Transform3d &assembly = instance->get_assemble_transformation().get_matrix();
        const double assembly_det = assembly.linear().determinant();
        const bool use_assembly = instance->is_assemble_initialized() && assembly.matrix().allFinite() &&
            std::isfinite(assembly_det) && assembly_det != 0.;
        const Transform3d world = (use_assembly ? assembly : instance->get_matrix()) * volume->get_matrix();
        const double det = world.linear().determinant();
        // GLVolume::world_matrix post-translates the combined matrix.
        // The explosion vector is thus transformed by both linear matrices.
        const Vec3d assembly_offset = instance->get_offset_to_assembly();
        const Vec3f explode = (world.linear() *
            ((assembly_offset.allFinite() ? assembly_offset : Vec3d::Zero()) + volume->get_offset())).cast<float>();
        if (!world.matrix().allFinite() || !std::isfinite(det) || det == 0. || !explode.allFinite())
            throw std::runtime_error(_u8L("Invalid assembly part transform"));

        const auto &mesh = volume->mesh().its;
        const size_t vertex_count = mesh.vertices.size(), triangle_count = mesh.indices.size();
        if (vertex_count > std::numeric_limits<uint32_t>::max() ||
            vertex_count > std::numeric_limits<size_t>::max() / (3 * sizeof(float)) ||
            triangle_count > std::numeric_limits<size_t>::max() / (3 * sizeof(uint32_t)))
            throw std::length_error(_u8L("Assembly part exceeds viewport mesh capacity"));
        std::unique_ptr<float[], decltype(&std::free)> positions(
            static_cast<float *>(std::malloc(vertex_count * 3 * sizeof(float))), &std::free);
        std::unique_ptr<uint32_t[], decltype(&std::free)> indices(
            static_cast<uint32_t *>(std::malloc(triangle_count * 3 * sizeof(uint32_t))), &std::free);
        if (!positions || !indices) throw std::bad_alloc();
        for (size_t i = 0; i < vertex_count; ++i) {
            const Vec3f point = (world * mesh.vertices[i].cast<double>()).cast<float>();
            if (!point.allFinite()) throw std::runtime_error(_u8L("Invalid assembly vertex position"));
            std::copy_n(point.data(), 3, positions.get() + 3 * i);
        }
        for (size_t i = 0; i < triangle_count; ++i) {
            const auto &face = mesh.indices[i];
            if ((face.array() < 0).any() || size_t(face.maxCoeff()) >= vertex_count)
                throw std::runtime_error(_u8L("Invalid assembly triangle"));
            // Desktop reverses the OpenGL front-face convention for mirrored volumes.
            // Baked positions need the corresponding winding in SceneKit's mesh.
            indices[3 * i] = uint32_t(face[0]);
            indices[3 * i + 1] = uint32_t(face[det < 0 ? 2 : 1]);
            indices[3 * i + 2] = uint32_t(face[det < 0 ? 1 : 2]);
        }
        *out_positions = positions.release();
        *out_indices = indices.release();
        *out_vertex_count = vertex_count;
        *out_index_count = triangle_count * 3;
        if (out_explode_xyz) std::copy_n(explode.data(), 3, out_explode_xyz);
        if (out_object_index) *out_object_index = part->object_index;
        if (out_volume_index) *out_volume_index = part->part_ordinal;
        if (out_instance_index) *out_instance_index = part->instance_index;
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
    } catch (...) {
        s->set_error(_u8L("Could not export assembly part"));
    }
    return -2;
}

int orca_session_save_3mf(orca_session_t *s, const char *path)
{
    if (!s || !path)
        return -1;
    s->clear_error();
    if (!s->has_model) {
        s->set_error("No model to save");
        return -2;
    }
    try {
        ensure_default_config(s);
        // Project files and any inactive snapshots shared as plates must not
        // carry the connection settings of an imported printer profile.
        bool ok = store_3mf_filtered(path, &s->model, &s->config, false, nullptr, true,
                                     is_printer_connection_option);
        if (!ok) {
            s->set_error("store_3mf failed");
            return -3;
        }
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("save_3mf: ") + ex.what());
        return -4;
    } catch (...) {
        s->set_error("save_3mf: unknown error");
        return -4;
    }
}

} // extern "C"

namespace {
using PublishJSON = nlohmann::json;

template <typename Config> void strip_mobile_connections(Config &config)
{
    for (const auto &key : config.keys())
        if (is_printer_connection_option(key))
            config.erase(key);
}

static std::string publish_string_at(const DynamicPrintConfig &cfg, const char *key, size_t i)
{
    const auto *option = cfg.option<ConfigOptionStrings>(key);
    return option && i < option->size() ? option->values[i] : std::string();
}

// A mobile editing session holds active values (including unsaved overrides).
// Reopen the printer's variant layout and put compacted values back in the
// exact column used to print. Never replace the project's slot count.
static DynamicPrintConfig mobile_publish_config(orca_session &session, DynamicPrintConfig &baseline)
{
    const auto &cfg = session.config;
    DynamicPrintConfig output = cfg;
    strip_mobile_connections(output);
    const auto *colors = cfg.option<ConfigOptionStrings>("filament_colour");
    if (!session.presets_loaded || !session.preset_bundle || !colors ||
        session.detached_preset[1] || session.detached_preset[2] ||
        colors->size() != session.preset_bundle->filament_presets.size())
        return output;
    baseline = session.preset_bundle->full_config_secure();
    const auto *layout = baseline.option<ConfigOptionInts>("filament_self_index");
    const auto *active = cfg.option<ConfigOptionInts>("filament_self_index");
    if (!layout || layout->size() <= colors->size() || (active && active->size() == layout->size()))
        return output;
    for (const auto *key : {"filament_self_index", "filament_extruder_variant"})
        if (const auto *opt = baseline.option(key))
            output.set_key_value(key, opt->clone());
    for (const auto &key : filament_options_with_variant) {
        if (key == "filament_extruder_variant" || key == "filament_self_index") continue;
        const auto *current = dynamic_cast<const ConfigOptionVectorBase *>(cfg.option(key));
        const auto *base = dynamic_cast<const ConfigOptionVectorBase *>(baseline.option(key));
        if (!current || !base || current->size() != colors->size() || base->size() != layout->size()) continue;
        output.set_key_value(key, base->clone());
        auto *dest = dynamic_cast<ConfigOptionVectorBase *>(output.option(key));
        for (size_t slot = 0; slot < colors->size(); ++slot) {
            auto col = publish_resolved_column(output, slot).file_column;
            if (col && *col < dest->size())
                dest->set_at(current, *col, slot);
        }
    }
    return output;
}

struct MobilePublication {
    DynamicPrintConfig baseline;
    DynamicPrintConfig cfg;
    PublishJSON settings = PublishJSON::array(), materials = PublishJSON::array();

    explicit MobilePublication(orca_session &session) : cfg(mobile_publish_config(session, baseline))
    {
        auto add = [&](PublishJSON &list, const std::string &key, const std::string &section,
                       std::optional<size_t> slot, std::optional<size_t> variant) {
            const ConfigOptionDef *def = lookup_option_def(key.c_str());
            const auto *opt = cfg.option(key);
            if (!def || !opt || opt->is_nil() || def->readonly || publish_structural_keys().count(key) ||
                is_printer_connection_option(key)) return;
            const auto *vec = dynamic_cast<const ConfigOptionVectorBase *>(opt);
            const auto *original = baseline.option(key);
            const auto *base_vec = dynamic_cast<const ConfigOptionVectorBase *>(original);
            const bool by_variant = !slot && vec && (print_options_with_variant.count(key) || publishable_printer_keys().count(key));
            const size_t count = by_variant ? vec->size() : 1;
            const std::string label = !def->full_label.empty() ? def->full_label : !def->label.empty() ? def->label : key;
            const std::string group = def->category.empty() ? section : section + " · " + def->category;
            const bool indexed = by_variant || (slot && vec);
            auto values = indexed ? vec->vserialize() : std::vector<std::string>{opt->serialize()};
            auto previous = indexed && base_vec ? base_vec->vserialize() :
                original ? std::vector<std::string>{original->serialize()} : std::vector<std::string>{};
            for (size_t i = 0; i < count; ++i) {
                size_t column = i;
                if (slot && vec)
                    column = filament_options_with_variant.count(key) ? variant.value_or(*slot) : *slot;
                if (column >= values.size()) continue;
                std::string title = label;
                if (by_variant && count > 1) {
                    auto name = publish_string_at(cfg, publishable_printer_keys().count(key) ?
                        "printer_extruder_variant" : "print_extruder_variant", i);
                    title += " · " + std::to_string(i + 1) + (name.empty() ? "" : " " + name);
                }
                list.push_back({{"key", by_variant ? key + "#" + std::to_string(i) : key},
                    {"group", group}, {"label", title}, {"value", values[column]},
                    {"dirty", column < previous.size() && previous[column] != values[column]}});
            }
        };
        std::set<std::string> seen;
        for (const auto &key : Preset::print_options())
            if (seen.insert(key).second && !publishable_printer_keys().count(key))
                add(settings, key, "Process", {}, {});
        for (const auto &key : publishable_printer_keys())
            add(settings, key, "Printer", {}, {});
        const auto *colors = cfg.option<ConfigOptionStrings>("filament_colour");
        const auto *mixed = cfg.option<ConfigOptionBools>("filament_is_mixed");
        for (size_t i = 0; colors && i < colors->size(); ++i) {
            std::string name = orca_session_filament_slot_name(&session, int(i));
            if (name.empty()) name = publish_string_at(cfg, "filament_settings_id", i);
            PublishJSON item = {{"slot", i}, {"name", name}, {"type", publish_string_at(cfg, "filament_type", i)},
                {"color", colors->values[i]}, {"settings", PublishJSON::array()}};
            if (mixed && i < mixed->size() && mixed->values[i]) {
                item["components"] = parse_mixed_components(publish_string_at(cfg, "filament_mixed_components", i));
            } else {
                const auto column = publish_resolved_column(cfg, i).file_column;
                seen.clear();
                for (const auto &key : Preset::filament_options())
                    if (key != "filament_type" && key != "filament_colour" && seen.insert(key).second)
                        add(item["settings"], key, "Filament", i, column);
            }
            materials.push_back(std::move(item));
        }
    }

    static std::vector<std::string> checked_keys(const PublishJSON &selection, const PublishJSON &items)
    {
        std::set<std::string> allowed;
        for (const auto &item : items)
            allowed.insert(item.at("key").get<std::string>());
        auto keys = selection.at("keys").get<std::vector<std::string>>();
        for (const auto &key : keys)
            if (!allowed.erase(key))
                throw std::runtime_error("The selection contains a duplicate or unavailable setting");
        return keys;
    }

    void populate(ModelInfo &metadata, const PublishJSON &selection) const
    {
        const auto keys = checked_keys(selection, settings);
        const auto &requests = selection.at("materials");
        if (!requests.is_array()) throw std::runtime_error("Invalid material selection");
        std::map<size_t, PublishJSON> slots;
        std::set<size_t> components;
        for (const auto &request : requests) {
            const auto slot = request.at("slot").get<size_t>();
            if (!request.at("slot").is_number_integer() || slot >= materials.size() ||
                !slots.emplace(slot, request).second)
                throw std::runtime_error("Invalid or repeated filament slot");
            const auto &item = materials[slot];
            if (item.contains("components")) {
                if (!request.at("full").get<bool>() || item.at("components").empty())
                    throw std::runtime_error("Publish a complete mix and its component filaments");
                for (size_t id : item.at("components").get<std::vector<size_t>>()) {
                    if (!id || id > materials.size() || materials[id - 1].contains("components"))
                        throw std::runtime_error("A mix refers to a missing or mixed component");
                    components.insert(id - 1);
                }
            }
        }
        // Do not silently expand a partial request. Full presets can include
        // custom G-code, so every component must have been confirmed in the UI.
        for (auto slot : components)
            if (!slots.count(slot) || !slots.at(slot).at("full").get<bool>())
                throw std::runtime_error("Confirm full publishing of the component filaments");

        std::vector<PublishedMaterialEntry> entries;
        for (const auto &[slot, request] : slots) {
            const auto &item = materials[slot];
            PublishedMaterialEntry entry;
            entry.slot = int(slot);
            entry.filament_type = item.at("type").get<std::string>();
            entry.filament_vendor = publish_string_at(cfg, "filament_vendor", slot);
            entry.filament_id = publish_string_at(cfg, "filament_ids", slot);
            entry.keys = checked_keys(request, item.at("settings"));
            bool mixed = item.contains("components");
            if (mixed) {
                entry.keys.assign(publish_mixed_keys().begin(), publish_mixed_keys().end());
            } else {
                entry.preset_name = item.at("name").get<std::string>();
                entry.full = request.at("full").get<bool>();
                if (entry.full) {
                    entry.keys.clear();
                    for (const auto &key : Preset::filament_options())
                        if (!publish_structural_keys().count(key) && !is_printer_connection_option(key))
                            entry.full_keys.emplace_back(key);
                    entry.full_keys.emplace_back("filament_colour");
                }
                if ((entry.full || request.at("publish_type").get<bool>()) && !entry.filament_type.empty()) {
                    entry.publish_type = true;
                    entry.publish_type_value = normalize_filament_type(entry.filament_type);
                }
            }
            const auto color = item.at("color").get<std::string>();
            ColorRGB decoded;
            if ((mixed || entry.full || request.at("publish_color").get<bool>()) && decode_color(color, decoded)) {
                entry.publish_color = true;
                entry.color = color;
            }
            if (entry.full || !entry.keys.empty() || entry.publish_type || entry.publish_color)
                entries.emplace_back(std::move(entry));
        }
        if (keys.empty() && entries.empty())
            throw std::runtime_error("Choose a setting or a material to publish");
        publish_normalize_material_entries(entries, cfg);
        auto materials_json = PublishJSON::array();
        for (const auto &e : entries)
            materials_json.push_back({{"material", {{"filament_type", e.filament_type}, {"filament_vendor", e.filament_vendor},
                {"filament_id", e.filament_id}, {"setting_id", e.setting_id}, {"name", e.preset_name}}},
                {"slot", e.slot}, {"keys", e.keys}, {"full", e.full}, {"full_keys", e.full_keys},
                {"publish_type", e.publish_type}, {"type", e.publish_type_value}, {"publish_color", e.publish_color}, {"color", e.color}});

        auto &items = metadata.metadata_items;
        items[ORCA_PUBLISHED_TAG] = "1";
        items[ORCA_PUBLISHED_KEYS_TAG] = PublishJSON(keys).dump();
        items[ORCA_PUBLISHED_MATERIAL_TAG] = materials_json.dump();
        const auto filtered = filter_published_config(cfg, keys, entries);
        auto &payload = items[ORCA_PUBLISHED_CONFIG_TAG];
        for (const auto &key : filtered.keys()) {
            const std::string value = filtered.opt_serialize(key);
            if (value.find_first_of("\r\n") == std::string::npos)
                payload += key + " = " + value + "\n";
        }
        const auto *ids = cfg.option<ConfigOptionInts>("printer_extruder_id");
        const auto *variants = cfg.option<ConfigOptionStrings>("printer_extruder_variant");
        const auto *print_ids = cfg.option<ConfigOptionInts>("print_extruder_id");
        const auto *print_variants = cfg.option<ConfigOptionStrings>("print_extruder_variant");
        if (ids && variants && print_ids && print_variants)
            items[ORCA_PUBLISHED_LAYOUT_TAG] = PublishJSON{{"extruder_ids", ids->values}, {"variants", variants->values},
                {"print_extruder_ids", print_ids->values}, {"print_variants", print_variants->values}}.dump();
    }
};
} // namespace

extern "C" {

const char *orca_session_publish_options(orca_session_t *s)
{
    if (!s || !s->has_model) return nullptr;
    s->clear_error();
    try {
        ensure_default_config(s);
        MobilePublication options(*s);
        const auto actions = s->model.plates_custom_gcodes.find(s->model.curr_plate_index);
        const bool has_actions = actions != s->model.plates_custom_gcodes.end() && !actions->second.gcodes.empty();
        s->publication_json = PublishJSON{{"includesPlateCode", has_actions}, {"settings", std::move(options.settings)},
            {"materials", std::move(options.materials)}}.dump();
        return s->publication_json.c_str();
    } catch (const std::exception &error) {
        s->set_error(error.what());
    } catch (...) {
        s->set_error("Could not read publishable settings");
    }
    return nullptr;
}

int orca_session_publish_3mf(orca_session_t *s, const char *path, const char *selection_json)
{
    if (!s || !s->has_model || !path || !*path || !selection_json) return -1;
    s->clear_error();
    try {
        if (fs::exists(path)) throw std::runtime_error("Choose a new filename for the published copy");
        ensure_default_config(s);
        MobilePublication publication(*s);
        // A fresh model avoids modifying the working project's metadata, SVG
        // archive paths, undo history and backup location, even on failure.
        Model output;
        output.model_info = std::make_shared<ModelInfo>();
        publication.populate(*output.model_info, PublishJSON::parse(selection_json));
        PlateData plate{};
        plate.plate_index = 0;
        const auto events = s->model.plates_custom_gcodes.find(s->model.curr_plate_index);
        if (events != s->model.plates_custom_gcodes.end())
            output.plates_custom_gcodes.emplace(0, events->second);
        for (const auto *object : s->model.objects) {
            const int index = int(output.objects.size());
            auto *copy = output.add_object(*object);
            strip_mobile_connections(copy->config);
            for (auto &[range, config] : copy->layer_config_ranges)
                strip_mobile_connections(config);
            for (auto *volume : copy->volumes)
                strip_mobile_connections(volume->config);
            for (size_t i = 0; i < copy->instances.size(); ++i)
                plate.objects_and_instances.emplace_back(index, int(i));
        }
        StoreParams params;
        params.path = path;
        params.model = &output;
        params.config = &publication.cfg;
        params.plate_data_list.push_back(&plate);
        params.strategy = SaveStrategy::SplitModel | SaveStrategy::ShareMesh | SaveStrategy::Silence |
                          SaveStrategy::Zip64 | SaveStrategy::SkipAuxiliary | SaveStrategy::MinimalPublished;
        if (!store_bbs_3mf(params))
            throw std::runtime_error("Could not write the published 3MF");
        return 0;
    } catch (const std::exception &error) {
        s->set_error(error.what());
    } catch (...) {
        s->set_error("Could not publish this plate");
    }
    return -2;
}

// The desktop archive has one project config and this explicit set of
// per-plate overrides. Mobile plates can have independent full configs.
static const std::set<std::string> project_plate_overrides = {
    "curr_bed_type", "print_sequence", "first_layer_print_sequence", "other_layers_print_sequence",
    "other_layers_print_sequence_nums", "spiral_mode", "skirt_start_angle",
    "imex_parallel_mode", "imex_head_filament_map", "filament_map_mode", "filament_map",
    "filament_volume_map", "wipe_tower_x", "wipe_tower_y"
};

static void copy_project_metadata(Model &target, const Model &source)
{
    target.model_info = source.model_info ? std::make_shared<ModelInfo>(*source.model_info) : nullptr;
    if (target.model_info) {
        auto &items = target.model_info->metadata_items;
        for (const char *key : {ORCA_PUBLISHED_TAG, ORCA_PUBLISHED_KEYS_TAG, ORCA_PUBLISHED_MATERIAL_TAG,
                                ORCA_PUBLISHED_CONFIG_TAG, ORCA_PUBLISHED_LAYOUT_TAG})
            items.erase(key);
    }
    target.design_info = source.design_info;
    target.profile_info = source.profile_info;
    target.mk_name = source.mk_name;
    target.mk_version = source.mk_version;
    target.md_name = source.md_name;
    target.md_value = source.md_value;
    target.cad_recipe = source.cad_recipe;
}

int orca_session_save_project(orca_session_t *s, const char *path, const char *const *snapshots,
                              const char *const *plate_names, int plate_count, int active_plate)
{
    if (!s || !path || !*path || plate_count < 1 || plate_count > 36 ||
        active_plate < 0 || active_plate >= plate_count || (!snapshots && plate_count > 1))
        return -1;
    s->clear_error();
    try {
        const fs::path target = fs::absolute(path).lexically_normal();
        if (fs::exists(fs::symlink_status(target)))
            throw std::runtime_error("The project destination already exists");

        Model output;
        copy_project_metadata(output, s->model);
        std::vector<PlateData> plates(size_t(plate_count), PlateData{});
        std::vector<double> wipe_x(size_t(plate_count), 0.0), wipe_y(size_t(plate_count), 0.0);
        DynamicPrintConfig common;
        Vec2d stride = Vec2d::Zero();
        const int columns = int(std::ceil(std::sqrt(double(plate_count))));
        const DynamicPrintConfig defaults = DynamicPrintAndCLIConfig::full_print_config();
        bool has_common_config = false;

        for (int index = 0; index < plate_count; ++index) {
            PlateData &plate = plates[size_t(index)];
            plate.plate_index = index;
            if (plate_names && plate_names[index])
                plate.plate_name = plate_names[index];

            Model snapshot;
            const Model *model = nullptr;
            DynamicPrintConfig config(defaults);
            if (index == active_plate) {
                if (!s->has_model || s->model.objects.empty())
                    continue;
                model = &s->model;
                if (s->has_config)
                    config.apply(s->config);
            } else if (snapshots[index]) {
                DynamicPrintConfig from_file;
                ConfigSubstitutionContext substitutions(ForwardCompatibilitySubstitutionRule::EnableSilent);
                if (!restore_3mf(snapshots[index], from_file, substitutions, &snapshot) || snapshot.objects.empty())
                    throw std::runtime_error("Could not read an occupied plate snapshot");
                config.apply(from_file);
                model = &snapshot;
            } else {
                continue;
            }
            strip_mobile_connections(config);
            config.erase("compatible_printers"); // excluded by project and snapshot writers
            if (config.opt_string("imex_parallel_mode").empty())
                config.apply_only(defaults, {"imex_parallel_mode"});
            if (!has_common_config) {
                common = config;
                // The desktop writer omits primary/empty overrides. Use those
                // defaults globally and store any non-default value per plate.
                common.apply_only(defaults, {"imex_parallel_mode", "imex_head_filament_map"});
                stride = desktop_plate_stride(common, common, false);
                has_common_config = true;
            } else {
                const auto changes = common.diff(config);
                if (common.keys() != config.keys() || std::any_of(changes.begin(), changes.end(), [](const auto &key) {
                        return !project_plate_overrides.count(key);
                    })) {
                    s->set_error("These plates use different project settings. Save them as separate 3MF files.");
                    return 1;
                }
            }

            const auto differences = common.diff(config);
            for (const auto &key : differences) {
                if (key != "wipe_tower_x" && key != "wipe_tower_y")
                    plate.config.set_key_value(key, config.option(key)->clone());
            }
            // The full desktop setting requires a map mode alongside an
            // explicitly overridden filament map, even if the mode is shared.
            if ((plate.config.has("filament_map") || plate.config.has("filament_volume_map")) &&
                !plate.config.has("filament_map_mode"))
                plate.config.set_key_value("filament_map_mode", config.option("filament_map_mode")->clone());

            const int local_plate = model->curr_plate_index;
            if (const auto *x = config.option<ConfigOptionFloats>("wipe_tower_x"); x && !x->values.empty())
                wipe_x[size_t(index)] = x->get_at(local_plate);
            if (const auto *y = config.option<ConfigOptionFloats>("wipe_tower_y"); y && !y->values.empty())
                wipe_y[size_t(index)] = y->get_at(local_plate);
            const auto events = model->plates_custom_gcodes.find(local_plate);
            if (events != model->plates_custom_gcodes.end())
                output.plates_custom_gcodes.emplace(index, events->second);

            for (const auto &[id, material] : model->materials) {
                auto material_config = material->config.get();
                strip_mobile_connections(material_config);
                const auto existing = output.materials.find(id);
                if (existing != output.materials.end() &&
                    (existing->second->attributes != material->attributes ||
                     existing->second->config.get() != material_config)) {
                    s->set_error("These plates have conflicting material definitions. Save them as separate 3MF files.");
                    return 1;
                }
                if (existing == output.materials.end()) {
                    auto *copy = output.add_material(id, *material);
                    copy->config.assign_config(std::move(material_config));
                }
            }

            const Vec3d origin((index % columns) * stride.x(), -(index / columns) * stride.y(), 0.0);
            for (const ModelObject *object : model->objects) {
                const int object_index = int(output.objects.size());
                // The volume copies keep shared ownership of their meshes.
                ModelObject *copy = output.add_object(*object);
                copy->translate_instances(origin);
                strip_mobile_connections(copy->config);
                for (auto &[range, options] : copy->layer_config_ranges)
                    strip_mobile_connections(options);
                for (auto *volume : copy->volumes)
                    strip_mobile_connections(volume->config);
                for (size_t i = 0; i < copy->instances.size(); ++i)
                    plate.objects_and_instances.emplace_back(object_index, int(i));
            }
        }

        if (output.objects.empty())
            throw std::runtime_error("There are no models to save");
        common.set_key_value("wipe_tower_x", new ConfigOptionFloats(std::move(wipe_x)));
        common.set_key_value("wipe_tower_y", new ConfigOptionFloats(std::move(wipe_y)));

        const fs::path staging = target.parent_path() / fs::unique_path(".orca-project-%%%%%%%%-%%%%%%%%");
        if (!fs::create_directory(staging))
            throw std::runtime_error("Could not create a project staging directory");
        ScopeGuard cleanup([&staging] {
            boost::system::error_code ignored;
            fs::remove_all(staging, ignored);
        });
        const fs::path staged_file = staging / "project.3mf";
        StoreParams params;
        params.path = staged_file.string();
        params.model = &output;
        params.config = &common;
        params.strategy = SaveStrategy::SplitModel | SaveStrategy::ShareMesh | SaveStrategy::Silence |
                          SaveStrategy::Zip64 | SaveStrategy::SkipAuxiliary;
        for (auto &plate : plates)
            params.plate_data_list.push_back(&plate);
        if (!store_bbs_3mf(params) || !fs::is_regular_file(staged_file) || fs::file_size(staged_file) == 0)
            throw std::runtime_error("Could not write the multi-plate project");
        // Publish the completed file without overwriting a destination created
        // while the archive was being generated. The stage is on the same volume.
        fs::create_hard_link(staged_file, target);
        return 0;
    } catch (const std::exception &error) {
        s->set_error(error.what());
    } catch (...) {
        s->set_error("Could not save the multi-plate project");
    }
    return -2;
}

int orca_session_export_models(orca_session_t *s, orca_model_export_format_t format,
                               const char *const *snapshots, int plate_count, int active_plate,
                               const char *destination)
{
    return orca_session_export_models_with_draco_bits(s, format, snapshots, plate_count, active_plate,
                                                     destination, DRC_BITS_DEFAULT);
}

int orca_session_export_models_with_draco_bits(orca_session_t *s, orca_model_export_format_t format,
                                               const char *const *snapshots, int plate_count, int active_plate,
                                               const char *destination, int draco_bits)
{
    if (!s || !destination || !*destination || plate_count < 1 ||
        active_plate < 0 || active_plate >= plate_count || (!snapshots && plate_count != 1))
        return -1;
    s->clear_error();
    if (format < ORCA_MODEL_EXPORT_STL || format > ORCA_MODEL_EXPORT_GENERIC_3MF) {
        s->set_error(_u8L("Unknown model export format"));
        return -1;
    }
    const bool is_drc = format == ORCA_MODEL_EXPORT_DRC || format == ORCA_MODEL_EXPORT_DRCS;
    if (is_drc && draco_bits != DRC_BITS_DEFAULT && (draco_bits < DRC_BITS_MIN || draco_bits > DRC_BITS_MAX)) {
        s->set_error(_u8L("Choose lossless Draco export or a bit depth from 8 to 30."));
        return -1;
    }

    try {
        const fs::path target = fs::absolute(destination).lexically_normal();
        if (fs::exists(fs::symlink_status(target)))
            throw std::runtime_error(_u8L("The model export destination already exists"));
        const fs::path stage = target.parent_path() / fs::unique_path(".orca-export-%%%%-%%%%-%%%%");
        if (!fs::create_directory(stage))
            throw std::runtime_error(_u8L("Could not create a model export directory"));
        ScopeGuard cleanup([&stage] {
            boost::system::error_code ignored;
            fs::remove_all(stage, ignored);
        });
        const fs::path staged_file = stage / target.filename();
        const bool separate = format == ORCA_MODEL_EXPORT_STLS || format == ORCA_MODEL_EXPORT_DRCS;
        const bool is_3mf = format == ORCA_MODEL_EXPORT_GENERIC_3MF;
        const auto write_mesh = [is_drc, draco_bits](const fs::path &path, TriangleMesh &mesh) {
            const std::string filename = path.string();
            if (is_drc) {
                if (!store_drc(filename.c_str(), &mesh, draco_bits) || fs::file_size(path) <= 5)
                    throw std::runtime_error(_u8L("Could not write the Draco mesh"));
            } else {
                // The STL writer reports success even when the underlying write
                // fails. Check the header and facet payload have reached disk.
                if (!store_stl(filename.c_str(), &mesh, true) ||
                    fs::file_size(path) != 84 + uintmax_t(50) * mesh.its.indices.size())
                    throw std::runtime_error(_u8L("Could not write the STL mesh"));
            }
        };

        TriangleMesh combined;
        Model archive_model;
        std::vector<PlateData> plates(size_t(plate_count), PlateData{});
        bool positive_only = false;
        size_t objects_written = 0;
        // Desktop locates plates in a square grid with a fifth of a bed
        // between neighbors. Mobile snapshots store plate-local coordinates.
        const int columns = int(std::ceil(std::sqrt(double(plate_count))));
        float width = 220, depth = 220;
        if (plate_count > 1 && s->has_config && orca_session_bed_size(s, &width, &depth, nullptr) != 0)
            throw std::runtime_error(_u8L("Could not read the print bed size for model export"));

        for (int index = 0; index < plate_count; ++index) {
            auto &plate = plates[size_t(index)];
            plate.plate_index = index;
            const Vec3d plate_offset((index % columns) * width * 1.2, -(index / columns) * depth * 1.2, 0);
            Model snapshot;
            if (index != active_plate) {
                if (!snapshots[index]) continue;
                DynamicPrintConfig unused;
                ConfigSubstitutionContext substitutions(ForwardCompatibilitySubstitutionRule::EnableSilent);
                if (!restore_3mf(snapshots[index], unused, substitutions, &snapshot))
                    throw std::runtime_error(_u8L("Could not read a saved plate for model export"));
            }
            const Model &model = index == active_plate ? s->model : snapshot;
            if (is_3mf) {
                // Mobile plate snapshots use plate-local indices. The archive
                // places each snapshot's layer events on its aggregate plate.
                const auto events = model.plates_custom_gcodes.find(model.curr_plate_index);
                if (events != model.plates_custom_gcodes.end())
                    archive_model.plates_custom_gcodes.emplace(index, events->second);
            }
            for (const ModelObject *object : model.objects) {
                if (is_3mf) {
                    const int object_index = int(archive_model.objects.size());
                    ModelObject *copy = archive_model.add_object(*object);
                    copy->translate_instances(plate_offset);
                    strip_mobile_connections(copy->config);
                    for (auto &[range, config] : copy->layer_config_ranges)
                        strip_mobile_connections(config);
                    for (ModelVolume *volume : copy->volumes)
                        strip_mobile_connections(volume->config);
                    for (size_t instance = 0; instance < copy->instances.size(); ++instance)
                        plate.objects_and_instances.emplace_back(object_index, int(instance));
                } else {
                    bool fallback = false;
                    TriangleMesh mesh = mesh_for_fff_export(*object, -1, fallback);
                    if (mesh.empty()) continue;
                    mesh.translate(plate_offset.cast<float>());
                    positive_only |= fallback;
                    if (separate) {
                        // Match desktop per-object exports' source origin handling.
                        mesh.translate(-object->origin_translation.cast<float>());
                        const std::string base = model_export_basename(object->name);
                        const char *ext = is_drc ? ".drc" : ".stl";
                        fs::path path = stage / (base + ext);
                        for (size_t version = 1; fs::exists(path); ++version)
                            path = stage / (base + "(" + std::to_string(version) + ")" + ext);
                        write_mesh(path, mesh);
                    } else {
                        combined.merge(mesh);
                    }
                }
                ++objects_written;
            }
        }
        if (objects_written == 0)
            throw std::runtime_error(_u8L("Add a model before exporting models"));

        if (is_3mf) {
            DynamicPrintConfig config = s->has_config ? s->config : DynamicPrintAndCLIConfig::full_print_config();
            strip_mobile_connections(config);

            StoreParams params;
            params.path = staged_file.string();
            params.model = &archive_model;
            params.config = &config;
            for (auto &plate : plates)
                params.plate_data_list.push_back(&plate);
            // Desktop Generic 3MF uses one model document without the
            // Production extension. Silence leaves the project untouched.
            params.strategy = SaveStrategy::Silence | SaveStrategy::Zip64 | SaveStrategy::SkipAuxiliary;
            if (!store_bbs_3mf(params))
                throw std::runtime_error(_u8L("Could not write the generic 3MF archive"));
        } else if (!separate) {
            write_mesh(staged_file, combined);
        }
        fs::rename(separate ? stage : staged_file, target);
        if (positive_only)
            s->set_error(_u8L("Unable to perform boolean operation on model meshes. Only positive parts will be exported."));
        return positive_only ? 1 : 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -2;
    } catch (...) {
        s->set_error(_u8L("Could not export the models"));
        return -2;
    }
}

int orca_session_last_slice_stats(
    orca_session_t *s,
    float *time_sec,
    float *filament_mm3,
    int *layers)
{
    if (!s || !s->has_slice_stats)
        return -1;
    if (time_sec) *time_sec = s->last_time_sec;
    if (filament_mm3) *filament_mm3 = s->last_filament_mm3;
    if (layers) *layers = s->last_layers;
    return 0;
}

int orca_session_last_slice_totals(orca_session_t *s, double *meters, double *grams, double *cost)
{
    if (!s || !s->has_slice_stats)
        return -1;
    if (meters) *meters = s->last_total_meters;
    if (grams) *grams = s->last_total_grams;
    if (cost) *cost = s->last_total_cost;
    return 0;
}

int orca_session_last_slice_analysis(
    orca_session_t *s,
    float *time_sec,
    float *initial_layer_time_sec,
    float *avg_layer_time_sec,
    float *filament_mm3,
    float *support_mm3,
    float *wipe_tower_mm3,
    int *layers)
{
    if (!s || !s->has_slice_stats)
        return -1;
    if (time_sec) *time_sec = s->last_time_sec;
    if (initial_layer_time_sec) *initial_layer_time_sec = s->last_initial_layer_time_sec;
    if (avg_layer_time_sec) {
        if (s->last_layers > 0)
            *avg_layer_time_sec = s->last_time_sec / float(s->last_layers);
        else
            *avg_layer_time_sec = 0.f;
    }
    if (filament_mm3) *filament_mm3 = s->last_filament_mm3;
    if (support_mm3) *support_mm3 = s->last_support_mm3;
    if (wipe_tower_mm3) *wipe_tower_mm3 = s->last_wipe_tower_mm3;
    if (layers) *layers = s->last_layers;
    return 0;
}

int orca_session_filament_role_count(orca_session_t *s)
{
    if (!s || !s->has_slice_stats)
        return 0;
    return int(s->role_names.size());
}

const char *orca_session_filament_role_name(orca_session_t *s, int index)
{
    if (!s || index < 0 || index >= int(s->role_names.size()))
        return nullptr;
    return s->role_names[size_t(index)].c_str();
}

float orca_session_filament_role_meters(orca_session_t *s, int index)
{
    if (!s || index < 0 || index >= int(s->role_meters.size()))
        return 0.f;
    return s->role_meters[size_t(index)];
}

float orca_session_filament_role_grams(orca_session_t *s, int index)
{
    if (!s || index < 0 || index >= int(s->role_grams.size()))
        return 0.f;
    return s->role_grams[size_t(index)];
}

int orca_session_set_data_dir(orca_session_t *s, const char *data_path)
{
    if (!s || !data_path || !*data_path)
        return -1;
    try {
        s->data_dir_path = data_path;
        set_data_dir(s->data_dir_path);
        return 0;
    } catch (...) {
        s->set_error("set_data_dir failed");
        return -2;
    }
}

int orca_session_set_catalog_owner(orca_session_t *s, const char *owner)
{
    if (!s) return -1;
    s->clear_error();
    std::lock_guard<std::mutex> lock(s->active_print_mutex);
    if (s->active_print) {
        s->set_error("Finish slicing before changing the preset account.");
        return -2;
    }
    try {
        std::optional<std::string> next;
        if (owner) next.emplace(owner);
        if (s->catalog_owner == next)
            return 0;
        s->catalog_owner = std::move(next);
        s->filament_migration_preview.clear();
        if (s->preset_bundle) {
            s->update_catalog_owner_visibility();
            s->preset_bundle->update_compatible(PresetSelectCompatibleType::Never);
            s->refresh_name_caches();
        }
        return 0;
    } catch (const std::exception &error) {
        s->printer_names.clear();
        s->printer_vendors.clear();
        s->process_names.clear();
        s->filament_names.clear();
        s->selected_printer_cache.clear();
        s->selected_process_cache.clear();
        s->selected_filament_cache.clear();
        s->scoped_user_process_names.clear();
        s->scoped_user_filament_names.clear();
        s->set_error(std::string("Set preset account: ") + error.what());
        return -3;
    }
}

int orca_session_load_all_presets(orca_session_t *s)
{
    if (!s)
        return -1;
    s->clear_error();
    try {
        if (s->resources_path.empty()) {
            s->set_error("resources_path empty");
            return -2;
        }
        if (s->data_dir_path.empty()) {
            // Fallback under resources (may be read-only on device — prefer set_data_dir)
            s->data_dir_path = (fs::path(s->resources_path) / "orca_data").string();
        }
        set_resources_dir(s->resources_path);
        set_data_dir(s->data_dir_path);
        set_var_dir(s->resources_path);

        // Collect vendor index names from resources/profiles/*.json
        fs::path prof = fs::path(s->resources_path) / "profiles";
        if (!fs::exists(prof)) {
            s->set_error("profiles/ not found in resources (bundle full profiles)");
            return -3;
        }
        std::vector<std::string> vendors;
        for (fs::directory_iterator it(prof), end; it != end; ++it) {
            if (!fs::is_regular_file(it->path()))
                continue;
            if (it->path().extension() != ".json")
                continue;
            std::string stem = it->path().stem().string();
            if (stem == "blacklist")
                continue;
            vendors.push_back(stem);
        }
        if (vendors.empty()) {
            s->set_error("no vendor json in profiles/");
            return -4;
        }

        s->filament_migration_preview.clear();
        s->owner_hidden = {};
        s->detached_preset.fill(false);
        s->preset_bundle = std::make_unique<PresetBundle>();
        s->preset_bundle->setup_directories();

        // Install each vendor into data_dir/system (continue on individual failures)
        // Prefer OrcaFilamentLibrary first so inheritance base exists on disk
        std::sort(vendors.begin(), vendors.end(), [](const std::string &a, const std::string &b) {
            if (a == "OrcaFilamentLibrary") return true;
            if (b == "OrcaFilamentLibrary") return false;
            return a < b;
        });
        // Install vendors only if not already present under data_dir/system
        // (avoids re-copy of ~80MB profile tree every launch — peak disk + RAM).
        int installed = 0;
        int skipped = 0;
        fs::path system_root = fs::path(s->data_dir_path) / "system";
        for (const std::string &v : vendors) {
            try {
                fs::path vendor_dir = system_root / v;
                bool already = false;
                if (fs::exists(vendor_dir) && fs::is_directory(vendor_dir)) {
                    // Treat as installed if vendor index or any child exists
                    already = fs::exists(vendor_dir / (v + ".json"))
                        || !fs::is_empty(vendor_dir);
                }
                if (already) {
                    ++skipped;
                    ++installed; // count as available for load_presets
                    continue;
                }
                if (install_vendor_bundles_from_resources({v}))
                    ++installed;
            } catch (...) {
                // keep going
            }
        }
        if (installed == 0) {
            s->set_error("install_vendor_bundles_from_resources failed for all vendors");
            return -5;
        }
        (void) skipped;

        // Public path: load_presets → private load_system_presets_from_json
        AppConfig app_config;
        try {
            s->preset_bundle->load_presets(
                app_config, ForwardCompatibilitySubstitutionRule::EnableSilent);
        } catch (const std::exception &ex) {
            s->set_error(std::string("load_presets: ") + ex.what());
            return -6;
        }

        // Make all system presets visible for mobile catalog
        for (Preset &p : s->preset_bundle->printers)
            p.is_visible = true;
        for (Preset &p : s->preset_bundle->prints)
            p.is_visible = true;
        for (Preset &p : s->preset_bundle->filaments)
            p.is_visible = true;

        s->update_catalog_owner_visibility();
        s->preset_bundle->update_compatible(PresetSelectCompatibleType::Never);
        s->scan_user_process_presets();
        s->scan_user_filament_presets();
        s->refresh_name_caches();
        s->presets_loaded = !s->printer_names.empty();
        if (!s->presets_loaded) {
            s->set_error(std::string("no printers after load; installed=") + std::to_string(installed));
            return -7;
        }
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("load_all_presets: ") + ex.what());
        return -7;
    } catch (...) {
        s->set_error("load_all_presets: unknown error");
        return -7;
    }
}

int orca_session_printer_count(orca_session_t *s)
{
    return s ? int(s->printer_names.size()) : 0;
}
const char *orca_session_printer_name(orca_session_t *s, int index)
{
    if (!s || index < 0 || index >= int(s->printer_names.size()))
        return nullptr;
    return s->printer_names[size_t(index)].c_str();
}
const char *orca_session_printer_vendor(orca_session_t *s, int index)
{
    if (!s || index < 0 || index >= int(s->printer_vendors.size()))
        return nullptr;
    return s->printer_vendors[size_t(index)].c_str();
}

const char *orca_session_printer_variants_json(orca_session_t *s)
{
    if (!s || !s->preset_bundle || !s->presets_loaded)
        return nullptr;
    try {
        auto rows = nlohmann::json::array();
        for (const Preset &preset : s->preset_bundle->printers) {
            if (!preset.is_system || preset.is_default || preset.is_external ||
                preset.is_project_embedded || preset.is_from_bundle() || !preset.vendor)
                continue;
            const auto *model = PresetUtils::system_printer_model(preset);
            const auto *variant = preset.config.opt<ConfigOptionString>("printer_variant");
            if (!model || model->technology != ptFFF || !variant || !model->variant(variant->value))
                continue;
            rows.push_back({{"vendorID", preset.vendor->id},
                            {"vendorName", preset.vendor->name.empty() ? preset.vendor->id : preset.vendor->name},
                            {"modelID", model->id}, {"modelName", model->name.empty() ? model->id : model->name},
                            {"variant", variant->value}, {"presetName", preset.name}});
        }
        s->printer_variants_json = rows.dump();
        return s->printer_variants_json.c_str();
    } catch (...) {
        return nullptr;
    }
}

int orca_session_process_count(orca_session_t *s)
{
    return s ? int(s->process_names.size()) : 0;
}
const char *orca_session_process_name(orca_session_t *s, int index)
{
    if (!s || index < 0 || index >= int(s->process_names.size()))
        return nullptr;
    return s->process_names[size_t(index)].c_str();
}

int orca_session_filament_count(orca_session_t *s)
{
    return s ? int(s->filament_names.size()) : 0;
}
const char *orca_session_filament_name(orca_session_t *s, int index)
{
    if (!s || index < 0 || index >= int(s->filament_names.size()))
        return nullptr;
    return s->filament_names[size_t(index)].c_str();
}

int orca_session_select_printer(orca_session_t *s, const char *name)
{
    if (!s || !name || !s->preset_bundle)
        return -1;
    try {
        auto &printers = s->preset_bundle->printers;
        const Preset *requested = printers.find_preset(name, false, true);
        if (!requested || !requested->is_visible || requested->name != name ||
            !s->allows_catalog_preset(printers, requested)) {
            s->set_error(std::string("printer not found: ") + name);
            return -2;
        }
        printers.select_preset_by_name(name, true);
        s->detached_preset.fill(false);
        s->preset_bundle->update_compatible(PresetSelectCompatibleType::Always);
        // Prefer printer's default process/filament when present
        {
            const Preset &pr = s->preset_bundle->printers.get_selected_preset();
            std::string def_print = pr.config.opt_string("default_print_profile");
            std::string def_fil;
            if (const ConfigOptionStrings *dfs = pr.config.option<ConfigOptionStrings>("default_filament_profile")) {
                if (!dfs->values.empty())
                    def_fil = dfs->values.front();
            } else {
                def_fil = pr.config.opt_string("default_filament_profile");
            }
            if (!def_print.empty())
                s->preset_bundle->prints.select_preset_by_name(def_print, true);
            else
                s->preset_bundle->prints.select_preset(s->preset_bundle->prints.first_compatible_idx());
            // Re-filter filaments against newly selected process
            s->preset_bundle->update_compatible(PresetSelectCompatibleType::Always);
            if (!def_fil.empty()) {
                s->preset_bundle->filaments.select_preset_by_name(def_fil, true);
                s->preset_bundle->set_filament_preset(0, s->catalog_owner ?
                    s->preset_bundle->filaments.get_selected_preset_name() : def_fil);
            } else {
                s->preset_bundle->filaments.select_preset(s->preset_bundle->filaments.first_compatible_idx());
                s->preset_bundle->set_filament_preset(
                    0, s->preset_bundle->filaments.get_selected_preset_name());
            }
        }
        // Rebuild process/filament name lists to compatible-only
        s->refresh_name_caches();
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("select_printer: ") + ex.what());
        return -3;
    }
}

int orca_session_select_process(orca_session_t *s, const char *name)
{
    if (!s || !name || !s->preset_bundle)
        return -1;
    try {
        auto &collection = s->preset_bundle->prints;
        if (!s->allows_catalog_name(collection, name)) {
            s->set_error("This preset is unavailable in this account.");
            return -2;
        }
        s->active_process_from_user = false;
        s->detached_preset[0] = false;
        // User-saved process JSON (not in system PresetBundle)
        fs::path user_json = s->user_process_dir() / (std::string(name) + ".json");
        if ((!s->catalog_owner || std::binary_search(s->user_process_names.begin(), s->user_process_names.end(), name)) &&
            fs::exists(user_json)) {
            ensure_default_config(s);
            std::map<std::string, std::string> key_values;
            std::string reason;
            ConfigSubstitutionContext ctx(ForwardCompatibilitySubstitutionRule::Enable);
            DynamicPrintConfig loaded;
            int rc = loaded.load_from_json(user_json.string(), ctx, true, key_values, reason);
            if (rc != 0) {
                s->set_error(reason.empty() ? "load user process failed" : reason);
                return -4;
            }
            s->sliced_plate.reset();
            s->config.apply_only(loaded, Preset::print_options(), true);
            s->has_config = true;
            s->selected_process_cache = name;
            s->active_process_from_user = true;
            s->detached_preset[0] = false;
            return 0;
        }
        const Preset *requested = s->catalog_owner ? collection.find_preset(name, false, true) : nullptr;
        if ((s->catalog_owner && (!requested || requested->name != name || !requested->is_visible)) ||
            !collection.select_preset_by_name(name, true)) {
            s->set_error(std::string("process not found: ") + name);
            return -2;
        }
        // Filament compatibility can depend on selected process
        s->preset_bundle->update_compatible(PresetSelectCompatibleType::Always);
        s->refresh_name_caches();
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("select_process: ") + ex.what());
        return -3;
    }
}

int orca_session_select_filament(orca_session_t *s, const char *name)
{
    if (!s || !name || !s->preset_bundle)
        return -1;
    try {
        auto &collection = s->preset_bundle->filaments;
        if (!s->allows_catalog_name(collection, name)) {
            s->set_error("This preset is unavailable in this account.");
            return -2;
        }
        // User-saved filament JSON
        fs::path user_json = s->user_filament_dir() / (std::string(name) + ".json");
        if ((!s->catalog_owner || std::binary_search(s->user_filament_names.begin(), s->user_filament_names.end(), name)) &&
            fs::exists(user_json)) {
            ensure_default_config(s);
            std::map<std::string, std::string> key_values;
            std::string reason;
            ConfigSubstitutionContext ctx(ForwardCompatibilitySubstitutionRule::Enable);
            DynamicPrintConfig loaded;
            int rc = loaded.load_from_json(user_json.string(), ctx, true, key_values, reason);
            if (rc != 0) {
                s->set_error(reason.empty() ? "load user filament failed" : reason);
                return -4;
            }
            s->sliced_plate.reset();
            s->config.apply_only(loaded, Preset::filament_options(), true);
            s->has_config = true;
            s->selected_filament_cache = name;
            s->active_filament_from_user = true;
            s->detached_preset[1] = false;
            return 0;
        }
        const Preset *requested = s->catalog_owner ? collection.find_preset(name, false, true) : nullptr;
        if ((s->catalog_owner && (!requested || requested->name != name || !requested->is_visible)) ||
            !collection.select_preset_by_name(name, true)) {
            s->set_error(std::string("filament not found: ") + name);
            return -2;
        }
        s->active_filament_from_user = false;
        s->detached_preset[1] = false;
        s->preset_bundle->set_filament_preset(0, name);
        s->sync_selected_caches();
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("select_filament: ") + ex.what());
        return -3;
    }
}

int orca_session_apply_presets(orca_session_t *s)
{
    if (!s || !s->preset_bundle)
        return -1;
    try {
        // Preserve custom options and detached project settings when applying
        // unrelated permitted catalog selections.
        DynamicPrintConfig user_process_overlay;
        DynamicPrintConfig user_filament_overlay;
        DynamicPrintConfig detached_printer_overlay;
        const bool had_user_proc = s->active_process_from_user;
        const bool had_user_fil = s->active_filament_from_user;
        const bool preserve_process = had_user_proc || s->detached_preset[0];
        const bool preserve_filament = had_user_fil || s->detached_preset[1];
        const std::string user_proc_name = s->selected_process_cache;
        const std::string user_fil_name = s->selected_filament_cache;
        if (preserve_process)
            user_process_overlay.apply_only(s->config, Preset::print_options(), true);
        if (preserve_filament)
            user_filament_overlay.apply_only(s->config, Preset::filament_options(), true);
        if (s->detached_preset[2]) {
            const auto &options = Preset::printer_technology(s->config) == ptSLA ?
                Preset::sla_printer_options() : Preset::printer_options();
            detached_printer_overlay.apply_only(s->config, options, true);
        }

        s->config = s->preset_bundle->full_config(true);
        s->sliced_plate.reset();
        if (preserve_process)
            s->config.apply(user_process_overlay);
        if (preserve_filament)
            s->config.apply(user_filament_overlay);
        if (s->detached_preset[2])
            s->config.apply(detached_printer_overlay);
        s->has_config = true;
        s->sync_selected_caches();
        if (had_user_proc && !user_proc_name.empty())
            s->selected_process_cache = user_proc_name;
        if (had_user_fil && !user_fil_name.empty())
            s->selected_filament_cache = user_fil_name;
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("apply_presets: ") + ex.what());
        return -2;
    }
}

void orca_session_set_compatible_only(orca_session_t *s, int enabled)
{
    if (!s)
        return;
    s->filter_compatible_only = enabled != 0;
    try {
        if (s->preset_bundle) {
            if (s->filter_compatible_only)
                s->preset_bundle->update_compatible(PresetSelectCompatibleType::Never);
            s->refresh_name_caches();
        }
    } catch (...) {
    }
}

int orca_session_get_compatible_only(orca_session_t *s)
{
    return (s && s->filter_compatible_only) ? 1 : 0;
}

static bool is_printer_connection_option(const std::string &key)
{
    return key == "print_host" || key == "print_host_webui" || key == "flashforge_serial_number" ||
           key.compare(0, 10, "printhost_") == 0;
}

int orca_session_save_user_printer(orca_session_t *s, const char *name)
{
    if (!s || !name || !s->presets_loaded || !s->preset_bundle || !s->has_config)
        return -1;
    s->clear_error();
    try {
        const std::string saved_name(name);
        if (saved_name.find_first_not_of(" .") == std::string::npos ||
            saved_name.find_first_of("<>[]:/\\|?*\"") != std::string::npos ||
            saved_name.find(PresetCollection::get_suffix_modified()) != std::string::npos ||
            std::any_of(saved_name.begin(), saved_name.end(), [](unsigned char c) { return c < 0x20 || c == 0x7f; })) {
            s->set_error("Enter a valid printer preset name.");
            return -2;
        }

        auto &bundle = *s->preset_bundle;
        auto &printers = bundle.printers;
        bundle.update_user_presets_directory(DEFAULT_USER_FOLDER_NAME);
        const fs::path machine_dir = fs::path(printers.path_from_name(saved_name, false)).parent_path();
        const Preset &current = printers.get_edited_preset();
        const Preset *existing = printers.find_preset(saved_name, false, true);
        if (existing) {
            const fs::path parent = fs::path(existing->file).parent_path();
            if (!s->allows_catalog_preset(printers, existing) || !existing->is_user() ||
                existing->name != saved_name || current.name != saved_name ||
                (parent != machine_dir && parent != machine_dir / "base")) {
                s->set_error("A printer preset already uses this name.");
                return -2;
            }
        }

        Preset saved = existing ? *existing : Preset(Preset::TYPE_PRINTER, saved_name);
        saved.config = current.config;
        // The session holds merged settings with the active extruder variants resolved.
        // Keep the printer's original variant tables for options the user did not edit.
        const DynamicPrintConfig applied = bundle.full_config(true);
        const auto &options = current.printer_technology() == ptFFF ?
            Preset::printer_options() : Preset::sla_printer_options();
        for (const auto &key : options) {
            if (key == "inherits" || is_printer_connection_option(key))
                continue;
            const ConfigOption *value = s->config.option(key);
            const ConfigOption *original = applied.option(key);
            if (value && (!original || *value != *original))
                saved.config.set_key_value(key, value->clone());
        }
        for (const auto &key : saved.config.keys()) {
            if (is_printer_connection_option(key))
                saved.config.erase(key);
        }

        if (!existing) {
            const Preset *base = printers.get_preset_base(current);
            // A system parent carries printer compatibility across installations.
            // A new copy must not depend on another account's personal profile.
            saved.inherits() = base && base->is_system ? base->name : std::string();
            saved.base_id = base && base->is_system ? base->setting_id : std::string();
            saved.file = printers.path_from_name(saved_name, saved.inherits().empty());
            fs::path dir_entry(saved.file);
            if (dir_entry.stem().string() != saved_name || fs::exists(dir_entry)) {
                s->set_error("This printer preset name is unavailable.");
                return -2;
            }
        }
        saved.config.option<ConfigOptionString>("printer_settings_id", true)->value = saved_name;
        saved.version = Semver::parse(SoftFever_VERSION).value_or(Semver());
        if (!saved.setting_id.empty())
            saved.sync_info = "update";
        if (!saved.save(nullptr)) {
            s->set_error("Could not write the printer preset.");
            return -3;
        }

        Preset &registered = printers.load_preset(saved.file, saved_name, std::move(saved.config), false, saved.version);
        registered.base_id = saved.base_id;
        registered.sync_info = saved.sync_info;
        registered.is_visible = true;
        printers.select_preset_by_name(saved_name, true);
        s->detached_preset[2] = false;
        bundle.update_compatible(PresetSelectCompatibleType::Never);
        s->config.option<ConfigOptionString>("printer_settings_id", true)->value = saved_name;
        s->sliced_plate.reset();
        s->refresh_name_caches();
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("save_user_printer: ") + ex.what());
        return -3;
    }
}

static void write_legacy_user_profile(const DynamicPrintConfig &config, const fs::path &path, const std::string &name)
{
    // The path overload logs write errors without returning them. Publish a
    // selection only after the complete preset has reached disk.
    std::ostringstream contents;
    config.save_to_json(contents, name, "User", SoftFever_VERSION);
    if (const std::error_code error = write_file_atomically(path.string(), contents.str()))
        throw std::system_error(error, "Could not write user preset");
}

int orca_session_save_user_process(orca_session_t *s, const char *name)
{
    if (!s || !name || !*name)
        return -1;
    s->clear_error();
    try {
        std::string safe = orca_session::sanitize_preset_name(name);
        if (safe.empty()) {
            s->set_error("invalid preset name");
            return -2;
        }
        if (s->preset_bundle && !s->allows_catalog_name(s->preset_bundle->prints, safe)) {
            s->set_error("This preset name is unavailable in this account.");
            return -2;
        }
        ensure_default_config(s);
        fs::path dir = s->user_process_dir();
        fs::create_directories(dir);
        fs::path path = dir / (safe + ".json");
        DynamicPrintConfig scoped;
        scoped.apply_only(s->config, Preset::print_options(), true);
        write_legacy_user_profile(scoped, path, safe);
        s->scan_user_process_presets();
        s->refresh_name_caches();
        s->selected_process_cache = safe;
        s->active_process_from_user = true;
        s->detached_preset[0] = false;
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("save_user_process: ") + ex.what());
        return -3;
    } catch (...) {
        s->set_error("save_user_process: unknown error");
        return -3;
    }
}

int orca_session_user_process_count(orca_session_t *s)
{
    if (!s)
        return 0;
    return int((s->catalog_owner && s->preset_bundle ? s->scoped_user_process_names : s->user_process_names).size());
}

const char *orca_session_user_process_name(orca_session_t *s, int index)
{
    if (!s || index < 0)
        return nullptr;
    const auto &names = s->catalog_owner && s->preset_bundle ? s->scoped_user_process_names : s->user_process_names;
    return size_t(index) < names.size() ? names[size_t(index)].c_str() : nullptr;
}

int orca_session_save_user_filament(orca_session_t *s, const char *name)
{
    if (!s || !name || !*name)
        return -1;
    s->clear_error();
    try {
        std::string safe = orca_session::sanitize_preset_name(name);
        if (safe.empty()) {
            s->set_error("invalid filament name");
            return -2;
        }
        if (s->preset_bundle && !s->allows_catalog_name(s->preset_bundle->filaments, safe)) {
            s->set_error("This preset name is unavailable in this account.");
            return -2;
        }
        ensure_default_config(s);
        fs::path dir = s->user_filament_dir();
        fs::create_directories(dir);
        fs::path path = dir / (safe + ".json");
        DynamicPrintConfig scoped;
        scoped.apply_only(s->config, Preset::filament_options(), true);
        normalize_first_filament(scoped, s->config);
        write_legacy_user_profile(scoped, path, safe);
        s->scan_user_filament_presets();
        s->refresh_name_caches();
        s->selected_filament_cache = safe;
        s->active_filament_from_user = true;
        s->detached_preset[1] = false;
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("save_user_filament: ") + ex.what());
        return -3;
    } catch (...) {
        s->set_error("save_user_filament: unknown error");
        return -3;
    }
}

int orca_session_user_filament_count(orca_session_t *s)
{
    if (!s)
        return 0;
    return int((s->catalog_owner && s->preset_bundle ? s->scoped_user_filament_names : s->user_filament_names).size());
}

const char *orca_session_user_filament_name(orca_session_t *s, int index)
{
    if (!s || index < 0)
        return nullptr;
    const auto &names = s->catalog_owner && s->preset_bundle ? s->scoped_user_filament_names : s->user_filament_names;
    return size_t(index) < names.size() ? names[size_t(index)].c_str() : nullptr;
}

int orca_session_export_config(orca_session_t *s, const char *path)
{
    if (!s || !path || !*path)
        return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        std::string name = s->selected_process_cache.empty() ? "OrcaConfig" : s->selected_process_cache;
        s->config.save_to_json(std::string(path), name, "User", SoftFever_VERSION);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("export_config: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("export_config: unknown error");
        return -2;
    }
}

int orca_session_import_config(orca_session_t *s, const char *path)
{
    if (!s || !path || !*path)
        return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        std::map<std::string, std::string> key_values;
        std::string reason;
        ConfigSubstitutionContext ctx(ForwardCompatibilitySubstitutionRule::Enable);
        DynamicPrintConfig next_config = s->config;
        int rc = next_config.load_from_json(std::string(path), ctx, true, key_values, reason);
        if (rc != 0) {
            s->set_error(reason.empty() ? "import_config failed" : reason);
            return -2;
        }
        s->config = std::move(next_config);
        s->has_config = true;
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("import_config: ") + ex.what());
        return -3;
    } catch (...) {
        s->set_error("import_config: unknown error");
        return -3;
    }
}

int orca_session_import_user_preset(orca_session_t *s, const char *path, int kind)
{
    if (!s || !path || !*path)
        return -1;
    if (kind != 0 && kind != 1) {
        s->set_error("import_user_preset kind must be 0=process or 1=filament");
        return -2;
    }
    s->clear_error();
    try {
        fs::path src(path);
        if (!fs::exists(src) || !fs::is_regular_file(src)) {
            s->set_error("preset file not found");
            return -3;
        }
        std::string stem = src.stem().string();
        std::string safe = orca_session::sanitize_preset_name(stem.c_str());
        if (safe.empty())
            safe = kind == 0 ? "Imported Process" : "Imported Filament";
        if (s->preset_bundle && !s->allows_catalog_name(
            kind == 0 ? static_cast<const PresetCollection &>(s->preset_bundle->prints) : s->preset_bundle->filaments, safe)) {
            s->set_error("This preset name is unavailable in this account.");
            return -2;
        }
        fs::path dest_dir = kind == 0 ? s->user_process_dir() : s->user_filament_dir();
        fs::create_directories(dest_dir);
        fs::path dest = dest_dir / (safe + ".json");
        // Load via official API then re-save into user_presets catalog
        ensure_default_config(s);
        std::map<std::string, std::string> key_values;
        std::string reason;
        ConfigSubstitutionContext ctx(ForwardCompatibilitySubstitutionRule::Enable);
        int rc = s->config.load_from_json(src.string(), ctx, true, key_values, reason);
        if (rc != 0) {
            s->set_error(reason.empty() ? "import preset load failed" : reason);
            return -5;
        }
        s->has_config = true;
        s->config.save_to_json(dest.string(), safe, "User", SoftFever_VERSION);
        s->detached_preset[size_t(kind)] = false;
        if (kind == 0) {
            s->scan_user_process_presets();
            s->refresh_name_caches();
            s->selected_process_cache = safe;
            s->active_process_from_user = true;
            return 0;
        } else {
            s->scan_user_filament_presets();
            s->refresh_name_caches();
            s->selected_filament_cache = safe;
            s->active_filament_from_user = true;
            return 0;
        }
    } catch (const std::exception &ex) {
        s->set_error(std::string("import_user_preset: ") + ex.what());
        return -4;
    } catch (...) {
        s->set_error("import_user_preset: unknown error");
        return -4;
    }
}

// The desktop importer checks name conflicts in memory. A different spelling
// can reach the same file on a case-insensitive or Unicode-normalizing volume.
static void check_catalog_import_destinations(const orca_session &session, const std::string &path)
{
    if (!session.catalog_owner)
        return;
    auto &bundle = *session.preset_bundle;
    const PresetCollection *collections[] = {&bundle.printers, &bundle.prints, &bundle.filaments};
    const char *keys[] = {"printer_settings_id", "print_settings_id", "filament_settings_id"};
    const char *folders[] = {PRESET_PRINTER_NAME, PRESET_PRINT_NAME, PRESET_FILAMENT_NAME};
    std::array<std::vector<fs::path>, 3> protected_files;
    for (size_t i = 0; i < protected_files.size(); ++i)
        for (const Preset &preset : *collections[i])
            if (!session.allows_catalog_preset(*collections[i], &preset) &&
                !preset.file.empty() && fs::exists(preset.file))
                protected_files[i].emplace_back(preset.file);
    if (std::all_of(protected_files.begin(), protected_files.end(), [](const auto &files) { return files.empty(); }))
        return;

    auto check_record = [&](const nlohmann::json &record, const fs::path &bundle_dir = {}) {
        if (!record.is_object())
            return;
        const auto name = record.find("name");
        if (name == record.end() || !name->is_string())
            return;
        const auto &value = name->get_ref<const std::string &>();
        for (size_t i = 0; i < protected_files.size(); ++i) {
            if (!record.contains(keys[i]))
                continue;
            const auto inherits = record.find("inherits");
            if (inherits != record.end() && inherits->is_string()) {
                const auto &base = inherits->get_ref<const std::string &>();
                if (!base.empty() && !session.allows_catalog_preset(*collections[i], collections[i]->find_preset2(base, true)))
                    throw std::runtime_error("The inherited preset is unavailable in this account.");
            }
            const fs::path root = collections[i]->path_from_name(value, false);
            const fs::path detached = collections[i]->path_from_name(value, true);
            auto is_protected = [&](const fs::path &target) {
                return fs::exists(target) && std::any_of(protected_files[i].begin(), protected_files[i].end(),
                    [&](const fs::path &existing) { return fs::equivalent(target, existing); });
            };
            // Check both locations when the inherited base is unresolved.
            if (bundle_dir.empty() ? is_protected(root) || is_protected(detached) :
                is_protected(bundle_dir / folders[i] / root.filename()))
                throw std::runtime_error("This preset name is used by another account.");
            return;
        }
    };

    if (is_json_file(path)) {
        std::ifstream input(path, std::ios::binary);
        check_record(nlohmann::json::parse(input, nullptr, false));
        return;
    }
    if (!boost::iends_with(path, ".zip") && !boost::iends_with(path, ".orca_printer") &&
        !boost::iends_with(path, ".orca_filament") && !boost::iends_with(path, ".orca_bundle"))
        return;

    struct ZipReader {
        mz_zip_archive archive{};
        bool open{false};
        ~ZipReader() { if (open) close_zip_reader(&archive); }
    } zip;
    zip.open = open_zip_reader(&zip.archive, path);
    if (!zip.open)
        throw std::runtime_error("Could not read the preset archive.");

    // Read ZIP members incrementally so bed assets are not copied into memory.
    struct ZipEntryStream : std::streambuf {
        std::unique_ptr<mz_zip_reader_extract_iter_state, decltype(&mz_zip_reader_extract_iter_free)> reader;
        std::array<char, 4096> buffer{};
        ZipEntryStream(mz_zip_archive &archive, mz_uint index)
            : reader(mz_zip_reader_extract_iter_new(&archive, index, 0), mz_zip_reader_extract_iter_free) {}
        int_type underflow() override {
            const size_t count = reader ? mz_zip_reader_extract_iter_read(reader.get(), buffer.data(), buffer.size()) : 0;
            setg(buffer.data(), buffer.data(), buffer.data() + count);
            return count ? traits_type::to_int_type(buffer.front()) : traits_type::eof();
        }
    };
    auto read_record = [&](mz_uint index) {
        ZipEntryStream buffer(zip.archive, index);
        if (!buffer.reader)
            throw std::runtime_error("Could not read a preset archive entry.");
        std::istream input(&buffer);
        return nlohmann::json::parse(input, nullptr, false);
    };
    fs::path bundle_dir;
    const int metadata_index = mz_zip_reader_locate_file(&zip.archive, BUNDLE_STRUCTURE_JSON_NAME, nullptr,
                                                        MZ_ZIP_FLAG_CASE_SENSITIVE | MZ_ZIP_FLAG_IGNORE_PATH);
    if (metadata_index >= 0) {
        const auto metadata = read_record(mz_uint(metadata_index));
        const auto id = metadata.is_object() ? metadata.find("id") : metadata.end();
        if (id != metadata.end() && id->is_string() && !id->get_ref<const std::string &>().empty())
            bundle_dir = fs::path(session.data_dir_path) / PRESET_USER_DIR / DEFAULT_USER_FOLDER_NAME /
                PRESET_LOCAL_DIR / id->get_ref<const std::string &>();
    }
    const mz_uint count = mz_zip_reader_get_num_files(&zip.archive);
    for (mz_uint i = 0; i < count; ++i)
        if (int(i) != metadata_index && !mz_zip_reader_is_file_a_directory(&zip.archive, i)) {
            const auto record = read_record(i);
            // A malformed manifest can send a preset through the default route.
            check_record(record);
            if (!bundle_dir.empty())
                check_record(record, bundle_dir);
        }
}

// Keep document imports in the official preset catalog. Session overlays are
// intentionally separate: importing a filament must not replace printer settings.
int orca_session_import_preset_catalog(orca_session_t *s, const char *path)
{
    if (!s || !path || !s->preset_bundle || !s->presets_loaded)
        return -1;
    s->clear_error();
    try {
        check_catalog_import_destinations(*s, path);
        // The upstream importer can return early with bundle reads paused.
        struct ResumeReads {
            PresetBundleMetadata &metadata;
            ~ResumeReads() { metadata.UnpauseRead(); }
        } resume{s->preset_bundle->bundles};
        std::vector<std::string> files{path};
        AppConfig config;
        auto &bundle = *s->preset_bundle;
        bundle.import_presets(files, [&](const std::string &name) {
            if (!s->catalog_owner)
                return 3;
            // The desktop callback only provides the canonical name. Keep
            // checking every conflict instead of enabling "overwrite all".
            return s->allows_catalog_name(bundle.prints, name) &&
                   s->allows_catalog_name(bundle.filaments, name) &&
                   s->allows_catalog_name(bundle.printers, name) ? 1 : 0;
        }, ForwardCompatibilitySubstitutionRule::EnableSilent, config);
        s->preset_bundle->update_compatible(PresetSelectCompatibleType::Never);
        s->refresh_name_caches();
        if (files.empty()) {
            s->set_error("No presets imported. Check the preset version, type, and inherited base preset.");
            return -2;
        }
        return int(files.size());
    } catch (const std::exception &ex) {
        s->set_error(std::string("import preset catalog: ") + ex.what());
        return -3;
    }
}

static std::vector<LegacyUserFilamentPreset> local_filament_migration_candidates(orca_session &session)
{
    // The official backup covers user/, while legacy iOS full-config overlays
    // in user_presets/ have no inherited compatibility to migrate.
    const fs::path user = fs::path(session.data_dir_path) / PRESET_USER_DIR;
    if (fs::is_symlink(fs::symlink_status(user)))
        throw std::runtime_error("The local user presets folder is a symbolic link");
    const fs::path folder = user / DEFAULT_USER_FOLDER_NAME / PRESET_FILAMENT_NAME;
    if (fs::is_symlink(fs::symlink_status(folder.parent_path())) || fs::is_symlink(fs::symlink_status(folder)))
        throw std::runtime_error("The local filament presets folder is a symbolic link");
    if (!fs::is_directory(folder))
        return {};

    // The desktop scanner reads each eligible preset file, so reject links
    // before it reads local catalog contents.
    for (const fs::directory_entry &entry : fs::directory_iterator(folder))
        if (fs::is_symlink(entry.symlink_status()))
            throw std::runtime_error("The local filament presets folder contains a symbolic link");

    auto candidates = session.preset_bundle->legacy_user_filament_presets();
    const auto &filaments = session.preset_bundle->filaments;
    candidates.erase(std::remove_if(candidates.begin(), candidates.end(), [&](const LegacyUserFilamentPreset &candidate) {
        const Preset *preset = filaments.find_preset(candidate.preset);
        return !preset || !preset->user_id.empty() || !preset->setting_id.empty()
            || fs::path(candidate.file).parent_path().lexically_normal() != folder.lexically_normal();
    }), candidates.end());
    return candidates;
}

static bool same_filament_migration(const LegacyUserFilamentPreset &first, const LegacyUserFilamentPreset &second)
{
    return std::tie(first.preset, first.parent, first.inherits, first.file, first.printers, first.compatible_printers)
        == std::tie(second.preset, second.parent, second.inherits, second.file, second.printers, second.compatible_printers);
}

const char *orca_session_filament_preset_migration(orca_session_t *s, int apply)
{
    if (!s || !s->presets_loaded || !s->preset_bundle)
        return nullptr;
    s->clear_error();
    // A session owns this directory, but libslic3r uses process-wide paths.
    if (s->data_dir_path.empty() || s->data_dir_path != data_dir() || s->resources_path != resources_dir()) {
        s->filament_migration_preview.clear();
        s->set_error("The active preset catalog changed.");
        return nullptr;
    }
    const auto report = [&](const nlohmann::json &value) {
        s->filament_migration_json = value.dump();
        return s->filament_migration_json.c_str();
    };
    try {
        const fs::path mapping = fs::path(s->resources_path) / "info" / "legacy_compatible_printers.json";
        if (!fs::is_regular_file(mapping))
            throw std::runtime_error("The bundled filament compatibility table is missing");
        if (!apply) {
            s->filament_migration_preview = local_filament_migration_candidates(*s);
            auto items = nlohmann::json::array();
            for (const LegacyUserFilamentPreset &candidate : s->filament_migration_preview)
                items.push_back({{"name", candidate.preset}, {"parent", candidate.parent}, {"printers", candidate.printers}});
            return report({{"state", "review"}, {"presets", std::move(items)}});
        }

        // A reviewed plan is single-use. Check it again under the same
        // user-preset lock held until the backup and all writes finish.
        auto approved = std::move(s->filament_migration_preview);
        s->filament_migration_preview.clear();
        if (approved.empty())
            return report({{"state", "stale"}});
        InstanceLock lock(user_presets_lock_path());
        if (!lock.locked())
            return report({{"state", "busy"}});
        const auto current = local_filament_migration_candidates(*s);
        if (!std::equal(approved.begin(), approved.end(), current.begin(), current.end(), same_filament_migration))
            return report({{"state", "stale"}});

        const fs::path backup_zip = fs::path(s->data_dir_path) /
            fs::unique_path("filament_preset_migration_%%%%%%%%-%%%%%%%%_backup.zip");
        const auto result = s->preset_bundle->migrate_legacy_user_filament_presets(current, backup_zip.string(), false);
        if (result.backup.empty())
            return report({{"state", "backupFailed"}});
        if (!result.locked)
            return report({{"state", "busy"}, {"backup", backup_zip.filename().string()}});
        s->preset_bundle->update_compatible(PresetSelectCompatibleType::Never);
        s->refresh_name_caches();
        return report({{"state", "finished"}, {"backup", backup_zip.filename().string()}, {"failed", result.failed}});
    } catch (const std::exception &error) {
        s->filament_migration_preview.clear();
        s->set_error(error.what());
        return nullptr;
    }
}

int orca_session_import_cloud_presets(orca_session_t *s, const char *path, const char *user_id)
{
    if (!s || !path || !user_id || !*user_id || !s->preset_bundle || !s->presets_loaded)
        return -1;
    s->clear_error();
    if (s->catalog_owner && *s->catalog_owner != user_id) {
        s->set_error("This preset import is for a different account.");
        return -1;
    }
    try {
        std::ifstream input(path);
        nlohmann::json payload;
        input >> payload;
        if (!payload.is_array())
            throw std::runtime_error("Expected a cloud preset array");
        auto &bundle = *s->preset_bundle;
        bundle.update_user_presets_directory(DEFAULT_USER_FOLDER_NAME);
        PresetsConfigSubstitutions substitutions;
        auto import_record = [&](const nlohmann::json &record) -> bool {
            const auto &content = record.at("content");
            const std::string id = record.at("id").get<std::string>();
            if (!content.is_object() || id.empty())
                throw std::runtime_error("Invalid cloud preset");
            // Older sync records can carry the owner in their content.
            // Confirm explicit ownership before registering or writing the preset.
            for (const auto *source : {&record, &content}) {
                const auto owner = source->find("user_id");
                if (owner == source->end() || owner->is_null())
                    continue;
                const auto value = owner->get<std::string>();
                if (!value.empty() && value != "null" && value != user_id)
                    throw std::runtime_error("Cloud preset belongs to another account");
            }
            const std::string name = content.value("name", record.value("name", std::string()));
            const std::string type = content.value("type", std::string());
            PresetCollection *collection = nullptr;
            if (type == "printer" || type == "machine") collection = &bundle.printers;
            else if (type == "filament") collection = &bundle.filaments;
            else if (type == "print" || type == "process") collection = &bundle.prints;
            if (!collection || name.empty() || name.find_first_of("/\\") != std::string::npos || name == "." || name == "..")
                throw std::runtime_error("Invalid cloud preset name or type");
            const std::string inherits = content.value("inherits", std::string());
            if (!inherits.empty()) {
                const Preset *parent = collection->find_preset2(inherits, true);
                if (!parent)
                    return false;
                if (!s->allows_catalog_preset(*collection, parent))
                    throw std::runtime_error("The inherited preset is unavailable in this account.");
            }
            const Preset *existing = collection->find_preset(name, false, true);
            const bool adopts_local = record.value("adopt_local", false);
            const bool adopting = existing && adopts_local && existing->is_user() && existing->user_id.empty();
            // A legacy mobile preset is selected ahead of the native catalog by
            // name. Do not silently make an unrelated local file shadow a new
            // cloud record or let it inherit that record's sync identity.
            const bool shadows_legacy = !existing && !adopts_local &&
                ((collection == &bundle.prints && fs::is_regular_file(s->user_process_dir() / (name + ".json"))) ||
                 (collection == &bundle.filaments && fs::is_regular_file(s->user_filament_dir() / (name + ".json"))));
            if (shadows_legacy)
                throw std::runtime_error("Cloud preset conflicts with a local preset: " + name);
            // An incoming record can omit inherits. Check the existing ancestry
            // before a Cloud upload identity is allowed to adopt a local preset.
            if (existing && (!s->allows_catalog_preset(*collection, existing) ||
                             !existing->is_user() || existing->name != name ||
                             (!adopting && (existing->setting_id != id || existing->user_id != user_id))))
                throw std::runtime_error("Cloud preset conflicts with a local preset: " + name);
            if (s->catalog_owner && !existing &&
                (fs::exists(collection->path_from_name(name, false)) || fs::exists(collection->path_from_name(name, true))))
                throw std::runtime_error("This preset name is unavailable in this account.");
            std::map<std::string, std::string> values;
            for (auto item = content.begin(); item != content.end(); ++item) {
                if (!is_printer_connection_option(item.key()))
                    values[item.key()] = item.value().is_string() ? item.value().get<std::string>() : item.value().dump();
            }
            values["setting_id"] = id;
            values["user_id"] = user_id;
            values["updated_time"] = std::to_string(record.value("updated_time", int64_t(0)));
            collection->load_user_preset(name, values, substitutions,
                ForwardCompatibilitySubstitutionRule::EnableSilent, PresetOrigin(PresetOrigin::Kind::User));
            Preset *preset = collection->find_preset(name, false, true);
            if (adopting && preset && preset->setting_id == id && preset->user_id.empty())
                preset->user_id = user_id;
            if (!preset || preset->setting_id != id || preset->user_id != user_id)
                throw std::runtime_error("Could not load cloud preset: " + name);
            if (preset->file.empty())
                preset->file = collection->path_from_name(name, inherits.empty());
            if (!preset->save(nullptr))
                throw std::runtime_error("Could not save cloud preset: " + name);
            if (collection->get_selected_preset_name() == name)
                collection->select_preset_by_name(name, true);
            return true;
        };

        std::vector<const nlohmann::json *> pending;
        for (const auto &record : payload)
            pending.push_back(&record);
        int loaded = 0;
        size_t skipped = 0;
        std::string first_error;
        while (!pending.empty()) {
            const size_t previous_count = pending.size();
            for (auto it = pending.begin(); it != pending.end();) {
                try {
                    if (!import_record(**it)) {
                        ++it;
                        continue;
                    }
                    ++loaded;
                } catch (const std::exception &ex) {
                    ++skipped;
                    if (first_error.empty())
                        first_error = ex.what();
                }
                it = pending.erase(it);
            }
            if (pending.size() == previous_count) {
                skipped += pending.size();
                if (first_error.empty())
                    first_error = "Cloud presets have missing or cyclic inherited base presets";
                break;
            }
        }
        bundle.normalize_compatible_presets();
        bundle.update_compatible(PresetSelectCompatibleType::Never);
        s->refresh_name_caches();
        if (skipped > 0)
            s->set_error(Slic3r::format(_u8L("Could not import %1% of the cloud presets."), skipped) + " " + first_error);
        return loaded == 0 && skipped > 0 ? -3 : loaded;
    } catch (const std::exception &ex) {
        s->refresh_name_caches();
        s->set_error(std::string("cloud preset import: ") + ex.what());
        return -3;
    }
}

static nlohmann::json user_profiles_for_export(orca_session_t *s)
{
    nlohmann::json records = nlohmann::json::array();
    auto add_collection = [&](PresetCollection &collection, const char *type) {
        for (const Preset &preset : collection) {
            if (!preset.is_user() || preset.is_default || preset.is_system || preset.is_project_embedded ||
                !s->allows_catalog_preset(collection, &preset))
                continue;
            std::ostringstream encoded;
            preset.config.save_to_json(encoded, get_preset_bare_name(preset.name), "User", preset.version.to_string());
            auto content = nlohmann::json::parse(encoded.str());
            content["type"] = type;
            if (!preset.filament_id.empty())
                content["filament_id"] = preset.filament_id;
            for (auto item = content.begin(); item != content.end();) {
                if (is_printer_connection_option(item.key())) item = content.erase(item);
                else ++item;
            }
            records.push_back({{"id", preset.setting_id}, {"name", get_preset_bare_name(preset.name)},
                {"user_id", preset.user_id}, {"updated_time", preset.updated_time}, {"content", content}});
        }
    };
    add_collection(s->preset_bundle->printers, "printer");
    add_collection(s->preset_bundle->filaments, "filament");
    add_collection(s->preset_bundle->prints, "print");
    auto add_legacy = [&](const fs::path &directory, PresetCollection &collection, const char *type) {
        if (!fs::is_directory(directory)) return;
        for (fs::directory_iterator it(directory), end; it != end; ++it) {
            if (!fs::is_regular_file(it->path()) || it->path().extension() != ".json") continue;
            const std::string name = it->path().stem().string();
            if (!s->allows_catalog_name(collection, name)) continue;
            DynamicPrintConfig config;
            ConfigSubstitutionContext substitutions(ForwardCompatibilitySubstitutionRule::EnableSilent);
            std::map<std::string, std::string> values;
            std::string reason;
            if (config.load_from_json(it->path().string(), substitutions, true, values, reason) != 0)
                throw std::runtime_error("Could not export local preset: " + it->path().stem().string());
            Preset::remove_invalid_keys(config, collection.default_preset_for(config).config);
            config.set_key_value("inherits", new ConfigOptionString(""));
            std::ostringstream encoded;
            config.save_to_json(encoded, name, "User", SoftFever_VERSION);
            auto content = nlohmann::json::parse(encoded.str());
            content["type"] = type;
            const Preset *existing = collection.find_preset(name, false);
            // Legacy saved edits take precedence over the catalog version.
            records.erase(std::remove_if(records.begin(), records.end(), [&](const auto &record) {
                return record["name"] == name && record["content"]["type"] == type;
            }), records.end());
            records.push_back({{"id", existing ? existing->setting_id : ""}, {"name", name},
                {"user_id", existing ? existing->user_id : ""}, {"updated_time", existing ? existing->updated_time : 0}, {"content", content}});
        }
    };
    add_legacy(s->user_process_dir(), s->preset_bundle->prints, "print");
    add_legacy(s->user_filament_dir(), s->preset_bundle->filaments, "filament");
    return records;
}

int orca_session_export_user_profiles(orca_session_t *s, const char *path)
{
    if (!s || !path || !s->preset_bundle || !s->presets_loaded)
        return -1;
    s->clear_error();
    try {
        const auto records = user_profiles_for_export(s);
        std::ofstream output(path);
        output << records.dump(2);
        if (!output.good()) throw std::runtime_error("Could not write user profile export");
        return int(records.size());
    } catch (const std::exception &ex) {
        s->set_error(std::string("export user profiles: ") + ex.what());
        return -3;
    }
}

int orca_session_export_preset_bundle(orca_session_t *s, const char *path)
{
    if (!s || !path || !*path || !s->preset_bundle || !s->presets_loaded)
        return -1;
    s->clear_error();
    try {
        auto records = user_profiles_for_export(s);
        if (records.empty())
            return 0;

        using ProfileKey = std::pair<std::string, std::string>;
        std::set<ProfileKey> remaining;
        for (const auto &record : records)
            remaining.emplace(record["content"]["type"], record["name"]);

        auto &bundle = *s->preset_bundle;
        for (auto &record : records) {
            auto &content = record["content"];
            const std::string type = content["type"];
            const std::string name = record["name"];
            const auto &collection = type == "printer" ? static_cast<const PresetCollection &>(bundle.printers) :
                type == "filament" ? bundle.filaments : bundle.prints;
            const std::string inherits = content.value("inherits", std::string());
            const Preset *parent = inherits.empty() ? nullptr : collection.find_preset(inherits, false);
            if (!inherits.empty() && !remaining.count({type, inherits}) && (!parent || !parent->is_system))
                content["inherits"] = "";
            // The desktop ZIP importer identifies profile scope from its settings ID.
            if (type == "printer") content["printer_settings_id"] = name;
            else if (type == "filament") content["filament_settings_id"] = nlohmann::json::array({name});
            else content["print_settings_id"] = name;
        }

        struct Archive {
            fs::path temporary;
            MZ_Archive writer;
            bool open{false};
            ~Archive() {
                if (open) close_zip_writer(&writer.arch);
                boost::system::error_code ec;
                fs::remove(temporary, ec);
            }
        } zip{fs::path(path).parent_path() / fs::unique_path("orca-presets-%%%%%%%%.tmp"), MZ_Archive()};
        zip.open = open_zip_writer(&zip.writer.arch, zip.temporary.string());
        if (!zip.open)
            throw std::runtime_error("Could not create the preset archive");
        int count = 0;
        while (!remaining.empty()) {
            const int previous = count;
            for (const auto &record : records) {
                const auto &content = record["content"];
                const std::string type = content["type"];
                const ProfileKey key(type, record["name"]);
                if (!remaining.count(key) || remaining.count({type, content.value("inherits", std::string())}))
                    continue;
                const std::string filename = type + "/" + std::to_string(count + 1) + ".json";
                const std::string body = content.dump(2);
                if (!mz_zip_writer_add_mem(&zip.writer.arch, filename.c_str(), body.data(), body.size(), MZ_DEFAULT_COMPRESSION))
                    throw std::runtime_error("Could not write a preset to the archive");
                remaining.erase(key);
                ++count;
            }
            if (count == previous)
                throw std::runtime_error("Preset archive contains cyclic inheritance");
        }
        const bool finalized = mz_zip_writer_finalize_archive(&zip.writer.arch);
        zip.open = false;
        if (!close_zip_writer(&zip.writer.arch) || !finalized)
            throw std::runtime_error("Could not finish the preset archive");
        fs::rename(zip.temporary, path);
        return count;
    } catch (const std::exception &ex) {
        s->set_error(std::string("export preset archive: ") + ex.what());
        return -2;
    }
}

int orca_session_clone_grid(orca_session_t *s, int index, int nx, int ny, float spacing_mm)
{
    if (!s || !s->has_model || index < 0 || index >= int(s->model.objects.size()))
        return -1;
    if (nx < 1 || ny < 1 || nx > 20 || ny > 20) {
        s->set_error("clone_grid: nx/ny must be 1..20");
        return -2;
    }
    s->clear_error();
    try {
        ModelObject *src = s->model.objects[size_t(index)];
        if (!src)
            return -3;
        const float spacing = spacing_mm > 0.f ? spacing_mm : 15.f;
        s->sliced_plate.reset();
        // Keep original at (0,0) relative offsets; add (nx*ny - 1) clones
        for (int iy = 0; iy < ny; ++iy) {
            for (int ix = 0; ix < nx; ++ix) {
                if (ix == 0 && iy == 0)
                    continue;
                ModelObject *dup = s->model.add_object(*src);
                if (!dup)
                    continue;
                const Vec3d delta(double(ix) * spacing, double(iy) * spacing, 0.0);
                for (ModelInstance *inst : dup->instances) {
                    if (!inst) continue;
                    inst->set_offset(inst->get_offset() + delta);
                }
                dup->name = src->name + " [" + std::to_string(ix) + "," + std::to_string(iy) + "]";
                dup->invalidate_bounding_box();
                dup->ensure_on_bed();
            }
        }
        // Nest onto bed if many clones (reuse official arrange path)
        try {
            Points bedpts = get_bed_shape(s->config);
            if (bedpts.size() >= 3) {
                BoundingBox bedbb = get_extents(bedpts);
                arrangement::ArrangeParams params;
                params.min_obj_distance = scaled(6.);
                params.accuracy = 0.65f;
                params.parallel = true;
                auto vfn = [](arrangement::ArrangePolygon &ap) {
                    if (ap.bed_idx == arrangement::UNARRANGED)
                        ap.bed_idx = 0;
                };
                arrange_objects(s->model, bedbb, params, vfn);
                for (ModelObject *obj : s->model.objects) {
                    if (!obj) continue;
                    obj->invalidate_bounding_box();
                    obj->ensure_on_bed();
                }
            }
        } catch (...) {
            // arrange optional — grid offsets still valid
        }
        // Object graph changed — invalidate explode baseline
        s->has_explode_baseline = false;
        s->explode_baseline_offsets.clear();
        s->explode_factor_current = 0.f;
        return int(s->model.objects.size());
    } catch (const std::exception &ex) {
        s->set_error(std::string("clone_grid: ") + ex.what());
        return -4;
    } catch (...) {
        s->set_error("clone_grid: unknown error");
        return -4;
    }
}

// ---------------------------------------------------------------------------
// Assembly explode / collapse and model creation
// ---------------------------------------------------------------------------

static void bed_center_xy(orca_session_t *s, double &bed_cx, double &bed_cy)
{
    bed_cx = 110.0;
    bed_cy = 110.0;
    if (!s) return;
    if (const ConfigOptionPoints *pa = s->config.option<ConfigOptionPoints>("printable_area")) {
        if (!pa->values.empty()) {
            BoundingBoxf bedbb;
            for (const Vec2d &p : pa->values)
                bedbb.merge(Vec2d(p.x(), p.y()));
            bed_cx = (bedbb.min.x() + bedbb.max.x()) * 0.5;
            bed_cy = (bedbb.min.y() + bedbb.max.y()) * 0.5;
        }
    }
}

static void save_explode_baseline(orca_session_t *s)
{
    s->explode_baseline_offsets.clear();
    s->explode_baseline_offsets.reserve(s->model.objects.size());
    for (ModelObject *obj : s->model.objects) {
        std::vector<Vec3d> inst_offs;
        if (obj) {
            inst_offs.reserve(obj->instances.size());
            for (ModelInstance *inst : obj->instances) {
                if (inst)
                    inst_offs.push_back(inst->get_offset());
                else
                    inst_offs.push_back(Vec3d::Zero());
            }
        }
        s->explode_baseline_offsets.push_back(std::move(inst_offs));
    }
    s->has_explode_baseline = true;
}

static void restore_explode_baseline(orca_session_t *s)
{
    if (!s->has_explode_baseline)
        return;
    const size_t n = std::min(s->model.objects.size(), s->explode_baseline_offsets.size());
    for (size_t oi = 0; oi < n; ++oi) {
        ModelObject *obj = s->model.objects[oi];
        if (!obj) continue;
        const auto &offs = s->explode_baseline_offsets[oi];
        const size_t ni = std::min(obj->instances.size(), offs.size());
        for (size_t ii = 0; ii < ni; ++ii) {
            if (ModelInstance *inst = obj->instances[ii])
                inst->set_offset(offs[ii]);
        }
        obj->invalidate_bounding_box();
        obj->ensure_on_bed();
    }
    s->explode_factor_current = 0.f;
}

int orca_session_explode_objects(orca_session_t *s, float factor, float spacing_mm)
{
    if (!s || !s->has_model || s->model.objects.empty())
        return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        const float spacing = spacing_mm > 0.f ? spacing_mm : 20.f;
        const float f = factor;

        // Collapse → restore baseline offsets
        if (f <= 0.001f) {
            if (s->has_explode_baseline) {
                s->sliced_plate.reset();
                restore_explode_baseline(s);
            }
            return 0;
        }

        s->sliced_plate.reset();
        // Save baseline on first explode (or when object count changed)
        if (!s->has_explode_baseline
            || s->explode_baseline_offsets.size() != s->model.objects.size()) {
            // If re-exploding after partial edits with mismatched baseline, use current as new base
            save_explode_baseline(s);
        } else if (s->explode_factor_current > 0.001f) {
            // Already exploded — restore first so we re-apply from original layout
            restore_explode_baseline(s);
            // restore clears factor; re-mark baseline still valid
            s->has_explode_baseline = true;
        }

        double bed_cx = 110.0, bed_cy = 110.0;
        bed_center_xy(s, bed_cx, bed_cy);

        const size_t n = s->model.objects.size();
        if (n == 0)
            return 0;

        for (size_t i = 0; i < n; ++i) {
            ModelObject *obj = s->model.objects[i];
            if (!obj || obj->instances.empty())
                continue;

            // Radial offset: factor * index * spacing around bed center
            const double radius = double(f) * double(i) * double(spacing);
            const double angle = (n > 1)
                ? (2.0 * M_PI * double(i) / double(n))
                : 0.0;
            const double tx = bed_cx + radius * std::cos(angle);
            const double ty = bed_cy + radius * std::sin(angle);

            // Move first instance so object AABB center XY lands on (tx, ty)
            ModelInstance *inst0 = obj->instances[0];
            if (!inst0) continue;
            obj->invalidate_bounding_box();
            BoundingBoxf3 bb = obj->instance_bounding_box(0, /*dont_translate=*/false);
            const Vec3d cur_c = bb.center();
            const Vec3d delta(tx - cur_c.x(), ty - cur_c.y(), 0.0);
            for (ModelInstance *inst : obj->instances) {
                if (!inst) continue;
                inst->set_offset(inst->get_offset() + delta);
            }
            obj->invalidate_bounding_box();
            obj->ensure_on_bed();
        }
        s->explode_factor_current = f;
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("explode_objects: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("explode_objects: unknown error");
        return -2;
    }
}

int orca_session_add_box(
    orca_session_t *s, const char *name,
    float size_x, float size_y, float size_z)
{
    if (!s)
        return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        const double sx = std::max(0.5, double(size_x > 0.f ? size_x : 40.f));
        const double sy = std::max(0.5, double(size_y > 0.f ? size_y : 10.f));
        const double sz = std::max(0.5, double(size_z > 0.f ? size_z : 2.f));
        TriangleMesh mesh = make_cube(sx, sy, sz);
        // Center cube on origin in XY, bottom on Z=0
        mesh.translate(float(-sx * 0.5), float(-sy * 0.5), 0.f);

        const char *obj_name = (name && name[0]) ? name : "Text plate";
        s->sliced_plate.reset();
        ModelObject *obj = s->model.add_object(obj_name, "", std::move(mesh));
        if (!obj) {
            s->set_error("add_box: failed to create object");
            return -2;
        }
        if (obj->instances.empty())
            obj->add_instance();
        // Place near bed center
        double bed_cx = 110.0, bed_cy = 110.0;
        bed_center_xy(s, bed_cx, bed_cy);
        for (ModelInstance *inst : obj->instances) {
            if (!inst) continue;
            inst->set_offset(Vec3d(bed_cx, bed_cy, 0.0));
        }
        obj->invalidate_bounding_box();
        obj->ensure_on_bed();
        s->has_model = true;
        s->has_explode_baseline = false;
        s->explode_baseline_offsets.clear();
        s->explode_factor_current = 0.f;
        return int(s->model.objects.size()) - 1;
    } catch (const std::exception &ex) {
        s->set_error(std::string("add_box: ") + ex.what());
        return -3;
    } catch (...) {
        s->set_error("add_box: unknown error");
        return -3;
    }
}

int orca_session_add_primitive(orca_session_t *s, int kind, float x, float y, float z)
{
    if (!s || kind < 0 || kind > 5 || !std::isfinite(x) || !std::isfinite(y) || !std::isfinite(z) ||
        x <= 0 || y <= 0 || z <= 0)
        return -1;
    s->clear_error();
    try {
        ensure_default_config(s);
        const auto step = [](double radius) {
            return std::clamp(2. * std::acos(1. - std::min(1., 0.002 / radius)),
                              2. * M_PI / 720., 2. * M_PI / 16.);
        };
        TriangleMesh mesh;
        const double radius = 0.5 * x;
        if (kind == 0) mesh = TriangleMesh(its_make_cube(x, y, z));
        else if (kind == 1 || kind == 5) mesh = TriangleMesh(its_make_cylinder(radius, z, step(radius)));
        else if (kind == 2) mesh = TriangleMesh(its_make_sphere(radius, step(radius)));
        else if (kind == 3) mesh = TriangleMesh(its_make_cone(radius, z, step(radius)));
        else {
            const double tube = 0.5 * y;
            mesh = TriangleMesh(its_make_torus(radius + tube, tube, step(radius + 2. * tube), step(tube)));
        }
        static const char *names[] = {"Cube", "Cylinder", "Sphere", "Cone", "Torus", "Disc"};
        s->sliced_plate.reset();
        ModelObject *obj = s->model.add_object(names[kind], "", std::move(mesh));
        obj->add_instance();
        double cx, cy;
        bed_center_xy(s, cx, cy);
        const Vec3d center = obj->instance_bounding_box(0).center();
        obj->instances.front()->set_offset(Vec3d(cx - center.x(), cy - center.y(), 0.));
        obj->invalidate_bounding_box();
        obj->ensure_on_bed();
        s->has_model = true;
        s->has_explode_baseline = false;
        s->explode_baseline_offsets.clear();
        s->explode_factor_current = 0.f;
        return int(s->model.objects.size()) - 1;
    } catch (const std::exception &ex) {
        s->set_error(std::string("add_primitive: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("add_primitive: unknown error");
        return -2;
    }
}

int orca_session_add_text(orca_session_t *s, const char *utf8, float font_height, float thickness)
{
    if (!s) return -1;
    s->clear_error();
    // Use the same font height and extrusion depth limits as the desktop emboss gizmo.
    if (!std::isfinite(font_height) || font_height < 0.1f || font_height > 1000.f ||
        !std::isfinite(thickness) || thickness < 0.01f || thickness > 10000.f) {
        s->set_error(_u8L("Enter a font height from 0.1 to 1000 mm and a thickness from 0.01 to 10000 mm"));
        return -1;
    }
    try {
        const std::string text = utf8 ? utf8 : "";
        if (text.find_first_not_of(" \t\r\n") == std::string::npos) {
            s->set_error(_u8L("Enter text to add to the plate"));
            return -1;
        }
        if (boost::nowide::narrow(boost::nowide::widen(text)) != text) {
            s->set_error(_u8L("The text is not valid UTF-8"));
            return -1;
        }

        const fs::path font_path = fs::path(s->resources_path) / "fonts" / "NanumGothic-Regular.ttf";
        if (s->resources_path.empty() || !fs::is_regular_file(font_path) || fs::file_size(font_path) == 0) {
            s->set_error(_u8L("The bundled text font is unavailable"));
            return -2;
        }
        Emboss::FontFileWithCache font(Emboss::create_font_file(font_path.string().c_str()));
        if (!font.has_value()) {
            s->set_error(_u8L("The bundled text font could not be loaded"));
            return -2;
        }
        bool unsupported_character = false;
        Emboss::create_range_text(text, *font.font_file, 0, &unsupported_character);
        if (unsupported_character) {
            s->set_error(_u8L("The bundled font does not support one or more characters in the text"));
            return -1;
        }

        const FontProp properties(font_height);
        const auto shape = Emboss::text2shapes(font, text.c_str(), properties);
        if (shape.expolygons.empty()) {
            s->set_error(_u8L("The text has no printable outlines"));
            return -1;
        }
        const double scale = Emboss::get_text_shape_scale(properties, *font.font_file);
        const Emboss::ProjectScale projection(std::make_unique<Emboss::ProjectZ>(thickness / scale), scale);
        TriangleMesh mesh(Emboss::polygons2model(shape.expolygons, projection));
        const float volume = mesh.volume();
        if (mesh.empty() || !std::isfinite(volume) || volume == 0 || mesh.stats().open_edges != 0) {
            s->set_error(_u8L("The text could not be made into a solid mesh"));
            return -2;
        }
        if (volume < 0) mesh.flip_triangles();

        double cx, cy;
        bed_center_xy(s, cx, cy);
        std::string name = text;
        std::replace_if(name.begin(), name.end(), [](char ch) { return ch == '\n' || ch == '\r' || ch == '\t'; }, ' ');
        const size_t index = s->model.objects.size();
        ScopeGuard rollback([&]() {
            if (s->model.objects.size() > index) s->model.delete_object(index);
        });
        ModelObject *object = s->model.add_object(name.c_str(), "", std::move(mesh));
        ModelInstance *instance = object->add_instance();
        const BoundingBoxf3 bounds = object->instance_bounding_box(0);
        const Vec3d center = bounds.center();
        instance->set_offset(Vec3d(cx - center.x(), cy - center.y(), -bounds.min.z()));
        object->invalidate_bounding_box();
        rollback.reset();

        s->has_model = true;
        s->has_explode_baseline = false;
        s->explode_baseline_offsets.clear();
        s->explode_factor_current = 0.f;
        invalidate_object_slice(s);
        return int(index);
    } catch (const std::exception &ex) {
        s->set_error(std::string("add_text: ") + ex.what());
        return -2;
    } catch (...) {
        s->set_error("add_text: unknown error");
        return -2;
    }
}

// Preserve desktop preset ownership instead of inferring it from display names.
int orca_session_preset_origin(orca_session_t *s, int scope, const char *name)
{
    if (!s || !s->preset_bundle || !name || scope < 0 || scope > 2) return -1;
    const PresetCollection &collection = scope == 2 ? s->preset_bundle->printers :
        scope == 1 ? s->preset_bundle->filaments : s->preset_bundle->prints;
    if (!s->allows_catalog_name(collection, name))
        return -1;
    const Preset *preset = collection.find_preset(name);
    if (preset && preset->is_user() && !preset->is_system && !preset->is_default)
        return preset->user_id.empty() ? 1 : 2;
    const auto &legacy = scope == 1 ? s->user_filament_names : s->user_process_names;
    if (scope != 2 && std::find(legacy.begin(), legacy.end(), name) != legacy.end()) return 1;
    return 0;
}

int orca_session_mesh_stats(
    orca_session_t *s, int index,
    int *facets, int *open_edges, int *parts, float *volume_mm3)
{
    if (!s || !s->has_model)
        return -1;
    s->clear_error();
    try {
        TriangleMeshStats st;
        size_t triangle_count = 0;
        auto accumulate = [&](const ModelObject &object) {
            st = st.merge(object.get_object_stl_stats());
            // get_object_stl_stats aggregates repair/volume statistics, but does
            // not populate number_of_facets. Read the actual topology instead.
            for (const ModelVolume *volume : object.volumes)
                if (volume) triangle_count += volume->mesh().facets_count();
        };
        if (index < 0) {
            for (ModelObject *obj : s->model.objects) {
                if (!obj) continue;
                accumulate(*obj);
            }
        } else {
            if (index >= int(s->model.objects.size()))
                return -2;
            ModelObject *obj = s->model.objects[size_t(index)];
            if (!obj)
                return -2;
            accumulate(*obj);
        }
        if (facets) *facets = int(triangle_count);
        if (open_edges) *open_edges = st.open_edges;
        if (parts) *parts = st.number_of_parts;
        if (volume_mm3) *volume_mm3 = st.volume;
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("mesh_stats: ") + ex.what());
        return -3;
    } catch (...) {
        s->set_error("mesh_stats: unknown error");
        return -3;
    }
}

int orca_session_repair_mesh(orca_session_t *s, int index)
{
    if (!s || !s->has_model)
        return -1;
    s->clear_error();
    try {
        std::vector<int> indices;
        if (index < 0) {
            for (int i = 0; i < int(s->model.objects.size()); ++i)
                indices.push_back(i);
        } else {
            if (index >= int(s->model.objects.size()))
                return -2;
            indices.push_back(index);
        }
        int repaired_vols = 0;
        std::string last_err;
        s->sliced_plate.reset();
        for (int oi : indices) {
            ModelObject *obj = s->model.objects[size_t(oi)];
            if (!obj) continue;
            for (ModelVolume *vol : obj->volumes) {
                if (!vol || !vol->is_model_part())
                    continue;
                TriangleMesh mesh = vol->mesh();
                MeshRepairStats stats;
                std::string err;
                if (repair_mesh(mesh, &stats, &err)) {
                    vol->set_mesh(std::move(mesh));
                    vol->calculate_convex_hull();
                    vol->invalidate_convex_hull_2d();
                    ++repaired_vols;
                } else if (!err.empty()) {
                    last_err = err;
                }
            }
            obj->invalidate_bounding_box();
            obj->ensure_on_bed();
        }
        if (repaired_vols == 0 && !last_err.empty()) {
            s->set_error(std::string("repair: ") + last_err);
            return -3;
        }
        // Success even if already manifold (0 vols changed)
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("repair_mesh: ") + ex.what());
        return -4;
    } catch (...) {
        s->set_error("repair_mesh: unknown error");
        return -4;
    }
}

int orca_session_cut_object_z(
    orca_session_t *s, int index, float z_mm, int keep_upper, int keep_lower)
{
    if (!s || !s->has_model || index < 0 || index >= int(s->model.objects.size()))
        return -1;
    if (!keep_upper && !keep_lower) {
        s->set_error("cut: keep_upper and/or keep_lower required");
        return -2;
    }
    s->clear_error();
    try {
        ModelObject *object = s->model.objects[size_t(index)];
        if (!object || object->instances.empty()) {
            s->set_error("cut: invalid object");
            return -3;
        }
        const size_t instance_idx = 0;
        const Vec3d instance_offset = object->instances[instance_idx]->get_offset();
        ModelObjectCutAttributes attrs =
            (keep_upper ? ModelObjectCutAttribute::KeepUpper : ModelObjectCutAttributes{}) |
            (keep_lower ? ModelObjectCutAttribute::KeepLower : ModelObjectCutAttributes{});
        // Official Cut plane (same as calib cut_model helper)
        Cut cut(object, int(instance_idx),
                Geometry::translation_transform(double(z_mm) * Vec3d::UnitZ() - instance_offset),
                attrs);
        const ModelObjectPtrs new_objects = cut.perform_with_plane();
        s->sliced_plate.reset();
        s->model.delete_object(size_t(index));
        for (ModelObject *mo : new_objects) {
            if (!mo) continue;
            ModelObject *added = s->model.add_object(*mo);
            if (added) {
                added->sort_volumes(true);
                added->ensure_on_bed();
            }
        }
        s->has_model = !s->model.objects.empty();
        return int(s->model.objects.size());
    } catch (const std::exception &ex) {
        s->set_error(std::string("cut_object_z: ") + ex.what());
        return -4;
    } catch (...) {
        s->set_error("cut_object_z: unknown error");
        return -4;
    }
}

static int copy_path_to_buf(orca_session_t *s, const std::string &path, char *buf, size_t buf_len)
{
    if (path.empty())
        return -3;
    if (path.size() >= buf_len) {
        s->set_error("buffer too small for path");
        return -4;
    }
    std::memcpy(buf, path.c_str(), path.size() + 1);
    return 0;
}

int orca_session_printer_cover_path(orca_session_t *s, char *buf, size_t buf_len)
{
    if (!s || !buf || buf_len == 0 || !s->preset_bundle)
        return -1;
    buf[0] = '\0';
    try {
        const Preset &pr = s->preset_bundle->printers.get_selected_preset();
        std::string model = (s->detached_preset[2] ? s->config : pr.config).opt_string("printer_model");
        std::string vendor;
        if (!s->detached_preset[2] && pr.vendor)
            vendor = pr.vendor->id.empty() ? pr.vendor->name : pr.vendor->id;
        if (model.empty())
            return -2;
        // Prefer official cover naming, then bed texture, then vendor name variants
        s->cover_path_cache.clear();
        if (!vendor.empty() && s->resolve_profile_image(vendor, model, "_cover.png", s->cover_path_cache))
            return copy_path_to_buf(s, s->cover_path_cache, buf, buf_len);
        // Vendor folder may use name instead of id
        if (!s->detached_preset[2] && pr.vendor && !pr.vendor->name.empty() && pr.vendor->name != vendor) {
            if (s->resolve_profile_image(pr.vendor->name, model, "_cover.png", s->cover_path_cache))
                return copy_path_to_buf(s, s->cover_path_cache, buf, buf_len);
        }
        // Fallback: official bed texture (often the plate logo)
        std::string tex = s->preset_bundle->get_texture_for_printer_model(model);
        if (!tex.empty() && fs::exists(tex)) {
            s->cover_path_cache = tex;
            return copy_path_to_buf(s, s->cover_path_cache, buf, buf_len);
        }
        return -3;
    } catch (...) {
        return -5;
    }
}

int orca_session_printer_bed_texture_path(orca_session_t *s, char *buf, size_t buf_len)
{
    if (!s || !buf || buf_len == 0 || !s->preset_bundle)
        return -1;
    buf[0] = '\0';
    try {
        const Preset &pr = s->preset_bundle->printers.get_selected_preset();
        std::string model = (s->detached_preset[2] ? s->config : pr.config).opt_string("printer_model");
        if (model.empty())
            return -2;
        std::string tex = s->preset_bundle->get_texture_for_printer_model(model);
        if (tex.empty() || !fs::exists(tex)) {
            // Fall back to cover art as plate graphic
            char tmp[1024];
            if (orca_session_printer_cover_path(s, tmp, sizeof(tmp)) != 0)
                return -3;
            s->bed_texture_cache = tmp;
            return copy_path_to_buf(s, s->bed_texture_cache, buf, buf_len);
        }
        s->bed_texture_cache = tex;
        return copy_path_to_buf(s, s->bed_texture_cache, buf, buf_len);
    } catch (...) {
        return -5;
    }
}

const char *orca_session_selected_printer(orca_session_t *s)
{
    return s ? s->selected_printer_cache.c_str() : "";
}
const char *orca_session_selected_process(orca_session_t *s)
{
    return s ? s->selected_process_cache.c_str() : "";
}
const char *orca_session_selected_filament(orca_session_t *s)
{
    return s ? s->selected_filament_cache.c_str() : "";
}

int orca_session_presets_loaded(orca_session_t *s)
{
    return (s && s->presets_loaded) ? 1 : 0;
}

int orca_session_preset_stats(
    orca_session_t *s, int *printers, int *process, int *filament)
{
    if (!s)
        return -1;
    if (printers) *printers = int(s->printer_names.size());
    if (process) *process = int(s->process_names.size());
    if (filament) *filament = int(s->filament_names.size());
    return 0;
}

void orca_session_purge_option_caches(orca_session_t *s)
{
    if (!s)
        return;
    s->option_keys_cache.clear();
    s->option_keys_cache.shrink_to_fit();
    s->enum_values_cache.clear();
    s->enum_values_cache.shrink_to_fit();
    s->enum_labels_cache.clear();
    s->enum_labels_cache.shrink_to_fit();
    s->enum_lookup_key.clear();
}

// The official tower has engraved 5 °C labels on 10 mm blocks, hottest first.
static constexpr int temp_tower_high = 500;
static constexpr int temp_tower_low = 155;
static constexpr int temp_tower_label_step = 5;
static constexpr double temp_tower_block_height = 10.0;

static bool valid_temperature_tower(double start, double end, double step)
{
    return end >= temp_tower_low && start <= temp_tower_high &&
           step >= temp_tower_label_step && start - end >= step &&
           std::fmod(start, temp_tower_label_step) == 0 && std::fmod(end, temp_tower_label_step) == 0 &&
           std::fmod(step, temp_tower_label_step) == 0 && std::fmod(start - end, step) == 0;
}

static std::string temperature_tower_range_error()
{
    return _u8L("Enter temperatures from 155 to 500 °C in multiples of 5. The step must evenly divide the decrease from start to end.");
}

int orca_session_set_calib(
    orca_session_t *s, int mode, double start, double end, double step)
{
    if (!s)
        return -1;
    s->clear_error();
    // Clamp to known CalibMode range (None … Cornering)
    if (mode < 0 || mode > static_cast<int>(CalibMode::Calib_Cornering)) {
        s->set_error("invalid calib mode");
        return -2;
    }
    if (mode == static_cast<int>(CalibMode::Calib_Temp_Tower) && !valid_temperature_tower(start, end, step)) {
        s->set_error(temperature_tower_range_error());
        return -2;
    }
    s->calib_params = Calib_Params();
    s->calib_params.mode = static_cast<CalibMode>(mode);
    s->calib_params.start = start;
    s->calib_params.end = end;
    s->calib_params.step = step;
    s->calib_params.temperature_by_block_height = s->calib_params.mode == CalibMode::Calib_Temp_Tower;
    // Temp tower / VFA: default nozzle-based resize on (matches desktop)
    s->calib_params.nozzle_based_resize = true;
    s->sliced_plate.reset();
    return 0;
}

int orca_session_clear_calib(orca_session_t *s)
{
    if (!s)
        return -1;
    s->calib_params = Calib_Params();
    s->calib_params.mode = CalibMode::Calib_None;
    s->sliced_plate.reset();
    return 0;
}

int orca_session_get_calib_mode(orca_session_t *s)
{
    if (!s)
        return 0;
    return static_cast<int>(s->calib_params.mode);
}

static void resolve_vfa_tower(const orca_session_t &session, const DynamicPrintConfig &config,
                             double nozzle, double start, double step, bool resize, bool auto_adjust,
                             orca_tower_result_t &result)
{
    const auto first = [&config](const char *key) {
        const auto *option = config.option<ConfigOptionFloats>(key);
        return option && !option->values.empty() ? option->values.front() : 0.0;
    };
    const auto *preset_height = config.option<ConfigOptionFloat>("layer_height");
    result.layer_height = resize || !preset_height || preset_height->value <= 0.0
        ? nozzle / 2.0 : preset_height->value;
    const double max_flow = first("filament_max_volumetric_speed");
    if (max_flow <= 0.0)
        return;

    double width = config.get_abs_value("outer_wall_line_width", nozzle);
    if (width <= 0.0) width = config.get_abs_value("line_width", nozzle);
    if (width <= 0.0) width = nozzle;
    const auto speed_at_height = [=](double height) {
        return max_flow / Flow(width, height, nozzle).mm3_per_mm();
    };
    result.wall_speed_limit = speed_at_height(result.layer_height);
    if (result.end <= result.wall_speed_limit)
        return;

    result.adjustment = ORCA_TOWER_SPEED_LIMITED;
    if (!resize || !auto_adjust || !session.preset_bundle)
        return;

    // Match the desktop VFA dialog. Choose the largest compatible profile
    // height no greater than the nozzle default that can reach the end speed.
    const double min_height = first("min_layer_height");
    const double max_height = first("max_layer_height");
    double smallest = std::numeric_limits<double>::infinity();
    double chosen = 0.0;
    for (const Preset &preset : session.preset_bundle->prints.get_presets()) {
        if (!preset.is_compatible || preset.is_default ||
            !session.allows_catalog_preset(session.preset_bundle->prints, &preset))
            continue;
        const auto *option = preset.config.option<ConfigOptionFloat>("layer_height");
        if (!option || option->value <= 0.0 || !std::isfinite(option->value))
            continue;
        const double height = option->value;
        if (height < min_height - 1e-6 || (max_height > 0.0 && height > max_height + 1e-6))
            continue;
        smallest = std::min(smallest, height);
        if (height <= result.layer_height + 1e-6 && speed_at_height(height) >= result.end)
            chosen = std::max(chosen, height);
    }
    if (chosen > 0.0) {
        result.layer_height = chosen;
        result.wall_speed_limit = speed_at_height(chosen);
        result.adjustment = ORCA_TOWER_LOWER_LAYER_HEIGHT;
    } else if (std::isfinite(smallest)) {
        result.layer_height = smallest;
        result.wall_speed_limit = speed_at_height(smallest);
        result.end = std::max(start + step, std::floor(result.wall_speed_limit / step) * step);
        result.adjustment = ORCA_TOWER_LOWER_END_SPEED;
    }
}

static bool prepare_tower_belt_support(DynamicPrintConfig &config, ModelObject &object, bool flip_ringing_tower = false)
{
    const auto *belt = config.option<ConfigOptionBool>("belt_printer");
    if (!belt || !belt->value)
        return false;
    FullPrintConfig printer;
    printer.apply(config, true);
    if (!BeltTransformPipeline::has_rotation(printer) ||
        printer.belt_slice_rotation.value == BeltRotationAxis::Z)
        return false;

    // Desktop's counter-rotation makes the test upright in slicing space.
    // The manual tree wedge supports the floating base beneath the test.
    if (flip_ringing_tower)
        object.rotate(PI, Vec3d::UnitZ());
    object.instances.front()->rotate(BeltTransformPipeline::build_rotation_matrix(printer).transpose());
    object.invalidate_bounding_box();
    object.ensure_on_bed();
    config.set_key_value("skirt_loops", new ConfigOptionInt(0));
    object.config.set_key_value("enable_support", new ConfigOptionBool(true));
    object.config.set_key_value("support_type", new ConfigOptionEnum<SupportType>(stTree));
    object.config.set_key_value("support_style", new ConfigOptionEnum<SupportMaterialStyle>(smsTreeHybrid));
    object.config.set_key_value("support_on_build_plate_only", new ConfigOptionBool(false));
    object.config.set_key_value("support_base_pattern", new ConfigOptionEnum<SupportMaterialPattern>(smpRectilinear));
    return true;
}

static void commit_calibration_tower(orca_session_t *s, Model &&model, DynamicPrintConfig &&config, Calib_Params &&params)
{
    s->model = std::move(model);
    s->config = std::move(config);
    s->has_model = s->has_config = true;
    s->calib_params = std::move(params);
    s->has_explode_baseline = false;
    s->explode_baseline_offsets.clear();
    s->explode_factor_current = 0.f;
    s->explode_saved = false;
    s->explode_origin_offsets.clear();
    invalidate_object_slice(s);
}

static TriangleMesh temperature_tower_section(const TriangleMesh &source, double bottom, double top)
{
    const auto box = source.bounding_box();
    indexed_triangle_set lower, band;
    const indexed_triangle_set *mesh = &source.its;
    if (top < box.max.z()) {
        cut_mesh(*mesh, float(top), nullptr, &lower);
        mesh = &lower;
    }
    if (bottom > box.min.z()) {
        cut_mesh(*mesh, float(bottom), &band, nullptr);
        mesh = &band;
    }
    if (mesh->indices.empty())
        throw std::runtime_error(_u8L("Could not trim an engraved temperature block."));
    if (mesh == &band)
        return TriangleMesh(std::move(band));
    if (mesh == &lower)
        return TriangleMesh(std::move(lower));
    return TriangleMesh(source);
}

int orca_session_prepare_temperature_tower(orca_session_t *s, int start, int end, int step, int resize)
{
    if (!s) return -1;
    s->clear_error();
    if (!valid_temperature_tower(start, end, step)) {
        s->set_error(temperature_tower_range_error());
        return -1;
    }

    try {
        DynamicPrintConfig config = s->has_config ? s->config : DynamicPrintAndCLIConfig::full_print_config();
        const bool belt = config.opt_bool("belt_printer");
        const auto *diameters = config.option<ConfigOptionFloats>("nozzle_diameter");
        const double configured_nozzle = diameters && !diameters->values.empty() ? diameters->values.front() : 0.0;
        const double nozzle = configured_nozzle > 0.0 && std::isfinite(configured_nozzle) ? configured_nozzle : 0.4;
        const double scale = resize ? nozzle / 0.4 : 1.0;
        const int bands = (start - end) / step + 1;
        const fs::path path = fs::path(s->resources_path) / "calib/temperature_tower/temperature_tower.drc";
        TriangleMesh source;
        if (s->resources_path.empty() || !load_drc(path.string().c_str(), &source) || source.empty())
            throw std::runtime_error(_u8L("Could not load the bundled temperature tower."));

        const auto source_box = source.bounding_box();
        const auto label_bottom = [&source_box](int temperature) {
            return source_box.min.z() + (temp_tower_high - temperature) / temp_tower_label_step * temp_tower_block_height;
        };
        // First discard geometry outside the requested temperature range. For 5 °C
        // upright towers this is the same pair of cuts as the desktop calibration.
        // Keep the full geometric frame when cutting individual blocks below.
        source = temperature_tower_section(source, label_bottom(start) + (start < temp_tower_high ? EPSILON : 0.0),
                                           label_bottom(end) + temp_tower_block_height - EPSILON);

        Model model;
        const std::string title = _u8L("Nozzle temperature test");
        if (!belt && step == temp_tower_label_step) {
            model.add_object(title.c_str(), path.string().c_str(), std::move(source));
        } else {
            // Larger steps skip engraved labels. Keep the corresponding mesh
            // sections, gathering every selected band into one printable object
            // on upright beds and placing separate specimens on conveyor beds.
            ModelObject *tower = nullptr;
            for (int band = 0; band < bands; ++band) {
                const int temperature = start - band * step;
                const double z = label_bottom(temperature);
                // Overlap neighbouring upright section caps very slightly so
                // even a slice plane landing on a joint sees connected material.
                const double joint = belt ? -EPSILON : 0.01;
                TriangleMesh section = temperature_tower_section(source, z - joint, z + temp_tower_block_height + joint);
                if (belt) {
                    const std::string name = "temp_" + std::to_string(temperature);
                    model.add_object(name.c_str(), path.string().c_str(), std::move(section));
                } else {
                    section.translate(0, 0, float(band * temp_tower_block_height - z));
                    if (!tower)
                        tower = model.add_object(title.c_str(), path.string().c_str(), std::move(section));
                    else
                        tower->add_volume(std::move(section));
                }
            }
        }

        model.add_default_instances();
        BoundingBoxf bed;
        if (const auto *area = config.option<ConfigOptionPoints>("printable_area"); area && !area->values.empty())
            bed = BoundingBoxf(area->values);
        const auto *axis = config.option<ConfigOptionEnum<BeltRotationAxis>>("belt_slice_rotation");
        const auto *angle = config.option<ConfigOptionFloat>("belt_slice_rotation_angle");
        const double slope = belt && axis && angle && (axis->value == BeltRotationAxis::X || axis->value == BeltRotationAxis::Y)
            ? std::tan(Geometry::deg2rad(std::abs(angle->value))) : 0.0;
        double cursor = 20.0;
        for (ModelObject *object : model.objects) {
            if (std::abs(scale - 1.0) > EPSILON) {
                // Instance scaling also scales the offsets between engraved volumes.
                object->instances.front()->set_scaling_factor(Vec3d::Constant(scale));
                object->invalidate_bounding_box();
            }
            object->ensure_on_bed();
            if (resize) object->config.set_key_value("layer_height", new ConfigOptionFloat(nozzle / 2));
            object->config.set_key_value("enable_support", new ConfigOptionBool(false));
            object->config.set_key_value("alternate_extra_wall", new ConfigOptionBool(false));
            object->config.set_key_value("seam_slope_type", new ConfigOptionEnum<SeamScarfType>(SeamScarfType::None));
            object->config.set_key_value("overhang_reverse", new ConfigOptionBool(false));
            object->config.set_key_value("precise_z_height", new ConfigOptionBool(false));
            if (!belt) {
                object->config.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btOuterOnly));
                object->config.set_key_value("brim_width", new ConfigOptionFloat(5.0));
                object->config.set_key_value("brim_object_gap", new ConfigOptionFloat(0.0));
            }
            const auto box = object->bounding_box_exact();
            const double x = bed.defined ? bed.center().x() - box.center().x() : 0.0;
            if (belt) {
                object->translate_instances(Vec3d(x, cursor - box.min.y(), 0));
                cursor += box.size().y() + box.size().z() / std::max(0.1, slope) + 5.0;
            } else if (bed.defined) {
                object->translate_instances(Vec3d(x, bed.center().y() - box.center().y(), 0));
            }
        }

        config.set_key_value("resonance_avoidance", new ConfigOptionBool(false));
        config.set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));
        for (const char *key : {"nozzle_temperature_initial_layer", "nozzle_temperature"}) {
            if (auto *temperatures = config.option<ConfigOptionInts>(key); temperatures && !temperatures->values.empty())
                std::fill(temperatures->values.begin(), temperatures->values.end(), start);
            else
                config.set_key_value(key, new ConfigOptionInts(1, start));
        }
        if (resize) config.set_key_value("initial_layer_print_height", new ConfigOptionFloat(nozzle / 2));
        if (belt) config.set_key_value("skirt_loops", new ConfigOptionInt(0));

        Calib_Params params;
        params.mode = CalibMode::Calib_Temp_Tower;
        params.temperature_by_block_height = true;
        params.start = start;
        params.end = end;
        params.step = step;
        params.nozzle_based_resize = resize != 0;
        commit_calibration_tower(s, std::move(model), std::move(config), std::move(params));
        return 0;
    } catch (const std::exception &error) {
        s->set_error(error.what());
        return -1;
    }
}

int orca_session_prepare_tower(orca_session_t *s, orca_tower_kind_t kind, double start, double end, double step,
                               int resize, int auto_adjust, int accept_adjustment, orca_tower_result_t *result)
{
    static_assert(int(ORCA_TOWER_MAX_FLOW) == int(CalibMode::Calib_Vol_speed_Tower));
    static_assert(int(ORCA_TOWER_VFA) == int(CalibMode::Calib_VFA_Tower));

    if (!s || !result) return -1;
    *result = {};
    s->clear_error();
    const bool vfa = kind == ORCA_TOWER_VFA;
    if ((!vfa && kind != ORCA_TOWER_MAX_FLOW) || !std::isfinite(start) || !std::isfinite(end) ||
        !std::isfinite(step) || start <= (vfa ? 10.0 : 0.0) || step <= 0.0 || end < start + step ||
        end <= start || end >= std::numeric_limits<float>::max() ||
        (vfa && (float(start + step) <= float(start) ||
                 (double(float(end)) - float(start)) / float(step) >= std::numeric_limits<int>::max() - 1.0))) {
        s->set_error(vfa ? _u8L("Enter a start speed above 10 mm/s, a positive step, and at least one step to the end speed.")
                         : _u8L("Enter a positive start flow and step, and at least one step to the end flow."));
        return -1;
    }

    try {
        DynamicPrintConfig config = s->has_config ? s->config : DynamicPrintAndCLIConfig::full_print_config();
        const auto *diameters = config.option<ConfigOptionFloats>("nozzle_diameter");
        const double configured_nozzle = diameters && !diameters->values.empty() ? diameters->values.front() : 0.0;
        const double nozzle = configured_nozzle > 0.0 && std::isfinite(configured_nozzle)
            ? configured_nozzle : vfa_base_nozzle_diameter;
        result->end = end;
        result->layer_height = nozzle * 0.8;
        if (vfa)
            resolve_vfa_tower(*s, config, nozzle, start, step, resize != 0, auto_adjust != 0, *result);
        if (!accept_adjustment && (result->adjustment == ORCA_TOWER_LOWER_END_SPEED ||
                                   result->adjustment == ORCA_TOWER_SPEED_LIMITED))
            return 1;

        const double height = vfa
            ? vfa_base_block_height * ((result->end - start) / step + 1) - EPSILON
            : (result->end - start + 1) / step;
        if (!std::isfinite(height) || height <= 0.0)
            throw std::runtime_error(_u8L("The calibration range cannot be represented as a tower height."));

        const fs::path path = fs::path(s->resources_path) / "calib" /
            (vfa ? "vfa/vfa.drc" : "volumetric_speed/SpeedTestStructure.drc");
        const std::string name = vfa ? _u8L("VFA test") : _u8L("Max volumetric speed test");
        Model model;
        if (s->resources_path.empty() || !load_drc(path.string().c_str(), &model, name.c_str()) ||
            model.objects.size() != 1)
            throw std::runtime_error(_u8L("Could not load the bundled calibration tower."));

        model.add_default_instances();
        ModelObject *object = model.objects.front();
        object->ensure_on_bed();
        BoundingBoxf bed;
        const auto *area = config.option<ConfigOptionPoints>("printable_area");
        if (area && !area->values.empty())
            bed = BoundingBoxf(area->values);
        if (!vfa && bed.defined) {
            const double tower_width = object->bounding_box_exact().size().x();
            const double usable_width = bed.size().x() - 10.0;
            if (usable_width <= 0.0 || tower_width <= 0.0)
                throw std::runtime_error(_u8L("The build plate is too narrow for the flow calibration tower."));
            if (usable_width < tower_width)
                object->scale(usable_width / tower_width, 1, 1);
        }
        if (height < object->bounding_box_exact().size().z()) {
            const Vec3d plane = Vec3d(0, 0, height) - object->instances.front()->get_offset();
            Cut cut(object, 0, Geometry::translation_transform(plane), ModelObjectCutAttribute::KeepLower);
            const ModelObjectPtrs &pieces = cut.perform_with_plane();
            if (pieces.size() != 1 || !pieces.front() || pieces.front()->facets_count() == 0)
                throw std::runtime_error(_u8L("Could not trim the calibration tower."));
            model.delete_object(size_t(0));
            object = model.add_object(*pieces.front());
        }
        if (vfa && resize) {
            const double xy = nozzle / vfa_base_nozzle_diameter;
            const double z = vfa_layers_per_block * result->layer_height / vfa_base_block_height;
            if (std::abs(xy - 1.0) > EPSILON || std::abs(z - 1.0) > EPSILON)
                object->scale(xy, xy, z);
            config.set_key_value("initial_layer_print_height", new ConfigOptionFloat(result->layer_height));
        }

        config.set_key_value("spiral_mode", new ConfigOptionBool(true));
        config.set_key_value("timelapse_type", new ConfigOptionEnum<TimelapseType>(tlTraditional));
        config.set_key_value("resonance_avoidance", new ConfigOptionBool(false));
        config.set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));
        config.set_key_value("slow_down_layer_time", new ConfigOptionFloats{0.0});
        auto &tower = object->config;
        tower.set_key_value("enable_overhang_speed", new ConfigOptionBoolsNullable(1, false));
        tower.set_key_value("wall_loops", new ConfigOptionInt(1));
        tower.set_key_value("alternate_extra_wall", new ConfigOptionBool(false));
        tower.set_key_value("top_shell_layers", new ConfigOptionInt(0));
        tower.set_key_value("bottom_shell_layers", new ConfigOptionInt(vfa ? 1 : 0));
        tower.set_key_value("sparse_infill_density", new ConfigOptionPercent(0));
        tower.set_key_value("precise_z_height", new ConfigOptionBool(false));
        tower.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(vfa ? btOuterOnly : btOuterAndInner));
        tower.set_key_value("brim_width", new ConfigOptionFloat(vfa ? 3.0 : 5.0));
        tower.set_key_value("brim_object_gap", new ConfigOptionFloat(0));
        if (!vfa || resize)
            tower.set_key_value("layer_height", new ConfigOptionFloat(result->layer_height));
        if (vfa)
            config.set_key_value("detect_thin_wall", new ConfigOptionBool(false));

        double mm3_per_mm = 1.0;
        if (!vfa) {
            const double width = nozzle * 1.75;
            tower.set_key_value("outer_wall_line_width", new ConfigOptionFloatOrPercent(width, false));
            if (auto *max_layers = config.option<ConfigOptionFloats>("max_layer_height"))
                for (double &max_height : max_layers->values)
                    max_height = std::max(max_height, result->layer_height);
            if (auto *max_flow = config.option<ConfigOptionFloats>("filament_max_volumetric_speed");
                max_flow && !max_flow->values.empty())
                std::fill(max_flow->values.begin(), max_flow->values.end(), std::max(200.0, max_flow->values[0]));
            config.set_key_value("spiral_starting_flow_ratio", new ConfigOptionFloat(1));
            config.set_key_value("max_volumetric_extrusion_rate_slope", new ConfigOptionFloat(0));
            const auto *flow = config.option<ConfigOptionFloatsNullable>("filament_flow_ratio");
            const double ratio = flow && !flow->values.empty() && std::isfinite(flow->values[0]) ? flow->values[0] : 1.0;
            mm3_per_mm = Flow(width, result->layer_height, nozzle).mm3_per_mm() * ratio;
            if (!std::isfinite(mm3_per_mm) || mm3_per_mm <= 0.0)
                throw std::runtime_error(_u8L("The nozzle and filament settings do not define a positive extrusion flow."));
        }
        object->ensure_on_bed();
        prepare_tower_belt_support(config, *object);
        if (bed.defined) {
            const Vec2d delta = bed.center() - object->bounding_box_exact().center().head<2>();
            object->translate_instances(Vec3d(delta.x(), delta.y(), 0));
        }

        Calib_Params params;
        params.mode = static_cast<CalibMode>(kind);
        params.nozzle_based_resize = vfa ? resize != 0 : true;
        params.vfa_layer_height = vfa && resize ? result->layer_height : 0.0;
        params.start = result->engine_start = start / mm3_per_mm;
        params.end = result->engine_end = result->end / mm3_per_mm;
        params.step = result->engine_step = step / mm3_per_mm;
        if (!std::isfinite(params.end) || params.end >= std::numeric_limits<float>::max())
            throw std::runtime_error(_u8L("The calibration range exceeds the supported wall speed."));

        commit_calibration_tower(s, std::move(model), std::move(config), std::move(params));
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -2;
    } catch (...) {
        s->set_error(_u8L("Could not prepare the calibration tower."));
        return -2;
    }
}

static GCodeFlavor motion_firmware(const DynamicPrintConfig &config)
{
    const auto *flavor = config.option<ConfigOptionEnum<GCodeFlavor>>("gcode_flavor");
    return flavor ? flavor->value : gcfMarlinLegacy;
}

static double motion_limit(const DynamicPrintConfig &config, const char *key)
{
    const auto *limit = config.option<ConfigOptionFloats>(key);
    return limit && !limit->empty() ? limit->values.front() : 0.0;
}

static const char *motion_shapers(GCodeFlavor flavor)
{
    // Same choices and order as the desktop calibration dialog (Tab.cpp).
    switch (flavor) {
    case gcfKlipper: return "Default ZV MZV ZVD EI 2HUMP_EI 3HUMP_EI";
    case gcfRepRapFirmware: return "Default MZV ZVD ZVDD ZVDDD EI2 EI3 DAA";
    case gcfMarlinFirmware: return "ZV";
    default: return "";
    }
}

static orca_cornering_kind_t cornering_kind(const DynamicPrintConfig &config)
{
    switch (motion_firmware(config)) {
    case gcfKlipper:
        return ORCA_CORNERING_SQUARE_CORNER_VELOCITY;
    case gcfMarlinFirmware:
        if (motion_limit(config, "machine_max_junction_deviation") > 0.0)
            return ORCA_CORNERING_JUNCTION_DEVIATION;
        return ORCA_CORNERING_CLASSIC_JERK;
    case gcfMarlinLegacy:
    case gcfRepetier:
        return ORCA_CORNERING_CLASSIC_JERK;
    default:
        // The desktop's generic M205 fallback cannot sweep RepRapFirmware's M566 jerk.
        return ORCA_CORNERING_UNSUPPORTED;
    }
}

const char *orca_session_motion_shapers(const orca_session_t *s)
{
    return s ? motion_shapers(motion_firmware(s->config)) : "";
}

orca_cornering_kind_t orca_session_cornering_kind(const orca_session_t *s)
{
    return s ? cornering_kind(s->config) : ORCA_CORNERING_UNSUPPORTED;
}

static Calib_Params motion_calibration_params(const DynamicPrintConfig &config, const orca_motion_calibration_t &request)
{
    static_assert(int(ORCA_MOTION_FREQUENCY) == int(CalibMode::Calib_Input_shaping_freq));
    static_assert(int(ORCA_MOTION_DAMPING) == int(CalibMode::Calib_Input_shaping_damp));
    static_assert(int(ORCA_MOTION_CORNERING) == int(CalibMode::Calib_Cornering));
    const bool cornering = request.kind == ORCA_MOTION_CORNERING;
    if ((!cornering && request.kind != ORCA_MOTION_FREQUENCY && request.kind != ORCA_MOTION_DAMPING) ||
        request.model < 0 || request.model > (cornering ? 2 : 1))
        throw std::invalid_argument(_u8L("Choose a supported calibration test and model."));

    const auto in_range = [](double value, double max) { return value >= 0.0 && value <= max; };
    const auto sweep = [&](double start, double end, double max) { return in_range(start, max) && start < end && end <= max; };
    Calib_Params params;
    params.mode = static_cast<CalibMode>(request.kind);
    params.test_model = request.model;
    params.start = request.start;
    params.end = request.end;
    if (cornering) {
        const auto kind = cornering_kind(config);
        if (kind == ORCA_CORNERING_UNSUPPORTED)
            throw std::invalid_argument(_u8L("This G-code flavor has no supported cornering sweep."));
        const bool junction_deviation = kind == ORCA_CORNERING_JUNCTION_DEVIATION;
        if (!sweep(request.start, request.end, junction_deviation ? 0.3 : 100.0))
            throw std::invalid_argument(junction_deviation
                ? _u8L("Enter an increasing junction deviation range from 0 to 0.3 mm.")
                : _u8L("Enter an increasing cornering range from 0 to 100 mm/s."));
        return params;
    }

    const auto flavor = motion_firmware(config);
    const char *supported = motion_shapers(flavor);
    if (!*supported)
        throw std::invalid_argument(_u8L("Input shaping requires Klipper, RepRapFirmware or Marlin 2."));
    std::istringstream tokens(supported);
    std::string token;
    while (tokens >> token) {
        if (request.shaper && token == request.shaper) {
            params.shaper_type = token;
            break;
        }
    }
    if (params.shaper_type.empty())
        throw std::invalid_argument(_u8L("Choose a shaper supported by the selected firmware."));

    params.freqStartX = request.x_start;
    params.freqEndX = request.x_end;
    params.freqStartY = flavor == gcfRepRapFirmware ? request.x_start : request.y_start;
    params.freqEndY = flavor == gcfRepRapFirmware ? request.x_end : request.y_end;
    if (request.kind == ORCA_MOTION_FREQUENCY) {
        if (!sweep(params.freqStartX, params.freqEndX, 500.0) || !sweep(params.freqStartY, params.freqEndY, 500.0) ||
            !(params.start >= 0.0 && params.start < 1.0))
            throw std::invalid_argument(_u8L("Enter increasing frequencies from 0 to 500 Hz and a damping ratio from 0 to less than 1."));
    } else {
        if (!in_range(params.freqStartX, 500.0) || !in_range(params.freqStartY, 500.0) ||
            !sweep(params.start, params.end, 1.0))
            throw std::invalid_argument(_u8L("Enter frequencies from 0 to 500 Hz and an increasing damping range from 0 to 1."));
    }
    return params;
}

int orca_session_restore_motion_calibration(orca_session_t *s, const orca_motion_calibration_t *request)
{
    if (!s || !request) return -1;
    s->clear_error();
    try {
        s->calib_params = motion_calibration_params(s->config, *request);
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -2;
    } catch (...) {
        s->set_error(_u8L("Could not restore the motion calibration sweep."));
        return -2;
    }
}

static void prepare_motion_pressure_advance(DynamicPrintConfig &config)
{
    auto *enabled = config.option<ConfigOptionBools>("enable_pressure_advance");
    auto *pressure = config.option<ConfigOptionFloats>("pressure_advance");
    auto *adaptive = config.option<ConfigOptionBools>("adaptive_pressure_advance");
    if (!enabled || !pressure || !adaptive || pressure->empty() || adaptive->empty())
        return;
    if (pressure->size() < enabled->size())
        pressure->resize(enabled->size());
    if (adaptive->size() < enabled->size())
        adaptive->resize(enabled->size());
    for (size_t i = 0; i < enabled->size(); ++i) {
        if (!enabled->get_at(i)) {
            enabled->values[i] = true;
            pressure->values[i] = 0.0;
            adaptive->values[i] = false;
        }
    }
}

int orca_session_prepare_motion_calibration(orca_session_t *s, const orca_motion_calibration_t *request)
{
    if (!s || !request) return -1;
    s->clear_error();
    try {
        DynamicPrintConfig config = s->has_config ? s->config : DynamicPrintAndCLIConfig::full_print_config();
        Calib_Params params = motion_calibration_params(config, *request);
        const bool cornering = params.mode == CalibMode::Calib_Cornering;
        const bool frequency = params.mode == CalibMode::Calib_Input_shaping_freq;
        const char *const paths[] = {
            "input_shaping/ringing_tower.drc", "input_shaping/fast_tower_test.drc", "cornering/SCV-V2.drc"
        };
        const std::string name = cornering ? _u8L("Cornering test") :
            (frequency ? _u8L("Input shaping frequency test") : _u8L("Input shaping damping test"));
        const fs::path path = fs::path(s->resources_path) / "calib" / paths[params.test_model];
        Model model;
        if (s->resources_path.empty() || !load_drc(path.string().c_str(), &model, name.c_str()) || model.objects.size() != 1)
            throw std::runtime_error(_u8L("Could not load the bundled calibration tower."));
        model.add_default_instances();
        ModelObject &object = *model.objects.front();
        object.ensure_on_bed();

        if (cornering_kind(config) == ORCA_CORNERING_JUNCTION_DEVIATION) {
            const char *key = "machine_max_junction_deviation";
            config.set_key_value(key, new ConfigOptionFloats{cornering ? params.end : std::max(0.25, motion_limit(config, key))});
            config.set_key_value("default_junction_deviation", new ConfigOptionFloatsNullable(1, 0.0));
        } else {
            const double jerk = motion_firmware(config) == gcfKlipper ? 5.0 : 10.0;
            for (const char *key : {"machine_max_jerk_x", "machine_max_jerk_y"})
                config.set_key_value(key, new ConfigOptionFloats{cornering ? params.end : std::max(jerk, motion_limit(config, key))});
            config.set_key_value("default_jerk", new ConfigOptionFloatsNullable(1, 0.0));
        }

        prepare_motion_pressure_advance(config);
        config.set_key_value("resonance_avoidance", new ConfigOptionBool(false));
        config.set_key_value("input_shaping_emit", new ConfigOptionBool(cornering));
        if (cornering) {
            config.set_key_value("input_shaping_type", new ConfigOptionEnum<InputShaperType>(InputShaperType::Disable));
            const char *key = "filament_max_volumetric_speed";
            config.set_key_value(key, new ConfigOptionFloats{std::max(200.0, motion_limit(config, key))});
        } else {
            config.set_key_value("accel_to_decel_enable", new ConfigOptionBool(true));
            config.set_key_value("accel_to_decel_factor", new ConfigOptionPercent(100));
        }
        if (frequency)
            config.set_key_value("layer_height", new ConfigOptionFloat(0.2));
        config.set_key_value("slow_down_layer_time", new ConfigOptionFloats{0.0});
        config.set_key_value("slow_down_min_speed", new ConfigOptionFloats{0.0});
        config.set_key_value("slow_down_for_layer_cooling", new ConfigOptionBools{false});
        config.set_key_value("enable_overhang_speed", new ConfigOptionBoolsNullable(1, false));
        config.set_key_value("timelapse_type", new ConfigOptionEnum<TimelapseType>(tlTraditional));
        config.set_key_value("wall_loops", new ConfigOptionInt(1));
        config.set_key_value("alternate_extra_wall", new ConfigOptionBool(false));
        config.set_key_value("enable_support", new ConfigOptionBool(false));
        config.set_key_value("enforce_support_layers", new ConfigOptionInt(0));
        config.set_key_value("raft_layers", new ConfigOptionInt(0));
        config.set_key_value("top_shell_layers", new ConfigOptionInt(0));
        config.set_key_value("bottom_shell_layers", new ConfigOptionInt(1));
        config.set_key_value("sparse_infill_density", new ConfigOptionPercent(0));
        config.set_key_value("detect_thin_wall", new ConfigOptionBool(false));
        config.set_key_value("spiral_mode", new ConfigOptionBool(true));
        config.set_key_value("spiral_mode_smooth", new ConfigOptionBool(false));
        config.set_key_value("bottom_surface_pattern", new ConfigOptionEnum<InfillPattern>(ipRectilinear));
        config.set_key_value("precise_z_height", new ConfigOptionBool(false));
        const double speed = std::min(motion_limit(config, "machine_max_speed_x"), motion_limit(config, "machine_max_speed_y"));
        const double acceleration = motion_limit(config, "machine_max_acceleration_extruding");
        config.set_key_value("outer_wall_speed", new ConfigOptionFloatsNullable(1, speed));
        config.set_key_value("default_acceleration", new ConfigOptionFloatsNullable(1, acceleration));
        config.set_key_value("outer_wall_acceleration", new ConfigOptionFloatsNullable(1, acceleration));
        const bool tilted_belt = prepare_tower_belt_support(config, object, params.test_model == 0);
        // Belt brims own layers below the model, which vase mode cannot share.
        if (tilted_belt)
            config.set_key_value("draft_shield", new ConfigOptionEnum<DraftShield>(dsDisabled));
        object.config.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(tilted_belt ? btNoBrim : btOuterOnly));
        object.config.set_key_value("brim_width", new ConfigOptionFloat(3.0));
        object.config.set_key_value("brim_object_gap", new ConfigOptionFloat(0.0));
        const auto *area = config.option<ConfigOptionPoints>("printable_area");
        if (area && !area->values.empty()) {
            const Vec2d delta = BoundingBoxf(area->values).center() - object.bounding_box_exact().center().head<2>();
            object.translate_instances(Vec3d(delta.x(), delta.y(), 0));
        }

        commit_calibration_tower(s, std::move(model), std::move(config), std::move(params));
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -2;
    } catch (...) {
        s->set_error(_u8L("Could not prepare the motion calibration tower."));
        return -2;
    }
}

static void validate_pressure_advance_printer(const DynamicPrintConfig &config, CalibMode mode)
{
    const auto flavor = motion_firmware(config);
    if (flavor != gcfKlipper && flavor != gcfMarlinFirmware && flavor != gcfMarlinLegacy &&
        flavor != gcfRepRapFirmware && flavor != gcfRepetier)
        throw std::invalid_argument(_u8L("The selected G-code flavor does not support this pressure advance test."));
    if (mode != CalibMode::Calib_PA_Tower && config.opt_bool("belt_printer"))
        throw std::invalid_argument(_u8L("Use the pressure advance tower on belt printers."));
    if (mode == CalibMode::Calib_PA_Pattern && config.opt_bool("is_imex"))
        throw std::invalid_argument(_u8L("The pressure advance pattern requires a single active nozzle."));
}

static Calib_Params pressure_advance_params(const DynamicPrintConfig &config, const orca_pa_calibration_t &request,
                                            double &resolved_end)
{
    static_assert(int(ORCA_PA_LINE) == int(CalibMode::Calib_PA_Line));
    static_assert(int(ORCA_PA_PATTERN) == int(CalibMode::Calib_PA_Pattern));
    static_assert(int(ORCA_PA_TOWER) == int(CalibMode::Calib_PA_Tower));
    if (request.kind != ORCA_PA_LINE && request.kind != ORCA_PA_PATTERN && request.kind != ORCA_PA_TOWER)
        throw std::invalid_argument(_u8L("Choose a pressure advance test method."));

    validate_pressure_advance_printer(config, static_cast<CalibMode>(request.kind));

    const double steps = (request.end - request.start) / request.step;
    if (!std::isfinite(request.start) || request.start < 0.0 || !std::isfinite(float(request.end)) ||
        !std::isfinite(request.step) || request.step < 10 * EPSILON || !std::isfinite(steps) || steps < 1.0 - 1e-8 ||
        steps > 255.0 + 1e-8 || float(request.start + request.step) <= float(request.start))
        throw std::invalid_argument(_u8L("Enter a nonnegative pressure advance range with at least one step and at most 256 samples."));

    const auto read_values = [](const double *values, size_t count, double max) {
        if (count > 12 || (count > 0 && values == nullptr))
            throw std::invalid_argument(_u8L("A pressure advance pattern batch can contain up to 12 tests."));
        std::vector<double> result;
        for (size_t i = 0; i < count; ++i) {
            const double value = values[i];
            if (!std::isfinite(value) || value < 1.0 || value > max)
                throw std::invalid_argument(_u8L("Enter valid positive pattern speeds and accelerations."));
            result.push_back(value);
        }
        return result;
    };
    Calib_Params params;
    params.mode = static_cast<CalibMode>(request.kind);
    params.start = request.start;
    params.step = request.step;
    resolved_end = request.start + std::floor(steps + 1e-8) * request.step;
    // The pattern generator uses ceil when counting its rows. Keep it within
    // the selected range at an exact step boundary despite floating rounding.
    params.end = request.kind == ORCA_PA_PATTERN ? resolved_end - request.step * 1e-7 : resolved_end;
    params.print_numbers = request.kind == ORCA_PA_PATTERN || (request.kind == ORCA_PA_LINE && request.print_numbers != 0);
    if (request.kind == ORCA_PA_PATTERN) {
        params.speeds = read_values(request.speeds, request.speed_count, 1000.0);
        params.accelerations = read_values(request.accelerations, request.acceleration_count, 100000.0);
        if (std::max(size_t(1), params.speeds.size()) * std::max(size_t(1), params.accelerations.size()) > 12)
            throw std::invalid_argument(_u8L("A pressure advance pattern batch can contain up to 12 tests."));
        if (!params.speeds.empty() && !params.accelerations.empty() &&
            *std::min_element(params.accelerations.begin(), params.accelerations.end()) <=
            *std::max_element(params.speeds.begin(), params.speeds.end()))
            throw std::invalid_argument(_u8L("Acceleration values must be greater than speed values."));
    }
    return params;
}

static void pressure_advance_defaults(DynamicPrintConfig &config)
{
    config.set_key_value("overhang_reverse", new ConfigOptionBool(false));
    config.set_key_value("precise_z_height", new ConfigOptionBool(false));
    config.set_key_value("wipe_inward", new ConfigOptionBool(false));
    config.set_key_value("resonance_avoidance", new ConfigOptionBool(false));
    config.set_key_value("enable_support", new ConfigOptionBool(false));
    config.set_key_value("enforce_support_layers", new ConfigOptionInt(0));
    config.set_key_value("raft_layers", new ConfigOptionInt(0));
    config.set_key_value("spiral_mode", new ConfigOptionBool(false));
    config.set_key_value("enable_wrapping_detection", new ConfigOptionBool(false));
    config.set_key_value("enable_pressure_advance", new ConfigOptionBools{false});
    config.set_key_value("adaptive_pressure_advance", new ConfigOptionBools{false});
}

static Polygon pa_pattern_rectangle(double left, double front, double right, double back)
{
    return Polygon{Point::new_scale(left, front), Point::new_scale(right, front),
                   Point::new_scale(right, back), Point::new_scale(left, back)};
}

static void configure_pa_pattern(DynamicPrintConfig &config, Model &model, Calib_Params &params, bool is_bambu)
{
    const double nozzle = motion_limit(config, "nozzle_diameter");
    const auto set = [&config](const char *key, double value) {
        config.set_key_value(key, new ConfigOptionFloatsNullable(1, value));
    };
    config.set_key_value("filament_retract_when_changing_layer", new ConfigOptionBoolsNullable(1, false));
    config.set_key_value("filament_wipe", new ConfigOptionBoolsNullable(1, false));
    config.set_key_value("wipe", new ConfigOptionBools{false});
    config.set_key_value("retract_when_changing_layer", new ConfigOptionBools{false});
    config.set_key_value("print_sequence", new ConfigOptionEnum<PrintSequence>(PrintSequence::ByLayer));
    config.set_key_value("alternate_extra_wall", new ConfigOptionBool(false));
    config.set_key_value("draft_shield", new ConfigOptionEnum<DraftShield>(dsDisabled));
    config.set_key_value("gcode_label_objects", new ConfigOptionBool(false));
    config.set_key_value("exclude_object", new ConfigOptionBool(false));
    for (const auto &[key, values] : SuggestedConfigCalibPAPattern().floats_pairs)
        set(key.c_str(), values.front());
    for (const auto &[key, ratio] : SuggestedConfigCalibPAPattern().nozzle_ratio_pairs)
        config.set_key_value(key, new ConfigOptionFloatOrPercent(nozzle * ratio / 100, false));
    for (const auto &[key, value] : SuggestedConfigCalibPAPattern().int_pairs)
        config.set_key_value(key, new ConfigOptionInt(value));
    const auto &brim = SuggestedConfigCalibPAPattern().brim_pair;
    config.set_key_value(brim.first, new ConfigOptionEnum<BrimType>(brim.second));

    const auto first_positive = [&config](std::initializer_list<const char *> keys) {
        for (const char *key : keys) {
            const double value = config.get_abs_value_at(key, 0);
            if (std::isfinite(value) && value > 0.0) return value;
        }
        return 0.0;
    };
    if (params.accelerations.empty()) {
        double accel = first_positive({"outer_wall_acceleration", "inner_wall_acceleration", "default_acceleration"});
        if (accel <= 0.0) accel = motion_limit(config, "machine_max_acceleration_extruding");
        if (!std::isfinite(accel) || accel < 1.0)
            throw std::invalid_argument(_u8L("Set a positive acceleration in the process profile."));
        params.accelerations.push_back(accel);
    }
    if (cornering_kind(config) == ORCA_CORNERING_JUNCTION_DEVIATION) {
        set("default_junction_deviation", 0.0);
    } else if (config.get_abs_value_at("default_jerk", 0) > 0.0) {
        const double jerk = first_positive({"outer_wall_jerk", "inner_wall_jerk", "default_jerk"});
        for (const char *key : {"default_jerk", "outer_wall_jerk", "inner_wall_jerk", "top_surface_jerk", "infill_jerk", "travel_jerk"})
            set(key, jerk);
    }
    const double height = config.opt_float("layer_height");
    const double first_height = config.opt_float("initial_layer_print_height");
    if (!(nozzle > 0.0 && std::isfinite(nozzle) && height > 0.0 && height <= nozzle &&
          first_height > 0.0 && first_height <= nozzle))
        throw std::invalid_argument(_u8L("The nozzle and layer heights cannot produce a pressure advance pattern."));
    if (params.speeds.empty()) {
        double speed = CalibPressureAdvance::find_optimal_PA_speed(config, config.get_abs_value("line_width", nozzle), height, 0, 0);
        if (speed <= 0.0 && motion_limit(config, "filament_max_volumetric_speed") <= 0.0)
            speed = first_positive({"outer_wall_speed", "inner_wall_speed"});
        if (!std::isfinite(speed) || speed < 1.0)
            throw std::invalid_argument(_u8L("Set a positive outer wall speed and a usable filament flow limit."));
        params.speeds.push_back(speed);
    }
    set("outer_wall_speed", params.speeds.front());
    set("outer_wall_acceleration", *std::max_element(params.accelerations.begin(), params.accelerations.end()));

    const auto make_handle = [&](double width, double height) {
        auto *object = model.add_object("pa_pattern", "", TriangleMesh(its_make_cube(width, width, height)));
        object->add_instance();
        return object;
    };
    const double anchor_height = first_height + 3 * height;
    auto *first = make_handle(5.0, anchor_height);
    const auto &area = config.option<ConfigOptionPoints>("printable_area")->values;
    if (area.size() < 3)
        throw std::invalid_argument(_u8L("The printer profile has no usable build plate."));
    arrangement::ArrangePolygons items;
    arrangement::ArrangePolygons excluded;
    for (const BedExcludeRegion &region : get_bed_excluded_regions(config)) {
        if (region.polygon.size() < 3 || region.polygon.area() == 0 ||
            (region.has_z_range && (region.z_min >= anchor_height || region.z_max <= 0)))
            continue;
        arrangement::ArrangePolygon obstacle;
        obstacle.poly.contour = bed_exclusion_arrange_polygon(region.polygon);
        obstacle.bed_idx = 0;
        obstacle.is_virt_object = true;
        excluded.push_back(std::move(obstacle));
    }

    for (double accel : params.accelerations) {
        for (double speed : params.speeds) {
            auto *object = items.empty() ? first : make_handle(5.0, anchor_height);
            object->name = "pa_pattern_" + std::to_string(items.size() + 1);
            object->config.set_key_value("outer_wall_speed", new ConfigOptionFloatsNullable(1, speed));
            object->config.set_key_value("outer_wall_acceleration", new ConfigOptionFloatsNullable(1, accel));
            CalibPressureAdvancePattern pattern(params, config, is_bambu, *object, Vec3d::Zero());
            const double x = pattern.print_size_x() / 2 + 2.0;
            const double y = pattern.print_size_y() / 2 + 2.0;
            if (!std::isfinite(x) || !std::isfinite(y) || x <= 0 || y <= 0)
                throw std::invalid_argument(_u8L("The pressure advance pattern dimensions are invalid."));
            arrangement::ArrangePolygon item;
            item.poly.contour = pa_pattern_rectangle(-x, -y, x, y);
            item.itemid = int(items.size());
            item.bed_idx = 0;
            items.push_back(std::move(item));
        }
    }
    arrangement::ArrangeParams arrange;
    arrange.allow_rotations = false;
    arrange.printable_height = config.opt_float("printable_height");
    arrangement::arrange(items, excluded, arrangement::get_shrink_bedpts(&config, arrange), arrange);
    for (const auto &item : items) {
        if (item.bed_idx != 0)
            throw std::invalid_argument(_u8L("The pressure advance patterns do not fit on one plate. Reduce the number of samples or tests."));
        auto &object = *model.objects.at(size_t(item.itemid));
        const CalibPressureAdvancePattern pattern(params, config, is_bambu, object, Vec3d::Zero());
        auto position = pattern.handle_pos_offset();
        const Vec3d center = object.instance_bounding_box(0).center();
        position += Vec3d(unscale<double>(item.translation.x()) - center.x(),
                          unscale<double>(item.translation.y()) - center.y(), -center.z());
        object.instances.front()->set_offset(position);
        object.invalidate_bounding_box();
        object.ensure_on_bed();
    }
}

static void prepare_pa_pattern_layer_gcode(Model &model, const DynamicPrintConfig &config,
                                         const Calib_Params &params, bool is_bambu)
{
    const auto &area = config.option<ConfigOptionPoints>("printable_area")->values;
    if (area.size() < 3 || model.objects.empty() || model.objects.size() > 12 ||
        config.opt_bool("belt_printer") || config.opt_bool("is_imex"))
        throw std::invalid_argument(_u8L("This plate cannot print a pressure advance pattern. Prepare the calibration again."));
    const Polygon bed = Polygon::new_scale(area);
    const auto excluded = get_bed_excluded_regions(config);
    Polygons placed;
    CustomGCode::Info custom;
    for (const auto *object : model.objects) {
        if (object->name.rfind("pa_pattern_", 0) != 0 || object->instances.size() != 1 || object->volumes.size() != 1 ||
            !object->volumes.front()->is_model_part() || !object->instances.front()->printable)
            throw std::invalid_argument(_u8L("The pressure advance test requires a single printable handle per pattern."));
        CalibPressureAdvancePattern pattern(params, config, is_bambu, *object, Vec3d::Zero());
        const auto bb = object->instance_bounding_box(0);
        const double handle = pattern.handle_xy_size();
        if (std::abs(bb.size().x() - handle) > 0.01 || std::abs(bb.size().y() - handle) > 0.01 ||
            std::abs(bb.min.z()) > 0.001 || std::abs(bb.max.z() - pattern.max_layer_z()) > 0.001 ||
            pattern.max_layer_z() > config.opt_float("printable_height"))
            throw std::invalid_argument(_u8L("The pressure advance handle or layer height changed. Prepare the calibration again."));
        const Vec3d start = pattern.get_start_offset();
        const Polygon footprint = pa_pattern_rectangle(start.x() - 0.5, start.y() - 0.5,
            start.x() + pattern.print_size_x() + 0.5, start.y() + pattern.print_size_y() + 0.5);
        if (!diff(footprint, bed).empty() || !intersection(Polygons{footprint}, placed).empty())
            throw std::invalid_argument(_u8L("The pressure advance patterns overlap or extend beyond the plate."));
        for (const BedExcludeRegion &region : excluded) {
            if (region.polygon.size() >= 3 && (!region.has_z_range ||
                (region.z_min < pattern.max_layer_z() && region.z_max > 0)) &&
                !intersection(Polygons{footprint}, Polygons{region.polygon}).empty())
                throw std::invalid_argument(_u8L("A pressure advance pattern overlaps a printer exclusion zone."));
        }
        placed.push_back(footprint);
        auto gcode = pattern.generate_custom_gcodes(config, is_bambu, *object, Vec3d::Zero());
        if (custom.gcodes.empty())
            custom = std::move(gcode);
        else
            for (size_t i = 0; i < custom.gcodes.size(); ++i)
                custom.gcodes[i].extra += gcode.gcodes.at(i).extra;
    }
    model.plates_custom_gcodes[model.curr_plate_index] = std::move(custom);
}

int orca_session_prepare_pressure_advance(orca_session_t *s, const orca_pa_calibration_t *request, double *resolved_end)
{
    if (!s || !request || !resolved_end) return -1;
    s->clear_error();
    try {
        DynamicPrintConfig config = s->has_config ? s->config : DynamicPrintAndCLIConfig::full_print_config();
        double end;
        Calib_Params params = pressure_advance_params(config, *request, end);
        pressure_advance_defaults(config);
        Model model;
        if (params.mode == CalibMode::Calib_PA_Pattern) {
            const bool is_bambu = s->preset_bundle && s->preset_bundle->is_bbl_vendor();
            configure_pa_pattern(config, model, params, is_bambu);
            // Preflight the actual native paths before committing the replacement plate.
            prepare_pa_pattern_layer_gcode(model, config, params, is_bambu);
            model.plates_custom_gcodes.clear();
        } else {
            const bool tower = params.mode == CalibMode::Calib_PA_Tower;
            const fs::path file = fs::path(s->resources_path) / "calib" / "pressure_advance" /
                (tower ? "tower_with_seam.drc" : "pressure_advance_test.drc");
            const std::string name = tower ? _u8L("Pressure advance tower") : _u8L("Pressure advance line");
            if (s->resources_path.empty() || !load_drc(file.string().c_str(), &model, name.c_str()) || model.objects.size() != 1)
                throw std::runtime_error(_u8L("Could not load the bundled pressure advance model."));

            model.add_default_instances();
            ModelObject *object = model.objects.front();
            object->ensure_on_bed();
            if (tower) {
                const double height = std::round((end - params.start) / params.step) + 1;
                if (height < object->bounding_box_exact().size().z()) {
                    const Vec3d plane = Vec3d(0, 0, height) - object->instances.front()->get_offset();
                    Cut cut(object, 0, Geometry::translation_transform(plane), ModelObjectCutAttribute::KeepLower);
                    const ModelObjectPtrs &pieces = cut.perform_with_plane();
                    if (pieces.size() != 1 || !pieces.front() || pieces.front()->facets_count() == 0)
                        throw std::runtime_error(_u8L("Could not trim the pressure advance tower."));
                    model.delete_object(size_t(0));
                    object = model.add_object(*pieces.front());
                }

                const double nozzle = motion_limit(config, "nozzle_diameter");
                const double layer = config.opt_float("layer_height");
                if (!(nozzle > 0.0 && std::isfinite(nozzle) && layer > 0.0 && layer <= nozzle))
                    throw std::invalid_argument(_u8L("The nozzle and layer height cannot produce a pressure advance tower."));
                double width = config.get_abs_value("line_width", nozzle);
                if (width <= 0.0) width = Flow::auto_extrusion_width(frPerimeter, nozzle);
                const double max_flow = motion_limit(config, "filament_max_volumetric_speed");
                if (max_flow > 0.0) {
                    const double speed = max_flow / Flow(width, layer, nozzle).mm3_per_mm();
                    for (const char *key : {"outer_wall_speed", "inner_wall_speed"})
                        config.set_key_value(key, new ConfigOptionFloatsNullable(1, speed));
                }
                config.set_key_value("slow_down_layer_time", new ConfigOptionFloats{1.0});
                config.set_key_value("max_volumetric_extrusion_rate_slope", new ConfigOptionFloat(0.0));
                auto &opts = object->config;
                opts.set_key_value("alternate_extra_wall", new ConfigOptionBool(false));
                opts.set_key_value("seam_position", new ConfigOptionEnum<SeamPosition>(spRear));
                opts.set_key_value("wall_loops", new ConfigOptionInt(2));
                opts.set_key_value("top_shell_layers", new ConfigOptionInt(0));
                opts.set_key_value("bottom_shell_layers", new ConfigOptionInt(0));
                opts.set_key_value("sparse_infill_density", new ConfigOptionPercent(0));
                opts.set_key_value("brim_type", new ConfigOptionEnum<BrimType>(btEar));
                opts.set_key_value("brim_width", new ConfigOptionFloat(6.0));
                opts.set_key_value("brim_object_gap", new ConfigOptionFloat(0.0));
                opts.set_key_value("brim_ears_max_angle", new ConfigOptionFloat(135.0));
                opts.set_key_value("seam_slope_type", new ConfigOptionEnum<SeamScarfType>(SeamScarfType::None));
                object->ensure_on_bed();
                prepare_tower_belt_support(config, *object);
            }
            const auto &area = config.option<ConfigOptionPoints>("printable_area")->values;
            if (!area.empty()) {
                const Vec2d delta = BoundingBoxf(area).center() - object->bounding_box_exact().center().head<2>();
                object->translate_instances(Vec3d(delta.x(), delta.y(), 0));
            }
        }
        *resolved_end = end;
        commit_calibration_tower(s, std::move(model), std::move(config), std::move(params));
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -2;
    } catch (...) {
        s->set_error(_u8L("Could not prepare the pressure advance calibration."));
        return -2;
    }
}

int orca_session_restore_pressure_advance(orca_session_t *s, const orca_pa_calibration_t *request)
{
    if (!s || !request) return -1;
    s->clear_error();
    try {
        double end;
        s->calib_params = pressure_advance_params(s->config, *request, end);
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -2;
    } catch (...) {
        s->set_error(_u8L("Could not restore the pressure advance calibration."));
        return -2;
    }
}

int orca_object_option_supported(const char *key)
{
    if (!key || !*key) return 0;
    // TabPrintObject uses this exact union. Do not expose printer/global-only
    // options as object overrides: the slicing pipeline does not consume them.
    static const std::set<std::string> keys = [] {
        const auto objects = PrintObjectConfig().keys();
        const auto regions = PrintRegionConfig().keys();
        std::set<std::string> result(objects.begin(), objects.end());
        result.insert(regions.begin(), regions.end());
        result.insert("extruder");
        return result;
    }();
    const ConfigOptionDef *def = lookup_option_def(key);
    return def && !def->readonly && keys.count(key) != 0 ? 1 : 0;
}

static ModelVolume *model_part_at(ModelObject *object, int index)
{
    if (!object || index < 0) return nullptr;
    for (ModelVolume *volume : object->volumes)
        if (volume && volume->is_model_part() && index-- == 0) return volume;
    return nullptr;
}

// A material id belongs to a model. Give collisions a new name while keeping
// volumes copied together linked to the same material and config.
static t_model_material_id copy_clipboard_material(Model &destination, const ModelVolume &volume,
    std::map<t_model_material_id, t_model_material_id> &copied)
{
    const ModelMaterial *material = volume.material();
    const auto source_id = volume.material_id();
    if (source_id.empty() || !material)
        return {};
    auto [entry, inserted] = copied.try_emplace(source_id, source_id);
    if (inserted) {
        for (size_t suffix = 1; destination.get_material(entry->second); ++suffix)
            entry->second = source_id + "(" + std::to_string(suffix) + ")";
        auto *copy = destination.add_material(entry->second);
        copy->attributes = material->attributes;
        copy->config.assign_config(material->config);
    }
    return entry->second;
}

static void finish_clipboard_edit(orca_session_t *s, Model &&staged)
{
    s->model = std::move(staged);
    s->has_model = !s->model.objects.empty();
    s->has_explode_baseline = false;
    s->explode_baseline_offsets.clear();
    s->explode_factor_current = 0.f;
    s->explode_saved = false;
    s->explode_origin_offsets.clear();
    invalidate_object_slice(s);
}

static void assign_new_print_label(ModelObject &object, size_t index, std::set<size_t> &used_ids)
{
    ModelInstance *instance = object.instances[index];
    while (!used_ids.insert(instance->id().id).second) {
        instance = object.add_instance(*instance);
        std::swap(object.instances[index], object.instances.back());
        object.delete_last_instance();
    }
    instance->loaded_id = 0;
    instance->use_loaded_id_for_label = false;
    instance->set_assemble_transformation(instance->get_transformation());
}

// Like desktop paste placement and the large FillBedJob fallback, look for
// empty cells on the active plate, nearest the source first. A group uses one
// cell so its relative positions and individual instance transforms stay intact.
static std::vector<Vec2d> clone_empty_cells(const Model &model, const DynamicPrintConfig &config,
    const BoundingBoxf3 &group, double spacing, size_t wanted)
{
    const Polygon bed{get_bed_shape(config)};
    if (bed.size() < 3 || !group.defined || wanted == 0) return {};
    const BoundingBox bed_bounds = bed.bounding_box();
    const Vec2d low = unscale(bed_bounds.min), high = unscale(bed_bounds.max);
    const Vec2d size = group.size().head<2>();
    const Vec2d center = group.center().head<2>();
    const Vec2d half = 0.5 * (size + Vec2d::Constant(spacing));
    const Vec2d step = 2 * half;
    std::vector<BoundingBoxf> occupied;
    for (const ModelObject *object : model.objects)
        for (size_t i = 0; i < object->instances.size(); ++i) {
            const BoundingBoxf3 box = solid_instance_bounds(*object, i);
            if (box.defined) occupied.emplace_back(box.min.head<2>(), box.max.head<2>());
        }
    for (const BedExcludeRegion &region : get_bed_excluded_regions(config)) {
        if (region.polygon.size() < 3 || (region.has_z_range &&
            (region.z_max <= group.min.z() || region.z_min >= group.max.z()))) continue;
        const BoundingBox box = region.polygon.bounding_box();
        occupied.emplace_back(unscale(box.min), unscale(box.max));
    }
    // Bound candidate work on unusually large beds or very small models.
    const Vec2d origin = center.cwiseMax(low).cwiseMin(high);
    const Vec2d first = (low + half - origin).cwiseQuotient(step).array().ceil();
    const Vec2d last = (high - half - origin).cwiseQuotient(step).array().floor();
    std::vector<Vec2d> offsets;
    for (double col = std::max(first.x(), -64.); col <= std::min(last.x(), 64.); ++col)
        for (double row = std::max(first.y(), -64.); row <= std::min(last.y(), 64.); ++row) {
            const Vec2d point = origin + Vec2d(col, row).cwiseProduct(step);
            const BoundingBoxf cell(point - half, point + half);
            if (std::any_of(occupied.begin(), occupied.end(), [&cell](const auto &other) { return cell.overlap(other); }))
                continue;
            const Polygon footprint{Points{scaled<coord_t>(cell.min), scaled<coord_t>(Vec2d(cell.max.x(), cell.min.y())),
                scaled<coord_t>(cell.max), scaled<coord_t>(Vec2d(cell.min.x(), cell.max.y()))}};
            if (diff(Polygons{footprint}, Polygons{bed}).empty()) offsets.emplace_back(point - center);
        }
    std::stable_sort(offsets.begin(), offsets.end(), [](const Vec2d &a, const Vec2d &b) {
        return a.squaredNorm() < b.squaredNorm();
    });
    if (offsets.size() > wanted) offsets.resize(wanted);
    return offsets;
}

static size_t fill_clone_bed(Model &model, const DynamicPrintConfig &config, size_t object_index, size_t template_index,
    float spacing, bool rotate, bool align, std::set<size_t> &instance_ids)
{
    ModelObject &object = *model.objects[object_index];
    if (object.instances.size() >= 1000) return 0;
    ModelInstance &source = *object.instances[template_index];
    auto prototype = get_instance_arrange_poly(&source, config);
    auto params = plate_arrange_params(config, spacing, rotate, align);
    const Polygon bed{get_bed_shape(config)};
    const ExPolygons inflated = offset_ex(prototype.poly, params.min_obj_distance / 2);
    const double area = std::abs(inflated.empty() ? prototype.poly.area() : inflated.front().area());
    if (bed.size() < 3 || area <= 0) return 0;
    const auto count = size_t(std::clamp(std::floor(std::abs(bed.area()) / area), 0., double(1000 - object.instances.size())));
    const auto initial = object.instances.size();
    if (count + initial > 100) {
        const auto box = solid_instance_bounds(object, template_index);
        const auto offsets = clone_empty_cells(model, config, box, std::max({double(spacing), prototype.brim_width, 1.}), count);
        for (const Vec2d &offset : offsets) {
            auto *copy = object.add_instance(source);
            copy->set_offset(copy->get_offset() + Vec3d(offset.x(), offset.y(), 0));
            assign_new_print_label(object, object.instances.size() - 1, instance_ids);
        }
        return object.instances.size() - initial;
    }

    arrangement::ArrangePolygons items, fixed = plate_arrange_obstacles(config);
    for (ModelObject *existing : model.objects)
        for (ModelInstance *instance : existing->instances) {
            auto item = get_instance_arrange_poly(instance, config);
            if (item.poly.contour.size() < 3 || item.poly.contour.area() == 0) continue;
            if (existing == &object && instance->printable) {
                item.priority = 1;
                item.itemid = int(items.size());
                items.push_back(std::move(item));
            } else {
                item.bed_idx = 0;
                fixed.push_back(std::move(item));
            }
        }
    const size_t existing = items.size();
    if (existing == 0 || count == 0) return 0;
    prototype.setter = nullptr;
    for (size_t i = 0; i < count; ++i) {
        prototype.itemid = int(items.size());
        items.push_back(prototype);
    }
    std::atomic<bool> full{false};
    params.on_packed = [&full](const arrangement::ArrangePolygon &item) {
        if (item.bed_idx > 0 && item.priority == 0) full.store(true);
    };
    params.stopcondition = [&full] { return full.load(); };
    arrangement::update_arrange_items(items, fixed, &config, params);
    arrangement::arrange(items, fixed, arrangement::get_shrink_bedpts(&config, params), params);
    for (auto &item : items) {
        if (item.priority != 0 && item.bed_idx != 0) return 0;
    }
    for (auto &item : items) {
        if (item.bed_idx != 0 || item.priority != 0) continue;
        auto *copy = object.add_instance(source);
        copy->apply_arrange_result(item.translation.cast<double>(), item.rotation);
        assign_new_print_label(object, object.instances.size() - 1, instance_ids);
    }
    if (object.instances.size() > initial)
        for (auto &item : items)
            if (item.priority != 0) item.apply();
    return object.instances.size() - initial;
}

int orca_session_clone_selection(orca_session_t *s, int object, int instance, int copies,
    int auto_arrange, int fill_bed, float spacing_mm, int allow_rotation, int align_to_y)
{
    if (!s) return -1;
    s->clear_error();
    if (!s->has_model || s->model.objects.empty() || object < -1 || object >= int(s->model.objects.size()) ||
        instance < -1 || (object < 0 && (instance >= 0 || fill_bed)) ||
        (fill_bed ? copies != 0 : (copies < 1 || copies > 1000)) ||
        !std::isfinite(spacing_mm) || spacing_mm < 0 || spacing_mm > 100) {
        s->set_error(_u8L("Select model geometry and choose 1 to 1000 additional copies, or Fill bed for one object."));
        return -1;
    }
    try {
        ensure_default_config(s);
        Model staged = s->model;
        std::set<size_t> instance_ids, cut_ids;
        for (const ModelObject *original : staged.objects) {
            if (original->is_cut()) cut_ids.insert(original->cut_id.id().id);
            for (const ModelInstance *copy : original->instances) {
                instance_ids.insert(copy->id().id);
                if (copy->loaded_id > 0) instance_ids.insert(copy->loaded_id);
            }
        }
        const size_t first = object < 0 ? 0 : size_t(object);
        const size_t end = object < 0 ? s->model.objects.size() : first + 1;
        const size_t instance_index = size_t(std::max(instance, 0));
        BoundingBoxf3 group;
        for (size_t i = first; i < end; ++i) {
            const ModelObject &original = *s->model.objects[i];
            if (instance_index >= original.instances.size())
                throw std::runtime_error(_u8L("The selected copy is unavailable."));
            if (instance >= 0) group.merge(solid_instance_bounds(original, instance_index));
            else for (size_t index = 0; index < original.instances.size(); ++index)
                group.merge(solid_instance_bounds(original, index));
        }
        if (!group.defined) throw std::runtime_error(_u8L("The selection has no solid geometry to clone."));
        size_t added = 0;
        if (fill_bed) {
            if (!staged.objects[first]->instances[instance_index]->printable)
                throw std::runtime_error(_u8L("Select a printable copy to fill the bed."));
            added = fill_clone_bed(staged, s->config, first, instance_index, spacing_mm,
                                   allow_rotation != 0, align_to_y != 0, instance_ids);
        } else {
            if (size_t(copies) > (size_t(std::numeric_limits<int>::max()) - staged.objects.size()) / (end - first))
                throw std::runtime_error(_u8L("The resulting selection would contain too many objects."));
            const auto offsets = auto_arrange ? std::vector<Vec2d>{} : clone_empty_cells(staged, s->config, group, 1., size_t(copies));
            const Polygon bed{get_bed_shape(s->config)};
            const double beyond_bed = bed.size() >= 3 ? unscale(bed.bounding_box().max).x() - group.min.x() : group.size().x();
            for (size_t repeat = 0; repeat < size_t(copies); ++repeat) {
                Vec2d offset = Vec2d::Zero();
                if (repeat < offsets.size()) offset = offsets[repeat];
                else if (!auto_arrange) offset.x() = std::max(beyond_bed, group.size().x()) + 1 +
                    (repeat - offsets.size()) * (group.size().x() + 1);
                std::map<size_t, CutObjectBase> cut_groups;
                for (size_t i = first; i < end; ++i) {
                    const ModelObject &source = *s->model.objects[i];
                    ModelObject *copy = staged.add_object(source);
                    copy->config.assign_config(source.config);
                    copy->cut_connectors = source.cut_connectors;
                    if (source.is_cut()) {
                        auto [cut_group, inserted] = cut_groups.try_emplace(source.cut_id.id().id, source.cut_id);
                        if (inserted) {
                            do { cut_group->second.init(); } while (!cut_ids.insert(cut_group->second.id().id).second);
                        }
                        copy->cut_id.copy(cut_group->second);
                    }
                    if (instance >= 0)
                        for (size_t index = copy->instances.size(); index-- > 0;)
                            if (index != instance_index) copy->delete_instance(index);
                    copy->translate_instances(Vec3d(offset.x(), offset.y(), 0));
                    for (size_t index = 0; index < copy->instances.size(); ++index)
                        assign_new_print_label(*copy, index, instance_ids);
                    ++added;
                }
            }
            if (auto_arrange && arrange_plate_model(s, staged, spacing_mm, allow_rotation != 0, align_to_y != 0) != 0)
                return -2;
        }
        if (added > 0) finish_clipboard_edit(s, std::move(staged));
        return int(added);
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -2;
    } catch (...) {
        s->set_error(_u8L("Could not clone the model selection."));
        return -2;
    }
}

int orca_session_capture_model_selection(orca_session_t *s, int object, int copy, int part, int cut)
{
    if (!s) return -1;
    s->clear_error();
    if (!s->has_model || object < -1 || copy < -1 || part < -1 || (copy >= 0 && part >= 0) ||
        (object < 0 && (copy >= 0 || part >= 0)) || object >= int(s->model.objects.size()) ||
        (cut != 0 && cut != 1)) {
        s->set_error(_u8L("Select model geometry to copy or cut"));
        return -1;
    }

    try {
        ModelObject *source = object < 0 ? nullptr : s->model.objects[size_t(object)];
        if (copy >= 0 && size_t(copy) >= source->instances.size())
            throw std::runtime_error(_u8L("The selected copy is unavailable"));
        const ModelVolume *source_part = model_part_at(source, part);
        if (part >= 0 && !source_part)
            throw std::runtime_error(_u8L("The selected part is unavailable"));
        if (cut && source_part &&
            std::none_of(source->volumes.begin(), source->volumes.end(), [source_part](const ModelVolume *volume) {
                return volume != source_part && volume->is_model_part();
            }))
            throw std::runtime_error(_u8L("Cut the whole object to remove its only solid part"));

        auto next = std::make_unique<ModelClipboard>();
        std::map<t_model_material_id, t_model_material_id> materials;
        if (source_part) {
            next->part_source = source->id();
            ModelObject *copy_object = next->model.add_object();
            const auto material = copy_clipboard_material(next->model, *source_part, materials);
            auto *volume = copy_object->add_volume(*source_part, ModelVolumeType::INVALID, true);
            volume->set_material_id(material);
        } else {
            const size_t first = object < 0 ? 0 : size_t(object);
            const size_t end = object < 0 ? s->model.objects.size() : first + 1;
            for (size_t index = first; index < end; ++index) {
                const ModelObject &original = *s->model.objects[index];
                ModelObject *copy_object = next->model.add_object(original);
                copy_object->config.assign_config(original.config);
                copy_object->cut_connectors = original.cut_connectors;
                for (size_t i = 0; i < original.volumes.size(); ++i)
                    copy_object->volumes[i]->set_material_id(
                        copy_clipboard_material(next->model, *original.volumes[i], materials));
                if (copy >= 0)
                    for (size_t i = copy_object->instances.size(); i-- > 0;)
                        if (i != size_t(copy))
                            copy_object->delete_instance(i);
            }
        }

        if (cut) {
            Model staged = s->model;
            if (object < 0) {
                staged.clear_objects();
            } else if (source_part) {
                auto *target = staged.objects[size_t(object)];
                const auto found = std::find(source->volumes.begin(), source->volumes.end(), source_part);
                target->delete_volume(size_t(found - source->volumes.begin()));
                target->invalidate_cut();
            } else if (copy >= 0 && source->instances.size() > 1) {
                staged.objects[size_t(object)]->delete_instance(size_t(copy));
            } else {
                staged.delete_object(size_t(object));
            }
            finish_clipboard_edit(s, std::move(staged));
        }
        s->model_clipboard = std::move(next);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -2;
    } catch (...) {
        s->set_error(_u8L("Could not copy the model selection"));
        return -2;
    }
}

static Vec3d clipboard_paste_offset(const orca_session_t &session, const Model &source)
{
    const BoundingBoxf3 group = source.bounding_box_exact();
    if (!group.defined) return Vec3d::Zero();
    BoundingBoxf bed(Vec2d::Zero(), Vec2d(220, 220));
    if (const auto *area = session.config.option<ConfigOptionPoints>("printable_area"); area && !area->values.empty()) {
        bed = BoundingBoxf{};
        for (const Vec2d &point : area->values)
            bed.merge(point);
    }

    std::vector<BoundingBoxf> occupied;
    for (const ModelObject *object : session.model.objects)
        for (size_t instance = 0; instance < object->instances.size(); ++instance) {
            const BoundingBoxf3 box = object->instance_bounding_box(instance);
            if (box.defined)
                occupied.emplace_back(box.min.head<2>(), box.max.head<2>());
        }
    const Vec2d center = bed.center() - group.center().head<2>();
    const double dx = group.size().x() + 2.0, dy = group.size().y() + 2.0;
    const std::array<Vec2d, 6> candidates{Vec2d::Zero(), Vec2d(dx, 0), Vec2d(0, dy),
                                         Vec2d(-dx, 0), Vec2d(0, -dy), center};
    for (const auto &offset : candidates) {
        const BoundingBoxf footprint(group.min.head<2>() + offset, group.max.head<2>() + offset);
        if (bed.contains(footprint) && std::none_of(occupied.begin(), occupied.end(),
            [&footprint](const BoundingBoxf &other) { return footprint.overlap(other); }))
            return Vec3d(offset.x(), offset.y(), 0);
    }
    return Vec3d(center.x(), center.y(), 0);
}

int orca_session_paste_model_selection(orca_session_t *s, int object)
{
    if (!s) return -1;
    s->clear_error();
    if (!s->model_clipboard) {
        s->set_error(_u8L("Copy or cut a model before pasting"));
        return -1;
    }
    const ModelClipboard &clipboard = *s->model_clipboard;
    if (clipboard.part_source.valid() && (object < 0 || object >= int(s->model.objects.size()))) {
        s->set_error(_u8L("Select an object to paste the part into"));
        return -1;
    }

    try {
        Model staged = s->model;
        std::map<t_model_material_id, t_model_material_id> materials;
        int destination = object;
        if (clipboard.part_source.valid()) {
            ModelObject *target = staged.objects[size_t(object)];
            const ModelVolume &source = *clipboard.model.objects.front()->volumes.front();
            const BoundingBoxf3 target_box = target->raw_mesh_bounding_box();
            const auto material = copy_clipboard_material(staged, source, materials);
            ModelVolume *volume = target->add_volume(source, ModelVolumeType::INVALID, true);
            volume->set_material_id(material);
            volume->invalidate_cut_info();
            if (clipboard.part_source != target->id()) {
                const auto box = source.mesh().bounding_box().transformed(source.get_matrix());
                volume->translate(Vec3d(target_box.max.x() - box.min.x() + 2,
                                       target_box.min.y() - box.min.y(), target_box.min.z() - box.min.z()));
            }
            target->invalidate_bounding_box();
        } else {
            destination = int(staged.objects.size());
            const Vec3d offset = clipboard_paste_offset(*s, clipboard.model);
            std::map<size_t, CutObjectBase> cut_groups;
            std::set<size_t> cut_ids;
            std::set<size_t> instance_ids;
            for (const ModelObject *existing : staged.objects) {
                if (existing->is_cut()) cut_ids.insert(existing->cut_id.id().id);
                for (const ModelInstance *instance : existing->instances) {
                    instance_ids.insert(instance->id().id);
                    if (instance->loaded_id > 0) instance_ids.insert(instance->loaded_id);
                }
            }
            for (const ModelObject *source : clipboard.model.objects) {
                ModelObject *target = staged.add_object(*source);
                target->config.assign_config(source->config);
                target->cut_connectors = source->cut_connectors;
                if (source->is_cut()) {
                    auto [group, inserted] = cut_groups.try_emplace(source->cut_id.id().id, source->cut_id);
                    if (inserted) {
                        do { group->second.init(); } while (!cut_ids.insert(group->second.id().id).second);
                    }
                    target->cut_id.copy(group->second);
                }
                for (size_t i = 0; i < source->volumes.size(); ++i)
                    target->volumes[i]->set_material_id(copy_clipboard_material(staged, *source->volumes[i], materials));
                target->translate_instances(offset);
                for (size_t i = 0; i < target->instances.size(); ++i) {
                    // Imported print labels can overlap the range of newly
                    // allocated object IDs. Keep every new print label distinct.
                    assign_new_print_label(*target, i, instance_ids);
                }
            }
        }
        finish_clipboard_edit(s, std::move(staged));
        return destination;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -2;
    } catch (...) {
        s->set_error(_u8L("Could not paste the model selection"));
        return -2;
    }
}

// Desktop copies share height, tilt and scale (Selection::synchronize_unselected_instances).
// XY placement and rotation around bed Z belong to an individual copy. A solid
// part belongs to the shared ModelObject and uses its parent's coordinate system.
int orca_session_transform_selection(orca_session_t *s, int object_index, int copy_index, int part_index,
                                     orca_transform_operation_t operation, int axis, double x, double y, double z)
{
    if (!s || !s->has_model) return -1;
    s->clear_error();
    const auto fail = [&](const char *detail) { s->set_error(detail); return -1; };
    if (object_index < 0 || size_t(object_index) >= s->model.objects.size() ||
        copy_index < -1 || part_index < -1 || (copy_index == -1) == (part_index == -1))
        return fail("Choose one copy or one model part");
    ModelObject *object = s->model.objects[size_t(object_index)];
    if (!object) return fail("The selected object is unavailable");
    const Vec3d values(x, y, z);
    if (!values.allFinite()) return fail("Enter finite values");
    if (operation != ORCA_TRANSFORM_MOVE && operation != ORCA_TRANSFORM_ROTATE && operation != ORCA_TRANSFORM_SCALE)
        return fail("Unknown transform");
    if (operation == ORCA_TRANSFORM_ROTATE && (axis < 0 || axis > 2))
        return fail("Choose a valid rotation axis");
    if (operation == ORCA_TRANSFORM_SCALE && (values.minCoeff() <= 0. || values.maxCoeff() > 100.))
        return fail("Scale must be greater than zero and at most 10000 percent");
    try {
        if (copy_index != -1) {
            if (size_t(copy_index) >= object->instances.size() || !object->instances[size_t(copy_index)])
                return fail("The selected copy is unavailable");
            if (operation == ORCA_TRANSFORM_SCALE || (operation == ORCA_TRANSFORM_ROTATE && axis != 2) ||
                (operation == ORCA_TRANSFORM_MOVE && z != 0.))
                return fail("Copies share scale, height and tilt. Apply this change to all copies.");
            ModelInstance *instance = object->instances[size_t(copy_index)];
            Transform3d next = instance->get_matrix();
            if (operation == ORCA_TRANSFORM_MOVE)
                next.translation() += values;
            else {
                const Vec3d pivot = object->instance_bounding_box(*instance).center();
                next = Eigen::Translation3d(pivot) * Eigen::AngleAxisd(x * (M_PI / 180.), Vec3d::UnitZ()) *
                       Eigen::Translation3d(-pivot) * next;
            }
            if (!next.matrix().allFinite() || next.translation().cwiseAbs().maxCoeff() > 1.e6)
                return fail("The copy would be outside the supported coordinate range");
            instance->set_transformation(Geometry::Transformation(next));
        } else {
            ModelVolume *part = model_part_at(object, part_index);
            if (!part || part->mesh().empty()) return fail("The selected model part is unavailable");
            Transform3d next = part->get_matrix();
            const auto &hull = part->get_convex_hull();
            if (operation == ORCA_TRANSFORM_MOVE)
                next.translation() += values;
            else {
                const Vec3d pivot = hull.transformed_bounding_box(next).center();
                if (operation == ORCA_TRANSFORM_ROTATE)
                    next.linear() = Eigen::AngleAxisd(x * (M_PI / 180.), Vec3d::Unit(axis)) * next.linear();
                else
                    next.linear() = next.linear() * values.asDiagonal();
                next.translation() += pivot - hull.transformed_bounding_box(next).center();
            }
            if (!next.matrix().allFinite() || next.translation().cwiseAbs().maxCoeff() > 1.e6 ||
                next.linear().colwise().norm().minCoeff() < 1.e-6 || next.linear().colwise().norm().maxCoeff() > 1.e6)
                return fail("The part would be outside the supported coordinate range");
            part->set_transformation(next);
        }
        object->invalidate_bounding_box();
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -2;
    } catch (...) {
        return fail("Could not transform the selection");
    }
}

int orca_session_selection_info(orca_session_t *s, int object_index, int instance_index,
                                int part_index, orca_selection_info *result)
{
    if (!s || !s->has_model || !result || object_index < 0 || size_t(object_index) >= s->model.objects.size() ||
        instance_index < 0 || part_index < -1)
        return -1;
    try {
        ModelObject *obj = s->model.objects[size_t(object_index)];
        if (!obj || size_t(instance_index) >= obj->instances.size() || !obj->instances[size_t(instance_index)])
            return -2;
        const ModelVolume *part = model_part_at(obj, part_index);
        if (part_index >= 0 && !part) return -2;
        const Transform3d instance = obj->instances[size_t(instance_index)]->get_matrix();
        BoundingBoxf3 bounds;
        orca_selection_info info{};
        // Mirror Plater's convex hull dimensions and use this copy's transform
        // for the volume as well. Copies may have different scale or mirroring.
        for (const ModelVolume *volume : obj->volumes) {
            if (!volume || !volume->is_model_part() || (part && volume != part)) continue;
            const Transform3d world = instance * volume->get_matrix();
            bounds.merge(volume->get_convex_hull().transformed_bounding_box(world));
            const TriangleMeshStats &stats = volume->mesh().stats();
            info.volume_mm3 += stats.volume * std::abs(world.linear().determinant());
            info.triangles += volume->mesh().facets_count();
            info.open_edges += stats.open_edges;
        }
        if (!bounds.defined || !std::isfinite(info.volume_mm3)) return -2;
        const Vec3d size = bounds.size();
        if (!size.allFinite()) return -2;
        info.width_mm = size.x();
        info.depth_mm = size.y();
        info.height_mm = size.z();
        *result = info;
        return 0;
    } catch (...) {
        return -3;
    }
}

int orca_override_supported(int scope, const char *key)
{
    if (scope == 0) return orca_object_option_supported(key);
    if ((scope != 1 && scope != 2) || !key || !*key) return 0;
    // TabPrintPart and TabPrintLayer share regional settings. Only height
    // ranges accept a different layer height. Both can assign a filament.
    static const auto keys = PrintRegionConfig().keys();
    const auto *def = lookup_option_def(key);
    return def && !def->readonly && (std::strcmp(key, "extruder") == 0 ||
        (scope == 2 && std::strcmp(key, "layer_height") == 0) ||
        std::find(keys.begin(), keys.end(), key) != keys.end());
}

static ModelObject *override_object(orca_session_t *s, int index)
{
    if (!s || !s->has_model || index < 0 || index >= int(s->model.objects.size())) return nullptr;
    return s->model.objects[size_t(index)];
}

static ModelConfig *override_config(ModelObject *object, int scope, int child)
{
    if (!object) return nullptr;
    if (scope == 0) return &object->config;
    if (scope == 1) {
        auto *part = model_part_at(object, child);
        return part ? &part->config : nullptr;
    }
    auto &ranges = object->layer_config_ranges;
    if (scope != 2 || child < 0 || size_t(child) >= ranges.size()) return nullptr;
    return &std::next(ranges.begin(), child)->second;
}

static double inherited_layer_height(orca_session_t *s, const ModelObject &object)
{
    ensure_default_config(s);
    const double height = object.config.has("layer_height") ? object.config.opt_float("layer_height")
                                                          : s->config.opt_float("layer_height");
    if (!std::isfinite(height) || height <= 0)
        throw std::runtime_error(_u8L("Choose a positive object layer height first"));
    return height;
}

int orca_session_range_count(orca_session_t *s, int index)
{
    auto *object = override_object(s, index);
    return object ? int(object->layer_config_ranges.size()) : 0;
}

int orca_session_range_bounds(orca_session_t *s, int index, int range, double *lo, double *hi)
{
    if (!lo || !hi || range < 0 || range >= orca_session_range_count(s, index)) return -1;
    const auto &ranges = s->model.objects[size_t(index)]->layer_config_ranges;
    const auto &bounds = std::next(ranges.begin(), range)->first;
    *lo = bounds.first;
    *hi = bounds.second;
    return 0;
}

int orca_session_put_range(orca_session_t *s, int index, int range, double lo, double hi)
{
    auto *object = override_object(s, index);
    if (!object) return -1;
    s->clear_error();
    try {
        auto &ranges = object->layer_config_ranges;
        if (range < -1 || range >= int(ranges.size()) || !std::isfinite(lo) || !std::isfinite(hi) ||
            lo < 0 || hi - lo < 0.001 || hi > 100000) {
            s->set_error(_u8L("Enter a valid start and end height in millimeters"));
            return -2;
        }
        auto previous = range < 0 ? ranges.end() : std::next(ranges.begin(), range);
        const t_layer_height_range bounds{lo, hi};
        if (previous != ranges.end() && previous->first == bounds) return range;
        for (auto it = ranges.begin(); it != ranges.end(); ++it) {
            if (it != previous && it->first.first < hi && lo < it->first.second) {
                s->set_error(_u8L("Height ranges cannot overlap"));
                return -2;
            }
        }
        ModelConfig config;
        if (previous != ranges.end()) config.assign_config(previous->second);
        else {
            config.set_key_value("layer_height", new ConfigOptionFloat(inherited_layer_height(s, *object)));
            config.set_key_value("extruder", new ConfigOptionInt(0));
        }
        const auto inserted = ranges.emplace(bounds, config);
        if (!inserted.second) return -2;
        if (previous != ranges.end()) ranges.erase(previous);
        invalidate_object_slice(s);
        return int(std::distance(ranges.begin(), inserted.first));
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -3;
    }
}

int orca_session_remove_range(orca_session_t *s, int index, int range)
{
    if (range < 0 || range >= orca_session_range_count(s, index)) return -1;
    s->clear_error();
    auto &ranges = s->model.objects[size_t(index)]->layer_config_ranges;
    ranges.erase(std::next(ranges.begin(), range));
    invalidate_object_slice(s);
    return 0;
}

int orca_session_set_override(orca_session_t *s, int index, int scope, int child, const char *key, const char *value)
{
    auto *object = override_object(s, index);
    auto *config = override_config(object, scope, child);
    if (!config || !key) return -1;
    s->clear_error();
    try {
        if (!orca_override_supported(scope, key)) {
            s->set_error(_u8L("This setting is unavailable for the selected item"));
            return -3;
        }
        const bool height = std::strcmp(key, "layer_height") == 0;
        const bool filament = std::strcmp(key, "extruder") == 0;
        DynamicPrintConfig staged = config->get();
        if (value) {
            staged.set_deserialize_strict(key, value);
            if (filament && staged.opt_int(key) < 0)
                throw std::runtime_error(_u8L("Choose a valid filament"));
            if (height && scope == 2) {
                if (!object->layer_height_profile.empty())
                    throw std::runtime_error(_u8L("Reset variable layer heights before changing the height of a range"));
                ensure_default_config(s);
                const double h = staged.opt_float(key);
                const int slot = staged.has("extruder") && staged.opt_int("extruder") > 0 ?
                    staged.opt_int("extruder") : (object->config.has("extruder") ? object->config.opt_int("extruder") : 0);
                const auto *mapping = s->config.option<ConfigOptionInts>("filament_map");
                const auto *diameters = s->config.option<ConfigOptionFloats>("nozzle_diameter");
                const int nozzle = slot > 0 && mapping && size_t(slot) <= mapping->values.size()
                    ? mapping->values[size_t(slot - 1)] : 1;
                if (!diameters || nozzle < 1 || size_t(nozzle) > diameters->values.size())
                    throw std::runtime_error(_u8L("Select a valid nozzle for this filament"));
                if (!std::isfinite(h) || h < Slicing::min_layer_height_from_nozzle(s->config, nozzle) ||
                    h > Slicing::max_layer_height_from_nozzle(s->config, nozzle))
                    throw std::runtime_error(_u8L("Layer height is outside the selected nozzle's limits"));
            }
        } else if (scope == 2 && height) {
            // layer_height_profile_from_ranges needs an explicit thickness.
            staged.set_key_value(key, new ConfigOptionFloat(inherited_layer_height(s, *object)));
        } else if (scope == 2 && filament) {
            staged.set_key_value(key, new ConfigOptionInt(0));
        } else {
            staged.erase(key);
        }
        if (staged != config->get()) {
            config->assign_config(std::move(staged));
            invalidate_object_slice(s);
        }
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -3;
    }
}

int orca_session_get_override(orca_session_t *s, int index, int scope, int child,
                              const char *key, char *buf, size_t len)
{
    if (!buf || len == 0 || !key) return -1;
    buf[0] = '\0';
    try {
        const auto *config = override_config(override_object(s, index), scope, child);
        if (!config) return -1;
        if (!config->has(key)) return -2;
        const std::string val = config->opt_serialize(key);
        if (val.size() >= len) {
            s->set_error("buffer too small");
            return -3;
        }
        std::memcpy(buf, val.c_str(), val.size() + 1);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(ex.what());
        return -4;
    }
}

// Keep the original object-only ABI for existing callers.
int orca_session_set_object_option(orca_session_t *s, int index, const char *key, const char *value)
{
    return value ? orca_session_set_override(s, index, 0, 0, key, value) : -1;
}

int orca_session_get_object_option(orca_session_t *s, int index, const char *key, char *buf, size_t len)
{
    return orca_session_get_override(s, index, 0, 0, key, buf, len);
}

int orca_session_erase_object_option(orca_session_t *s, int index, const char *key)
{
    return orca_session_set_override(s, index, 0, 0, key, nullptr);
}

static SlicingParameters layer_profile_parameters(orca_session_t *s, int index)
{
    ensure_default_config(s);
    DynamicPrintConfig config = s->config;
    normalize_flush_config(config);
    // Applying without processing obtains the actual printer/nozzle variants,
    // shrinkage and object transforms used by slicing, without altering the
    // session or recomputing extrusion paths.
    Print print;
    print.apply(s->model, std::move(config));
    const auto validation = print.validate();
    if (!validation.string.empty()) throw std::runtime_error(validation.string);
    const ObjectID id = s->model.objects[size_t(index)]->id();
    for (const PrintObject *object : print.objects()) {
        if (object->model_object()->id() != id) continue;
        const auto params = object->slicing_parameters();
        if (!params.valid || !std::isfinite(params.min_layer_height) || !std::isfinite(params.max_layer_height) ||
            !std::isfinite(params.object_print_z_uncompensated_height()) ||
            !std::isfinite(params.first_object_layer_height) || params.first_object_layer_height <= 0 || params.min_layer_height <= 0 ||
            params.max_layer_height < params.min_layer_height || params.object_print_z_uncompensated_height() <= 0)
            throw std::runtime_error(_u8L("The printer has invalid layer-height limits"));
        return params;
    }
    throw std::runtime_error(_u8L("Select a printable object to edit its layer heights"));
}

int orca_session_export_layer_profile(orca_session_t *s, int index,
    orca_layer_profile_info_t *info, orca_layer_height_point_t **points)
{
    if (info) *info = {};
    if (points) *points = nullptr;
    if (!s || !info || !points || !s->has_model || index < 0 || index >= int(s->model.objects.size())) return -1;
    s->clear_error();
    try {
        const ModelObject *object = s->model.objects[size_t(index)];
        if (!object) return -1;
        const auto params = layer_profile_parameters(s, index);
        std::vector<coordf_t> profile;
        PrintObject::update_layer_height_profile(*object, params, profile);
        if (profile.empty() || profile.size() % 2 != 0 ||
            std::any_of(profile.begin(), profile.end(), [](double value) { return !std::isfinite(value); }))
            throw std::runtime_error(_u8L("Invalid layer-height profile"));
        const size_t count = profile.size() / 2;
        auto *data = static_cast<orca_layer_height_point_t *>(std::malloc(count * sizeof(orca_layer_height_point_t)));
        if (!data) return -3;
        for (size_t i = 0; i < count; ++i) data[i] = {profile[2 * i], profile[2 * i + 1]};
        *info = {params.min_layer_height, params.max_layer_height, params.object_print_z_uncompensated_height(),
                 count, !object->layer_height_profile.empty() && profile == object->layer_height_profile.get() ? 1 : 0};
        *points = data;
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("layer heights: ") + ex.what()); return -2;
    }
}

int orca_session_edit_layer_profile(orca_session_t *s, int index, int mode, float quality, int radius, int keep_min)
{
    if (!s || !s->has_model || index < 0 || index >= int(s->model.objects.size())) return -1;
    s->clear_error();
    try {
        ModelObject *object = s->model.objects[size_t(index)];
        if (!object) return -1;
        if (mode < 0 || mode > 2 ||
            (mode == 0 && (!std::isfinite(quality) || quality < 0 || quality > 1)) ||
            (mode == 1 && (radius < 1 || radius > 10 || (keep_min != 0 && keep_min != 1))))
            throw std::runtime_error(_u8L("Choose a valid adaptive quality or smoothing radius"));
        if (mode == 2) object->layer_height_profile.clear();
        else {
            const auto params = layer_profile_parameters(s, index);
            std::vector<coordf_t> profile;
            if (mode == 0) profile = layer_height_profile_adaptive(params, *object, quality);
            else {
                PrintObject::update_layer_height_profile(*object, params, profile);
                profile = smooth_height_profile(profile, params, HeightProfileSmoothingParams(unsigned(radius), keep_min != 0));
            }
            if (profile.empty() || profile.size() % 2 != 0 ||
                std::any_of(profile.begin(), profile.end(), [](double value) { return !std::isfinite(value); }))
                throw std::runtime_error(_u8L("The native layer-height operation produced an invalid profile"));
            object->layer_height_profile.set(std::move(profile));
        }
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("layer heights: ") + ex.what()); return -2;
    }
}

int orca_session_brush_layer_profile(orca_session_t *s, int index, int action,
    double band_width, const double *z, size_t point_count)
{
    if (!s || !s->has_model || index < 0 || index >= int(s->model.objects.size())) return -1;
    s->clear_error();
    try {
        ModelObject *object = s->model.objects[size_t(index)];
        if (!object) return -1;
        constexpr std::array actions{LAYER_HEIGHT_EDIT_ACTION_INCREASE, LAYER_HEIGHT_EDIT_ACTION_DECREASE,
            LAYER_HEIGHT_EDIT_ACTION_REDUCE, LAYER_HEIGHT_EDIT_ACTION_SMOOTH};
        if (action < 0 || size_t(action) >= actions.size() || !std::isfinite(band_width) ||
            band_width < 1.5 || band_width > 10 || !z || point_count == 0 || point_count > 4096)
            throw std::runtime_error(_u8L("Choose a valid layer-height brush and stroke"));

        const auto params = layer_profile_parameters(s, index);
        const double object_height = params.object_print_z_uncompensated_height();
        for (size_t i = 0; i < point_count; ++i)
            if (!std::isfinite(z[i]) || z[i] < 0 || z[i] > object_height)
                throw std::runtime_error(_u8L("The stroke must stay within the object's height"));
        if (params.first_object_layer_height_fixed() && object_height <= params.first_object_layer_height)
            return 0;

        auto valid_profile = [object_height](const std::vector<coordf_t> &curve) {
            if (curve.size() < 4 || curve.size() % 2 != 0 || curve.front() != 0 ||
                std::abs(curve[curve.size() - 2] - object_height) > 1e-3 || curve[curve.size() - 4] > object_height)
                return false;
            for (size_t i = 0; i < curve.size(); i += 2)
                if (!std::isfinite(curve[i]) || !std::isfinite(curve[i + 1]) || curve[i + 1] <= 0 ||
                    (i > 0 && curve[i] < curve[i - 2]))
                    return false;
            return true;
        };
        std::vector<coordf_t> profile;
        PrintObject::update_layer_height_profile(*object, params, profile);
        if (!valid_profile(profile))
            throw std::runtime_error(_u8L("Invalid layer-height profile"));
        // 3MF rounds stored coordinates. Match the exact top that the native brush expects.
        profile[profile.size() - 2] = object_height;
        const auto original = profile;
        constexpr double strength = 0.005;
        const double spacing = band_width * 0.25;
        auto brush = [&](double position) {
            adjust_layer_height_profile(*object, params, profile, position, strength, band_width, actions[size_t(action)]);
        };
        brush(z[0]);
        double remaining = spacing;
        size_t samples = 1;
        for (size_t i = 1; i < point_count; ++i) {
            const double difference = z[i] - z[i - 1];
            const double distance = std::abs(difference);
            for (; remaining <= distance; remaining += spacing) {
                if (++samples > 8192)
                    throw std::runtime_error(_u8L("The layer-height stroke is too long"));
                brush(std::clamp(z[i - 1] + std::copysign(remaining, difference), 0.0, object_height));
            }
            remaining -= distance;
        }
        if (remaining <= 0.5 * spacing) brush(z[point_count - 1]);
        if (profile == original) return 0;
        if (!valid_profile(profile))
            throw std::runtime_error(_u8L("The native layer-height operation produced an invalid profile"));
        object->layer_height_profile.set(std::move(profile));
        invalidate_object_slice(s);
        return 1;
    } catch (const std::exception &ex) {
        s->set_error(std::string("layer heights: ") + ex.what());
        return -2;
    }
}

int orca_session_set_object_extruder(
    orca_session_t *s, int index, int extruder_1based)
{
    char buf[32];
    std::snprintf(buf, sizeof(buf), "%d", extruder_1based);
    return orca_session_set_object_option(s, index, "extruder", buf);
}

int orca_session_snapshot(orca_session_t *s, const char *path)
{
    return orca_session_save_3mf(s, path);
}

int orca_session_restore_snapshot(orca_session_t *s, const char *path)
{
    if (!s || !path)
        return -1;
    // Preserve bed size across restore when possible
    float bw = 220, bd = 220, bh = 250;
    orca_session_bed_size(s, &bw, &bd, &bh);
    int rc = load_model_impl(s, path, false, true, true);
    if (rc != 0)
        return rc;
    // Snapshot is a full plate state — drop explode baselines
    s->explode_saved = false;
    s->explode_origin_offsets.clear();
    // Re-assert bed if stripped
    float w2 = 0, d2 = 0, h2 = 0;
    if (orca_session_bed_size(s, &w2, &d2, &h2) != 0 || w2 < 1.f)
        orca_session_set_printable_area(s, bw, bd, bh);
    return 0;
}

} // extern "C"

// -----------------------------------------------------------------------------
// Facet painting (support / seam / MMU / fuzzy) via ModelVolume FacetsAnnotation
// Helpers are C++-only (not extern "C") because they return Eigen types.
// -----------------------------------------------------------------------------

namespace {

FacetsAnnotation *paint_annotation_for(ModelVolume *vol, int paint_kind)
{
    if (!vol)
        return nullptr;
    switch (paint_kind) {
    case 0: return &vol->supported_facets;
    case 1: return &vol->seam_facets;
    case 2: return &vol->mmu_segmentation_facets;
    case 3: return &vol->fuzzy_skin_facets;
    default: return nullptr;
    }
}

bool paint_state_valid(int paint_kind, int state)
{
    if (state < 0)
        return false;
    if (paint_kind == 0 || paint_kind == 1)
        return state <= 2; // NONE / ENFORCER / BLOCKER
    if (paint_kind == 2)
        return state <= int(EnforcerBlockerType::ExtruderMax);
    if (paint_kind == 3)
        return state <= 1; // NONE / FUZZY_SKIN(=ENFORCER)
    return false;
}

Transform3d volume_world_matrix(const ModelObject *obj, const ModelVolume *vol, size_t instance = 0)
{
    Transform3d inst = Transform3d::Identity();
    if (obj && instance < obj->instances.size() && obj->instances[instance])
        inst = obj->instances[instance]->get_transformation().get_matrix();
    return inst * vol->get_matrix();
}

int paint_volume_near_point(
    ModelVolume *vol,
    const Transform3d &world_matrix,
    const Vec3f &hit_world,
    float radius_mm,
    int paint_kind,
    EnforcerBlockerType ebt)
{
    FacetsAnnotation *ann = paint_annotation_for(vol, paint_kind);
    if (!ann)
        return 0;
    const indexed_triangle_set &its = vol->mesh().its;
    if (its.indices.empty())
        return 0;

    const float r2 = radius_mm * radius_mm;
    const float r_min = std::max(radius_mm, 0.15f);
    const float r2_min = r_min * r_min;

    TriangleSelector selector(vol->mesh());
    // Keep existing paint when present
    if (!ann->empty())
        selector.deserialize(ann->get_data(), false);

    int painted = 0;
    int closest_idx = -1;
    float closest_d2 = std::numeric_limits<float>::max();

    for (int fi = 0; fi < int(its.indices.size()); ++fi) {
        const stl_triangle_vertex_indices &face = its.indices[size_t(fi)];
        const Vec3f &a = its.vertices[size_t(face[0])];
        const Vec3f &b = its.vertices[size_t(face[1])];
        const Vec3f &c = its.vertices[size_t(face[2])];
        const Vec3f centroid_local = (a + b + c) / 3.f;
        const Vec3d cw = world_matrix * centroid_local.cast<double>();
        const Vec3f cwf = cw.cast<float>();
        const float d2 = (cwf - hit_world).squaredNorm();
        if (d2 < closest_d2) {
            closest_d2 = d2;
            closest_idx = fi;
        }
        if (d2 <= r2) {
            selector.set_facet(fi, ebt);
            ++painted;
        }
    }
    // Always paint at least the nearest facet if within a small snap radius
    if (painted == 0 && closest_idx >= 0 && closest_d2 <= r2_min * 4.f) {
        selector.set_facet(closest_idx, ebt);
        painted = 1;
    }
    if (painted > 0)
        ann->set(selector);
    return painted;
}

int paint_volume_all(ModelVolume *vol, int paint_kind, EnforcerBlockerType ebt)
{
    FacetsAnnotation *ann = paint_annotation_for(vol, paint_kind);
    if (!ann)
        return 0;
    const indexed_triangle_set &its = vol->mesh().its;
    if (its.indices.empty())
        return 0;
    TriangleSelector selector(vol->mesh());
    if (!ann->empty())
        selector.deserialize(ann->get_data(), false);
    for (int fi = 0; fi < int(its.indices.size()); ++fi)
        selector.set_facet(fi, ebt);
    ann->set(selector);
    return int(its.indices.size());
}

void append_its_world(
    const indexed_triangle_set &src,
    const Transform3d &world,
    std::vector<float> &pos,
    std::vector<uint32_t> &idx)
{
    const uint32_t base = uint32_t(pos.size() / 3);
    for (const Vec3f &v : src.vertices) {
        const Vec3d w = world * v.cast<double>();
        pos.push_back(float(w.x()));
        pos.push_back(float(w.y()));
        pos.push_back(float(w.z()));
    }
    for (const auto &f : src.indices) {
        idx.push_back(base + uint32_t(f[0]));
        idx.push_back(base + uint32_t(f[1]));
        idx.push_back(base + uint32_t(f[2]));
    }
}

int count_painted_on_volume(const ModelVolume *vol, int paint_kind, int state_filter)
{
    const FacetsAnnotation *ann = nullptr;
    switch (paint_kind) {
    case 0: ann = &vol->supported_facets; break;
    case 1: ann = &vol->seam_facets; break;
    case 2: ann = &vol->mmu_segmentation_facets; break;
    case 3: ann = &vol->fuzzy_skin_facets; break;
    default: return 0;
    }
    if (!ann || ann->empty())
        return 0;
    if (state_filter >= 0) {
        return ann->has_facets(*vol, EnforcerBlockerType(state_filter))
            ? int(ann->get_facets(*vol, EnforcerBlockerType(state_filter)).indices.size())
            : 0;
    }
    // Any non-NONE: count ENFORCER..max
    int total = 0;
    const int max_s = (paint_kind == 2)
        ? int(EnforcerBlockerType::ExtruderMax)
        : 2;
    for (int st = 1; st <= max_s; ++st) {
        if (ann->has_facets(*vol, EnforcerBlockerType(st)))
            total += int(ann->get_facets(*vol, EnforcerBlockerType(st)).indices.size());
    }
    return total;
}

} // namespace

extern "C" {

// The SceneKit element has the same triangle order as export_render_buffers.
// Resolve the original part and copy from that index, never an overlay or a
// nearest centroid. An annotation belongs to the volume shared by its copies.
static bool paint_surface_facet(ModelVolume &volume, const Transform3d &world, int facet,
                                const Vec3d &hit, const Vec3d &eye, int kind, int state,
                                int mode, float radius, float angle, float highlight_deg, const Vec3f &up)
{
    const auto &mesh = volume.mesh();
    FacetsAnnotation *annotation = paint_annotation_for(&volume, kind);
    if (!annotation || !world.matrix().allFinite() || std::abs(world.linear().determinant()) < 1e-12)
        throw std::invalid_argument("Invalid paint target");
    const Transform3d inverse = world.inverse();
    const auto &face = mesh.its.indices.at(size_t(facet));
    const auto vertex = [&](int i) -> Vec3d { return mesh.its.vertices.at(size_t(face[i])).cast<double>(); };
    const Vec3d a = vertex(0), b = vertex(1), c = vertex(2);
    if ((b-a).cross(c-a).squaredNorm() < 1e-24)
        return false;
    const Vec3d local = AABBTreeIndirect::detail::closest_point_to_triangle<Vec3d>(inverse * hit, a, b, c);
    if (!local.allFinite() || (world * local - hit).squaredNorm() > 0.05 * 0.05)
        throw std::invalid_argument("The hit no longer matches the displayed face");
    const Vec3f point = local.cast<float>();
    const Vec3f camera = (inverse * eye).cast<float>();
    Transform3d linear = world;
    linear.translation().setZero();
    TriangleSelector selector(mesh);
    if (!annotation->empty())
        selector.deserialize(annotation->get_data(), false);

    const auto value = EnforcerBlockerType(state);
    const TriangleSelector::ClippingPlane clip;
    if (mode == 0 || mode == 1) {
        if (!camera.allFinite() || (camera - point).squaredNorm() < 1e-12f)
            throw std::invalid_argument("Invalid brush direction");
        const auto shape = mode == 0 ? TriangleSelector::CursorType::SPHERE : TriangleSelector::CursorType::CIRCLE;
        auto cursor = TriangleSelector::SinglePointCursor::cursor_factory(point, camera, radius, shape, world, clip);
        selector.select_patch(facet, std::move(cursor), value, linear, true, highlight_deg, up);
    } else {
        if (selector.select_unsplit_triangle(point, facet) < 0)
            return false;
        if (mode == 3)
            selector.seed_fill_select_triangles(point, facet, linear, clip, angle, highlight_deg, up, true);
        else
            selector.bucket_fill_select_triangles(point, facet, clip, mode == 2 ? -1.f : angle, mode == 4, true);
        selector.seed_fill_apply_on_triangles(value);
    }
    return annotation->set(selector);
}

int orca_session_paint_surface_filtered(orca_session_t *s, int object_index, int face_index,
    float x, float y, float z, float eye_x, float eye_y, float eye_z,
    int paint_kind, int state, int mode, float radius_mm, float angle,
    float highlight_deg, float up_x, float up_y, float up_z)
{
    if (!s || !s->has_model) return -1;
    s->clear_error();
    const Vec3d hit(x, y, z), eye(eye_x, eye_y, eye_z);
    if (object_index < 0 || size_t(object_index) >= s->model.objects.size() || face_index < 0 ||
        !paint_state_valid(paint_kind, state) || mode < 0 || mode > 4 ||
        !hit.allFinite() || !eye.allFinite() || !(radius_mm >= 0.1f && radius_mm <= 50.f) ||
        !(angle >= 0.f && angle <= 180.f)) {
        s->set_error("Invalid paint target or brush settings");
        return -2;
    }
    Vec3f up = Vec3f::UnitZ();
    if (!(highlight_deg >= 0.f && highlight_deg <= 90.f)) {
        s->set_error("Invalid overhang painting angle");
        return -2;
    }
    if (highlight_deg > 0.f) {
        up = Vec3f(up_x, up_y, up_z);
        if (paint_kind != 0 || (mode != 0 && mode != 1 && mode != 3) ||
            !up.allFinite() || std::abs(up.squaredNorm() - 1.f) > 1e-3f) {
            s->set_error("Overhang filtering requires a support brush or smart fill and a unit up direction");
            return -2;
        }
        up.normalize();
    }
    try {
        ModelObject *object = s->model.objects[size_t(object_index)];
        if (!object) throw std::invalid_argument("Missing paint object");
        size_t remaining = size_t(face_index);
        for (size_t copy = 0; copy < object->instances.size(); ++copy) {
            if (!object->instances[copy]) continue;
            for (auto *part : object->volumes) {
                if (!part || !part->is_model_part()) continue;
                const size_t count = part->mesh().its.indices.size();
                if (remaining < count) {
                    if (!paint_surface_facet(*part, volume_world_matrix(object, part, copy), int(remaining),
                                             hit, eye, paint_kind, state, mode, radius_mm, angle, highlight_deg, up))
                        return 0;
                    invalidate_object_slice(s);
                    return 1;
                }
                remaining -= count;
            }
        }
        s->set_error("Paint face no longer present");
        return -3;
    } catch (const std::exception &error) {
        s->set_error(std::string("Surface paint: ") + error.what());
        return -4;
    } catch (...) {
        s->set_error("Surface paint failed");
        return -4;
    }
}

int orca_session_paint_surface(orca_session_t *s, int object_index, int face_index,
    float x, float y, float z, float eye_x, float eye_y, float eye_z,
    int paint_kind, int state, int mode, float radius_mm, float angle)
{
    return orca_session_paint_surface_filtered(s, object_index, face_index, x, y, z, eye_x, eye_y, eye_z,
        paint_kind, state, mode, radius_mm, angle, 0.f, 0.f, 0.f, 1.f);
}

int orca_session_paint_at(
    orca_session_t *s,
    int object_index,
    float x, float y, float z,
    int paint_kind,
    int state,
    float radius_mm)
{
    if (!s || !s->has_model)
        return -1;
    if (paint_kind < 0 || paint_kind > 3 || !paint_state_valid(paint_kind, state)) {
        s->set_error("paint_at: bad paint_kind/state");
        return -2;
    }
    if (radius_mm < 0.f)
        radius_mm = 0.f;
    try {
        const Vec3f hit(x, y, z);
        const EnforcerBlockerType ebt = EnforcerBlockerType(state);
        int total = 0;

        auto paint_object = [&](ModelObject *obj, size_t instance) -> int {
            if (!obj)
                return 0;
            int n = 0;
            for (ModelVolume *vol : obj->volumes) {
                if (!vol || !vol->is_model_part())
                    continue;
                const Transform3d world = volume_world_matrix(obj, vol, instance);
                n += paint_volume_near_point(vol, world, hit, radius_mm, paint_kind, ebt);
            }
            return n;
        };

        if (object_index >= int(s->model.objects.size())) {
            s->set_error("paint_at: bad object index");
            return -3;
        }
        ModelObject *selected = object_index >= 0 ? s->model.objects[size_t(object_index)] : nullptr;
        if (selected && selected->instances.size() <= 1) {
            total = paint_object(selected, 0);
        } else {
            // Annotations are shared by instances. Resolve the touched copy in
            // world space before applying the brush in its volume coordinates.
            int best_obj = -1;
            size_t best_instance = 0;
            float best_d2 = std::numeric_limits<float>::max();
            const int first = object_index >= 0 ? object_index : 0;
            const int end = object_index >= 0 ? object_index + 1 : int(s->model.objects.size());
            for (int oi = first; oi < end; ++oi) {
                ModelObject *obj = s->model.objects[size_t(oi)];
                if (!obj)
                    continue;
                for (ModelVolume *vol : obj->volumes) {
                    if (!vol || !vol->is_model_part())
                        continue;
                    const indexed_triangle_set &its = vol->mesh().its;
                    for (size_t instance = 0; instance < std::max(size_t(1), obj->instances.size()); ++instance) {
                        const Transform3d world = volume_world_matrix(obj, vol, instance);
                        for (const auto &face : its.indices) {
                            const Vec3f c =
                                (its.vertices[size_t(face[0])]
                                 + its.vertices[size_t(face[1])]
                                 + its.vertices[size_t(face[2])]) / 3.f;
                            const Vec3f cw = (world * c.cast<double>()).cast<float>();
                            const float d2 = (cw - hit).squaredNorm();
                            if (d2 < best_d2) {
                                best_d2 = d2;
                                best_obj = oi;
                                best_instance = instance;
                            }
                        }
                    }
                }
            }
            if (best_obj >= 0)
                total = paint_object(s->model.objects[size_t(best_obj)], best_instance);
        }
        if (total > 0)
            invalidate_object_slice(s);
        return total;
    } catch (const std::exception &ex) {
        s->set_error(std::string("paint_at: ") + ex.what());
        return -4;
    } catch (...) {
        s->set_error("paint_at: unknown error");
        return -4;
    }
}

int orca_session_paint_fill(
    orca_session_t *s, int object_index, int paint_kind, int state)
{
    if (!s || !s->has_model || object_index < 0
        || object_index >= int(s->model.objects.size()))
        return -1;
    if (paint_kind < 0 || paint_kind > 3 || !paint_state_valid(paint_kind, state)) {
        s->set_error("paint_fill: bad paint_kind/state");
        return -2;
    }
    try {
        ModelObject *obj = s->model.objects[size_t(object_index)];
        if (!obj)
            return -3;
        const EnforcerBlockerType ebt = EnforcerBlockerType(state);
        int total = 0;
        for (ModelVolume *vol : obj->volumes) {
            if (!vol || !vol->is_model_part())
                continue;
            total += paint_volume_all(vol, paint_kind, ebt);
        }
        if (total > 0)
            invalidate_object_slice(s);
        return total;
    } catch (const std::exception &ex) {
        s->set_error(std::string("paint_fill: ") + ex.what());
        return -4;
    }
}

int orca_session_paint_clear(
    orca_session_t *s, int object_index, int paint_kind)
{
    if (!s || !s->has_model)
        return -1;
    if (paint_kind < 0 || paint_kind > 3) {
        s->set_error("paint_clear: bad paint_kind");
        return -2;
    }
    try {
        bool changed = false;
        auto clear_obj = [paint_kind, &changed](ModelObject *obj) {
            if (!obj)
                return;
            for (ModelVolume *vol : obj->volumes) {
                if (!vol)
                    continue;
                if (FacetsAnnotation *ann = paint_annotation_for(vol, paint_kind); ann && !ann->empty()) {
                    ann->reset();
                    changed = true;
                }
            }
        };
        if (object_index < 0) {
            for (ModelObject *obj : s->model.objects)
                clear_obj(obj);
        } else {
            if (object_index >= int(s->model.objects.size()))
                return -3;
            clear_obj(s->model.objects[size_t(object_index)]);
        }
        if (changed)
            invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("paint_clear: ") + ex.what());
        return -4;
    }
}

int orca_session_paint_stats(
    orca_session_t *s, int object_index, int paint_kind, int state,
    int *painted_count)
{
    if (!s || !painted_count)
        return -1;
    *painted_count = 0;
    if (!s->has_model)
        return 0;
    if (paint_kind < 0 || paint_kind > 3)
        return -2;
    try {
        int total = 0;
        auto acc = [&](ModelObject *obj) {
            if (!obj)
                return;
            for (ModelVolume *vol : obj->volumes) {
                if (!vol || !vol->is_model_part())
                    continue;
                total += count_painted_on_volume(vol, paint_kind, state);
            }
        };
        if (object_index < 0) {
            for (ModelObject *obj : s->model.objects)
                acc(obj);
        } else {
            if (object_index >= int(s->model.objects.size()))
                return -3;
            acc(s->model.objects[size_t(object_index)]);
        }
        *painted_count = total;
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("paint_stats: ") + ex.what());
        return -4;
    }
}

int orca_session_export_paint_mesh(
    orca_session_t *s,
    int object_index,
    int paint_kind,
    int state,
    float **out_positions,
    size_t *out_vertex_count,
    uint32_t **out_indices,
    size_t *out_index_count)
{
    if (!s || !out_positions || !out_vertex_count || !out_indices || !out_index_count)
        return -1;
    *out_positions = nullptr;
    *out_indices = nullptr;
    *out_vertex_count = 0;
    *out_index_count = 0;
    if (!s->has_model || paint_kind < 0 || paint_kind > 3)
        return -2;
    try {
        std::vector<float> pos;
        std::vector<uint32_t> idx;

        auto export_obj = [&](ModelObject *obj) {
            if (!obj)
                return;
            for (ModelVolume *vol : obj->volumes) {
                if (!vol || !vol->is_model_part())
                    continue;
                FacetsAnnotation *ann = paint_annotation_for(vol, paint_kind);
                if (!ann || ann->empty())
                    continue;
                // Extract shared annotations once, then render their geometry
                // through every instance transform, as with the prepare mesh.
                auto append_instances = [&](const indexed_triangle_set &its) {
                    for (size_t instance = 0; instance < std::max(size_t(1), obj->instances.size()); ++instance)
                        append_its_world(its, volume_world_matrix(obj, vol, instance), pos, idx);
                };
                if (state >= 0) {
                    indexed_triangle_set its =
                        ann->get_facets(*vol, EnforcerBlockerType(state));
                    if (!its.indices.empty())
                        append_instances(its);
                } else {
                    const int max_s = (paint_kind == 2)
                        ? int(EnforcerBlockerType::ExtruderMax)
                        : 2;
                    for (int st = 1; st <= max_s; ++st) {
                        if (!ann->has_facets(*vol, EnforcerBlockerType(st)))
                            continue;
                        indexed_triangle_set its =
                            ann->get_facets(*vol, EnforcerBlockerType(st));
                        if (!its.indices.empty())
                            append_instances(its);
                    }
                }
            }
        };

        if (object_index < 0) {
            for (ModelObject *obj : s->model.objects)
                export_obj(obj);
        } else {
            if (object_index >= int(s->model.objects.size()))
                return -3;
            export_obj(s->model.objects[size_t(object_index)]);
        }

        if (pos.empty())
            return 0;

        auto *p = static_cast<float *>(std::malloc(pos.size() * sizeof(float)));
        auto *i = static_cast<uint32_t *>(std::malloc(idx.size() * sizeof(uint32_t)));
        if (!p || !i) {
            std::free(p);
            std::free(i);
            s->set_error("export_paint_mesh: oom");
            return -4;
        }
        std::memcpy(p, pos.data(), pos.size() * sizeof(float));
        std::memcpy(i, idx.data(), idx.size() * sizeof(uint32_t));
        *out_positions = p;
        *out_vertex_count = pos.size() / 3;
        *out_indices = i;
        *out_index_count = idx.size();
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("export_paint_mesh: ") + ex.what());
        return -5;
    } catch (...) {
        s->set_error("export_paint_mesh: unknown error");
        return -5;
    }
}

// ---------------------------------------------------------------------------
// W1: Brim ears (ModelObject::brim_points — point markers, not facets)
// ---------------------------------------------------------------------------

static Transform3d object_instance_matrix(const ModelObject *obj)
{
    if (obj && !obj->instances.empty() && obj->instances[0])
        return obj->instances[0]->get_transformation().get_matrix();
    return Transform3d::Identity();
}

static float brim_ear_default_radius(const orca_session_t *s)
{
    // Desktop: initial_layer_line_width * nozzle * 8, clamped 0.1–100.
    // Fallback 5 mm when config incomplete.
    double nozzle = 0.4;
    if (s->config.has("nozzle_diameter")) {
        if (const auto *opt = s->config.option<ConfigOptionFloats>("nozzle_diameter")) {
            if (!opt->values.empty())
                nozzle = opt->values.front();
        }
    }
    double ilw = nozzle;
    if (s->config.has("initial_layer_line_width")) {
        try {
            ilw = s->config.get_abs_value("initial_layer_line_width", nozzle);
        } catch (...) {
            ilw = nozzle;
        }
    }
    return std::clamp(float(ilw * 8.0), 0.1f, 100.f);
}

static void ensure_brim_type_painted(orca_session_t *s, ModelObject *obj)
{
    // Prefer object-level + global brim_type=painted so MakeBrim uses brim_points.
    ConfigSubstitutionContext ctx(ForwardCompatibilitySubstitutionRule::Enable);
    if (obj)
        obj->config.set_deserialize("brim_type", "painted", ctx);
    s->config.set_deserialize("brim_type", "painted", ctx);
}

int orca_session_brim_ear_add(
    orca_session_t *s, int object_index,
    float world_x, float world_y, float radius_mm)
{
    if (!s || !s->has_model)
        return -1;
    if (object_index < 0)
        object_index = 0;
    if (object_index >= int(s->model.objects.size())) {
        s->set_error("brim_ear_add: bad object index");
        return -2;
    }
    try {
        ModelObject *obj = s->model.objects[size_t(object_index)];
        if (!obj || obj->instances.empty()) {
            s->set_error("brim_ear_add: invalid object");
            return -3;
        }
        if (radius_mm <= 0.f)
            radius_mm = brim_ear_default_radius(s);

        const Transform3d trsf = object_instance_matrix(obj);
        // Desktop: place ear on bed plane (world z ≈ 0−), then store object-space.
        Vec3d world_pos(double(world_x), double(world_y), -0.0001);
        Vec3d object_pos = trsf.inverse() * world_pos;
        s->sliced_plate.reset();
        obj->brim_points.emplace_back(
            float(object_pos.x()), float(object_pos.y()), float(object_pos.z()),
            radius_mm);
        ensure_brim_type_painted(s, obj);
        return int(obj->brim_points.size());
    } catch (const std::exception &ex) {
        s->set_error(std::string("brim_ear_add: ") + ex.what());
        return -4;
    }
}

int orca_session_brim_ear_remove_nearest(
    orca_session_t *s, int object_index,
    float world_x, float world_y, float max_dist_mm)
{
    if (!s || !s->has_model)
        return -1;
    if (object_index < 0)
        object_index = 0;
    if (object_index >= int(s->model.objects.size()))
        return -2;
    if (max_dist_mm <= 0.f)
        max_dist_mm = 5.f;
    try {
        ModelObject *obj = s->model.objects[size_t(object_index)];
        if (!obj)
            return -3;
        const Transform3d trsf = object_instance_matrix(obj);
        const float max_d2 = max_dist_mm * max_dist_mm;
        int best = -1;
        float best_d2 = max_d2;
        for (int i = 0; i < int(obj->brim_points.size()); ++i) {
            // BrimPoint::transform is non-const; apply matrix manually
            const Vec3d w = trsf * obj->brim_points[size_t(i)].pos.cast<double>();
            const float dx = float(w.x()) - world_x;
            const float dy = float(w.y()) - world_y;
            const float d2 = dx * dx + dy * dy;
            if (d2 <= best_d2) {
                best_d2 = d2;
                best = i;
            }
        }
        if (best < 0)
            return int(obj->brim_points.size()); // nothing removed
        s->sliced_plate.reset();
        obj->brim_points.erase(obj->brim_points.begin() + best);
        return int(obj->brim_points.size());
    } catch (const std::exception &ex) {
        s->set_error(std::string("brim_ear_remove: ") + ex.what());
        return -4;
    }
}

int orca_session_brim_ear_clear(orca_session_t *s, int object_index)
{
    if (!s || !s->has_model)
        return -1;
    try {
        if (object_index >= int(s->model.objects.size()))
            return -2;
        s->sliced_plate.reset();
        if (object_index < 0) {
            for (ModelObject *obj : s->model.objects)
                if (obj)
                    obj->brim_points.clear();
        } else {
            if (ModelObject *obj = s->model.objects[size_t(object_index)])
                obj->brim_points.clear();
        }
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("brim_ear_clear: ") + ex.what());
        return -3;
    }
}

int orca_session_brim_ear_count(orca_session_t *s, int object_index, int *count)
{
    if (!s || !count)
        return -1;
    *count = 0;
    if (!s->has_model)
        return 0;
    try {
        if (object_index < 0) {
            for (const ModelObject *obj : s->model.objects)
                if (obj)
                    *count += int(obj->brim_points.size());
        } else {
            if (object_index >= int(s->model.objects.size()))
                return -2;
            if (const ModelObject *obj = s->model.objects[size_t(object_index)])
                *count = int(obj->brim_points.size());
        }
        return 0;
    } catch (...) {
        return -3;
    }
}

int orca_session_brim_ear_list(
    orca_session_t *s, int object_index,
    float **out_xyzr, size_t *count)
{
    if (!s || !out_xyzr || !count)
        return -1;
    *out_xyzr = nullptr;
    *count = 0;
    if (!s->has_model)
        return 0;
    try {
        std::vector<float> flat;
        auto acc = [&](ModelObject *obj) {
            if (!obj)
                return;
            const Transform3d trsf = object_instance_matrix(obj);
            for (const BrimPoint &bp : obj->brim_points) {
                const Vec3d w = trsf * bp.pos.cast<double>();
                flat.push_back(float(w.x()));
                flat.push_back(float(w.y()));
                flat.push_back(float(w.z()));
                flat.push_back(bp.head_front_radius);
            }
        };
        if (object_index < 0) {
            for (ModelObject *obj : s->model.objects)
                acc(obj);
        } else {
            if (object_index >= int(s->model.objects.size()))
                return -2;
            acc(s->model.objects[size_t(object_index)]);
        }
        if (flat.empty())
            return 0;
        auto *p = static_cast<float *>(std::malloc(flat.size() * sizeof(float)));
        if (!p) {
            s->set_error("brim_ear_list: oom");
            return -3;
        }
        std::memcpy(p, flat.data(), flat.size() * sizeof(float));
        *out_xyzr = p;
        *count = flat.size() / 4;
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("brim_ear_list: ") + ex.what());
        return -4;
    }
}

int orca_session_export_brim_ear_mesh(
    orca_session_t *s, int object_index,
    float **out_positions, size_t *out_vertex_count,
    uint32_t **out_indices, size_t *out_index_count)
{
    if (!s || !out_positions || !out_vertex_count || !out_indices || !out_index_count)
        return -1;
    *out_positions = nullptr;
    *out_indices = nullptr;
    *out_vertex_count = 0;
    *out_index_count = 0;
    if (!s->has_model)
        return 0;
    try {
        std::vector<float> pos;
        std::vector<uint32_t> idx;
        constexpr int N = 16; // disc sides
        auto add_disc = [&](float cx, float cy, float cz, float r) {
            const uint32_t base = uint32_t(pos.size() / 3);
            // center + ring
            pos.push_back(cx);
            pos.push_back(cy);
            pos.push_back(cz + 0.05f);
            for (int i = 0; i < N; ++i) {
                const double a = 2.0 * M_PI * i / N;
                pos.push_back(cx + r * float(std::cos(a)));
                pos.push_back(cy + r * float(std::sin(a)));
                pos.push_back(cz + 0.05f);
            }
            for (int i = 0; i < N; ++i) {
                idx.push_back(base);
                idx.push_back(base + 1 + uint32_t(i));
                idx.push_back(base + 1 + uint32_t((i + 1) % N));
            }
        };
        auto acc = [&](ModelObject *obj) {
            if (!obj)
                return;
            const Transform3d trsf = object_instance_matrix(obj);
            for (const BrimPoint &bp : obj->brim_points) {
                const Vec3d w = trsf * bp.pos.cast<double>();
                add_disc(float(w.x()), float(w.y()), 0.f, std::max(0.2f, bp.head_front_radius));
            }
        };
        if (object_index < 0) {
            for (ModelObject *obj : s->model.objects)
                acc(obj);
        } else {
            if (object_index >= int(s->model.objects.size()))
                return -2;
            acc(s->model.objects[size_t(object_index)]);
        }
        if (pos.empty())
            return 0;
        auto *p = static_cast<float *>(std::malloc(pos.size() * sizeof(float)));
        auto *i = static_cast<uint32_t *>(std::malloc(idx.size() * sizeof(uint32_t)));
        if (!p || !i) {
            std::free(p);
            std::free(i);
            s->set_error("export_brim_ear_mesh: oom");
            return -3;
        }
        std::memcpy(p, pos.data(), pos.size() * sizeof(float));
        std::memcpy(i, idx.data(), idx.size() * sizeof(uint32_t));
        *out_positions = p;
        *out_vertex_count = pos.size() / 3;
        *out_indices = i;
        *out_index_count = idx.size();
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("export_brim_ear_mesh: ") + ex.what());
        return -4;
    }
}

// ---------------------------------------------------------------------------
// W2: Mesh boolean + simplify + advanced plane cut
// ---------------------------------------------------------------------------

int orca_session_mesh_boolean(
    orca_session_t *s, int object_a, int object_b, int op, int delete_b)
{
    if (!s || !s->has_model)
        return -1;
    if (object_a < 0 || object_b < 0
        || object_a >= int(s->model.objects.size())
        || object_b >= int(s->model.objects.size())
        || object_a == object_b) {
        s->set_error("mesh_boolean: need two distinct valid object indices");
        return -2;
    }
    if (op < 0 || op > 2) {
        s->set_error("mesh_boolean: op 0=union 1=diff 2=intersect");
        return -3;
    }
    try {
        ModelObject *A = s->model.objects[size_t(object_a)];
        ModelObject *B = s->model.objects[size_t(object_b)];
        if (!A || !B) {
            s->set_error("mesh_boolean: null object");
            return -4;
        }
        const char *op_str = (op == 0) ? "UNION" : (op == 1) ? "A_NOT_B" : "INTERSECTION";
        // ModelObject::mesh already includes every instance in world space.
        // Applying its first-instance matrix again shifts/rotates the operands
        // twice and can turn an overlapping union into disjoint geometry.
        TriangleMesh mesh_a = A->mesh();
        TriangleMesh mesh_b = B->mesh();
        const Transform3d ta = object_instance_matrix(A);

        std::vector<TriangleMesh> results;
        MeshBoolean::mcut::make_boolean(mesh_a, mesh_b, results, op_str);
        if (results.empty()) {
            s->set_error("mesh_boolean: empty result");
            return -5;
        }
        // Put result into A's local space (un-apply A instance)
        const Transform3d inv_a = ta.inverse();
        s->sliced_plate.reset();
        A->clear_volumes();
        int i = 1;
        for (TriangleMesh &m : results) {
            m.transform(inv_a);
            ModelVolume *vol = A->add_volume(std::move(m));
            if (vol)
                vol->name = A->name + "_" + std::to_string(i++);
        }
        // The result already contains all world-space instances. Keep A's
        // first frame/metadata and avoid rendering that result once per copy.
        while (A->instances.size() > 1)
            A->delete_last_instance();
        A->invalidate_bounding_box();
        A->ensure_on_bed();

        if (delete_b) {
            // delete higher index first if needed — object_b may shift if a < b after delete
            s->model.delete_object(size_t(object_b));
        }
        s->has_model = !s->model.objects.empty();
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("mesh_boolean: ") + ex.what());
        return -6;
    } catch (...) {
        s->set_error("mesh_boolean: unknown error");
        return -6;
    }
}

static bool simplify_model_volume(ModelVolume *vol, uint32_t wanted_faces, float *error_limit)
{
    const TriangleMesh &mesh = vol->mesh();
    const size_t cur = mesh.its.indices.size();
    if (wanted_faces >= cur) return false;
    if (cur > std::numeric_limits<uint32_t>::max())
        throw std::length_error(_u8L("The selected part has too many triangles to simplify."));
    indexed_triangle_set its = mesh.its;
    its_quadric_edge_collapse(its, wanted_faces, error_limit, nullptr, nullptr);
    if (its.indices.size() == cur) return false;
    if (its.indices.empty())
        throw std::runtime_error(_u8L("Simplifying would remove the selected mesh."));

    std::array<int, 4> uniform_states;
    for (int kind = 0; kind < 4; ++kind) {
        uniform_states[kind] = -1;
        const auto &annotation = paint_annotation_for(vol, kind)->get_data();
        if (annotation.triangles_to_split.size() != cur) continue;
        // Normalize through the official selector so omitted/unpainted
        // roots and stale serialized state flags cannot look uniform.
        TriangleSelector selector(mesh);
        selector.deserialize(annotation, false);
        const auto data = selector.serialize();
        if (data.triangles_to_split.size() == cur && !data.used_states[0] &&
            std::count(data.used_states.begin(), data.used_states.end(), true) == 1)
            uniform_states[kind] = int(std::distance(data.used_states.begin(),
                std::find(data.used_states.begin(), data.used_states.end(), true)));
    }
    auto painting = vol->save_painting();
    if (painting) {
        std::array<TriangleSelector::TriangleSplittingData *, 4> channels = {
            &painting->supported, &painting->seam, &painting->mmu, &painting->fuzzy};
        for (int kind = 0; kind < 4; ++kind)
            if (uniform_states[kind] >= 0) *channels[kind] = {};
    }
    // Rebuild cached statistics after editing the indexed triangles,
    // and remap annotations through the desktop simplify path.
    vol->set_mesh(TriangleMesh(std::move(its)));
    vol->restore_painting(painting);
    // Uniform paint is independent of surface tessellation. Spatial
    // remapping it can create hundreds of thousands of subdivisions and
    // leave holes when simplification moves the surface inward.
    for (int kind = 0; kind < 4; ++kind)
        if (uniform_states[kind] >= 0)
            paint_volume_all(vol, kind, EnforcerBlockerType(uniform_states[kind]));
    vol->calculate_convex_hull();
    vol->invalidate_convex_hull_2d();
    vol->set_new_unique_id();
    return true;
}

int orca_session_simplify_mesh(orca_session_t *s, int object_index, int target_faces)
{
    if (!s || !s->has_model) return -1;
    s->clear_error();
    if (object_index < 0) object_index = 0;
    if (size_t(object_index) >= s->model.objects.size() || !s->model.objects[size_t(object_index)]) {
        s->set_error("simplify_mesh: bad object index");
        return -2;
    }
    try {
        Model staged = s->model;
        ModelObject *object = staged.objects[size_t(object_index)];
        bool changed = false;
        size_t total_faces = 0;
        for (ModelVolume *volume : object->volumes) {
            if (!volume || !volume->is_model_part()) continue;
            const size_t current = volume->mesh().its.indices.size();
            const size_t target = target_faces > 0 ? std::min(size_t(target_faces), current) : current / 2;
            if (target > std::numeric_limits<uint32_t>::max())
                throw std::length_error(_u8L("The selected part has too many triangles to simplify."));
            changed |= simplify_model_volume(volume, uint32_t(std::max(size_t(4), target)), nullptr);
            const size_t faces = volume->mesh().its.indices.size();
            if (faces > size_t(std::numeric_limits<int>::max()) - total_faces)
                throw std::length_error(_u8L("The result has too many triangles."));
            total_faces += faces;
        }
        if (changed) {
            object->invalidate_bounding_box();
            object->ensure_on_bed();
            finish_clipboard_edit(s, std::move(staged));
        }
        return int(total_faces);
    } catch (const std::exception &ex) {
        s->set_error(std::string("simplify_mesh: ") + ex.what());
    } catch (...) {
        s->set_error(_u8L("Could not simplify the mesh."));
    }
    return -4;
}

int orca_session_simplify_part_detail(orca_session_t *s, int object_index, int part_index, int detail_level)
{
    if (!s || !s->has_model) return -1;
    s->clear_error();
    // GLGizmoSimplify passes these quadric error limits to the native worker.
    constexpr std::array<float, 5> limits{1e-3f, 1e-2f, 0.1f, 0.5f, 1.f};
    if (object_index < 0 || size_t(object_index) >= s->model.objects.size() ||
        part_index < 0 || !model_part_at(s->model.objects[size_t(object_index)], part_index) ||
        detail_level < 0 || size_t(detail_level) >= limits.size()) {
        s->set_error(_u8L("Select a valid model part and detail level."));
        return -2;
    }
    try {
        Model staged = s->model;
        ModelObject *object = staged.objects[size_t(object_index)];
        ModelVolume *volume = model_part_at(object, part_index);
        float error_limit = limits[size_t(detail_level)];
        if (!simplify_model_volume(volume, 0, &error_limit)) return 0;
        const size_t faces = volume->mesh().its.indices.size();
        if (faces > size_t(std::numeric_limits<int>::max()))
            throw std::length_error(_u8L("The result has too many triangles."));
        object->invalidate_bounding_box();
        object->ensure_on_bed();
        finish_clipboard_edit(s, std::move(staged));
        return int(faces);
    } catch (const std::exception &ex) {
        s->set_error(std::string("simplify_part_detail: ") + ex.what());
    } catch (...) {
        s->set_error(_u8L("Could not simplify the selected part."));
    }
    return -4;
}

int orca_session_model_part_count(orca_session_t *s, int object_index)
{
    if (!s || object_index < 0 || object_index >= int(s->model.objects.size())) return 0;
    const ModelObject *object = s->model.objects[size_t(object_index)];
    if (!object) return 0;
    return int(std::count_if(object->volumes.begin(), object->volumes.end(),
        [](const ModelVolume *volume) { return volume && volume->is_model_part(); }));
}

const char *orca_session_model_part_name(orca_session_t *s, int object_index, int part_index)
{
    if (!s || object_index < 0 || object_index >= int(s->model.objects.size())) return nullptr;
    const ModelVolume *part = model_part_at(s->model.objects[size_t(object_index)], part_index);
    return part ? part->name.c_str() : nullptr;
}

int orca_session_split_model(orca_session_t *s, int object_index, int part_index, int to_objects, int drop_to_bed)
{
    if (!s) return -1;
    s->clear_error();
    if (!s->has_model || object_index < 0 || object_index >= int(s->model.objects.size()) ||
        (to_objects != 0 && to_objects != 1)) {
        s->set_error("Select one valid object to split");
        return -2;
    }
    try {
        // Desktop also splits a model copy: its routines can consume volume
        // meshes and append objects before determining whether a split exists.
        Model staged = s->model;
        ModelObject *object = staged.objects[size_t(object_index)];
        if (!object) { s->set_error("The selected object is unavailable"); return -2; }
        int pieces = 0;
        if (to_objects) {
            ModelObjectPtrs results;
            object->split(&results, true);
            pieces = int(results.size());
            if (pieces <= 1) {
                s->set_error("The selected object cannot be split into multiple objects");
                return -3;
            }
            for (ModelObject *result : results) {
                result->invalidate_bounding_box();
                if (drop_to_bed) result->ensure_on_bed();
            }
            staged.delete_object(size_t(object_index));
        } else {
            ModelVolume *part = model_part_at(object, part_index);
            if (!part) {
                s->set_error("Select a solid model part to split");
                return -2;
            }
            const auto *colors = s->config.option<ConfigOptionStrings>("filament_colour");
            pieces = int(part->split(colors ? unsigned(colors->values.size()) : 1, true));
            if (pieces <= 1) {
                s->set_error("The selected part contains only one connected piece");
                return -3;
            }
            object->input_file.clear();
            object->invalidate_bounding_box();
        }
        s->model = std::move(staged);
        invalidate_object_slice(s);
        s->preview_metadata.clear();
        s->role_names.clear();
        s->role_meters.clear();
        s->role_grams.clear();
        s->has_explode_baseline = false;
        s->explode_baseline_offsets.clear();
        s->explode_factor_current = 0.f;
        s->explode_saved = false;
        s->explode_origin_offsets.clear();
        return pieces;
    } catch (const std::exception &ex) {
        s->set_error(std::string("split_model: ") + ex.what());
        return -4;
    } catch (...) {
        s->set_error("split_model: unknown error");
        return -4;
    }
}

int orca_session_bake_texture_displacement(orca_session_t *s, int object_index, int part_index,
    const uint8_t *png_bytes, size_t png_size, float depth, float tile_size, float refinement, int projection, int invert)
{
    if (!s) return -1;
    s->clear_error();
    if (object_index < 0 || size_t(object_index) >= s->model.objects.size() || part_index < 0) {
        s->set_error(_u8L("Select a solid model part for texture displacement"));
        return -1;
    }
    if (!std::isfinite(depth) || depth < 0.01f || depth > 10.f ||
        !std::isfinite(tile_size) || tile_size < 0.2f || tile_size > 200.f ||
        !std::isfinite(refinement) || (refinement != 0.f && (refinement < 0.02f || refinement > 2.f)) ||
        projection < 0 || projection > 2 || (invert != 0 && invert != 1)) {
        s->set_error(_u8L("Choose a valid depth, tile size, refinement and projection"));
        return -1;
    }
    try {
        if (!png_bytes || png_size < 24 || !png::is_decodable_8bit_png({png_bytes, png_size})) {
            s->set_error(_u8L("Choose a readable 8-bit PNG height map"));
            return -1;
        }
        // The engine keeps both height and color buffers for color PNGs. Check IHDR dimensions
        // before decoding to bound the size of those buffers on a mobile device.
        auto png_dimension = [png_bytes](size_t offset) {
            return uint32_t(png_bytes[offset]) << 24 | uint32_t(png_bytes[offset + 1]) << 16 |
                   uint32_t(png_bytes[offset + 2]) << 8 | uint32_t(png_bytes[offset + 3]);
        };
        if (png_dimension(16) > 4096 || png_dimension(20) > 4096) {
            s->set_error(_u8L("Choose a height map no larger than 4096 by 4096 pixels"));
            return -1;
        }
        ModelObject *object = s->model.objects[size_t(object_index)];
        ModelVolume *volume = model_part_at(object, part_index);
        if (!volume || volume->mesh().empty()) {
            s->set_error(_u8L("The selected model part has no mesh"));
            return -1;
        }

        TextureDisplacementLayer layer;
        layer.slot = 0;
        layer.image_data = std::make_shared<std::vector<unsigned char>>(png_bytes, png_bytes + png_size);
        layer.depth_mm = depth;
        layer.tiling_scale = tile_size;
        layer.projection_method = TextureProjectionMethod(projection);
        layer.invert = invert != 0;
        {
            const DecodedHeightTexture image = decode_height_texture(layer);
            if (image.empty()) {
                s->set_error(_u8L("The PNG height map could not be decoded"));
                return -2;
            }
            const uint8_t flat_value = layer.invert ? 255 : 0;
            if (std::all_of(image.pixels.begin(), image.pixels.end(), [flat_value](uint8_t pixel) { return pixel == flat_value; })) {
                s->set_error(_u8L("The height map does not produce any relief"));
                return -2;
            }
        }

        const indexed_triangle_set &base = volume->mesh().its;
        TextureDisplacementFacetsData masks;
        {
            // A full-part bake uses the same facet representation as painted desktop regions.
            TriangleSelector selector(volume->mesh());
            for (size_t face = 0; face < base.indices.size(); ++face)
                selector.set_facet(int(face), EnforcerBlockerType::ENFORCER);
            masks.front() = selector.serialize();
        }
        const Transform3d world = texture_displacement_volume_to_world(*volume);
        const Vec3d anchor = texture_displacement_volume_to_world(*model_part_at(object, 0)).translation();
        const double selected_bottom = volume->mesh().transformed_bounding_box(world).min.z();
        double object_bottom = selected_bottom;
        for (const ModelVolume *part : object->volumes) {
            if (part && part != volume && part->is_model_part() && !part->mesh().empty())
                object_bottom = std::min(object_bottom, part->mesh().transformed_bounding_box(texture_displacement_volume_to_world(*part)).min.z());
        }
        TextureDisplacementOptions options;
        options.v2_refine_mm = refinement;
        indexed_triangle_set result = build_texture_displacement(base, {layer}, masks, options, {}, nullptr,
            world, nullptr, nullptr, nullptr, &anchor, float(selected_bottom - object_bottom));
        if (result.empty() || !std::all_of(result.vertices.begin(), result.vertices.end(), [](const Vec3f &v) { return v.allFinite(); })) {
            s->set_error(_u8L("The texture bake did not create a valid mesh"));
            return -2;
        }
        const bool unchanged = result.indices.size() == base.indices.size() && result.vertices.size() == base.vertices.size() &&
            std::equal(result.vertices.begin(), result.vertices.end(), base.vertices.begin(), [](const Vec3f &a, const Vec3f &b) {
                return (a - b).cwiseAbs().maxCoeff() < 1e-5f;
            });
        if (unchanged) {
            s->set_error(_u8L("The height map does not produce any relief"));
            return -2;
        }

        Model staged(s->model);
        ModelObject *edited_object = staged.objects[size_t(object_index)];
        ModelVolume *edited = model_part_at(edited_object, part_index);
        edited->set_mesh(std::move(result));
        edited->calculate_convex_hull();
        edited->set_new_unique_id();
        const auto &baked = edited->mesh().its;
        auto transfer_paint = [&](const FacetsAnnotation &before, FacetsAnnotation &after) {
            if (before.empty()) return;
            const auto states = transfer_facet_paint(base, before.get_data(), baked);
            TriangleSelector selector(edited->mesh());
            for (size_t face = 0; face < states.size(); ++face)
                if (states[face] != 0) selector.set_facet(int(face), EnforcerBlockerType(states[face]));
            after.set(selector);
        };
        transfer_paint(volume->supported_facets, edited->supported_facets);
        transfer_paint(volume->seam_facets, edited->seam_facets);
        transfer_paint(volume->mmu_segmentation_facets, edited->mmu_segmentation_facets);
        transfer_paint(volume->fuzzy_skin_facets, edited->fuzzy_skin_facets);
        for (size_t slot = 0; slot < TEXTURE_DISPLACEMENT_MAX_LAYERS; ++slot)
            transfer_paint(volume->texture_displacement_facet(int(slot)), edited->texture_displacement_facet(int(slot)));
        for (auto &existing : edited->texture_displacement_layers) {
            // Seam/UV overrides refer to vertex or facet indices from the original topology.
            existing.lscm_seam_edges.clear();
            existing.lscm_uv_overrides.clear();
        }
        if (volume->has_texture_uv()) edited->texture_uv = transfer_uv_channel(base, volume->texture_uv, baked);
        edited_object->invalidate_bounding_box();
        s->model = std::move(staged);
        invalidate_object_slice(s);
        return 0;
    } catch (const std::exception &ex) {
        s->set_error(std::string("texture bake: ") + ex.what());
        return -3;
    } catch (...) {
        s->set_error(_u8L("The texture bake failed"));
        return -3;
    }
}

int orca_session_cut_object_plane(
    orca_session_t *s, int index,
    float px, float py, float pz,
    float nx, float ny, float nz,
    int keep_upper, int keep_lower)
{
    if (!s || !s->has_model || index < 0 || index >= int(s->model.objects.size()))
        return -1;
    s->clear_error();
    if (!keep_upper && !keep_lower) {
        s->set_error("cut_plane: keep_upper and/or keep_lower required");
        return -2;
    }
    try {
        ModelObject *object = s->model.objects[size_t(index)];
        if (!object || object->instances.empty() || !object->instances.front()) {
            s->set_error("cut_plane: invalid object");
            return -3;
        }
        const Vec3d point(px, py, pz);
        Vec3d n(nx, ny, nz);
        const double nlen = n.norm();
        if (!point.allFinite() || !n.allFinite() || nlen < 1e-9) {
            s->set_error(_u8L("Choose a valid cut plane."));
            return -4;
        }
        n /= nlen;
        constexpr size_t instance_idx = 0;
        const BoundingBoxf3 bounds = solid_instance_bounds(*object, instance_idx);
        if (!bounds.defined || std::abs(n.dot(point - bounds.center())) >= 0.5 * n.cwiseAbs().dot(bounds.size())) {
            s->set_error(_u8L("The cut plane must pass through the selected object."));
            return -4;
        }
        // Build cut matrix: rotation that maps +Z to n, then translate so origin is on plane.
        // Cut expects transform of the cut plane (local XY plane → world cut plane).
        Matrix3d rot_m = Matrix3d::Identity();
        Vec3d axis = Vec3d::UnitX();
        double phi = 0.;
        Geometry::rotation_from_two_vectors(Vec3d::UnitZ(), n, axis, phi, &rot_m);
        Transform3d rot = Transform3d::Identity();
        rot.linear() = rot_m;
        const Vec3d instance_offset = object->instances[instance_idx]->get_offset();
        // Plane point relative to instance offset (same convention as cut_object_z)
        Transform3d cut_matrix = Geometry::translation_transform(point - instance_offset) * rot;

        Cut cut(object, int(instance_idx), cut_matrix, ModelObjectCutAttribute::KeepUpper |
            ModelObjectCutAttribute::KeepLower | ModelObjectCutAttribute::KeepPaint);
        const ModelObjectPtrs &pieces = cut.perform_with_plane();
        if (pieces.size() != 2 || !pieces[0] || !pieces[1] ||
            pieces[0]->facets_count() == 0 || pieces[1]->facets_count() == 0) {
            s->set_error(_u8L("The cut plane did not separate the selected object."));
            return -4;
        }
        Model staged = s->model;
        staged.delete_object(size_t(index));
        // Desktop Cut emits the normal-facing half first, then the opposite half.
        for (size_t side = 0; side < pieces.size(); ++side) {
            if (!(side == 0 ? keep_upper : keep_lower))
                continue;
            ModelObject *added = staged.add_object(*pieces[side]);
            added->sort_volumes(true);
            added->ensure_on_bed();
        }
        s->model = std::move(staged);
        invalidate_object_slice(s);
        return int(s->model.objects.size());
    } catch (const std::exception &ex) {
        s->set_error(std::string("cut_object_plane: ") + ex.what());
        return -5;
    } catch (...) {
        s->set_error("cut_object_plane: unknown error");
        return -5;
    }
}

const char *orca_session_last_error(orca_session_t *s)
{
    if (!s)
        return "null session";
    return s->last_error.c_str();
}

const char *orca_version_string(void)
{
    // Real Orca version from generated libslic3r_version.h + port tag
    return "OrcaSlicer " SoftFever_VERSION " (iOS port · official libslic3r)";
}

} // extern "C"
