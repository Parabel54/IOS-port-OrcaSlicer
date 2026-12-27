#include "CustomGCode3mf.hpp"

#include "../PrintConfig.hpp"
#include "../Utils.hpp"

#include <boost/property_tree/ptree.hpp>
#include <boost/property_tree/xml_parser.hpp>

#include <cmath>
#include <cstddef>
#include <exception>
#include <iomanip>
#include <limits>
#include <locale>
#include <sstream>
#include <string>
#include <utility>

namespace Slic3r::CustomGCode {
namespace {

namespace pt = boost::property_tree;

Info parse_plate_events(const pt::ptree& tree)
{
    Info events;
    for (const auto& [tag, value] : tree) {
        if (tag == "mode") {
            const std::string mode = value.get<std::string>("<xmlattr>.value");
            events.mode = mode == SingleExtruderMode ? SingleExtruder :
                mode == MultiAsSingleMode ? MultiAsSingle : MultiExtruder;
        } else if (tag == "layer") {
            const auto& attributes = value.get_child("<xmlattr>");
            const double z = attributes.get<double>("top_z");
            if (!std::isfinite(z))
                continue;
            Item event{z, Unknown, attributes.get<int>("extruder"), attributes.get<std::string>("color"), {}};
            if (const auto type = attributes.get_optional<int>("type")) {
                if (*type >= ColorChange && *type <= Unknown)
                    event.type = static_cast<Type>(*type);
                event.extra = attributes.get<std::string>("extra");
            } else {
                // Orca's older files encoded the event type in the command itself.
                const std::string gcode = attributes.get<std::string>("gcode");
                event.type = gcode == "M600" ? ColorChange : gcode == "M601" ? PausePrint :
                    gcode == "tool_change" ? ToolChange : Custom;
                if (event.type == PausePrint)
                    event.extra = event.color;
                else if (event.type == Custom)
                    event.extra = gcode;
            }
            // Tool ordering uses one-based IDs as indices. Discard invalid
            // imported changes before they reach the print pipeline.
            if ((event.type == ColorChange || event.type == ToolChange) && event.extruder < 1)
                continue;
            events.gcodes.push_back(std::move(event));
        }
    }
    return events;
}

std::string event_command(const Item& event, const DynamicPrintConfig* config)
{
    if (event.type == ToolChange)
        return "tool_change";
    if (event.type == PausePrint || event.type == Template) {
        const auto* option = config ? config->option<ConfigOptionString>(
            event.type == PausePrint ? "machine_pause_gcode" : "template_custom_gcode") : nullptr;
        return option ? option->value : std::string{};
    }
    return event.extra;
}

} // namespace

bool read_layer_events_3mf(mz_zip_archive& archive, const mz_zip_archive_file_stat& entry,
                           std::map<int, Info>& events)
{
    if (entry.m_uncomp_size == 0)
        return true;
    if (entry.m_uncomp_size > std::numeric_limits<size_t>::max())
        return false;
    try {
        std::string xml(size_t(entry.m_uncomp_size), '\0');
        if (!mz_zip_reader_extract_to_mem(&archive, entry.m_file_index, xml.data(), xml.size(), 0))
            return false;
        std::istringstream input(std::move(xml));
        pt::ptree document;
        pt::read_xml(input, document);
        const auto root = document.get_child_optional("custom_gcodes_per_layer");
        if (!root)
            return false;

        std::map<int, Info> parsed;
        bool has_plates = false;
        for (const auto& [tag, plate] : *root) {
            if (tag != "plate")
                continue;
            has_plates = true;
            const auto id = plate.get_optional<int>("plate_info.<xmlattr>.id");
            if (id && *id > 0)
                parsed.insert_or_assign(*id - 1, parse_plate_events(plate));
        }
        if (!has_plates)
            parsed.emplace(0, parse_plate_events(*root));
        events = std::move(parsed);
        return true;
    } catch (const std::exception&) {
        return false;
    }
}

bool write_layer_events_3mf(mz_zip_archive& archive, const std::map<int, Info>& events,
                            const DynamicPrintConfig* config)
{
    if (events.empty())
        return true;
    std::ostringstream xml;
    xml.imbue(std::locale::classic());
    xml << std::setprecision(std::numeric_limits<double>::max_digits10)
        << "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<custom_gcodes_per_layer>\n";
    for (const auto& [index, plate] : events) {
        xml << "  <plate>\n    <plate_info id=\"" << static_cast<long long>(index) + 1 << "\"/>\n";
        for (const Item& event : plate.gcodes) {
            // XML readers normalize literal line breaks inside attributes. Escape
            // them as character references so commands keep their line boundaries.
            xml << "    <layer top_z=\"" << event.print_z
                << "\" type=\"" << static_cast<int>(event.type)
                << "\" extruder=\"" << event.extruder
                << "\" color=\"" << xml_escape_double_quotes_attribute_value(event.color)
                << "\" extra=\"" << xml_escape_double_quotes_attribute_value(event.extra)
                << "\" gcode=\"" << xml_escape_double_quotes_attribute_value(event_command(event, config))
                << "\"/>\n";
        }
        const char* mode = plate.mode == SingleExtruder ? SingleExtruderMode :
            plate.mode == MultiAsSingle ? MultiAsSingleMode : MultiExtruderMode;
        xml << "    <mode value=\"" << mode << "\"/>\n  </plate>\n";
    }
    xml << "</custom_gcodes_per_layer>\n";
    const std::string contents = xml.str();
    return mz_zip_writer_add_mem(&archive, layer_events_archive_path, contents.data(), contents.size(),
                                 MZ_DEFAULT_COMPRESSION) != 0;
}

} // namespace Slic3r::CustomGCode
