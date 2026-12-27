# iOS workspace, materials and preview

The iOS host uses SwiftUI/UIKit and a C ABI over the shared OrcaSlicer engine.
Desktop wxWidgets code supplies the reference layout and setting ownership;
portable core algorithms perform model operations and slicing. The host does
not load desktop executables or claim compatibility with wx/Python plugins.

## Workspace and settings

Prepare, Preview and Device navigation sits outside the viewport's controls.
Compact layouts use dismissible sheets and a short tool strip; wider layouts can
show an inspector beside the viewport. Common setting labels, values and units
share a row when they fit, with stacked layouts for narrow widths, long values
and accessibility text. Native setting explanations load lazily in help sheets.
Independent row buttons prevent Apply, reset and help from sharing a List action.

The setting catalog uses native preset ownership and visibility metadata.
Generated page/group ordering follows desktop `Tab.cpp`, with drift tests for
the generated catalog. Printer, Filament and Process share typed boolean, enum
and serialized-value editors. Vector/nullable values retain their native shape.

Global and object option reads grow their UTF-8 buffer only when the native ABI
reports insufficient capacity. Long machine G-code and serialized values remain
editable instead of appearing absent at a fixed buffer size. Missing keys and
other native failures return without retry. These reads retain the same session
ownership and idle-cache rules as other option queries.

Objects settings use the union of `PrintObjectConfig` and `PrintRegionConfig`.
The toolbar and settings tab open the same browser. Inherited and overridden
values remain distinct, with per-key reset. The bridge rejects global/printer
keys as object overrides and stages strict deserialization before committing.
Object edits do not save into a global preset; native 3MF preserves them.
The Objects tab targets a whole object, one solid part, or a height range.
Parts use desktop PrintRegionConfig keys. Height ranges add layer height.
A missing child value resolves through the object and global settings.
Ranges can touch but cannot overlap. Their native settings follow their
bounds when moved in Z. New ranges copy the current layer height and use
the object's filament. Resetting a range thickness restores a concrete
parent height because the slicer consumes an explicit value. Variable
layer profiles take precedence until reset. These editors use the
background snapshot dispatcher for a single undoable edit per action.

## Model tools and ownership

The host exposes core primitives/handy models, selection, translation, axis
rotation/scaling, mirror, fit/drop, arrange/orient, point measurement, painting
and mesh repair/simplify/cut/boolean/split operations. Split to objects/parts uses
the shared model routines and retains native transforms, overrides and painting.
Lay on Face maps the tapped world point into the touched instance, uses native
hull-plane picking and invokes the shared lay-on-face algorithm. The model library extrudes text with the bundled Nanum Gothic font. Files can open
or append STEP assemblies, SVG solids, Draco, glTF, FBX and Apple Model I/O
formats. The importer stages a single file. External sidecars, texture-to-color
dialogs, interactive STEP tolerances and surface emboss remain open. Mesh Tools
can bake an 8-bit PNG across a solid part with physical depth, tiling and
projection controls. It does not expose the complete desktop layer/mask editor.
Candidate-plane highlighting, the full part tree and assembly workspace are
also outstanding.

A session gate serializes native imports, slicing, preset mutation and model
algorithms. Heavy model/profile operations prepare a 3MF undo snapshot and run
outside the UI thread. Staged failures preserve the original model/preview.
Successful edits invalidate derived slicing. Undo, Redo and public project saving
honor the same gate, including keyboard-triggered actions.
Snapshot restoration preserves instance Z positions, including raised/sunk
geometry; automatic bed placement remains part of new file imports.

Copies uses native instances of one object rather than independent duplicated
objects. Add instance, Fewer instances and a total count from 0 to 1000 retain
the last instance's scale/rotation/mirror and height, with desktop's diagonal
offset proportional to the bed size. Zero removes the selected object. Meshes,
parts, paint and object settings remain shared. Instance changes stage a model
copy, invalidate processed slicing only after commit and use the asynchronous
snapshot/undo dispatcher. Unchanged counts preserve preview and undo history.
Counts and transforms persist in native 3MF; individual-instance tree selection
and gizmos remain distinct from this object-level count editor.

