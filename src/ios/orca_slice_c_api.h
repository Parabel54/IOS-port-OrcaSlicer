/**
 * OrcaSlicer iOS C ABI — thin wrapper over official libslic3r.
 * Port surface only; algorithms live in src/libslic3r (upstream).
 *
 * Source: https://github.com/OrcaSlicer/OrcaSlicer
 * License: AGPL-3.0
 */
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32) || defined(__CYGWIN__)
  #define ORCA_API
#else
  #define ORCA_API __attribute__((visibility("default")))
#endif

typedef struct orca_session orca_session_t;

/** Create session (optional path to official resources/ bundle). */
ORCA_API orca_session_t *orca_session_create(const char *resources_path);

ORCA_API void orca_session_destroy(orca_session_t *s);

/**
 * Replace the plate with a model or project, including STEP via read_from_step,
 * SVG via the native emboss path and supported meshes via read_from_file.
 * A reader failure leaves the existing plate intact.
 */
ORCA_API int orca_session_load_model(orca_session_t *s, const char *path);
/** Open a project, preserving desktop plate membership and placement. Ordinary
 * files use load_model behavior. Multi-plate projects activate the first occupied
 * plate and write the remaining occupied plates to a new empty staging directory
 * as <zero-based index>.3mf. Failure preserves the current session.
 */
ORCA_API int orca_session_open_project(orca_session_t *s, const char *path, const char *staging_dir);
/** JSON with zero-based active index and ordered {name, occupied} plate records,
 * or NULL after an ordinary import. Session-owned until the next successful load. */
ORCA_API const char *orca_session_opened_plates_json(orca_session_t *s);
// Borrowed optional message about the last successful project import.
ORCA_API const char *orca_session_import_notice(orca_session_t *s);

/** Same as load_model with append=1 (keep existing objects). */
ORCA_API int orca_session_add_model(orca_session_t *s, const char *path);
/** Append geometry only (desktop handy-model behavior); preserve current printer/process/filament settings. */
ORCA_API int orca_session_add_model_geometry(orca_session_t *s, const char *path);

/**
 * Load config from official .json / .ini profile.
 * Implementation: DynamicPrintConfig::load_from_json / load_from_ini
 * Staged failures preserve the current configuration and processed preview.
 * Success invalidates previous slicing/statistics.
 */
ORCA_API int orca_session_load_config(orca_session_t *s, const char *config_path);

/**
 * Set a single DynamicPrintConfig option (e.g. "layer_height", "0.2").
 * Stage strict deserialization; failure preserves config and processed preview.
 * Success invalidates previous slicing/statistics, including global settings.
 */
ORCA_API int orca_session_set_option(orca_session_t *s, const char *key, const char *value);

/**
 * Optional progress callback during slice (percent 0–100, message may be null).
 * Called from the slicing thread; keep work light / hop to main for UI.
 */
typedef void (*orca_progress_fn)(int percent, const char *message, void *user);

ORCA_API void orca_session_set_progress_callback(
    orca_session_t *s, orca_progress_fn fn, void *user);

/**
 * Slice and write G-code.
 * Implementation: Print::apply + Print::process + Print::export_gcode
 * @return 0 on success
 */
ORCA_API int orca_session_slice_to_gcode(orca_session_t *s, const char *gcode_out_path);

// Optional, synchronous geometry plugin. This entry point is called only
// for an explicit app selection, never based on a project-provided module.
struct orca_layer_plugin;
typedef int (*orca_inset_runner)(const char *library, double mm, const struct orca_layer_plugin *view,
                                 char *error, size_t capacity);
ORCA_API int orca_session_slice_with_inset(orca_session_t *s, const char *gcode_out_path, const char *library,
                                           double mm, orca_inset_runner runner);
typedef struct orca_fuzzy_settings {
    double thickness_mm;
    double point_distance_mm;
    int fuzz_holes;
    int skip_first_layer;
} orca_fuzzy_settings_t;
typedef int (*orca_fuzzy_runner)(const char *library, const orca_fuzzy_settings_t *settings,
                                 const struct orca_layer_plugin *view, char *error, size_t capacity);
/** Run the reviewed, app-enabled layer plugins on live slices before perimeters. */
ORCA_API int orca_session_slice_with_layer_plugins(orca_session_t *s, const char *gcode_out_path,
    const char *library, double inset_mm, orca_inset_runner inset,
    const orca_fuzzy_settings_t *fuzzy_settings, orca_fuzzy_runner fuzzy);

typedef struct orca_twistify_settings {
    double twist_deg_per_mm;
    double taper_per_mm;
    double wobble_ampl_mm;
    double wobble_period_mm;
    double min_scale;
} orca_twistify_settings_t;
struct orca_twistify_view;
typedef int (*orca_twistify_runner)(const char *library, const orca_twistify_settings_t *settings,
                                    const struct orca_twistify_view *view, char *error, size_t capacity);
/** Extended ABI for Twistify. Preserves the original entry points and descriptors. */
ORCA_API int orca_session_slice_with_layer_plugins_v2(orca_session_t *s, const char *gcode_out_path,
    const char *library, double inset_mm, orca_inset_runner inset,
    const orca_fuzzy_settings_t *fuzzy_settings, orca_fuzzy_runner fuzzy,
    const orca_twistify_settings_t *twistify_settings, orca_twistify_runner twistify);

/** Package the current locally sliced plate as an Orca .gcode.3mf archive.
 * Use the slice output path after host post-processing and a separate destination.
 * The caller serializes access and keeps the G-code file available during export.
 * Returns 0 on success. The preview buffer may already have been transferred.
 */
ORCA_API int orca_session_export_sliced_3mf(orca_session_t *s, const char *gcode_path, const char *output_path);

/** Detach a plate's export metadata, independent of the worker session and meshes.
 * Keep the finalized G-code file in place until export. Indices are zero-based.
 * Destroy each successful result exactly once with orca_sliced_plate_release.
 */
typedef struct orca_plate_export orca_plate_export_t;
ORCA_API orca_plate_export_t *orca_session_retain_sliced_plate(orca_session_t *s, int index);
ORCA_API void orca_sliced_plate_release(orca_plate_export_t *record);

/** Store an ascending set of retained plates, preserving gaps from empty slots.
 * The session carries diagnostics. The caller owns the records throughout the call.
 */
ORCA_API int orca_session_export_sliced_plates(orca_session_t *s, const orca_plate_export_t *const *records,
                                               int count, const char *output_path);

/** Bounded, read-only probe of an existing 3MF for the Recent files list.
 * The handle is confined to a single caller and does not require a slicer session.
 */
typedef struct orca_recent_3mf orca_recent_3mf_t;
typedef struct orca_recent_3mf_info {
    int sliced_plate_count;
    int first_sliced_plate;
    int has_project_settings;
} orca_recent_3mf_info_t;

typedef enum orca_recent_3mf_part {
    ORCA_RECENT_3MF_RELATIONSHIPS = 0,
    ORCA_RECENT_3MF_MODEL_PREFIX,
    ORCA_RECENT_3MF_IMAGE
} orca_recent_3mf_part_t;

ORCA_API orca_recent_3mf_t *orca_recent_3mf_open(const char *path, orca_recent_3mf_info_t *info);
/** image_path is used only for IMAGE and is a relative member name inside the
 * archive. Returns owned bytes, or NULL when absent or unreadable. Use orca_free().
 */
ORCA_API unsigned char *orca_recent_3mf_read(orca_recent_3mf_t *reader, orca_recent_3mf_part_t part,
                                            const char *image_path, size_t *size);
ORCA_API void orca_recent_3mf_close(orca_recent_3mf_t *reader);

