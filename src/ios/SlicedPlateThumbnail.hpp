#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <limits>
#include <vector>

#include "libslic3r/GCode/ThumbnailData.hpp"
#include "libslic3r/Point.hpp"

namespace Slic3r {

// A fixed-resolution, depth-tested orthographic preview of the model triangles.
// Color and object-picking images share the depth test and pixel coverage.
class SlicedPlateThumbnail
{
public:
    static constexpr int resolution = 256;
    using Pixel = std::array<unsigned char, 4>;

    SlicedPlateThumbnail(ThumbnailData &color, ThumbnailData &alternate, bool picking)
        : m_color(color), m_alternate(alternate), m_picking(picking),
          m_depth(resolution * resolution, -std::numeric_limits<float>::infinity())
    {
        for (auto *image : { &m_color, &m_alternate }) {
            image->set(resolution, resolution);
            std::fill(image->pixels.begin(), image->pixels.end(), 0);
        }
    }

    void triangle(const std::array<Vec3f, 3> &p, Pixel color, unsigned int instance_id)
    {
        if (!p[0].allFinite() || !p[1].allFinite() || !p[2].allFinite())
            return;
        const Vec3f normal = (p[1] - p[0]).cross(p[2] - p[0]);
        const float area = normal.z();
        if (!normal.allFinite() || std::abs(area) < 1e-6f)
            return;

        const auto pixel_index = [](float v) { return int(std::clamp(v, 0.f, float(resolution - 1))); };
        const int x0 = pixel_index(std::floor(std::min({p[0].x(), p[1].x(), p[2].x()})));
        const int y0 = pixel_index(std::floor(std::min({p[0].y(), p[1].y(), p[2].y()})));
        const int x1 = pixel_index(std::ceil(std::max({p[0].x(), p[1].x(), p[2].x()})));
        const int y1 = pixel_index(std::ceil(std::max({p[0].y(), p[1].y(), p[2].y()})));
        const auto edge = [](const Vec3f &a, const Vec3f &b, float x, float y) {
            return (b.x() - a.x()) * (y - a.y()) - (b.y() - a.y()) * (x - a.x());
        };

        Pixel alternate = color;
        if (m_picking) {
            alternate = { static_cast<unsigned char>(instance_id), static_cast<unsigned char>(instance_id >> 8),
                          static_cast<unsigned char>(instance_id >> 16), 255 };
        } else {
            // Soft directional shading in camera coordinates. Flat companion
            // retains the exact filament color.
            static const Vec3f light = Vec3f(-0.45f, 0.6f, 1.f).normalized();
            const float shade = 0.5f + 0.5f * std::abs(normal.normalized().dot(light));
            for (size_t c = 0; c < 3; ++c)
                color[c] = static_cast<unsigned char>(std::clamp(std::round(color[c] * shade), 0.f, 255.f));
        }

        const float inverse_area = 1.f / area;
        for (int y = y0; y <= y1; ++y) {
            for (int x = x0; x <= x1; ++x) {
                const float a = edge(p[1], p[2], x + 0.5f, y + 0.5f) * inverse_area;
                const float b = edge(p[2], p[0], x + 0.5f, y + 0.5f) * inverse_area;
                const float c = 1.f - a - b;
                if (a < 0.f || b < 0.f || c < 0.f)
                    continue;
                const float depth = a * p[0].z() + b * p[1].z() + c * p[2].z();
                const size_t pixel = size_t(y * resolution + x);
                if (depth <= m_depth[pixel])
                    continue;
                m_drawn = true;
                m_depth[pixel] = depth;
                std::copy(color.begin(), color.end(), m_color.pixels.data() + 4 * pixel);
                std::copy(alternate.begin(), alternate.end(), m_alternate.pixels.data() + 4 * pixel);
            }
        }
    }

    void discard_if_empty()
    {
        if (!m_drawn) {
            m_color.reset();
            m_alternate.reset();
        }
    }

private:
    ThumbnailData &m_color;
    ThumbnailData &m_alternate;
    bool m_picking;
    bool m_drawn = false;
    std::vector<float> m_depth;
};

} // namespace Slic3r
