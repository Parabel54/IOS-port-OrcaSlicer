#include "ModelExport.hpp"

#include <algorithm>
#include <iterator>
#include <tuple>
#include <vector>

#include <boost/algorithm/string.hpp>

#include "libslic3r/CSGMesh/CSGMesh.hpp"
#include "libslic3r/CSGMesh/ModelToCSGMesh.hpp"
#include "libslic3r/CSGMesh/PerformCSGMeshBooleans.hpp"
#include "libslic3r/MeshBoolean.hpp"
#include "libslic3r/Model.hpp"
#include "libslic3r/Point.hpp"
#include "libslic3r/TriangleMesh.hpp"
#include "libslic3r/Utils.hpp"

namespace Slic3r {

TriangleMesh mesh_for_fff_export(const ModelObject &object, int instance, bool &positive_only)
{
    std::vector<csg::CSGPart> parts;
    parts.reserve(2 * object.volumes.size());
    csg::model_to_csgmesh(object, Transform3d::Identity(), std::back_inserter(parts),
                         csg::mpartsPositive | csg::mpartsNegative | csg::mpartsDoSplits);

    TriangleMesh mesh;
    auto part_range = range(parts);
    if (csg::is_all_positive(part_range)) {
        mesh = TriangleMesh{csg::csgmesh_merge_positive_parts(part_range)};
    } else if (std::get<2>(csg::check_csgmesh_booleans(part_range)) == part_range.end()) {
        try {
            auto cgal_mesh = csg::perform_csgmesh_booleans(part_range);
            if (cgal_mesh)
                mesh = MeshBoolean::cgal::cgal_to_triangle_mesh(*cgal_mesh);
        } catch (...) {}
    }

    positive_only = mesh.empty();
    if (positive_only)
        for (const ModelVolume *volume : object.volumes)
            if (volume->is_model_part()) {
                TriangleMesh part(volume->mesh());
                part.transform(volume->get_matrix(), true);
                mesh.merge(part);
            }

    if (instance == -1) {
        TriangleMesh instances;
        for (const ModelInstance *copy : object.instances) {
            TriangleMesh transformed(mesh);
            transformed.transform(copy->get_matrix(), true);
            instances.merge(transformed);
        }
        return instances;
    }
    if (0 <= instance && instance < int(object.instances.size()))
        mesh.transform(object.instances[instance]->get_matrix(), true);
    return mesh;
}

std::string model_export_basename(const std::string &name)
{
    static constexpr const char *extensions[] = {
        ".gcode.3mf", ".zip.amf",
        ".stl", ".3mf", ".obj", ".step", ".stp", ".amf", ".xml", ".drc", ".ply", ".svg", ".oltp",
        ".gltf", ".glb", ".fbx", ".usd", ".usda", ".usdc", ".usdz", ".abc"
    };

    std::string basename = sanitize_file_basename(name);
    std::replace_if(basename.begin(), basename.end(), [](unsigned char c) { return c < 0x20 || c == 0x7f; }, '_');
    for (;;) {
        boost::trim_if(basename, boost::is_any_of(". "));
        auto ext = std::find_if(std::begin(extensions), std::end(extensions),
                                [&basename](const char *suffix) { return boost::iends_with(basename, suffix); });
        if (ext == std::end(extensions))
            break;
        basename.resize(basename.size() - std::char_traits<char>::length(*ext));
    }

    // Leave room for the format suffix and a counter without splitting a UTF-8 character.
    if (basename.size() > 200) {
        size_t length = 200;
        while ((static_cast<unsigned char>(basename[length]) & 0xc0) == 0x80)
            --length;
        basename.resize(length);
    }
    return basename.empty() ? "object" : basename;
}

} // namespace Slic3r