/** Enumerate the positive plate IDs in a sliced 3MF in ascending order.
 * Copies up to capacity IDs to plate_ids and returns the total number of IDs.
 * Pass NULL and 0 to obtain the count. A ZIP with no matching plates returns 0.
 *
 * Both sliced 3MF functions use these negative error codes:
 * -1 invalid argument, -2 unreadable, malformed or unsupported archive,
 * -3 plate missing, -4 archive limit exceeded, -5 insufficient disk space,
 * -6 destination exists, -7 destination I/O failure.
 */
ORCA_API int orca_sliced_3mf_read(const char *archive_path, int *plate_ids, int capacity);

/** Extract a single Metadata/plate_N.gcode entry into a new file.
 * Returns 0 on success. The destination is published only after validation.
 */
ORCA_API int orca_sliced_3mf_extract(const char *archive_path, int plate_id, const char *output_path);

/** List importable regular model members in a ZIP archive without extracting them.
 * Returns a thread-local JSON array on success and reports the sliced archive status
 * codes in status. Member IDs, sizes and checksums must be passed back for extraction. */
ORCA_API const char *orca_model_zip_members_json(const char *archive_path, int *status);
ORCA_API int orca_model_zip_extract(const char *archive_path, int member, uint64_t size,
                                    uint32_t crc, const char *output_path);

/**
 * Request cancellation of the active slice. Safe from another thread or the
 * progress callback. Other session calls must be serialized by the caller;
 * do not destroy the session until slice_to_gcode returns. Cancellation returns -7.
 */
ORCA_API void orca_session_cancel_slice(orca_session_t *s);


/** Processed toolpath segment, in mm; feedrate is mm/min for the mobile viewer. */
typedef struct orca_preview_segment {
    float start_x, start_y, start_z;
    float end_x, end_y, end_z;
    float width, feedrate;
    int role;
    int travel;
    float height; // processed extrusion height in mm (0 for travel)
    float actual_speed, volumetric_flow, actual_volumetric_flow;
    float fan_speed, temperature, pressure_advance, acceleration, jerk, layer_duration;
    int extruder_id, color_id;
    int move_type; // GCodeProcessor EMoveType: retract=1 ... travel=8, wipe=9, extrude=10
    unsigned int layer_id, gcode_id;
    unsigned int color_rgba; // interpreted filament/color-change RGB, alpha in low byte
} orca_preview_segment_t;

/**
 * Preview from the last successful slice's official GCodeProcessorResult.
 * Includes every physical move and preview event; no layer or path sampling.
 * count equals total_count. Free *segments with orca_free().
 * Returns an error if no successful slice is available or its buffers were transferred.
 */
ORCA_API int orca_session_export_preview(
    orca_session_t *s, orca_preview_segment_t **segments, size_t *count, size_t *total_count);

/** Owns the processed record vector independently of the originating session. */
typedef struct orca_preview_buffer orca_preview_buffer_t;
/** Transfer every processed record without copying. Null on failure; outputs are
 * cleared. The returned data stays valid until buffer_destroy, including across
 * later session edits, reloads or destruction. Never pass data to orca_free.
 * Caller serializes session access. Stats/metadata stay in the session; another
 * preview export/take requires reloading or slicing G-code again. */
ORCA_API orca_preview_buffer_t *orca_session_take_preview(orca_session_t *s,
    const orca_preview_segment_t **data, size_t *count, size_t *total_count);
ORCA_API void orca_preview_buffer_destroy(orca_preview_buffer_t *buffer);

/** Open a text G-code through the desktop GCodeProcessor without changing the
 * model or selected presets. Failure retains the prior preview. File bytes are
 * never modified and post-processing hooks are not run. Caller serializes access. */
ORCA_API int orca_session_load_gcode(orca_session_t *s, const char *path);

/** Last processed file's bed, filament and time/usage estimates as JSON.
 * Pointer remains valid until the next preview result/session mutation. */
ORCA_API const char *orca_session_preview_metadata_json(orca_session_t *s);

/** Official feature label; valid until the next call on this thread. */
ORCA_API const char *orca_preview_role_name(int role);

/**
 * Axis-aligned bounding box of loaded model (mm).
 * @return 0 on success
 */
ORCA_API int orca_session_model_bounds(
    orca_session_t *s,
    float *min_x, float *min_y, float *min_z,
    float *max_x, float *max_y, float *max_z);

/**
 * Export triangle mesh for 3D preview (object-space mm).
 * Caller must free *out_positions and *out_indices with orca_free().
 * positions: xyz float triples (vertex_count * 3)
 * indices: triangle vertex indices (index_count, multiple of 3)
 * @return 0 on success
 */
ORCA_API int orca_session_export_mesh(
    orca_session_t *s,
    float **out_positions,
    size_t *out_vertex_count,
    uint32_t **out_indices,
    size_t *out_index_count);

/** Free memory returned by orca_session_export_mesh. */
ORCA_API void orca_free(void *p);

/** Number of model objects currently loaded. */
ORCA_API int orca_session_object_count(orca_session_t *s);

/**
 * Name of model object at index (0-based).
 * @return pointer valid until next API call on this session; NULL if OOB
 */
ORCA_API const char *orca_session_object_name(orca_session_t *s, int index);

/**
 * Read a DynamicPrintConfig option as string into buf.
 * @return 0 on success
 */
ORCA_API int orca_session_get_option(
    orca_session_t *s, const char *key, char *buf, size_t buf_len);

/**
 * Full settings browser: enumerate DynamicPrintConfig keys (sorted).
 * Call after presets/options applied. Keys valid until next option_count/refresh.
 */
ORCA_API int orca_session_option_count(orca_session_t *s);
ORCA_API const char *orca_session_option_key(orca_session_t *s, int index);

/**
 * Option metadata from official print_config_def.
 * type_out: 0=bool 1=int 2=float 3=percent 4=string 5=enum 6=other
 * Buffers may be NULL to skip. @return 0 on success
 */
ORCA_API int orca_session_option_info(
    orca_session_t *s,
    const char *key,
    int *type_out,
    char *label_buf, size_t label_len,
    char *category_buf, size_t category_len,
    char *sidetext_buf, size_t sidetext_len);

/** Configured post-processing commands; returned strings belong to the session. */
ORCA_API int orca_session_post_process_count(orca_session_t *s);
ORCA_API const char *orca_session_post_process_script(orca_session_t *s, int index);

/** Desktop presentation: scope 0=process, 1=filament, 2=printer, -1=internal.
 * Returns the minimum ConfigOptionMode, or -1 for hidden/read-only options. */
ORCA_API int orca_session_option_presentation(const char *key, int *scope_out);

/** Native option explanation; borrowed process-lifetime text, null for missing/empty help. */
ORCA_API const char *orca_option_tooltip(const char *key);

/** Enum serialize keys / labels for coEnum options (from ConfigOptionDef). */
ORCA_API int orca_session_option_enum_count(orca_session_t *s, const char *key);
ORCA_API const char *orca_session_option_enum_value(orca_session_t *s, const char *key, int index);
ORCA_API const char *orca_session_option_enum_label(orca_session_t *s, const char *key, int index);

/** Center all objects on the printable bed (XY). */
ORCA_API int orca_session_center_on_bed(orca_session_t *s);

/**
 * Translate object by delta mm (world XY/Z). index = -1 applies to all objects.
 * @return 0 on success
 */
ORCA_API int orca_session_translate_object(
    orca_session_t *s, int index, float dx, float dy, float dz);

/**
 * Rotate object around Z by degrees (plate yaw). index = -1 → all.
 */
ORCA_API int orca_session_rotate_object_z(
    orca_session_t *s, int index, float degrees);

/**
 * Rotate around axis: axis 0=X, 1=Y, 2=Z (degrees). index = -1 → all.
 */
ORCA_API int orca_session_rotate_object_axis(
    orca_session_t *s, int index, int axis, float degrees);

/**
 * Mirror object on axis 0=X, 1=Y, 2=Z. index = -1 → all.
 */
ORCA_API int orca_session_mirror_object(
    orca_session_t *s, int index, int axis);

