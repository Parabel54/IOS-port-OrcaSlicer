// Read sliced projects and model ZIP archives using bounded, streaming ZIP I/O.
#include "orca_slice_c_api.h"

#define MINIZ_NO_ZLIB_COMPATIBLE_NAMES
#include <miniz/miniz.h>
#include <nlohmann/json.hpp>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <limits>
#include <memory>
#include <random>
#include <set>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>

namespace {

enum Sliced3mfStatus {
    Sliced3mfInvalidArgument = -1,
    Sliced3mfInvalidArchive = -2,
    Sliced3mfMissingPlate = -3,
    Sliced3mfLimitExceeded = -4,
    Sliced3mfNoSpace = -5,
    Sliced3mfDestinationExists = -6,
    Sliced3mfDestinationError = -7,
};

constexpr mz_uint sliced_3mf_max_entries = 16384;
constexpr size_t sliced_3mf_max_directory_bytes = 16 * 1024 * 1024;
constexpr mz_uint64 sliced_3mf_max_gcode_bytes = mz_uint64{1} << 30;
constexpr std::string_view sliced_3mf_prefix = "Metadata/plate_";
constexpr std::string_view sliced_3mf_suffix = ".gcode";
constexpr size_t sliced_3mf_max_name_size =
    sliced_3mf_prefix.size() + sliced_3mf_suffix.size() + std::numeric_limits<int>::digits10 + 1;

std::FILE *open_sliced_3mf_file(const std::filesystem::path &path, bool exclusive_write)
{
#ifdef _WIN32
    return ::_wfopen(path.c_str(), exclusive_write ? L"wbx" : L"rb");
#else
    return std::fopen(path.c_str(), exclusive_write ? "wbx" : "rb");
#endif
}

struct MobileZipReader {
    mz_zip_archive zip{};
    std::FILE *file = nullptr;
    bool limit_exceeded = false;
    mz_uint max_entries = sliced_3mf_max_entries;
    size_t max_directory_bytes = sliced_3mf_max_directory_bytes;

    ~MobileZipReader()
    {
        if (zip.m_pState)
            mz_zip_reader_end(&zip);
        if (file)
            std::fclose(file);
    }