History stores populated plates as native 3MF and empty plates as native JSON
configuration snapshots. This preserves Redo after deleting the final object,
including settings edited on the empty plate, and makes the first primitive
addition undoable. Undo/Redo capture the outgoing state before restoring the
target and commit their stack changes only after both operations succeed.
Failed captures/restores retain the previous history entries.

User Duplicate/Delete/Clear actions share the asynchronous snapshot dispatcher.
Duplicate with All selected clones every source object; Delete with All selected
clears the whole selection. Explicit object actions retain their requested target
across the background task. Raw plate clearing remains separate for plate
switching and snapshot restore, so those internal paths do not create history.
Snapshot capture failure returns before changing the existing rendered preview.
Successful native Duplicate/Delete/Clear calls also invalidate cached toolpaths
and slice statistics; rejected object indices preserve them.

Paint annotations belong to shared model volumes. Overlay export transforms each
color/annotation through every instance, while annotation counts remain per
volume. SceneKit picks the underlying object mesh. The render face index
identifies the copy and source volume. Native painting validates the hit against
that triangle and uses the desktop triangle selector for sphere, visible circle,
single triangle, smart fill and bucket fill. The radius is in millimeters, so
painting a scaled copy still follows the selected physical size. The first
on-model hit starts an undo group even if the drag started on the bed.
Accepted mutations invalidate derived native toolpaths and statistics.

Sphere and Circle can be constrained to horizontal or vertical strokes in
screen coordinates. Support painting starts with the selected object’s automatic
support angle or the global setting. **Overhangs** can override that highlight
without editing the slicing profile. **On highlighted overhangs only** passes
the desktop one-degree tolerance and build-plate up direction to the support
brushes and Smart Fill. Triangle, Bucket Fill and whole-object Fill have no
angle filter. **Off** disables the restriction.

Synchronous model, painting, plate, calibration and global-setting entry points
also check import/slice/preset ownership themselves. Disabled controls alone do
not serialize keyboard commands or notification handlers. Accepted global edits
invalidate the old preview in both host and bridge; rejected deserialization is
staged and preserves the previous configuration and processed paths.
UI option/material-name reads use their last idle values while a worker owns the
session. Catalog, enum and overlay queries defer native access. Completion paths
refresh owned values after awaiting the worker; slicing captures width/density
inputs before handing the session to its background task.
Single-object imports reuse the same immutable Swift mesh arrays for framing and
selection rather than exporting that geometry twice.

## Variable layer height

The object-level panel shows the effective height/thickness graph and supports
adaptive heights, profile smoothing with radius and Keep min, and reset. Drag
along the graph to highlight and brush a Z band, or set its center with the Z
slider and apply the brush there. The brush increases or decreases thickness,
moves it toward the default, or smooths the local band. The width control uses
the desktop brush's 1.5–10 mm range. Adaptive quality runs from finer detail to
faster printing.

`Print::apply` and validation resolve printer and nozzle variants, shrinkage,
and object slicing parameters. The bridge samples between stroke positions and
applies Orca's `adjust_layer_height_profile` to a staged curve so a whole drag
commits in one edit. The shared algorithms update the object's existing
`ModelObject::layer_height_profile`, which native 3MF persists.

Profile reads and edits own the session gate. A committed stroke adds one
snapshot undo entry and invalidates slicing without exporting mesh geometry.
The panel reloads after edits and mesh revisions from Undo or Redo. Reset can
clear a malformed stored curve when an effective profile cannot be read.

## Materials and mixing

Physical slots retain their assigned preset and nozzle variants. Assignment uses
native preset composition/mapping while preserving other slots and unsaved
physical edits. Local process/filament saves use canonical names and independent
scopes. Cloud origin metadata allows personal presets to be presented before
system presets. File persistence and credential storage are independent.