/** Relative scale along local X/Y/Z axes. Keeps the visible center and bed contact. */
ORCA_API int orca_session_scale_object_axes(orca_session_t *s, int index, float x, float y, float z);
/** Primitive kinds: cube=0, cylinder=1, sphere=2, cone=3, torus=4, disc=5.
 * x/y/z are cube dimensions; x is diameter, z height; torus x is hole diameter, y tube diameter.
 * Returns the appended object index, or a negative error. */
ORCA_API int orca_session_add_primitive(orca_session_t *s, int kind, float x, float y, float z);
/** Extrude UTF-8 text in the bundled font, centered on the bed. Font height and Z thickness
 *  use the desktop emboss units (mm). Returns the new object index or a negative error. */
ORCA_API int orca_session_add_text(orca_session_t *s, const char *utf8, float font_height, float thickness);
/** Bake a PNG height map into one solid part (0-based among solid parts).
 *  Projection: 0 = triplanar, 1 = cylindrical, 2 = spherical. Depth and tile size use world mm.
 *  Refinement edge length uses world mm, with 0 choosing the desktop automatic resolution.
 *  The mesh and its copies share the result. Returns 0 on success or a negative error. */
ORCA_API int orca_session_bake_texture_displacement(orca_session_t *s, int object, int part,
    const uint8_t *png, size_t png_size, float depth, float tile_size, float refinement, int projection, int invert);
/** Preset scope: process=0, filament=1, printer=2. Origin: system=0, local=1, cloud=2. */
ORCA_API int orca_session_preset_origin(orca_session_t *s, int scope, const char *name);

/** Uniform scale about the selection center; index = -1 applies to the whole group. */
ORCA_API int orca_session_scale_object(
    orca_session_t *s, int index, float factor);

/**
 * Uniform scale so object fits bed with margin_mm padding. index = -1 → all (each).
 */
ORCA_API int orca_session_scale_to_fit(
    orca_session_t *s, int index, float margin_mm);

/**
 * Official auto-orient (libslic3r orient) for object; index = -1 → all.
 */
ORCA_API int orca_session_orient_object(orca_session_t *s, int index);
/** Desktop Lay on Face. Pick a world-space point on a candidate hull face;
 * native code resolves the touched instance, rotates that face down and drops
 * that instance to the bed. Rejected picks leave model/preview untouched. */
ORCA_API int orca_session_lay_on_face(orca_session_t *s, int object_index, float x, float y, float z);

/** Enumerate desktop hull polygons for the copy containing a rendered object-mesh triangle.
 * Each callback receives the object-space outward normal and inset world-space display vertices in XYZ mm.
 * Arrays are borrowed only during the callback. Returns the copy index or a negative error. */
typedef void (*orca_lay_face_visitor)(void *context, const float *normal, const float *xyz, size_t vertex_count);
ORCA_API int orca_session_visit_lay_faces(orca_session_t *s, int object_index, int mesh_triangle,
    orca_lay_face_visitor visit, void *context);
/** Validate a candidate normal from the visitor and place that face on this copy only. */
ORCA_API int orca_session_lay_on_copy_face(orca_session_t *s, int object_index, int copy, float nx, float ny, float nz);

/**
 * Auto-arrange objects on bed (libnest2d arrange_objects).
 */
ORCA_API int orca_session_arrange(orca_session_t *s);
/** Arrange printable instances on the active plate. Spacing is 0 (automatic)
 * or up to 100 mm. Auto rotation takes precedence over Y alignment.
 * Returns 0 on success or a negative code without changing placement. */
ORCA_API int orca_session_arrange_plate(
    orca_session_t *s, float spacing_mm, int allow_rotation, int align_to_y);

/**
 * FFF extruder / multi-filament slots from selected printer.
 * @return nozzle count (max(1, nozzle_diameter.size()))
 */
/** Add one project filament using desktop PresetBundle sizing and flush data.
 * Preserves existing material/process edits; respects the desktop paint limit. */
ORCA_API int orca_max_project_filaments(void);
ORCA_API int orca_max_paint_filaments(void);
ORCA_API int orca_session_add_project_filament(orca_session_t *s);
/** Desktop virtual mixed filament: 2-3 distinct physical, 1-based slots,
 * positive integer percentages totaling 100. Linear gradients require 2 slots. */
ORCA_API int orca_session_add_mixed_filament(orca_session_t *s, const int *components, const int *ratios,
                                           size_t count, int gradient, int reverse, int per_part);

/** Existing mixed slot data as JSON. Null on error; copy before the next call. */
ORCA_API const char *orca_session_mixed_filament_json(orca_session_t *s, int slot);

/* Per-slot RGB swatches for gradient mixes. Unblended and fixed slots return empty
 * arrays. Colors are sampled bottom to top. The returned JSON is thread-local. */
ORCA_API const char *orca_session_filament_gradient_swatches_json(orca_session_t *s);

/* Preview an unsaved mix from two or three semicolon-separated sRGB colors.
 * A nonnull range enables the two-color gradient. The JSON is thread-local. */
ORCA_API const char *orca_mixed_filament_swatch_json(const char *colors, const int *weights,
                                                    size_t count, const char *range, const char *curve);
/** Edit an existing mix without changing its slot/components/painting IDs.
 * Optional integer percentages must total 100; count=0 preserves original ratios.
 * gradient_mode: -1 preserves all gradient fields, 0 disables, 1/2 use forward/
 * reverse native linear gradients. per_part applies only with a new linear mode. */
ORCA_API int orca_session_update_mixed_filament(orca_session_t *s, int slot,
    const int *ratios, size_t count, int gradient_mode, int per_part);
/** Replace 2/3 physical components of an existing mix, preserving its slot ID.
 * Components are 1-based. A count change requires matching ratio_count;
 * ratio_count=0 otherwise preserves exact original ratios. Gradient modes as above. */
ORCA_API int orca_session_replace_mixed_components(orca_session_t *s, int slot,
    const int *components, size_t component_count, const int *ratios, size_t ratio_count,
    int gradient_mode, int per_part);

/** Native editor limits for gradient shares (both components keep flowing). */
ORCA_API void orca_mixed_gradient_limits(double *minimum, double *maximum);
typedef struct orca_gradient_anchor {
    double x, y;
    double m_in, m_out; /* NaN selects the native automatic tangent. */
} orca_gradient_anchor_t;
/** Pure native curve helpers; no project/session mutation. Returned strings are
 * borrowed until the next call to the same function on this thread. Invalid
 * inputs return null (NaN for sample). Inspect JSON includes anchors and 129
 * equally spaced samples from the desktop Hermite/PCHIP evaluator. */
ORCA_API const char *orca_gradient_curve_json(const char *encoded);
ORCA_API const char *orca_gradient_curve_encode(const orca_gradient_anchor_t *anchors, size_t count);
ORCA_API double orca_gradient_curve_sample(const char *encoded, double position);
/** Add/edit gradient fields using the existing native range/curve encodings.
 * Empty curve selects a linear gradient. Edit can atomically include component
 * and ratio changes; null components/count=0 and ratio_count=0 preserve them.
 * Disabling a gradient keeps its range/curve for later re-enabling. */
ORCA_API int orca_session_add_mixed_gradient(orca_session_t *s,
    const int *components, const int *ratios, size_t count, int enabled,
    const char *range, const char *curve, int per_part);
ORCA_API int orca_session_edit_mixed_gradient(orca_session_t *s, int slot,
    const int *components, size_t component_count, const int *ratios, size_t ratio_count,
    int enabled, const char *range, const char *curve, int per_part);

ORCA_API int orca_session_extruder_count(orca_session_t *s);

/**
 * Filament preset name assigned to extruder slot (0-based).
 * Pointer valid until next API call; empty string if unset.
 */
ORCA_API const char *orca_session_filament_slot_name(orca_session_t *s, int slot);

/**
 * Assign a system/cloud/personal profile to an existing physical project slot.
 * Preserves process/printer/project settings and other slot values; resolves
 * native nozzle variants and updates mixes derived from this physical slot.
 */
