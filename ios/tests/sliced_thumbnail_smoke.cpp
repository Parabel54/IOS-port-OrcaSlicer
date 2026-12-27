#include "../../src/ios/SlicedPlateThumbnail.hpp"
#include <cassert>
#include <cstdio>
using namespace Slic3r;

static SlicedPlateThumbnail::Pixel pixel(const ThumbnailData &data, int x, int y)
{
    SlicedPlateThumbnail::Pixel rgba{};
    std::copy_n(data.pixels.data() + (y * SlicedPlateThumbnail::resolution + x) * 4, 4, rgba.begin());
    return rgba;
}

int main()
{
    const SlicedPlateThumbnail::Pixel green{30, 180, 100, 255};
    const SlicedPlateThumbnail::Pixel blue{40, 70, 200, 255};
    const SlicedPlateThumbnail::Pixel clear{0, 0, 0, 0};
    ThumbnailData color, pick, lit, unlit, empty_color, empty_pick;
    SlicedPlateThumbnail top(color, pick, true);
    const std::array<Vec3f, 3> low{Vec3f(4, 4, 0), Vec3f(50, 4, 0), Vec3f(4, 50, 0)};
    const std::array<Vec3f, 3> high{Vec3f(4, 4, 2), Vec3f(4, 50, 2), Vec3f(50, 4, 2)};
    top.triangle(high, green, 0xC03412);
    top.triangle(low, blue, 0xABCD);
    const SlicedPlateThumbnail::Pixel high_id{0x12, 0x34, 0xC0, 255};
    assert(pixel(color, 10, 10) == green && pixel(pick, 10, 10) == high_id);
    assert(pixel(color, 200, 200) == clear && pixel(pick, 200, 200) == clear);
    SlicedPlateThumbnail iso(lit, unlit, false);
    iso.triangle(low, blue, 1);
    assert(pixel(unlit, 10, 10) == blue && pixel(lit, 10, 10)[2] < blue[2]);
    top.discard_if_empty();
    assert(color.is_valid() && pick.is_valid());
    SlicedPlateThumbnail empty(empty_color, empty_pick, true);
    empty.triangle({Vec3f(-9, -9, 0), Vec3f(-6, -9, 0), Vec3f(-9, -6, 0)}, green, 2);
    empty.discard_if_empty();
    assert(!empty_color.is_valid() && !empty_pick.is_valid());
    std::puts("PASS: model triangle coverage, reverse winding, transparent background, nearest IDs and flat/shaded color");
}
