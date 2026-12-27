#pragma once

#include <string>

namespace Slic3r {

class ModelObject;
class TriangleMesh;

// Bake the volume and instance transforms for an FFF mesh export. Instance -1
// includes all copies. If subtraction fails, return the positive geometry.
TriangleMesh mesh_for_fff_export(const ModelObject &object, int instance, bool &positive_only);

std::string model_export_basename(const std::string &name);

} // namespace Slic3r
