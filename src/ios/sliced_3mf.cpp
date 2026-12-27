// Read toolpath-only projects without constructing a model or loading the entire ZIP into RAM.
#include "orca_slice_c_api.h"

#define MINIZ_NO_ZLIB_COMPATIBLE_NAMES
#include <miniz/miniz.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdint>
#include <cstdio>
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

struct Sliced3mfArchive {
    mz_zip_archive zip{};
    std::FILE *file = nullptr;
    bool limit_exceeded = false;

    ~Sliced3mfArchive()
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
            auto &reader = *static_cast<Sliced3mfArchive *>(opaque);
            if (reader.zip.m_total_files > sliced_3mf_max_entries ||
                (size && items > sliced_3mf_max_directory_bytes / size)) {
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

int sliced_3mf_check_plate(mz_zip_archive &zip, mz_uint index, mz_zip_archive_file_stat &entry)
{
    if (!mz_zip_reader_file_stat(&zip, index, &entry))
        return Sliced3mfInvalidArchive;

    // Reject explicitly non-regular ZIP members, including Unix symlinks.
    const auto file_type = (entry.m_external_attr >> 16) & 0170000;
    if (entry.m_is_directory || (file_type && file_type != 0100000) ||
        !entry.m_is_supported || !entry.m_uncomp_size || !entry.m_comp_size)
        return Sliced3mfInvalidArchive;
    if (entry.m_comp_size > sliced_3mf_max_gcode_bytes || entry.m_uncomp_size > sliced_3mf_max_gcode_bytes)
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
    if (name_size != std::char_traits<char>::length(entry.m_filename) ||
        header.size() + name_size + extra_size + entry.m_comp_size > zip.m_central_directory_file_ofs - offset)
        return Sliced3mfInvalidArchive;

    std::array<char, sliced_3mf_max_name_size> name;
    if (name_size > name.size() || mz_zip_read_archive_data(&zip, offset + header.size(), name.data(), name_size) != name_size ||
        std::string_view(name.data(), name_size) != entry.m_filename)
        return Sliced3mfInvalidArchive;
    return 0;
}

struct Sliced3mfOutput {
    std::filesystem::path path;
    std::FILE *file = nullptr;
    mz_uint64 expected_size;
    mz_uint64 bytes_written = 0;
    mz_ulong crc = MZ_CRC32_INIT;
    int write_error = 0;

    ~Sliced3mfOutput()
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
        auto &output = *static_cast<Sliced3mfOutput *>(context);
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

} // namespace

int orca_sliced_3mf_read(const char *archive_path, int *plate_ids, int capacity)
{
    if (!archive_path || !*archive_path || capacity < 0 || (capacity > 0 && !plate_ids))
        return Sliced3mfInvalidArgument;

    try {
        Sliced3mfArchive reader;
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
        Sliced3mfArchive reader;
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

        Sliced3mfOutput output{{}, nullptr, entry.m_uncomp_size};
        if (const int status = output.open(parent); status < 0)
            return status;
        if (!mz_zip_reader_extract_to_callback(&reader.zip, selected, Sliced3mfOutput::write, &output, 0))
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
    } catch (...) {
        return Sliced3mfDestinationError;
    }
}