    int open(const char *path)
    {
        const auto source = std::filesystem::u8path(path);
        if (!std::filesystem::is_regular_file(source))
            return Sliced3mfInvalidArchive;
        file = open_sliced_3mf_file(source, false);
        if (!file)
            return Sliced3mfInvalidArchive;

        // miniz reads the directory into memory during initialization.
        // Reject oversized allocations and too many entries before that read.
        zip.m_pAlloc_opaque = this;
        zip.m_pRealloc = [](void *opaque, void *address, size_t items, size_t size) -> void * {
            auto &reader = *static_cast<MobileZipReader *>(opaque);
            if (reader.zip.m_total_files > reader.max_entries ||
                (size && items > reader.max_directory_bytes / size)) {
                reader.limit_exceeded = true;
                return nullptr;
            }
            return miniz_def_realloc_func(nullptr, address, items, size);
        };
        if (!mz_zip_reader_init_cfile(&zip, file, 0, MZ_ZIP_FLAG_DO_NOT_SORT_CENTRAL_DIRECTORY))
            return limit_exceeded ? Sliced3mfLimitExceeded : Sliced3mfInvalidArchive;
        return 0;
    }
};

int sliced_3mf_plate_id(mz_zip_archive &zip, mz_uint index)
{
    constexpr size_t fixed_size = sliced_3mf_prefix.size() + sliced_3mf_suffix.size();
    std::array<char, sliced_3mf_max_name_size + 1> buffer;
    const mz_uint length = mz_zip_reader_get_filename(&zip, index, nullptr, 0);
    if (length < fixed_size + 2 || length > buffer.size() ||
        mz_zip_reader_get_filename(&zip, index, buffer.data(), length) != length)
        return 0;

    const std::string_view name(buffer.data(), length - 1);
    if (name.substr(0, sliced_3mf_prefix.size()) != sliced_3mf_prefix ||
        name.substr(name.size() - sliced_3mf_suffix.size()) != sliced_3mf_suffix)
        return 0;
    const auto digits = name.substr(sliced_3mf_prefix.size(), name.size() - fixed_size);
    if (digits.front() == '0')
        return 0;
    int id = 0;
    for (const char digit : digits) {
        if (digit < '0' || digit > '9' || id > (std::numeric_limits<int>::max() - (digit - '0')) / 10)
            return 0;
        id = id * 10 + (digit - '0');
    }
    return id;
}

int check_zip_member(mz_zip_archive &zip, const mz_zip_archive_file_stat &entry,
                     std::string_view filename, mz_uint64 max_bytes, bool prefix_only = false)
{
    // Reject explicitly non-regular ZIP members, including Unix symlinks.
    const auto file_type = (entry.m_external_attr >> 16) & 0170000;
    if (entry.m_is_directory || (file_type && file_type != 0100000) ||
        !entry.m_is_supported || !entry.m_uncomp_size || !entry.m_comp_size)
        return Sliced3mfInvalidArchive;
    if (entry.m_comp_size > max_bytes || (!prefix_only && entry.m_uncomp_size > max_bytes))
        return Sliced3mfLimitExceeded;
    // Validate the member path and data bounds without imposing a descriptor
    // width. ZIP64 archives can still contain entries with 32-bit descriptors.
    alignas(mz_uint32) std::array<unsigned char, 30> header;
    const auto offset = entry.m_local_header_ofs;
    if (offset >= zip.m_central_directory_file_ofs || zip.m_central_directory_file_ofs - offset < header.size() ||
        mz_zip_read_archive_data(&zip, offset, header.data(), header.size()) != header.size() ||
        MZ_READ_LE32(header.data()) != 0x04034b50 || MZ_READ_LE16(header.data() + 8) != entry.m_method ||
        MZ_READ_LE16(header.data() + 6) != entry.m_bit_flag)
        return Sliced3mfInvalidArchive;
    const size_t name_size = MZ_READ_LE16(header.data() + 26);
    const size_t extra_size = MZ_READ_LE16(header.data() + 28);
    if (name_size != filename.size() ||
        header.size() + name_size + extra_size + entry.m_comp_size > zip.m_central_directory_file_ofs - offset)
        return Sliced3mfInvalidArchive;

    std::string name(name_size, '\0');
    if (mz_zip_read_archive_data(&zip, offset + header.size(), name.data(), name_size) != name_size || name != filename)
        return Sliced3mfInvalidArchive;
    return 0;
}

int sliced_3mf_check_plate(mz_zip_archive &zip, mz_uint index, mz_zip_archive_file_stat &entry)
{
    if (!mz_zip_reader_file_stat(&zip, index, &entry))
        return Sliced3mfInvalidArchive;
    return check_zip_member(zip, entry, entry.m_filename, sliced_3mf_max_gcode_bytes);
}

struct MobileZipOutput {
    std::filesystem::path path;
    std::FILE *file = nullptr;
    mz_uint64 expected_size;
    mz_uint64 bytes_written = 0;
    mz_ulong crc = MZ_CRC32_INIT;
    int write_error = 0;

    ~MobileZipOutput()
    {
        if (file)
            std::fclose(file);
        if (!path.empty()) {
            std::error_code ignored;
            std::filesystem::remove(path, ignored);
        }
    }

    int open(const std::filesystem::path &parent)
    {
        std::random_device random;
        for (int attempt = 0; attempt < 4; ++attempt) {
            auto temp = parent / (".orca-plate-" + std::to_string(random()) + "-" + std::to_string(random()));
            file = open_sliced_3mf_file(temp, true);
            if (file) {
                path = std::move(temp);
                return 0;
            }
            if (errno != EEXIST)
                return errno == ENOSPC ? Sliced3mfNoSpace : Sliced3mfDestinationError;
        }
        return Sliced3mfDestinationError;
    }