ORCA_API int orca_session_set_filament_slot(
    orca_session_t *s, int slot, const char *filament_name);

/**
 * Delete model object at index. Reindexes remaining objects.
 * @return 0 on success
 */
ORCA_API int orca_session_delete_object(orca_session_t *s, int index);

/**
 * Clear all model objects.
 */
ORCA_API int orca_session_clear_model(orca_session_t *s);

/**
 * Read printable bed size from config (printable_area polygon extents).
 * @return 0 on success
 */
ORCA_API int orca_session_bed_size(orca_session_t *s, float *width, float *depth, float *height);

/** Read full-height configured collision prisms and their colored bed footprints.
 * The JSON contains flat XYZ position arrays, triangle indices, and footprint
 * RGBA values. The pointer is thread-local. This does not change the session. */
ORCA_API const char *orca_session_collision_volume_preview_json(orca_session_t *s);

/**
 * Convenience: set rectangular printable area 0..w × 0..d and printable_height h (mm).
 * Writes printable_area + printable_height into DynamicPrintConfig.
 * @return 0 on success
 */
ORCA_API int orca_session_set_printable_area(
    orca_session_t *s, float width, float depth, float height);

/**
 * Model summary for UI: object count and approximate solid volume (mm³).
 * volume_mm3 may be NULL to skip volume (cheaper). Volume uses mesh stats / its_volume.
 * @return 0 on success (has model); -1 if no model
 */
ORCA_API int orca_session_model_info(
    orca_session_t *s, int *object_count, float *volume_mm3);

/**
 * Duplicate object at index (clone + offset).
 * @return new object index, or <0 on error
 */
ORCA_API int orca_session_duplicate_object(orca_session_t *s, int index);

/** Replace the session's model clipboard with a native copy of the selection.
 * Object -1 selects the whole plate. Copy and part are zero-based, with -1
 * meaning the whole object. Parts are indexed among solid volumes.
 * In cut mode the selected geometry is also removed. Returns 0 on success.
 * A failure preserves both the editing model and the previous clipboard.
 */
ORCA_API int orca_session_capture_model_selection(orca_session_t *s, int object, int copy, int part, int cut);

/** Paste the session clipboard. A part needs a destination object index;
 * a copied object or plate creates independent objects on the active plate.
 * Returns the destination/first new object index, or a negative error.
 * The clipboard survives repeated paste, plate changes and snapshot restore.
 */
ORCA_API int orca_session_paste_model_selection(orca_session_t *s, int object);

/** Number of instances of one object, or <0 for an invalid object. */
ORCA_API int orca_session_object_instance_count(orca_session_t *s, int index);

/** Center of one copy's transformed solid volume boxes in viewport (Z-up) coordinates.
 * out_center_xyz has room for three floats. Returns 0 on success, <0 for an invalid
 * object, instance or empty volume box. This uses cached mesh bounds. */
ORCA_API int orca_session_object_instance_center(
    orca_session_t *s, int object_index, int instance_index, float *out_center_xyz);

/** One copy's transformed solid volume bounds in viewport (Z-up) coordinates.
 * Each output has room for three floats. Uses cached mesh bounds. */
ORCA_API int orca_session_object_instance_bounds(
    orca_session_t *s, int object_index, int instance_index, float *out_min_xyz, float *out_max_xyz);

/**
 * Set the selected object's total instances (desktop Copies, 0..1000).
 * Zero removes the object. Added instances share its mesh, settings and paint,
 * retain the last instance's transform, and receive a diagonal bed-sized offset.
 * Invalid input/failures leave the model and preview unchanged. Success returns
 * 0; an unchanged count is a no-op. Independent objects use duplicate_object.
 */
ORCA_API int orca_session_set_object_instances(orca_session_t *s, int index, int count);

/**
 * Export mesh for a single object (world space after instances).
 * Same layout as orca_session_export_mesh; free with orca_free.
 */
ORCA_API int orca_session_export_object_mesh(
    orca_session_t *s,
    int index,
    float **out_positions,
    size_t *out_vertex_count,
    uint32_t **out_indices,
    size_t *out_index_count);

/** Number of renderable assembly parts, or <0 on error. The list follows object,
 * instance, then solid part order and skips empty meshes. Serialize access to the
 * session and keep the editing model unchanged while reading the list. */
ORCA_API int orca_session_assembly_count(orca_session_t *s);

/** Export one assembly part at explode ratio 1, in world slicer XYZ mm.
 * Positions and triangle indices use the same layout as export_object_mesh.
 * Free both buffers with orca_free(). Optional out_explode_xyz holds three floats
 * giving the world offset to add per +1 of the explode ratio. Optional IDs identify the object,
 * its solid-part ordinal (as in model_part_name), and its instance.
 * Returns 0 on success or <0 on error. The editing model and preview are read-only. */
ORCA_API int orca_session_export_assembly_part(orca_session_t *s, int part_index,
    float **out_positions, size_t *out_vertex_count, uint32_t **out_indices, size_t *out_index_count,
    float *out_explode_xyz, int *out_object_index, int *out_volume_index, int *out_instance_index);

/**
 * Save project as 3MF (model + DynamicPrintConfig).
 * Implementation: Slic3r::store_3mf
 * @return 0 on success
 */
ORCA_API int orca_session_save_3mf(orca_session_t *s, const char *path);
/** Save one editable desktop 3MF with ordered plate slots. Inactive NULL
 * snapshots represent empty plates. Active geometry comes from the session
 * and does not require a snapshot. Optional names align with the same slots.
 * Returns 0 on success, +1 if the plates require separate 3MF files, or a
 * negative error on invalid input or failure. Never replaces an existing file. */
ORCA_API int orca_session_save_project(orca_session_t *s, const char *path,
                                      const char *const *snapshots, const char *const *plate_names,
                                      int plate_count, int active_plate);

/** Active-plate publish settings, grouped by process, printer and material slot.
 * Session-owned JSON remains valid until the next query or session destruction. */
ORCA_API const char *orca_session_publish_options(orca_session_t *s);
/** Export a minimal published 3MF without changing the current project.
 * Selection JSON contains keys and materials (slot, keys, full, publish_type,
 * publish_color). A mix requires full entries for all its components. */
ORCA_API int orca_session_publish_3mf(orca_session_t *s, const char *path, const char *selection_json);


typedef enum orca_model_export_format {
    ORCA_MODEL_EXPORT_STL = 0,
    ORCA_MODEL_EXPORT_STLS,
    ORCA_MODEL_EXPORT_DRC,
    ORCA_MODEL_EXPORT_DRCS,
    ORCA_MODEL_EXPORT_GENERIC_3MF
} orca_model_export_format_t;

/** Export model geometry from the current and saved plates. The caller
 * serializes session access and keeps the snapshots available. For multiple
 * plates, pass a path per inactive plate, or NULL for the active or empty slots.
 * For just the current plate, pass NULL, 1, 0.
 * destination must be a new file path, or a new directory for STLs/DRCs.
 * Returns 0 on success, 1 for the positive-parts fallback, or <0 on failure.
 */
ORCA_API int orca_session_export_models(orca_session_t *s, orca_model_export_format_t format,
                                        const char *const *snapshots, int plate_count, int active_plate,
                                        const char *destination);

/** The same export with desktop Draco position quantization. DRC and DRCs
 * accept 0 for lossless export or 8–30 for quantized export. Other formats
 * ignore draco_bits. The original entry point uses the lossless default. */
ORCA_API int orca_session_export_models_with_draco_bits(orca_session_t *s, orca_model_export_format_t format,
                                                         const char *const *snapshots, int plate_count, int active_plate,
                                                         const char *destination, int draco_bits);

/**
 * Stats from last successful slice (from GCodeProcessorResult).
 * time_sec: estimated print time (normal mode)
 * filament_mm3: total model extrusion volume (mm³)
 * layers: estimated layer count from Z range / layer_height (0 if unknown)
 * @return 0 if stats available
 */
