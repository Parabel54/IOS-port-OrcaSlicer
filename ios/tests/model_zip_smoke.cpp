#include "orca_slice_c_api.h"

#include <miniz.h>
#include <nlohmann/json.hpp>
#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <string>

namespace fs = std::filesystem;

static void add(mz_zip_archive &zip, const char *name, const std::string &payload, mz_uint compression = 0)
{
    assert(mz_zip_writer_add_mem(&zip, name, payload.data(), payload.size(), compression));
}

static void finish(mz_zip_archive &zip)
{
    assert(mz_zip_writer_finalize_archive(&zip));
    assert(mz_zip_writer_end(&zip));
    mz_zip_zero_struct(&zip);
}

static std::string bytes(const fs::path &path)
{
    std::ifstream input(path, std::ios::binary);
    assert(input);
    return std::string(std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>());
}

static void patch_byte(const fs::path &path, std::streamoff offset, char value)
{
    std::fstream file(path, std::ios::binary | std::ios::in | std::ios::out);
    file.seekp(offset);
    assert(file.put(value));
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    const fs::path root(argv[1]);
    const auto archive = root / "models.zip";
    const auto output = root / "selected.stl";
    const auto malformed = root / "malformed.zip";
    const auto link_archive = root / "symlink.zip";
    const auto folder_limit = root / "too-many-models.zip";
    const auto size_limit = root / "model-size-limit.zip";
    const auto preset = root / "preset.zip";
    const auto blocked = root / "blocked.stl";
    const auto protected_file = root / "protected.stl";

    const std::string stored("solid example\nendsolid example\n");
    const std::string compressed(1024 * 1024, 'x');
    mz_zip_archive zip{};
    assert(mz_zip_writer_init_file_v2(&zip, archive.c_str(), 0, MZ_ZIP_FLAG_WRITE_ZIP64));
    add(zip, "nested/Part.STL", stored);
    add(zip, "other/Part.STL", compressed, MZ_DEFAULT_COMPRESSION);
    add(zip, "assembly.3mf", "project");
    add(zip, "unselected.gcode.3mf", "toolpath");
    add(zip, "profiles/process.json", "{}");
    add(zip, "scripts/anything.py", "ignored");
    add(zip, "../outside.stl", "ignored");
    add(zip, "nested/../outside.obj", "ignored");
    add(zip, "nested//invalid.obj", "ignored");
    add(zip, "__MACOSX/._Part.STL", "ignored");
    add(zip, "placeholder.stl/", "");
    finish(zip);

    int status = -1;
    const char *list = orca_model_zip_members_json(archive.c_str(), &status);
    assert(list && status == 0);
    const auto entries = nlohmann::json::parse(list);
    assert(entries.size() == 3);
    assert(entries[0]["path"] == "nested/Part.STL");
    assert(entries[1]["path"] == "other/Part.STL");
    assert(entries[2]["path"] == "assembly.3mf");
    const auto extract = [&](const fs::path &source, int entry, const fs::path &destination) {
        return orca_model_zip_extract(source.c_str(), entries[entry]["id"], entries[entry]["size"],
                                      entries[entry]["crc"], destination.c_str());
    };
    assert(extract(archive, 0, output) == 0 && bytes(output) == stored);
    assert(extract(archive, 1, output) == -6 && bytes(output) == stored);
    fs::remove(output);
    assert(extract(archive, 1, output) == 0 && bytes(output) == compressed);
    fs::remove(output);
    std::ofstream(protected_file) << "original";
    fs::create_symlink(protected_file.filename(), blocked);
    assert(extract(archive, 0, blocked) == -6 && bytes(protected_file) == "original");
    assert(orca_model_zip_extract(archive.c_str(), 6, 7, 0, output.c_str()) == -3);
    assert(orca_model_zip_extract(archive.c_str(), 0, stored.size() + 1, entries[0]["crc"], output.c_str()) == -2);
    assert(!fs::exists(output));

    assert(mz_zip_writer_init_file(&zip, malformed.c_str(), 0));
    add(zip, "nested/Part.STL", stored);
    finish(zip);
    patch_byte(malformed, 30 + std::string("nested/Part.STL").size(), 'X');
    assert(extract(malformed, 0, output) == -2 && !fs::exists(output));
    patch_byte(malformed, 30, 'X');
    list = orca_model_zip_members_json(malformed.c_str(), &status);
    assert(list && nlohmann::json::parse(list).empty() && !fs::exists(output));
    fs::resize_file(malformed, 26);
    assert(!orca_model_zip_members_json(malformed.c_str(), &status) && status == -2);

    assert(mz_zip_writer_init_file(&zip, link_archive.c_str(), 0));
    add(zip, "link.stl", "protected.stl");
    finish(zip);
    const auto link_directory = bytes(link_archive).find("PK\x01\x02");
    assert(link_directory != std::string::npos);
    // Set the archived Unix file type to a symbolic link.
    patch_byte(link_archive, link_directory + 41, char(0xA0));
    list = orca_model_zip_members_json(link_archive.c_str(), &status);
    assert(list && nlohmann::json::parse(list).empty());

    assert(mz_zip_writer_init_file(&zip, preset.c_str(), 0));
    add(zip, "Supplied process.json", "{}");
    finish(zip);
    list = orca_model_zip_members_json(preset.c_str(), &status);
    assert(list && nlohmann::json::parse(list).empty());

    assert(mz_zip_writer_init_file(&zip, folder_limit.c_str(), 0));
    for (int i = 0; i < 16385; ++i)
        add(zip, "metadata.txt", "x");
    finish(zip);
    assert(!orca_model_zip_members_json(folder_limit.c_str(), &status) && status == -4);

    assert(mz_zip_writer_init_file(&zip, size_limit.c_str(), 0));
    add(zip, "Part.stl", stored, MZ_DEFAULT_COMPRESSION);
    finish(zip);
    const auto directory = bytes(size_limit).find("PK\x01\x02");
    assert(directory != std::string::npos);
    for (int byte = 0; byte < 4; ++byte)
        patch_byte(size_limit, directory + 24 + byte, char(byte == 3 ? 0x70 : 0));
    assert(!orca_model_zip_members_json(size_limit.c_str(), &status) && status == -4);

    std::cout << "PASS: model ZIP listing, distinct member IDs, streamed extraction, CRC, confined paths, metadata limits, and destination safety\n";
}