Mixed slots use native component, ratio and gradient metadata. Two/three physical
components share a material type, with native positive proportions and pigment
color blending. Existing-slot edits preserve slot IDs and painted assignments.
Physical color changes recompute valid dependent swatches with the same native
pigment mixer. Single/multi-color fields are staged together in the session and
project configuration. Broken imported component references retain their stored
swatch and metadata while other physical colors remain editable. Ratio and
component edits update both swatch fields without rewriting retained curve text.
A changed first component supplies its material/nozzle variants without replacing
that physical source. Imported ratios and untouched curve text retain precision.
Physical/project and painted/mixed slot limits come from the native ABI; available
printing colors still depend on printer hardware or manual changes.

The curve editor uses native parsing, serialization and Hermite/PCHIP sampling.
Anchor insertion/removal/dragging, automatic or numeric tangents, component views,
reverse and reset edit a draft. Automatic tangents use null values at the ABI;
invalid/overlapping points are rejected. Linear endpoints and retained custom
curves follow the native precedence rules. Desktop line-body/tangent-handle
interactions and pigment-ramp swatches are not provided. Mixed deletion, physical
insertion after mixed slots and full per-slot parameter editing need additional
host support.

## Processed preview

Sliced and opened text G-code use the native `GCodeProcessor` stream. Physical
moves/events retain width, height, roles, tool/color IDs and analysis metrics.
No path/layer sampling is used. An owned-buffer transfer moves the record vector
from the session into an opaque handle, valid until explicit destruction even
across later session mutation/destruction. Swift frees it after conversion; native
statistics/metadata remain available. Another export/take of a consumed cache
fails explicitly until reload/slice repopulates it. Copying export remains an
option for other ABI clients. Swift conversion reserves its known record count
before appending, avoiding array-growth reallocations for large jobs.

SceneKit batches paths below the 16-bit vertex limit, uses normalized byte colors
and shares job materials. Layer/filter/color changes rebuild selected geometry.
Manual scrubbing and playback reuse its buffers: binary-searched primitive ranges
show completed moves and a small partial bead/travel edge follows the fractional
cursor. Original move IDs survive clipping, and compact visible intervals prevent
hidden features from reappearing. Objective-C associations retain cursor state
and are explicitly copied when cloning a preview root.

Manual input keeps a Double cursor with incremental precision control and adjacent
move actions. Optional smoothing samples the actual polyline rather than cutting
across corners. Automatic playback advances by commanded feedrates at selected
speed multipliers; acceleration/dwell physics are not simulated. Show complete,
pause and step actions reuse the cached geometry.

Open **Toolhead position** in Preview controls while dragging or playing to see
XYZ in the active display frame and the executing segment's properties. The
source line and layer use the same mapping as the G-code window. Length is
the full move in machine space. Speed is converted from mm/min to mm/s.
The time field reports the layer duration. Elapsed job time remains open.

Preview controls expose native feature/event filters, tool/filament visibility,
layer bounds and color metrics. Memory-saving rendering bakes shading into the vertex colors without adding a normal buffer. Desktop marker meshes,
G-code text editing and binary G-code opening are separate viewer capabilities.

## Camera and plugin boundaries

Face presets construct an explicit orthonormal camera basis, including Back's
exact 180-degree rotation and the chosen top/bottom screen-up directions.
Framing preserves the coordinate conversion from slicer Z-up to SceneKit Y-up.

Camera state includes the target, projection and orientation. Orbit/pan and
centroid pinch zoom preserve that target/framing; explicit projection policy
separates manual orthographic choices from automatic face alignment. Six face
views and Home share the same framing path. Focused camera/GPU assertions are
separate from native/full-app/hardware validation; see [renderer validation](ios-renderer-validation.md).

Native Zmod-compatible hooks run before an exported URL is published for sharing
or upload. The [bundled plugin host](ios-plugin-runtime.md) dispatches G-code Stamp after Zmod. Unknown commands fail explicitly. This does not supply the general
desktop plugin runtime, its Python/native dependencies, wx UI or the reported
third-party plugin packages. Account/provider and printer/VPN protocols likewise
require real service/device acceptance beyond fixtures.