ORCA_API int orca_session_last_slice_stats(
    orca_session_t *s,
    float *time_sec,
    float *filament_mm3,
    int *layers);

/** Native desktop Preview events for the active editing plate only. The JSON
 * pointer is thread-local and remains valid until the next call on that thread.
 * Tool numbers use Orca's one-based filament IDs. A delete requires a matching
 * event. Successful edits invalidate the previous slice and require re-slicing.
 */
typedef enum orca_layer_action {
    ORCA_LAYER_DELETE = -1,
    ORCA_LAYER_PAUSE = 1,
    ORCA_LAYER_FILAMENT = 2,
    ORCA_LAYER_TEMPLATE = 3,
    ORCA_LAYER_CUSTOM = 4
} orca_layer_action_t;
ORCA_API const char *orca_session_layer_actions_json(orca_session_t *s);
ORCA_API int orca_session_set_layer_action(orca_session_t *s, double z, orca_layer_action_t action,
                                            int filament, const char *text);

/** All used material, including supports, flush and wipe tower, as in Preview.
 * Returns zero on success. The cost uses the current profiles' currency unit.
 */
ORCA_API int orca_session_last_slice_totals(orca_session_t *s, double *meters, double *grams, double *cost);

/**
 * Extended analysis from last GCodeProcessorResult.
 * initial_layer_time_sec / avg_layer_time_sec (time/layers estimate).
 * support_mm3 / wipe_tower_mm3 from volume maps.
 * @return 0 if stats available
 */
ORCA_API int orca_session_last_slice_analysis(
    orca_session_t *s,
    float *time_sec,
    float *initial_layer_time_sec,
    float *avg_layer_time_sec,
    float *filament_mm3,
    float *support_mm3,
    float *wipe_tower_mm3,
    int *layers);

/**
 * Filament usage by extrusion role (official used_filaments_per_role).
 * meters / grams per role after last successful slice.
 */
ORCA_API int orca_session_filament_role_count(orca_session_t *s);
ORCA_API const char *orca_session_filament_role_name(orca_session_t *s, int index);
ORCA_API float orca_session_filament_role_meters(orca_session_t *s, int index);
ORCA_API float orca_session_filament_role_grams(orca_session_t *s, int index);

/**
 * Writable data dir for installed system presets (Documents/OrcaSlicer).
 * Call after create, before load_all_presets.
 */
ORCA_API int orca_session_set_data_dir(orca_session_t *s, const char *data_path);

/**
 * Restrict catalog access while the session is idle. NULL uses the legacy
 * unscoped catalog. An empty string permits local presets, while an account
 * ID also permits presets for that account. Bundled system presets remain
 * available. Effective project settings and preset files are undisturbed.
 * @return 0 on success, negative on failure.
 */
ORCA_API int orca_session_set_catalog_owner(orca_session_t *s, const char *owner);

/**
 * Install + load ALL system profiles from resources/profiles via official PresetBundle.
 * May take several seconds on first run (copies to data_dir/system).
 * @return 0 on success (partial vendor failures still return 0 if any loaded)
 */
ORCA_API int orca_session_load_all_presets(orca_session_t *s);

/** Number of system printer (machine) presets after load_all_presets. */
ORCA_API int orca_session_printer_count(orca_session_t *s);
ORCA_API const char *orca_session_printer_name(orca_session_t *s, int index);
/** Official FFF printer variants registered by their vendor profiles. Each JSON row
 * identifies a variant and the system preset that implements it. The returned
 * string is valid until the next call on this session or session destruction. */
ORCA_API const char *orca_session_printer_variants_json(orca_session_t *s);

ORCA_API int orca_session_process_count(orca_session_t *s);
ORCA_API const char *orca_session_process_name(orca_session_t *s, int index);

ORCA_API int orca_session_filament_count(orca_session_t *s);
ORCA_API const char *orca_session_filament_name(orca_session_t *s, int index);

/** Select machine / process / filament by exact preset name, then merge into session config. */
ORCA_API int orca_session_select_printer(orca_session_t *s, const char *name);
ORCA_API int orca_session_select_process(orca_session_t *s, const char *name);
ORCA_API int orca_session_select_filament(orca_session_t *s, const char *name);

/**
 * Apply currently selected presets → session DynamicPrintConfig (full_config).
 * Updates bed size from printable_area.
 */
ORCA_API int orca_session_apply_presets(orca_session_t *s);

/**
 * When enabled (default 1), process/filament lists only include presets marked
 * is_compatible with the selected printer (official update_compatible).
 */
ORCA_API void orca_session_set_compatible_only(orca_session_t *s, int enabled);
ORCA_API int orca_session_get_compatible_only(orca_session_t *s);

/** Save and select a printer preset in the native user catalog. The current
 * user printer may be updated in place, retaining its cloud identity. */
ORCA_API int orca_session_save_user_printer(orca_session_t *s, const char *name);

/**
 * Save current session process-related config as a user process preset JSON
 * under data_dir/user_presets/process/{name}.json. Survives app relaunch.
 */
ORCA_API int orca_session_save_user_process(orca_session_t *s, const char *name);

/** Number of user-saved process presets (also merged into process list). */
ORCA_API int orca_session_user_process_count(orca_session_t *s);
ORCA_API const char *orca_session_user_process_name(orca_session_t *s, int index);

/**
 * Save current session filament-related config as user filament preset JSON
 * under data_dir/user_presets/filament/{name}.json.
 */
ORCA_API int orca_session_save_user_filament(orca_session_t *s, const char *name);

ORCA_API int orca_session_user_filament_count(orca_session_t *s);
ORCA_API const char *orca_session_user_filament_name(orca_session_t *s, int index);

/**
 * Export current DynamicPrintConfig to JSON path (official save_to_json).
 * Suitable for Share / Files export.
 */
ORCA_API int orca_session_export_config(orca_session_t *s, const char *path);

/**
 * Import config JSON path and apply as overlay on session config.
 * Does not write into user_presets catalog (use import_user_preset for that).
 */
ORCA_API int orca_session_import_config(orca_session_t *s, const char *path);

/**
 * Import a preset JSON file into user_presets and select it.
 * kind: 0 = process, 1 = filament
 */
ORCA_API int orca_session_import_user_preset(
    orca_session_t *s, const char *path, int kind);

/** Import native JSON or an Orca/ZIP preset bundle into the official catalog.
 * Returns the number imported, or a negative error. Does not select or apply it. */
ORCA_API int orca_session_import_preset_catalog(orca_session_t *s, const char *path);
/** Preview local legacy filament changes with apply=0, then apply that exact
 * plan with apply=1. Successful writes require a local backup and preset lock.
 * Returned JSON is valid until the next migration call or session destruction.
 * A null result gives a diagnostic in orca_session_last_error. */
ORCA_API const char *orca_session_filament_preset_migration(orca_session_t *s, int apply);
/** Apply cloud profile records using official preset inheritance and identity.
 * path contains a JSON array of {id,name,updated_time,content}.
 * Returns the number imported or a negative error. A partial import returns a
 * positive count and leaves a diagnostic in orca_session_last_error. */
ORCA_API int orca_session_import_cloud_presets(orca_session_t *s, const char *path, const char *user_id);
/** Export user printer, filament and process presets as cloud profile records. */
ORCA_API int orca_session_export_user_profiles(orca_session_t *s, const char *path);
/** Write an importable ZIP of user preset JSON files. Returns the number exported. */
ORCA_API int orca_session_export_preset_bundle(orca_session_t *s, const char *path);

/**
 * Clone object into an Nx × Ny grid with spacing_mm between origins, then arrange.
 * index = source object; nx,ny >= 1 (total clones = nx*ny including original kept).
 * @return number of objects after clone, or <0 on error
 */