    static size_t write(void *context, mz_uint64 offset, const void *data, size_t size)
    {
        auto &output = *static_cast<MobileZipOutput *>(context);
        if (offset != output.bytes_written || size > output.expected_size - output.bytes_written)
            return 0;
        if (std::fwrite(data, 1, size, output.file) != size) {
            output.write_error = errno == ENOSPC ? Sliced3mfNoSpace : Sliced3mfDestinationError;
            return 0;
        }
        output.bytes_written += size;
        output.crc = mz_crc32(output.crc, static_cast<const unsigned char *>(data), size);
        return size;
    }
};

int extract_zip_member(MobileZipReader &reader, mz_uint selected, const mz_zip_archive_file_stat &entry,
                       const char *output_path)
{
    const auto destination = std::filesystem::absolute(std::filesystem::u8path(output_path));
    if (destination.filename().empty())
        return Sliced3mfInvalidArgument;
    std::error_code error;
    if (std::filesystem::exists(std::filesystem::symlink_status(destination, error)))
        return Sliced3mfDestinationExists;
    if (error && error != std::errc::no_such_file_or_directory)
        return Sliced3mfDestinationError;

    const auto parent = destination.parent_path();
    const auto space = std::filesystem::space(parent, error);
    if (error || space.available == std::uintmax_t(-1))
        return Sliced3mfDestinationError;
    if (space.available < entry.m_uncomp_size)
        return Sliced3mfNoSpace;

    MobileZipOutput output{{}, nullptr, entry.m_uncomp_size};
    if (const int status = output.open(parent); status < 0)
        return status;
    if (!mz_zip_reader_extract_to_callback(&reader.zip, selected, MobileZipOutput::write, &output, 0))
        return output.write_error ? output.write_error : Sliced3mfInvalidArchive;
    if (output.bytes_written != entry.m_uncomp_size || output.crc != entry.m_crc32)
        return Sliced3mfInvalidArchive;
    if (std::fclose(std::exchange(output.file, nullptr)) != 0)
        return errno == ENOSPC ? Sliced3mfNoSpace : Sliced3mfDestinationError;

    // Linking publishes the completed file atomically and fails if the destination exists.
    std::filesystem::create_hard_link(output.path, destination, error);
    if (error == std::errc::file_exists)
        return Sliced3mfDestinationExists;
    if (error == std::errc::no_space_on_device)
        return Sliced3mfNoSpace;
    return error ? Sliced3mfDestinationError : 0;
}

constexpr mz_uint64 model_zip_max_archive_bytes = mz_uint64{2} << 30;
constexpr mz_uint64 model_zip_max_model_bytes = mz_uint64{1} << 30;
constexpr size_t model_zip_max_name_bytes = 1024;

int open_model_zip(MobileZipReader &reader, const char *path)
{
    const auto source = std::filesystem::u8path(path);
    std::error_code error;
    const auto size = std::filesystem::file_size(source, error);
    if (error)
        return Sliced3mfInvalidArchive;
    if (size > model_zip_max_archive_bytes)
        return Sliced3mfLimitExceeded;
    return reader.open(path);
}

std::string model_zip_member_name(mz_zip_archive &zip, mz_uint index)
{
    const auto size = mz_zip_reader_get_filename(&zip, index, nullptr, 0);
    if (size < 2 || size > model_zip_max_name_bytes + 1)
        return {};
    std::string name(size, '\0');
    if (mz_zip_reader_get_filename(&zip, index, name.data(), size) != size)
        return {};
    name.pop_back();
    return name;
}

std::string safe_model_zip_path(std::string name)
{
    std::replace(name.begin(), name.end(), '\\', '/');
    if (std::any_of(name.begin(), name.end(), [](unsigned char c) { return c < 32 || c == 127 || c == ':'; }))
        return {};
    size_t start = 0;
    for (;;) {
        const auto end = name.find('/', start);
        const std::string_view component = std::string_view(name).substr(start,
            end == std::string::npos ? end : end - start);
        if (component.empty() || component == "." || component == ".." ||
            component == "__MACOSX" || component.substr(0, 2) == "._")
            return {};
        if (end == std::string::npos)
            break;
        start = end + 1;
    }

    std::string_view leaf = std::string_view(name).substr(start);
    const auto dot = leaf.rfind('.');
    if (dot == std::string_view::npos || dot == 0)
        return {};
    std::string lowercase(leaf);
    for (char &c : lowercase)
        if (c >= 'A' && c <= 'Z')
            c = char(c - 'A' + 'a');
    constexpr std::string_view sliced = ".gcode.3mf";
    if (lowercase.size() >= sliced.size() &&
        lowercase.compare(lowercase.size() - sliced.size(), sliced.size(), sliced) == 0)
        return {};

    // Keep in sync with DocumentImportStore.modelExtensions.
    constexpr std::array<std::string_view, 17> extensions = {
        "stl", "obj", "3mf", "amf", "step", "stp", "svg", "drc", "glb",
        "gltf", "fbx", "usd", "usda", "usdc", "usdz", "abc", "ply"
    };
    const auto ext = std::string_view(lowercase).substr(dot + 1);
    if (ext.empty() || std::find(extensions.begin(), extensions.end(), ext) == extensions.end())
        return {};
    return name;
}

} // namespace

