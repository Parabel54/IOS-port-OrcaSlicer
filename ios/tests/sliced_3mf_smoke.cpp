#include "orca_slice_c_api.h"

#include <miniz.h>
#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <string>

namespace fs = std::filesystem;

static void add(mz_zip_archive &zip, const char *name, const std::string &data, mz_uint compression = 0)
{
    assert(mz_zip_writer_add_mem(&zip, name, data.data(), data.size(), compression));
}

static void add_desktop_plate(mz_zip_archive &archive, const char *name, const std::string &data)
{
    mz_zip_archive staged{};
    mz_zip_writer_staged_context context{};
    assert(mz_zip_writer_init_heap(&staged, 0, 1024 * 1024));
    assert(mz_zip_writer_add_staged_open(&staged, &context, name, mz_uint64{16} << 30, nullptr, nullptr, 0,
                                         MZ_DEFAULT_COMPRESSION, nullptr, 0, nullptr, 0));
    auto chunk = data.size() / 2;
    assert(mz_zip_writer_add_staged_data(&context, data.data(), chunk));
    assert(mz_zip_writer_add_staged_data(&context, data.data() + chunk, data.size() - chunk));
    assert(mz_zip_writer_add_staged_finish(&context));
    void *buffer = nullptr;
    size_t size = 0;
    assert(mz_zip_writer_finalize_heap_archive(&staged, &buffer, &size));
    assert(mz_zip_writer_end(&staged));
    mz_zip_zero_struct(&staged);
    assert(mz_zip_reader_init_mem(&staged, buffer, size, 0));
    assert(mz_zip_writer_add_from_zip_reader(&archive, &staged, 0));
    assert(mz_zip_reader_end(&staged));
    mz_free(buffer);
}

static void close(mz_zip_archive &zip)
{
    assert(mz_zip_writer_finalize_archive(&zip));
    assert(mz_zip_writer_end(&zip));
    mz_zip_zero_struct(&zip);
}