ORCA_API int orca_session_clone_grid(
    orca_session_t *s, int index, int nx, int ny, float spacing_mm);

/** Desktop Clone Selected. object = -1 selects the active plate, instance = -1
 * selects all copies of that object. Each of 1–1000 repetitions adds an
 * independent copy of the selection. With fill_bed, select one object and pass
 * copies = 0 to add linked instances that fit on the active plate instead.
 * Fill and auto-arrange use the supplied Arrange settings. Returns the number
 * of objects or instances added, 0 when Fill finds no space, or <0 on failure.
 * The session's model and clipboard are retained on failure. */
ORCA_API int orca_session_clone_selection(orca_session_t *s, int object, int instance, int copies,
    int auto_arrange, int fill_bed, float spacing_mm, int allow_rotation, int align_to_y);

/**
 * Explode / collapse assembly: offset each object from plate center along XY.
 * factor: 0 = collapse (restore pre-explode offsets), 1 = default spacing,
 *         >1 farther. spacing_mm: base radial step between objects (default 20).
 * Stores pre-explode offsets on first non-zero factor; factor≈0 restores them.
 * Radial offset for object i: factor * i * spacing_mm around bed center.
 * @return 0 on success
 */
ORCA_API int orca_session_explode_objects(
    orca_session_t *s, float factor, float spacing_mm);

/**
 * Add a rectangular box volume (text-plate / placeholder part).
 * name: object name (also used as display label for emboss-lite "Text plate").
 * size_x/y/z: dimensions in mm (clamped to ≥0.5). Placed near bed center on bed.
 * @return new object index, or <0 on error
 */
ORCA_API int orca_session_add_box(
    orca_session_t *s, const char *name,
    float size_x, float size_y, float size_z);

/**
 * Mesh health for object index (-1 = all combined).
 * open_edges == 0 ⇒ manifold. volume_mm3 may be NULL.
 */
ORCA_API int orca_session_mesh_stats(
    orca_session_t *s, int index,
    int *facets, int *open_edges, int *parts, float *volume_mm3);

/**
 * Attempt official repair_mesh on object volumes (CGAL).
 * index = -1 → all objects. Updates mesh in place.
 * @return 0 on success (partial repairs still 0 if any volume fixed)
 */
ORCA_API int orca_session_repair_mesh(orca_session_t *s, int index);

typedef enum orca_transform_operation {
    ORCA_TRANSFORM_MOVE,
    ORCA_TRANSFORM_ROTATE,
    ORCA_TRANSFORM_SCALE
} orca_transform_operation_t;

/** Supply either a zero-based copy or solid part index, with -1 for the other.
 * Move uses millimeters, rotation uses x degrees about axis 0/1/2, scale uses
 * local XYZ multipliers. Copies support XY move and bed-Z rotation. Changes
 * to a part are relative to its object and apply to every linked copy.
 */
ORCA_API int orca_session_transform_selection(orca_session_t *s, int object_index, int copy_index,
                                             int part_index, orca_transform_operation_t operation,
                                             int axis, double x, double y, double z);

/* Desktop selection measurements for one instance. Use -1 for the entire
 * object, otherwise the same solid part indices as model_part_name. */
typedef struct orca_selection_info {
    double width_mm, depth_mm, height_mm, volume_mm3;
    uint64_t triangles, open_edges;
} orca_selection_info;
ORCA_API int orca_session_selection_info(orca_session_t *s, int object_index, int instance_index,
                                         int part_index, orca_selection_info *result);

/** Desktop plugin volume_count includes helpers and modifiers. Returns -1 on invalid input. */
ORCA_API int orca_session_object_volume_count(orca_session_t *s, int index);

/** Solid model parts (excludes modifiers/negative/support volumes).
 * part_index is an ordinal in this filtered list, not a raw volume index.
 * Names remain valid until the model changes; invalid queries return 0/NULL.
 */
ORCA_API int orca_session_model_part_count(orca_session_t *s, int object_index);
ORCA_API const char *orca_session_model_part_name(orca_session_t *s, int object_index, int part_index);

/** Desktop Split to objects / Split to parts, using native painting remapping.
 * to_objects=1 splits the whole object; part_index is ignored. drop_to_bed
 * optionally drops the resulting independent objects (otherwise Z is retained).
 * to_objects=0 splits one selected solid part into volumes in the same object,
 * preserving their placement. Original model is retained on failure/no split.
 * Returns the number of resulting pieces (>1), or <0 with a diagnostic.
 */
ORCA_API int orca_session_split_model(orca_session_t *s, int object_index,
    int part_index, int to_objects, int drop_to_bed);

/**
 * Horizontal plane cut at world Z = z_mm (mm).
 * keep_upper/keep_lower: non-zero to keep that half as separate objects.
 * Replaces the source object with cut results (official Cut::perform_with_plane).
 * @return number of objects after cut, or <0 on error
 */
ORCA_API int orca_session_cut_object_z(
    orca_session_t *s, int index, float z_mm, int keep_upper, int keep_lower);

/**
 * Path to machine cover PNG / bed texture under resources/profiles (may be empty).
 * Tries official bed_texture, then Vendor/Model_cover.png.
 */
ORCA_API int orca_session_printer_cover_path(
    orca_session_t *s, char *buf, size_t buf_len);

/**
 * Official bed texture path (grid/logo PNG from vendor model).
 * Prefer this for plate surface; cover is for picker thumbnails.
 */
ORCA_API int orca_session_printer_bed_texture_path(
    orca_session_t *s, char *buf, size_t buf_len);

/** Vendor id string for printer at index (empty if unknown). */
ORCA_API const char *orca_session_printer_vendor(orca_session_t *s, int index);

/** Currently selected preset names (empty string if none). */
ORCA_API const char *orca_session_selected_printer(orca_session_t *s);
ORCA_API const char *orca_session_selected_process(orca_session_t *s);
ORCA_API const char *orca_session_selected_filament(orca_session_t *s);

/** Whether system presets finished loading. */
ORCA_API int orca_session_presets_loaded(orca_session_t *s);

/**
 * Lightweight catalog stats for memory / UI budgeting.
 * printers / process / filament counts after last name-cache refresh.
 * @return 0 on success
 */
ORCA_API int orca_session_preset_stats(
    orca_session_t *s, int *printers, int *process, int *filament);

/**
 * Drop settings-browser caches (option key / enum lists). Safe anytime.
 * Call under memory pressure; next option_count rebuilds.
 */
ORCA_API void orca_session_purge_option_caches(orca_session_t *s);

/**
 * Official calibration mode for next slice (Print::set_calib_params).
 * mode matches Slic3r::CalibMode:
 *   0=None 1=PA_Line 2=PA_Pattern 3=PA_Tower 4=Auto_PA_Line
 *   5=Flow_Rate 6=Temp_Tower 7=Vol_speed_Tower 8=VFA_Tower
 *   9=Retraction_tower 10=Input_shaping_freq 11=Input_shaping_damp 12=Cornering
 * start/end/step: tower or PA sweep ranges (temps °C, PA unitless, retraction mm, …).
 * @return 0 on success
 */
ORCA_API int orca_session_set_calib(
    orca_session_t *s, int mode, double start, double end, double step);

/** Clear calibration (mode = None). Next slice is a normal print. */
ORCA_API int orca_session_clear_calib(orca_session_t *s);

/** Current calib mode (CalibMode int), or 0 if none / null session. */
ORCA_API int orca_session_get_calib_mode(orca_session_t *s);

/** Build the desktop engraved temperature tower or Standard belt specimens.
 * Start, end and step are in °C on the official model's 5 °C label grid.
 * End must be below start by a whole number of steps. Only success replaces the plate.
 */
ORCA_API int orca_session_prepare_temperature_tower(orca_session_t *s, int start, int end, int step, int resize);

typedef enum orca_tower_kind {
    ORCA_TOWER_MAX_FLOW = 7,
    ORCA_TOWER_VFA = 8
} orca_tower_kind_t;

