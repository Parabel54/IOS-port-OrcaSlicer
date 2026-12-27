#pragma once

#include "../CustomGCode.hpp"

#include <map>
#include <miniz.h>

namespace Slic3r::CustomGCode {

inline constexpr char layer_events_archive_path[] = "Metadata/custom_gcode_per_layer.xml";

// Both Orca project formats use the same one-based plate IDs in this entry.
bool read_layer_events_3mf(mz_zip_archive& archive, const mz_zip_archive_file_stat& entry,
                           std::map<int, Info>& events);
bool write_layer_events_3mf(mz_zip_archive& archive, const std::map<int, Info>& events,
                            const DynamicPrintConfig* config);

} // namespace Slic3r::CustomGCode