static std::string read_file(const fs::path &path)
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
    assert(fs::is_directory(root));
    const auto archive = root / "desktop.gcode.3mf";
    const auto output = root / "result.gcode";
    const auto corrupt = root / "corrupt.gcode.3mf";
    const auto duplicates = root / "duplicates.gcode.3mf";
    const auto ordinary = root / "ordinary.3mf";
    const auto too_many = root / "too-many.gcode.3mf";
    const auto size_claim = root / "size-claim.gcode.3mf";
    const auto link = root / "dangling.gcode";
    assert(orca_sliced_3mf_read(nullptr, nullptr, 0) == -1);
    assert(orca_sliced_3mf_read(archive.c_str(), nullptr, 1) == -1);
    assert(orca_sliced_3mf_extract(archive.c_str(), 0, output.c_str()) == -1);
    assert(orca_sliced_3mf_read(archive.c_str(), nullptr, 0) == -2);
    assert(orca_sliced_3mf_read(root.c_str(), nullptr, 0) == -2);

    std::string staged_bytes;
    for (int i = 0; i < 12000; ++i)
        staged_bytes += "G1 X2.5 Y3.2 E1.1\r\n";
    staged_bytes.append("\0\x1a", 2);
    mz_zip_archive zip{};
    assert(mz_zip_writer_init_file_v2(&zip, archive.c_str(), 0, MZ_ZIP_FLAG_WRITE_ZIP64));
    add_desktop_plate(zip, "Metadata/plate_27.gcode", staged_bytes);
    add(zip, "Metadata/plate_2.gcode", "G0 X2\n", MZ_DEFAULT_COMPRESSION);
    add(zip, "Metadata/plate_2147483647.gcode", "G0 X3\n");
    add(zip, "Metadata/plate_2147483648.gcode", "ignore");
    add(zip, "Metadata/plate_02.gcode", "ignore");
    add(zip, "Metadata/plate_0.gcode", "ignore");
    add(zip, "Metadata/plate_-5.gcode", "ignore");
    add(zip, "Metadata/plate_31.gcode.md5", "ignore");
    add(zip, "Metadata/plate_32.gcode/", "");
    add(zip, "Metadata/../plate_33.gcode", "ignore");
    add(zip, "Metadata/other/plate_34.gcode", "ignore");
    add(zip, "metadata/plate_35.gcode", "ignore");
    add(zip, "plate_36.gcode", "ignore");
    close(zip);
    int ids[]{-1, -1, -1};
    assert(orca_sliced_3mf_read(archive.c_str(), nullptr, 0) == 3);
    assert(orca_sliced_3mf_read(archive.c_str(), ids, 1) == 3);
    assert(ids[0] == 2 && ids[1] == -1);
    assert(orca_sliced_3mf_read(archive.c_str(), ids, 3) == 3);
    assert(ids[0] == 2 && ids[1] == 27 && ids[2] == 2147483647);
    assert(orca_sliced_3mf_extract(archive.c_str(), 31, output.c_str()) == -3);
    assert(!fs::exists(output));
    assert(orca_sliced_3mf_extract(archive.c_str(), 27, output.c_str()) == 0);
    assert(read_file(output) == staged_bytes);
    assert(orca_sliced_3mf_extract(archive.c_str(), 2, output.c_str()) == -6);
    assert(read_file(output) == staged_bytes);
    assert(orca_sliced_3mf_extract(archive.c_str(), 2, archive.c_str()) == -6);
    fs::remove(output);

    fs::create_symlink(output.filename(), link);
    assert(orca_sliced_3mf_extract(archive.c_str(), 2, link.c_str()) == -6);
    assert(fs::is_symlink(link));
    assert(!fs::exists(output));

    assert(mz_zip_writer_init_file(&zip, duplicates.c_str(), 0));
    add(zip, "Metadata/plate_27.gcode", "G0 X1\n");
    add(zip, "Metadata/plate_27.gcode", "G0 X2\n");
    add(zip, "Metadata/plate_2.gcode", "G0 X3\n");
    close(zip);
    assert(orca_sliced_3mf_read(duplicates.c_str(), ids, 3) == 2);
    assert(ids[0] == 2 && ids[1] == 27);
    assert(orca_sliced_3mf_extract(duplicates.c_str(), 27, output.c_str()) == -2);
    assert(!fs::exists(output));

    assert(mz_zip_writer_init_file(&zip, corrupt.c_str(), 0));
    add(zip, "Metadata/plate_1.gcode", "G0 X1\n");
    close(zip);
    // Corrupt stored payload without changing the CRC or headers.
    patch_byte(corrupt, 30 + std::string("Metadata/plate_1.gcode").size(), 'Z');
    assert(orca_sliced_3mf_read(corrupt.c_str(), ids, 3) == 1);
    assert(orca_sliced_3mf_extract(corrupt.c_str(), 1, output.c_str()) == -2);
    assert(!fs::exists(output));
    // Corrupt the local filename without changing the central directory name.
    patch_byte(corrupt, 30, 'X');
    assert(orca_sliced_3mf_read(corrupt.c_str(), ids, 3) == -2);
    assert(orca_sliced_3mf_extract(corrupt.c_str(), 1, output.c_str()) == -2);
    assert(!fs::exists(output));
    fs::resize_file(corrupt, 31);
    assert(orca_sliced_3mf_read(corrupt.c_str(), ids, 3) == -2);

    assert(mz_zip_writer_init_file(&zip, ordinary.c_str(), 0));
    add(zip, "3D/3dmodel.model", "<model/>");
    close(zip);
    assert(orca_sliced_3mf_read(ordinary.c_str(), ids, 3) == 0);
    assert(orca_sliced_3mf_extract(ordinary.c_str(), 1, output.c_str()) == -3);

    assert(mz_zip_writer_init_file(&zip, too_many.c_str(), 0));
    for (int i = 0; i < 16385; ++i)
        add(zip, "Metadata/comment.txt", "x");
    close(zip);
    assert(orca_sliced_3mf_read(too_many.c_str(), ids, 3) == -4);
    assert(orca_sliced_3mf_extract(too_many.c_str(), 1, output.c_str()) == -4);

    assert(mz_zip_writer_init_file(&zip, size_claim.c_str(), 0));
    add(zip, "Metadata/plate_1.gcode", std::string(4096, 'G'), MZ_DEFAULT_COMPRESSION);
    close(zip);
    const auto directory = read_file(size_claim).find("PK\x01\x02");
    assert(directory != std::string::npos);
    // Inflate the claimed (uncompressed) size in central directory metadata.
    patch_byte(size_claim, directory + 24, 1);
    patch_byte(size_claim, directory + 25, 0);
    patch_byte(size_claim, directory + 26, 0);
    patch_byte(size_claim, directory + 27, 0x40);
    assert(orca_sliced_3mf_read(size_claim.c_str(), ids, 3) == -4);
    assert(orca_sliced_3mf_extract(size_claim.c_str(), 1, output.c_str()) == -4);
    patch_byte(size_claim, directory + 24, 0);
    assert(orca_sliced_3mf_read(size_claim.c_str(), ids, 3) == 1);
    if (fs::space(root).available < (mz_uint64{1} << 30))
        assert(orca_sliced_3mf_extract(size_claim.c_str(), 1, output.c_str()) == -5);
    assert(!fs::exists(output));

    for (const auto &entry : fs::directory_iterator(root))
        assert(entry.path().filename().string().find(".orca-plate-") != 0);
    std::cout << "Sliced 3MF ABI smoke test passed\n";
}
