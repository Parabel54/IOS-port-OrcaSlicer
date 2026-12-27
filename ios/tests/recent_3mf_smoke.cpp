#include "orca_slice_c_api.h"

#define MINIZ_NO_ZLIB_COMPATIBLE_NAMES
#include <miniz/miniz.h>

#include <cstdlib>
#include <initializer_list>
#include <iostream>
#include <memory>
#include <string>
#include <string_view>
#include <utility>

static bool write_archive(const std::string &path,
                          std::initializer_list<std::pair<std::string, std::string>> members)
{
    mz_zip_archive archive{};
    if (!mz_zip_writer_init_file_v2(&archive, path.c_str(), 0, MZ_ZIP_FLAG_WRITE_ZIP64))
        return false;
    bool success = true;
    for (const auto &[name, data] : members)
        success &= mz_zip_writer_add_mem(&archive, name.c_str(), data.data(), data.size(), MZ_DEFAULT_COMPRESSION);
    success &= mz_zip_writer_finalize_archive(&archive);
    return mz_zip_writer_end(&archive) && success;
}

int main(int argc, char **argv)
{
    if (argc != 2) return 1;
    const std::string path = std::string(argv[1]) + "/recent.3mf";
    const std::string relationships = "<Relationships><Relationship Target='/Metadata/custom.png'/></Relationships>";
    const std::string model = "<model><metadata name='orca_published'>1</metadata><resources>" +
        std::string(256 * 1024, 'x') + "</resources></model>";
    const std::string image = "\x89PNG\r\n\x1a\n" "fixture";
    if (!write_archive(path,
        {{"_rels/.rels", relationships}, {"3D/3dmodel.model", model}, {"Metadata/custom.png", image},
         {"Metadata/project_settings.config", "{}"}, {"Metadata/plate_4.gcode", "G1 X5"},
         {"Metadata/plate_7.gcode", "G1 Y5"}, {"Metadata/../escape.png", image}}))
        return 2;

    using Reader = std::unique_ptr<orca_recent_3mf_t, decltype(&orca_recent_3mf_close)>;
    orca_recent_3mf_info_t info{};
    Reader reader(orca_recent_3mf_open(path.c_str(), &info), orca_recent_3mf_close);
    if (!reader || info.sliced_plate_count != 2 || info.first_sliced_plate != 4 || !info.has_project_settings)
        return 3;

    const auto read = [&](orca_recent_3mf_part_t part, const char *name = nullptr) {
        size_t size = 0;
        std::unique_ptr<unsigned char, decltype(&std::free)> bytes(orca_recent_3mf_read(reader.get(), part, name, &size), &std::free);
        return bytes ? std::string(reinterpret_cast<const char *>(bytes.get()), size) : std::string();
    };
    if (read(ORCA_RECENT_3MF_RELATIONSHIPS) != relationships ||
        read(ORCA_RECENT_3MF_IMAGE, "Metadata/custom.png") != image ||
        !read(ORCA_RECENT_3MF_IMAGE, "Metadata/../escape.png").empty() ||
        !read(ORCA_RECENT_3MF_IMAGE, "missing.png").empty() ||
        read(ORCA_RECENT_3MF_MODEL_PREFIX) != model.substr(0, 64 * 1024))
        return 4;

    const std::string oversized = std::string(argv[1]) + "/recent-oversized.3mf";
    if (!write_archive(oversized, {{"_rels/.rels", std::string(65537, ' ')},
                                  {"Metadata/thumbnail.png", std::string(1048577, 'x')}}))
        return 5;
    reader.reset(orca_recent_3mf_open(oversized.c_str(), &info));
    if (!reader || !read(ORCA_RECENT_3MF_RELATIONSHIPS).empty() ||
        !read(ORCA_RECENT_3MF_IMAGE, "Metadata/thumbnail.png").empty())
        return 6;
    reader.reset(orca_recent_3mf_open("missing-recent.3mf", &info));
    if (reader || info.sliced_plate_count || info.has_project_settings)
        return 7;
    std::cout << "PASS: recent 3MF metadata, sparse plate count, bounded prefix and image lookup\n";
}