typedef enum orca_tower_adjustment {
    ORCA_TOWER_AS_REQUESTED = 0,
    ORCA_TOWER_LOWER_LAYER_HEIGHT,
    ORCA_TOWER_LOWER_END_SPEED,
    ORCA_TOWER_SPEED_LIMITED
} orca_tower_adjustment_t;

typedef struct orca_tower_result {
    double end;                /* resolved user-facing end, in mm³/s or mm/s */
    double layer_height;
    double wall_speed_limit;   /* VFA filament limit (0 means unlimited) */
    double engine_start, engine_end, engine_step; /* native sweep in mm/s */
    orca_tower_adjustment_t adjustment;
} orca_tower_result_t;

/** Prepare an official desktop calibration tower on the current plate.
 * For VFA, resize controls nozzle-based scaling, and auto_adjust considers
 * compatible process layer heights. Max flow always uses nozzle-based flow
 * geometry. Returns 1 and fills result if a lower end speed or clamping needs
 * confirmation. Retry with accept_adjustment=1 to apply that result.
 * Returns 0 on success or a negative error. Only success changes the session.
 */
ORCA_API int orca_session_prepare_tower(orca_session_t *s, orca_tower_kind_t kind,
                                       double start, double end, double step, int resize,
                                       int auto_adjust, int accept_adjustment, orca_tower_result_t *result);

typedef enum orca_pa_calibration_kind {
    ORCA_PA_LINE = 1,
    ORCA_PA_PATTERN = 2,
    ORCA_PA_TOWER = 3
} orca_pa_calibration_kind_t;

typedef struct orca_pa_calibration {
    orca_pa_calibration_kind_t kind;
    double start, end, step;
    int print_numbers;
    const double *speeds;
    size_t speed_count;
    const double *accelerations;
    size_t acceleration_count;
} orca_pa_calibration_t;

/** Load the native pressure advance calibration on the active plate. Empty
 * pattern speed or acceleration lists use the profile defaults. A batch must
 * fit on one plate. Only success changes the model or configuration. */
ORCA_API int orca_session_prepare_pressure_advance(orca_session_t *s, const orca_pa_calibration_t *request,
                                                  double *resolved_end);
/** Restore sweep metadata alongside an already restored model/config snapshot. */
ORCA_API int orca_session_restore_pressure_advance(orca_session_t *s, const orca_pa_calibration_t *request);

typedef enum orca_motion_calibration_kind {
    ORCA_MOTION_FREQUENCY = 10,
    ORCA_MOTION_DAMPING = 11,
    ORCA_MOTION_CORNERING = 12
} orca_motion_calibration_kind_t;

typedef enum orca_cornering_kind {
    ORCA_CORNERING_UNSUPPORTED = 0,
    ORCA_CORNERING_CLASSIC_JERK,
    ORCA_CORNERING_SQUARE_CORNER_VELOCITY,
    ORCA_CORNERING_JUNCTION_DEVIATION
} orca_cornering_kind_t;

typedef struct orca_motion_calibration {
    orca_motion_calibration_kind_t kind;
    int model;                 /* 0: Ringing Tower, 1: Fast Tower, 2: SCV-V2 (cornering only) */
    const char *shaper;         /* firmware shaper token; unused for cornering */
    double start, end;         /* damping range or cornering range; frequency uses start as fixed damping */
    double x_start, x_end;     /* frequency range in Hz; damping uses x_start as fixed frequency */
    double y_start, y_end;     /* as above; ignored on RepRapFirmware, which shares both axes */
} orca_motion_calibration_t;

/** Space-separated shaper tokens for the current firmware, or an empty string.
 * The returned string has static storage. */
ORCA_API const char *orca_session_motion_shapers(const orca_session_t *s);
ORCA_API orca_cornering_kind_t orca_session_cornering_kind(const orca_session_t *s);

/** Apply the official desktop motion tower model and its calibration setup.
 * Request strings are copied during the call. Only success changes the plate.
 */
ORCA_API int orca_session_prepare_motion_calibration(orca_session_t *s, const orca_motion_calibration_t *request);

/** Restore a motion sweep alongside an already restored model/config snapshot. */
ORCA_API int orca_session_restore_motion_calibration(orca_session_t *s, const orca_motion_calibration_t *request);

/**
 * Per-object config override (ModelObject::config) — desktop Object Settings.
 * index: object index. set: strictly deserialize a supported key into object config.
 * Successful edits/erases invalidate slice statistics and cached preview.
 * get: serialize option into buf (empty if not overridden).
 * erase: remove override so global process value applies.
 */
/** 1 for desktop PrintObjectConfig/PrintRegionConfig keys (including extruder), else 0. */
ORCA_API int orca_object_option_supported(const char *key);

ORCA_API int orca_session_set_object_option(
    orca_session_t *s, int index, const char *key, const char *value);
ORCA_API int orca_session_get_object_option(
    orca_session_t *s, int index, const char *key, char *buf, size_t buf_len);
ORCA_API int orca_session_erase_object_option(
    orca_session_t *s, int index, const char *key);

/** Desktop TabPrintPart and TabPrintLayer use PrintRegionConfig keys.
 * Scope 0 is the object, 1 a solid part (as in model_part_name), 2 a height
 * range in ascending Z order. Child is zero-based and ignored for scope 0.
 * Get returns -2 for an inherited option. Passing NULL to set resets it. */
ORCA_API int orca_override_supported(int scope, const char *key);
ORCA_API int orca_session_get_override(orca_session_t *s, int object, int scope, int child,
                                       const char *key, char *buf, size_t len);
ORCA_API int orca_session_set_override(orca_session_t *s, int object, int scope, int child,
                                       const char *key, const char *value);

ORCA_API int orca_session_range_count(orca_session_t *s, int object);
ORCA_API int orca_session_range_bounds(orca_session_t *s, int object, int range, double *lo, double *hi);
/** Insert (-1) or move an existing range. Returns its new sorted index, or a negative error. */
ORCA_API int orca_session_put_range(orca_session_t *s, int object, int range, double lo, double hi);
ORCA_API int orca_session_remove_range(orca_session_t *s, int object, int range);

/** Native variable-layer profile, with Z referenced to the object's print base. */
typedef struct orca_layer_height_point { double z, height; } orca_layer_height_point_t;
typedef struct orca_layer_profile_info {
    double min_height, max_height, object_height;
    size_t point_count;
    int is_custom;
} orca_layer_profile_info_t;
/** Export the effective profile from native PrintObject slicing parameters.
 * Free *points with orca_free. Failure clears outputs and leaves the model intact. */
ORCA_API int orca_session_export_layer_profile(orca_session_t *s, int object_index,
    orca_layer_profile_info_t *info, orca_layer_height_point_t **points);
/** mode: 0=adaptive (quality 0..1), 1=smooth (radius 1..10, keep_min 0/1),
 * 2=reset. Stages native adaptive/smoothing output before changing the object's
 * existing 3MF layer_height_profile. Successful edits invalidate prior slicing. */
ORCA_API int orca_session_edit_layer_profile(orca_session_t *s, int object_index,
    int mode, float quality, int radius, int keep_min);

typedef enum orca_layer_brush_action {
    ORCA_LAYER_BRUSH_THICKER = 0,
    ORCA_LAYER_BRUSH_THINNER = 1,
    ORCA_LAYER_BRUSH_RESTORE = 2,
    ORCA_LAYER_BRUSH_SMOOTH = 3
} orca_layer_brush_action_t;
/** Apply one stroke using the desktop brush strength and a band width of 1.5–10 mm.
 * z contains 1–4096 touch samples in capture order, in object-relative mm.
 * Sampling between touches keeps fast strokes continuous.
 * Returns 1 for a committed change, 0 for no change, or a negative code on error.
 * Only a committed change invalidates the last slice. */