struct orca_recent_3mf {
    MobileZipReader archive;
};

orca_recent_3mf_t *orca_recent_3mf_open(const char *path, orca_recent_3mf_info_t *info)
{
    if (!info) return nullptr;
    *info = {};
    if (!path || !*path) return nullptr;
    try {
        auto reader = std::make_unique<orca_recent_3mf>();
        reader->archive.max_entries = 8192;
        reader->archive.max_directory_bytes = 2 * 1024 * 1024;
        if (reader->archive.open(path) != 0) return nullptr;
        auto &zip = reader->archive.zip;
        std::set<int> plates;
        for (mz_uint index = 0; index < mz_zip_reader_get_num_files(&zip); ++index) {
            const int plate = sliced_3mf_plate_id(zip, index);
            mz_zip_archive_file_stat entry{};
            if (plate > 0 && sliced_3mf_check_plate(zip, index, entry) == 0)
                plates.insert(plate);
        }
        info->sliced_plate_count = static_cast<int>(plates.size());
        info->first_sliced_plate = plates.empty() ? 0 : *plates.begin();
        info->has_project_settings =
            mz_zip_reader_locate_file(&zip, "Metadata/project_settings.config", nullptr, 0) >= 0 ||
            mz_zip_reader_locate_file(&zip, "Metadata/Slic3r_PE.config", nullptr, 0) >= 0;
        return reader.release();
    } catch (...) {
        return nullptr;
    }
}

void orca_recent_3mf_close(orca_recent_3mf_t *reader)
{
    delete reader;
}

unsigned char *orca_recent_3mf_read(orca_recent_3mf_t *reader, orca_recent_3mf_part_t part,
                                   const char *image_path, size_t *size)
{
    if (!size) return nullptr;
    *size = 0;
    if (!reader) return nullptr;
    constexpr size_t xml_bytes = 64 * 1024;
    constexpr size_t image_bytes = 1024 * 1024;
    const char *path;
    size_t limit;
    switch (part) {
    case ORCA_RECENT_3MF_RELATIONSHIPS: path = "_rels/.rels"; limit = xml_bytes; break;
    case ORCA_RECENT_3MF_MODEL_PREFIX: path = "3D/3dmodel.model"; limit = 8 * 1024 * 1024; break;
    case ORCA_RECENT_3MF_IMAGE: path = image_path; limit = image_bytes; break;
    default: return nullptr;
    }
    if (!path || !*path || std::strlen(path) >= MZ_ZIP_MAX_ARCHIVE_FILENAME_SIZE)
        return nullptr;
    if (part == ORCA_RECENT_3MF_IMAGE) {
        const std::string_view member(path);
        if (member.front() == '/' || member.find_first_of("\\:#?") != std::string_view::npos)
            return nullptr;
        for (size_t start = 0; start <= member.size();) {
            const size_t end = member.find('/', start);
            const auto component = member.substr(start, end == std::string_view::npos ? end : end - start);
            if (component.empty() || component == "." || component == "..")
                return nullptr;
            if (end == std::string_view::npos) break;
            start = end + 1;
        }
    }

    try {
        auto &zip = reader->archive.zip;
        const int index = mz_zip_reader_locate_file(&zip, path, nullptr, 0);
        const bool prefix = part == ORCA_RECENT_3MF_MODEL_PREFIX;
        mz_zip_archive_file_stat entry{};
        if (index < 0 || !mz_zip_reader_file_stat(&zip, index, &entry) ||
            check_zip_member(zip, entry, entry.m_filename, limit, prefix) != 0)
            return nullptr;

        const size_t count = static_cast<size_t>(prefix ? std::min<mz_uint64>(xml_bytes, entry.m_uncomp_size) : entry.m_uncomp_size);
        std::unique_ptr<unsigned char, decltype(&std::free)> bytes(static_cast<unsigned char *>(std::malloc(count)), &std::free);
        if (!bytes) return nullptr;

        if (prefix && entry.m_uncomp_size > count) {
            struct Prefix {
                unsigned char *buffer;
                size_t capacity;
                size_t written = 0;
            } output{bytes.get(), count};
            mz_zip_reader_extract_to_callback(&zip, index, [](void *opaque, mz_uint64 offset, const void *data, size_t length) {
                auto &out = *static_cast<Prefix *>(opaque);
                if (offset != out.written) return size_t{0};
                const size_t copy = std::min(length, out.capacity - out.written);
                std::memcpy(out.buffer + out.written, data, copy);
                out.written += copy;
                return out.written == out.capacity ? size_t{0} : copy;
            }, &output, 0);
            // Reaching the prefix limit intentionally stops decompression.
            if (output.written != count) return nullptr;
        } else if (!mz_zip_reader_extract_to_mem(&zip, index, bytes.get(), count, 0)) {
            return nullptr;
        }
        *size = count;
        return bytes.release();
    } catch (...) {
        return nullptr;
    }
}

int orca_sliced_3mf_read(const char *archive_path, int *plate_ids, int capacity)
{
    if (!archive_path || !*archive_path || capacity < 0 || (capacity > 0 && !plate_ids))
        return Sliced3mfInvalidArgument;

    try {
        MobileZipReader reader;
        if (const int status = reader.open(archive_path); status < 0)
            return status;
        std::set<int> ids;
        const auto count = mz_zip_reader_get_num_files(&reader.zip);
        for (mz_uint index = 0; index < count; ++index) {
            const int id = sliced_3mf_plate_id(reader.zip, index);
            if (!id)
                continue;
            mz_zip_archive_file_stat entry{};
            if (const int status = sliced_3mf_check_plate(reader.zip, index, entry); status < 0)
                return status;
            ids.insert(id);
        }
        if (capacity > 0)
            std::copy_n(ids.begin(), std::min(capacity, static_cast<int>(ids.size())), plate_ids);
        return static_cast<int>(ids.size());
    } catch (...) {
        return Sliced3mfInvalidArchive;
    }
}