ORCA_API int orca_session_brush_layer_profile(orca_session_t *s, int object_index,
    int action, double band_width, const double *z, size_t point_count);

/**
 * Assign extruder (1-based desktop convention; 0 = default) on object config.
 */
ORCA_API int orca_session_set_object_extruder(
    orca_session_t *s, int index, int extruder_1based);

/** Snapshot model+config to path for undo stack (3MF). */
ORCA_API int orca_session_snapshot(orca_session_t *s, const char *path);

/**
 * Restore model+config from 3MF path (keeps printable_area if missing in file).
 */
ORCA_API int orca_session_restore_snapshot(orca_session_t *s, const char *path);

/**
 * Facet painting (desktop GLGizmoFdmSupports / Seam / MMU / FuzzySkin).
 * Writes ModelVolume FacetsAnnotation via official TriangleSelector.
 *
 * paint_kind:
 *   0 = support (supported_facets)  state: 0=none 1=enforcer 2=blocker
 *   1 = seam (seam_facets)          state: 0=none 1=enforcer 2=blocker
 *   2 = mmu / multi-material        state: 0=none, 1..orca_max_paint_filaments() = extruder (EnforcerBlockerType)
 *   3 = fuzzy skin                  state: 0=none 1=fuzzy (ENFORCER)
 *
 * object_index: specific object, or -1 for auto (nearest object under hit).
 * x,y,z: hit point in world/slic3r mm (instance-transformed).
 * radius_mm: brush radius; triangles whose centroid is within radius are painted.
 * @return number of facets painted, or <0 on error
 */
ORCA_API int orca_session_paint_at(
    orca_session_t *s,
    int object_index,
    float x, float y, float z,
    int paint_kind,
    int state,
    float radius_mm);

/** Paint a face from orca_session_export_object_mesh. Hit and camera are in
 * world millimeters. Mode 0 sphere, 1 circle, 2 triangle, 3 smart fill,
 * 4 bucket fill. Radius 0.1...50 mm and angle 0...180 degrees.
 * Returns 1 if the annotation changed, 0 if unchanged, or a negative error. */
ORCA_API int orca_session_paint_surface(orca_session_t *s, int object_index, int face_index,
    float x, float y, float z, float eye_x, float eye_y, float eye_z,
    int paint_kind, int state, int mode, float radius_mm, float angle);

/** The same surface operation with desktop overhang filtering. highlight_deg
 * is the effective angle after the desktop threshold adjustment, with 0 for
 * unrestricted painting. Positive angles through 90 degrees require support
 * paint (kind 0), a sphere, circle, or smart fill, and a unit world-space up
 * vector. The up vector is unused when highlight_deg is 0. */
ORCA_API int orca_session_paint_surface_filtered(orca_session_t *s, int object_index, int face_index,
    float x, float y, float z, float eye_x, float eye_y, float eye_z,
    int paint_kind, int state, int mode, float radius_mm, float angle,
    float highlight_deg, float up_x, float up_y, float up_z);

/**
 * Paint every original facet on model-part volumes of object (fill).
 * object_index must be >= 0. @return facets painted or <0.
 */
ORCA_API int orca_session_paint_fill(
    orca_session_t *s, int object_index, int paint_kind, int state);

/**
 * Clear all painting of paint_kind on object (-1 = all objects).
 * @return 0 on success
 */
ORCA_API int orca_session_paint_clear(
    orca_session_t *s, int object_index, int paint_kind);

/**
 * Count facets currently annotated for paint_kind (any non-NONE state if state<0).
 * object_index -1 = all objects.
 * @return 0 on success
 */
ORCA_API int orca_session_paint_stats(
    orca_session_t *s, int object_index, int paint_kind, int state,
    int *painted_count);

/**
 * Export shared painted facets through every instance's world transform for
 * the SceneKit overlay. paint_stats counts annotations once per model volume.
 * state: specific EnforcerBlockerType value, or -1 for any non-NONE.
 * Free *out_positions / *out_indices with orca_free().
 * @return 0 on success (empty mesh is still 0 with counts 0)
 */
ORCA_API int orca_session_export_paint_mesh(
    orca_session_t *s,
    int object_index,
    int paint_kind,
    int state,
    float **out_positions,
    size_t *out_vertex_count,
    uint32_t **out_indices,
    size_t *out_index_count);

/**
 * Brim ears (desktop GLGizmoBrimEars) — point markers on ModelObject::brim_points.
 * Coordinates are world/slic3r mm (instance-transformed). Points are stored in
 * object space with world Z forced near the bed (same as desktop gizmo).
 * Set brim_type=painted so MakeBrim uses painted ears.
 *
 * radius_mm: ear head radius (default ~ nozzle*8). Use <=0 for auto default 5 mm.
 * @return 0 on success, or new count for add; <0 on error
 */
ORCA_API int orca_session_brim_ear_add(
    orca_session_t *s, int object_index,
    float world_x, float world_y, float radius_mm);

/** Remove nearest ear within max_dist_mm of world (x,y). @return remaining count or <0. */
ORCA_API int orca_session_brim_ear_remove_nearest(
    orca_session_t *s, int object_index,
    float world_x, float world_y, float max_dist_mm);

/** Clear all brim ears on object (-1 = all objects). */
ORCA_API int orca_session_brim_ear_clear(orca_session_t *s, int object_index);

/** Count brim ears. object_index -1 = all. @return 0 and *count filled. */
ORCA_API int orca_session_brim_ear_count(
    orca_session_t *s, int object_index, int *count);

/**
 * List brim ears as flat floats [wx,wy,wz,radius, ...] (world coords).
 * Free *out with orca_free(). *count = number of ears.
 */
ORCA_API int orca_session_brim_ear_list(
    orca_session_t *s, int object_index,
    float **out_xyzr, size_t *count);

/**
 * Export disc meshes at each brim ear for SceneKit overlay.
 * Free *out_positions / *out_indices with orca_free().
 */
ORCA_API int orca_session_export_brim_ear_mesh(
    orca_session_t *s, int object_index,
    float **out_positions, size_t *out_vertex_count,
    uint32_t **out_indices, size_t *out_index_count);

/**
 * Mesh boolean between two objects (desktop GLGizmoMeshBoolean).
 * op: 0=union, 1=difference (A − B), 2=intersection.
 * All world-space instances are included and flattened into one instance of A.
 * Result replaces object A volumes; object B is deleted when delete_b != 0.
 * @return 0 on success
 */
ORCA_API int orca_session_mesh_boolean(
    orca_session_t *s, int object_a, int object_b, int op, int delete_b);

/**
 * Simplify object mesh(es) via official its_quadric_edge_collapse.
 * target_faces: desired triangle count (0 = ~50% of current).
 * @return remaining triangle count, or <0 on error
 */
ORCA_API int orca_session_simplify_mesh(
    orca_session_t *s, int object_index, int target_faces);

/** Simplify one solid part using desktop's Detail level presets. Levels 0–4
 * map Extra high through Extra low to quadric error limits of 0.001, 0.01,
 * 0.1, 0.5 and 1. Returns the new part triangle count, 0 if unchanged, or a
 * negative error. The native model is edited only when simplification succeeds. */
ORCA_API int orca_session_simplify_part_detail(
    orca_session_t *s, int object_index, int part_index, int detail_level);

/**
 * Advanced plane cut: plane point (px,py,pz) + unit normal (nx,ny,nz) in world mm.
 * The plane is applied in the first instance's frame. Copies share the cut geometry.
 * keep_upper/keep_lower: which half-spaces to keep (normal side = upper).
 * @return new object count, or <0 with the original model retained.
 */
ORCA_API int orca_session_cut_object_plane(
    orca_session_t *s, int index,
    float px, float py, float pz,
    float nx, float ny, float nz,
    int keep_upper, int keep_lower);

ORCA_API const char *orca_session_last_error(orca_session_t *s);

ORCA_API const char *orca_version_string(void);

#ifdef __cplusplus
}
#endif