int orca_sliced_3mf_extract(const char *archive_path, int plate_id, const char *output_path)
{
    if (!archive_path || !*archive_path || plate_id <= 0 || !output_path || !*output_path)
        return Sliced3mfInvalidArgument;

    try {
        MobileZipReader reader;
        if (const int status = reader.open(archive_path); status < 0)
            return status;
        const auto count = mz_zip_reader_get_num_files(&reader.zip);
        mz_uint selected = count;
        for (mz_uint index = 0; index < count; ++index) {
            if (sliced_3mf_plate_id(reader.zip, index) == plate_id) {
                if (selected != count)
                    return Sliced3mfInvalidArchive;
                selected = index;
            }
        }
        if (selected == count)
            return Sliced3mfMissingPlate;

        mz_zip_archive_file_stat entry{};
        if (const int status = sliced_3mf_check_plate(reader.zip, selected, entry); status < 0)
            return status;

        return extract_zip_member(reader, selected, entry, output_path);
    } catch (...) {
        return Sliced3mfDestinationError;
    }
}


const char *orca_model_zip_members_json(const char *archive_path, int *status)
{
    static thread_local std::string result;
    if (!status)
        return nullptr;
    *status = Sliced3mfInvalidArgument;
    if (!archive_path || !*archive_path)
        return nullptr;

    try {
        MobileZipReader reader;
        *status = open_model_zip(reader, archive_path);
        if (*status < 0)
            return nullptr;
        nlohmann::json members = nlohmann::json::array();
        bool oversized = false;
        const mz_uint count = mz_zip_reader_get_num_files(&reader.zip);
        for (mz_uint index = 0; index < count; ++index) {
            const std::string filename = model_zip_member_name(reader.zip, index);
            const std::string path = safe_model_zip_path(filename);
            if (path.empty())
                continue;
            mz_zip_archive_file_stat entry{};
            if (!mz_zip_reader_file_stat(&reader.zip, index, &entry)) {
                *status = Sliced3mfInvalidArchive;
                return nullptr;
            }
            const int checked = check_zip_member(reader.zip, entry, filename, model_zip_max_model_bytes);
            if (checked < 0) {
                oversized |= checked == Sliced3mfLimitExceeded;
                continue;
            }
            members.push_back({{"id", index}, {"path", path}, {"size", entry.m_uncomp_size}, {"crc", entry.m_crc32}});
        }
        if (oversized && members.empty()) {
            *status = Sliced3mfLimitExceeded;
            return nullptr;
        }
        result = members.dump(-1, ' ', false, nlohmann::json::error_handler_t::replace);
        return result.c_str();
    } catch (...) {
        *status = Sliced3mfInvalidArchive;
        return nullptr;
    }
}

int orca_model_zip_extract(const char *archive_path, int member, uint64_t size, uint32_t crc, const char *output_path)
{
    if (!archive_path || !*archive_path || member < 0 || !output_path || !*output_path)
        return Sliced3mfInvalidArgument;
    try {
        MobileZipReader reader;
        if (const int status = open_model_zip(reader, archive_path); status < 0)
            return status;
        const auto index = static_cast<mz_uint>(member);
        if (index >= mz_zip_reader_get_num_files(&reader.zip))
            return Sliced3mfMissingPlate;
        const std::string filename = model_zip_member_name(reader.zip, index);
        if (safe_model_zip_path(filename).empty())
            return Sliced3mfMissingPlate;
        mz_zip_archive_file_stat entry{};
        if (!mz_zip_reader_file_stat(&reader.zip, index, &entry))
            return Sliced3mfInvalidArchive;
        if (entry.m_uncomp_size != size || entry.m_crc32 != crc)
            return Sliced3mfInvalidArchive;
        if (const int status = check_zip_member(reader.zip, entry, filename, model_zip_max_model_bytes); status < 0)
            return status;
        return extract_zip_member(reader, index, entry, output_path);
    } catch (...) {
        return Sliced3mfDestinationError;
    }
}
