# Desktop toolbar, gizmo and device coverage on iOS

The inventory compares iOS `850ff77c2` with desktop OrcaSlicer `v2.5.4` (`74449c731`). The desktop toolbar, canvas menu, gizmo registration, and print-host lists agree at these revisions. Rows describe paths reachable in the iOS source and their limits. A source path alone does not establish simulator, hardware, or service acceptance. Follow-up work on the Prepare display modes, Texture Displacement, PrusaLink and Repetier is identified below with its outstanding checks.

The inventory test reads the desktop registrations and iOS modes and routes from the working tree. It also checks the reference revisions when their Git objects are present. Top-level application commands, CAD, and vendor integrations below give context for the toolbar and Device tab without implying coverage of every desktop menu item. [Inventory test](../../scripts/tests/test_ios_desktop_inventory.py)

## Main toolbar

Desktop registers these actions in `GLCanvas3D::_init_main_toolbar`. The iOS actions are divided among Files, the plate selector, Objects and tools, and the viewport. Geometry-only additions and project replacement use the same staged import pipeline. [Desktop toolbar](../../src/slic3r/GUI/GLCanvas3D.cpp) · [iOS workspace](../../ios/OrcaSlicerApp/OrcaSlicerApp.swift) · [iOS engine](../../ios/OrcaSlicerApp/OrcaEngine.swift)

| Desktop ID | iOS entry point and limits |
| --- | --- |
| `add` | `fileProjectMenu` opens or adds documents. `modelLibrary` adds primitives, handy models, and 3D text. `NativeDocumentPicker` and `DocumentInbox` handle Files providers. CAD import produces model geometry for slicing. |
| `addplate` | `plateTabsRow` calls `OrcaEngine.addPlate`, `selectPlate`, `duplicateCurrentPlate` and `removeCurrentPlate`. Duplicate plate appends a copy including settings and calibration, preserving the original Undo history separately. The desktop thumbnail strip, simultaneous plate canvas and cross-plate arrangement remain open. |
| `orient` | `plateToolsRow` → Orient → `OrcaEngine.autoOrient` → `orca_session_orient_object`. The iOS command targets selected or current-plate objects. Desktop exposes additional scope and keyboard behavior. |
| `arrange` | `plateToolsRow` → Arrange → `OrcaEngine.arrange` → `orca_session_arrange_plate`. The active plate supports automatic or manual spacing, rotation and Y alignment. Cross-plate redistribution and calibration-region options remain open. |
| `more` | `copiesMenu` and `MeshToolsPanel` add native object instances or set a total count through `OrcaEngine.editMesh(.copies)`. Copies retain one shared object and its configuration. Desktop per-instance tree and selection affordances are missing. |
| `fewer` | The same Copies UI removes instances. A count of zero removes the object and is undoable. |
| `splitobjects` | `MeshToolsPanel` → Split to objects → `OrcaEngine.editMesh(.split)` → `orca_session_split_model`. Uses native split and placement logic. |
| `splitvolumes` | The same dispatcher handles Split to parts, including the chosen part when one is targeted. Desktop part-tree context and visual selection differ. |
| `layersediting` | `LayerHeightPanel` → adaptive, smooth, reset or brush. The bridge shares the desktop slicing parameters and brush kernel. The iOS graph uses Z bands and a per-stroke undo entry. The desktop integrated 3D layer-band display is missing. |

## Assembly toolbar

Desktop opens a dedicated Assembly View canvas with its own return control. The iOS plate tools operate on the regular Prepare viewport. [Desktop assembly toolbar](../../src/slic3r/GUI/GLCanvas3D.cpp) · [iOS workspace](../../ios/OrcaSlicerApp/OrcaSlicerApp.swift)

| Desktop ID | iOS entry point and limits |
| --- | --- |
| `assembly_view` | `plateToolsRow` exposes Explode, Explode+ and Collapse through `OrcaEngine.explode`. These change the object layout on the active plate. The dedicated assembly canvas, assembled part transforms, connectors and the associated return workflow are missing. |

The desktop settings sidebar collapse action maps to the adaptive sidebar and sheet in `OrcaRootView`. The iOS Object Settings, part settings, height ranges, Undo and Redo are separate native controls. Desktop bulk object-list gestures and the separate Design/CAD modelling page are absent. STEP import does not expose the Design feature tree or editable sketches on iOS. [Settings and document design](ios-native-import-and-cloud.md) · [Desktop Design](design-tab.md)

## Canvas View menu

This table follows `CanvasToolbarMenu` in `GLCanvas3D::_render_canvas_toolbar`. The iOS View controls share `cameraViewMenuItems` between the viewport and the header menu. [Desktop canvas](../../src/slic3r/GUI/GLCanvas3D.cpp) · [iOS controls](../../ios/OrcaSlicerApp/OrcaSlicerApp.swift) · [SceneKit viewport](../../ios/OrcaSlicerApp/PlateSceneView.swift)

| Desktop item | iOS entry point and limits |
| --- | --- |
| `3D Navigator` | `cameraViewMenuItems` persists `show3DNavigator`. `PlateSceneView.Coordinator` shows or hides the interactive navigation cube. |
| `Zoom button` | `cameraViewMenuItems` persists `showZoomButton`. `viewportCameraControls` fits the selected object or the plate at the desktop plate angle. The menu also offers Fit plate, Fit model and Fit selection. |
| `Overhangs` | Follow-up Prepare toggle in `cameraViewMenuItems`. `PrepareOverhangSettings` follows desktop threshold angle, overlap, wall nozzle and plate tilt rules. A cancellable render worker colors unsupported facets red and facets on the contact plane cyan. The iOS contact highlight covers whole qualifying triangles. Classification refreshes after a committed transform. Simulator visual checks are pending. |
| `Outline` | `cameraViewMenuItems` persists the Prepare toggle, which defaults off. SceneKit draws a depth-tested silhouette around the selected object using its geometry sources and triangle indices. The outline pauses during X-Ray and painting. The camera smoke fixture checks selection changes and rendered pixels. |
| `Wireframe` | Follow-up Prepare toggle in `cameraViewMenuItems`. SceneKit draws the original triangle edges in model color over the shaded surface, sharing its geometry sources. Simulator visual checks are pending. |
| `X-Ray` | Follow-up Prepare toggle in `cameraViewMenuItems`. The SceneKit fragment modifier follows the desktop front-facing and edge-facing transparency with depth writes off. X-Ray pauses while painting. The camera smoke fixture checks compositing through two surfaces. Simulator execution is pending. Preview still has its own translucent mesh shell toggle. |
| `Realistic View` | Prepare and Preview share a persistent View switch, with separate Preview opt-in, glossy toolpaths and fixed SceneKit shadows. Desktop translucent filament blending, screen-space ambient occlusion and orbiting shadows are missing. |
| `Perspective` | `cameraViewMenuItems` and Preferences expose Perspective, Orthographic and Auto Perspective. Camera face presets and explicit projection use `CameraViewPolicy` and `PlateSceneView.Coordinator.setProjection`. |
| `Axes` | `cameraViewMenuItems` persists `showPlateAxes`. `PlateSceneView.makeAxesNode` displays the desktop axis colors at the plate's origin. |
| `Gridlines` | `cameraViewMenuItems` persists `showPlateGridlines`. `PlateSceneView.updateBedVisibility` toggles the grid independently of axes and plate surface. |
| `Focus mode` | Missing desktop focus rendering that hides inactive plates. The mobile workspace already displays one active plate. |
| `Labels` | The Prepare View toggle persists and defaults off. Object names are projected from the active plate's transformed solid volume bounds. Copies are numbered and selected objects take priority when labels overlap. Labels hide while a gizmo is active. The desktop sequential print order annotation is still missing. |
| `Center of mass` | `previewControlsPanel` shows finished plate mass and a second marker through the displayed upper layer, using the desktop extrusion moments including support, brim and raft. Display filters leave the physical mass unchanged. The model-only estimate remains available for files without native mass data. Prepare mesh and individual object, body and support markers are missing. |
| `Show raw G-code (belt only)` | Preview → View switches between the designed model and raw machine toolpaths using the native belt transform. Layer filtering and the command cursor stay tied to the source layer and move. Standalone files need embedded belt settings and lack the original model shell anchor. |

Desktop Section View is a separate canvas toolbar action. iOS Preview uses layer bounds, feature/tool/filament visibility, color metrics, and a progressive move scrubber over native processed G-code. These controls do not provide an arbitrary clipping plane, the desktop G-code text window, or the native desktop legend with feature totals. The Renderer and Workspace tests cover selected cases, including compact beads and cursor visibility. [Desktop Section View](section-view.md) · [Renderer validation](ios-renderer-validation.md) · [iOS Preview controls](../../ios/OrcaSlicerApp/OrcaSlicerApp.swift)

## Selection and Preview

On the current mobile branch, **Information → Object information** measures an object, copy or solid part using the transformed hull, volume and actual triangle count. This follows the desktop object information panel in [Plater.cpp](../../src/slic3r/GUI/Plater.cpp). Changing units affects the readout only. Choosing a copy here does not enable independent transform editing.

**Layer navigation** follows desktop `IMSlider`. Tap the layer number to jump. Single layer keeps both ends of the range together and restores the last isolated layer when re-enabled from the full model. Manual scrubbing and playback use the selected layer range. The command index stays absolute within the job.

**Layer actions** follow desktop `IMSlider::render_add_menu`. The plus beside the layer number edits the active sliced plate at that height. Pause and template use the printer preset. Custom commands and physical filament changes go to the shared print engine. Saving creates an Undo snapshot, invalidates the previous output, then slices again. Controls list existing events for edits and removal. Both project writers retain Orca’s per-layer XML. Standalone G-code remains read-only. As on desktop, by-object printing restricts insertions. The linked engine must verify actual output and project restoration.

**Preview controls** include normal-mode estimates, per-role timing, usage, movement and event counts and a command window tied to the layer or move cursor. A native slice keeps a mapping of the pre-processing source to preserve the original movement line IDs. A separately imported file uses its own commands. For the reference cube, desktop standalone reports no total length despite the header recording 1215.32 mm. Mobile reports the processor's calculated length. Unknown material density must not be replaced with an assumed PLA weight. Simulator verification and additional time modes remain outstanding.

## File exports

The Files menu's **Export models** submenu merges or separates objects into STL and Draco files. It includes transformed copies across plate snapshots, matching the desktop plate grid. The FFF mesh builder is shared with desktop, including its positive-parts warning on boolean failure. Generic 3MF keeps object/plate membership and uses the active plate's project settings. Printer connection settings are excluded. Exporting the active plate as an editable project remains a separate command.

In Preview, **Export toolpaths as OBJ** writes a Wavefront mesh and MTL file together. The export uses the displayed belt coordinates, layer bounds, color mode, visible extrusion roles, tools, filaments and partial move. It excludes travel and annotations. Keep the two files together for material colors.

## Slice and print actions

Desktop `MainFrame` offers Slice all and Slice plate. In Prepare, Slice plate processes the active plate. Slice all processes each nonempty plate in sequence, retaining the active plate and its Undo history. Preview controls list the results with layer counts, durations, total estimated time, cost, filament length and weight, and individual and group G-code sharing. Switching output files leaves the editing plate in place. The desktop print dropdown uses the stable keys below. Its legacy `eUploadGcode` value has no selectable entry. [Desktop action registry](../../src/slic3r/GUI/MainFrame.cpp) · [iOS workspace](../../ios/OrcaSlicerApp/OrcaSlicerApp.swift)

| Desktop key | iOS entry point and limits |
| --- | --- |
| `print_all` | Slice all produces independent G-code files. One-click printing of an entire batch is missing. |
| `print_plate` | Device can upload and start the current G-code through an available host. The desktop printer-agent print flow with vendor device and material selection is missing. |
| `export_sliced_file` | Preview and Files export a sliced .gcode.3mf using the desktop writer with finalized G-code, settings, checksum and statistics. Mesh covers, picking IDs and a first-layer image are embedded. Per-face paint, bed textures and first-layer bounding-box JSON remain open. Opening a sliced archive in Files routes to Preview with a plate chooser. The reader limits any individual toolpath to 1 GiB and the archive directory to 16 MiB and 16,384 entries. The mobile selector accepts up to 1,024 plates. |
| `export_all_sliced_file` | After Slice all, Preview → Sliced plates or Files exports a single `.gcode.3mf` with each finalized G-code file, checksum, statistics and original plate number. Empty slots remain gaps. Jobs with different printer layouts require separate exports. Each occupied slot includes rendered thumbnails. First-layer bounding-box JSON remains open. |
| `export_gcode` | Preview shares the current G-code file. The session exports it using the native slicer and configured supported post-processing hooks. |
| `send_gcode` | Device uses `uploadGCodeToHost` and `startHostPrint` for the selected address and protocol. The desktop host queue dialog workflow is missing. |
| `send_to_printer` | Mobile Device has individual host upload actions. The desktop vendor Send dialog and its printer-managed workflow are missing. |
| `send_to_printer_all` | Missing bulk send across plates. |
| `print_multi_machine` | Missing vendor fleet dispatch. |

## Gizmos

The rows follow active constructors in `GLGizmosManager::init`. Selection, orbit and pan are mobile viewport modes outside the desktop gizmo registry. The commented-out SLA supports, face detection, and hollowing registrations do not appear in the desktop toolbar. [Desktop gizmo registry](../../src/slic3r/GUI/Gizmos/GLGizmosManager.cpp) · [Native bridge](../../src/ios/orca_slice_c_api.h)

| Desktop class | iOS mode | iOS entry point and limits |
| --- | --- | --- |
| `GLGizmoMove3D` | `move` | `PlateSceneView` drags on the bed plane. The transform inspector accepts numeric translation. Apply to selects individual copies for bed-plane moves or individual parts for object-relative XYZ moves. Desktop 3D handles remain open. |
| `GLGizmoRotate3D` | `rotate` | Viewport rotation uses a chosen axis. The inspector accepts angle and axis values for objects and parts. One linked copy can turn around bed Z. As in desktop Selection, copies share tilt, height and scale. Desktop rings, free multi-axis interaction and fine alignment aids are missing. |
| `GLGizmoScale3D` | `scale` | Touch scaling, uniform and local-axis percentages for objects and individual solid parts in the transform inspector, and Fit bed through `OrcaEngine.scaleToFit`. Desktop individual handles and selection-box interaction are missing. |
| `GLGizmoFlatten` | `layOnFace` | A face tap calls `OrcaEngine.editMesh(.layOnFace)` and the native hull-plane operation. Desktop candidate-face highlighting is missing. |
| `GLGizmoCut3D` | — | `MeshToolsPanel` → Cut → `orca_session_cut_object_plane`. Axis-aligned cuts retain chosen halves. Desktop interactive plane manipulation, connector creation and dovetail workflow are missing. |
| `GLGizmoMeshBoolean` | — | `MeshToolsPanel` → Boolean offers two-object union, difference or intersection through `OrcaEngine.editMesh`. Desktop volume-level operand picking and interactive editing are missing. |
| `GLGizmoFdmSupports` | `paintSupport` | `plateToolsRow` invokes the shared annotation bridge through brush/fill/clear painting. Desktop brush variants, clipping, smart-fill selection details and support gizmo interaction are incomplete. |
| `GLGizmoSeam` | `paintSeam` | `plateToolsRow` paints native seam annotations with mobile brush/fill/clear controls. Desktop clipping and additional selection tools are missing. |
| `GLGizmoFuzzySkin` | `paintFuzzy` | `plateToolsRow` paints native fuzzy-skin facets. Desktop paint-selection and clipping options differ. |
| `GLGizmoMmuSegmentation` | `paintMMU` | `plateToolsRow` assigns native filament annotations through brush, fill, and erase actions. The paint palette directly selects physical and mixed slots, shows the native pigment color or height gradient, and opens the mixed-filament editor. Desktop clipping and the other selection tools remain incomplete. |
| `GLGizmoTextureDisplacement` | — | Unverified. The audited build offers no texture displacement control. The follow-up exposes a PNG mesh bake through `MeshToolsPanel` and `orca_session_bake_texture_displacement`. Desktop interactive texture painting and preview are separate, and the follow-up still needs geometry, project-transfer, and simulator evidence. |
| `GLGizmoEmboss` | — | `modelLibrary` → 3D text → `OrcaEngine.addText` → `orca_session_add_text` builds a solid from the bundled font using native Emboss geometry. Desktop font/style controls, projection onto surfaces and re-editing the text are missing. |
| `GLGizmoSVG` | — | Files accepts SVG and the C bridge imports a planar solid from printable outlines. Desktop editing, face placement and conformal projection are missing. |
| `GLGizmoMeasure` | `measure` | `PlateMeasurement` measures distance, XYZ deltas, three-point angles and the acute angle between face planes. It snaps to a picked mesh triangle’s vertices, edges or midpoints. Merged planar features, fitted circles and desktop scale-to-measure are still missing. |
| `GLGizmoAssembly` | — | iOS exposes native layout explode/collapse. Desktop assembly relationship selection and constraints are missing. |
| `GLGizmoSimplify` | — | `MeshToolsPanel` → Simplify through `orca_session_simplify_mesh` sets a target triangle count. Desktop live error/quality controls and visualization are missing. |
| `GLGizmoBrimEars` | `paintBrimEars` | `plateToolsRow` adds, erases and clears native brim-ear points using a plate tap and adjustable radius. Desktop automatic and interactive placement workflow differs. |

## Printer hosts

The desktop factory `PrintHost::get_print_host` and the `PrintHostType` option registry define this list. The mobile Device host picker (`PrinterHostType`) exposes its own Swift adapters. A printer profile or web URL does not establish adapter support. [Desktop factory](../../src/slic3r/Utils/PrintHost.cpp) · [Desktop option registry](../../src/libslic3r/PrintConfig.cpp) · [iOS Device workspace](../../ios/OrcaSlicerApp/OrcaSlicerApp.swift)

| Desktop type | Host key | Factory class | iOS routes | iOS entry point and limits |
| --- | --- | --- | --- | --- |
| `htOctoPrint` | `octoprint` | `OctoPrint` | `octoprint` | `connectOctoPrint`, `uploadGCodeToOctoPrint`, and the OctoPrint job/temperature endpoints. Since `7ce8734b1`, Start requires an upload of the current file and sends the print flag with the upload. Hardware acceptance remains open. |
| `htDuet` | `duet` | `Duet` | `duet` | `DuetClient` detects RepRapFirmware and Duet Software Framework, reads status and uploads, and binds explicit start/simulate to the selected endpoint and upload. Cancel and live heater controls are missing. Protocol fixtures do not exercise Duet hardware. |
| `htUltiMaker` | `ultimaker` | `UltiMaker` | `ultimaker` | **Device → UltiMaker** pairs through the printer’s approval prompt and verifies with Digest. Saved credentials stay in Keychain. UltiMaker 3, 3 Extended and S5 receive a private Griffin-compatible multipart upload only after confirmation because sending can start the print. The original G-code is preserved. Hardware acceptance remains open. |
| `htFlashAir` | `flashair` | `FlashAir` | `flashair` | `FlashAirClient` probes whether uploads are enabled, sets write protection and the FAT timestamp, selects the destination folder, and sends the selected G-code. Start is handled at the printer. Card and firmware acceptance remain open. |
| `htAstroBox` | `astrobox` | `AstroBox` | `astrobox` | `AstroBoxClient` checks the server identity, sends G-code with an optional Keychain API key, and starts only the selected upload after confirmation. Bonjour discovery depends on the services advertised by the host. Device and TLS acceptance remain open. |
| `htRepetier` | `repetier` | `Repetier` | `repetier` | Queue discovery, upload and queue-specific control have offline fixtures in `7ce8734b1`. Hardware acceptance remains open. |
| `htPrusaLink` | `prusalink` | `PrusaLink` | `prusalink` | Since `a6be1e800`, PrusaLink uses an API key or Digest, writable storage selection, capability-based PUT or legacy upload and job-specific cancellation. The Apple Digest challenge and hardware operations remain unverified. |
| `htPrusaConnect` | `prusaconnect` | `PrusaConnect` | `Prusa Connect` | Device uses the printer’s Prusa Connect API key for connection checks, upload, upload and queue, and confirmed upload and print. HTTP 202 preserves the server warning. The web interface handles account access, job monitoring, and cancellation. Service and hardware acceptance remain unverified. |
| `htMKS` | `mks` | `MKS` | `mks` | `SerialPrintHostClient` probes with `M105` over TCP port 8080 and uploads the selected G-code as a raw HTTP body. The confirmed start selects the uploaded file with `M23` and waits for its acknowledgement before `M24`. The route must carry both HTTP and TCP. Hardware acceptance remains open. |
| `htESP3D` | `esp3d` | `ESP3D` | `esp3d` | `SerialPrintHostClient` probes with HTTP `M105` and sends a multipart serial upload using a firmware-safe 8.3 filename. The confirmed start sends HTTP `M23` with that filename, followed by `M24` after a successful selection request. Hardware acceptance remains open. |
| `htCrealityPrint` | `crealityprint` | `CrealityPrint` | `crealityPrint` | The native adapter verifies the reported model and uploads G-code with optional Keychain bearer authentication. Confirmed starts use an exact printer-listed upload path over WebSocket port 9999 through direct HTTP LAN or VPN routes. On CFS-capable models, users can map filaments consumed by the selected G-code to loaded slots or choose the reported spool holder for a single-filament job. Calibration is optional. The client rechecks the path and selected slots before sending the desktop start commands. HTTPS relay routes support uploads. Vendor discovery, live status, cancel and firmware acceptance remain open. |
| `htObico` | `obico` | `Obico` | `obico` | `ObicoClient` verifies the API, lists account printers, opens the selected printer's control page, and sends the desktop multipart upload with a start flag after confirmation. The Device workspace supports HTTPS sign-in and saved Keychain tokens for hosted and self-hosted servers. Public self-hosted Obico releases may store the file without acting on the start flag. Hosted sign-in and printer acceptance remain open. [Obico self-hosted upload handler](https://github.com/TheSpaghettiDetective/obico-server/blob/3c9c9d331dce33638d64bd024de84fb7119f0a1d/backend/api/viewsets.py#L603) |
| `htFlashforge` | `flashforge` | `Flashforge` | `flashforge`, `flashforgeTCP` | `FlashforgeClient` handles AD5X/5M HTTP status/upload, mapped slots, and start/cancel. `FlashforgeTCPClient` is the legacy transport with connect/upload/start and no verified cancel. Test fixtures include a loopback TCP peer. Hardware/model acceptance remains open. |
| `htSimplyPrint` | `simplyprint` | `SimplyPrint` | `simplyPrint` | The hosted account uses browser OAuth with PKCE and Keychain tokens that rotate after an authorization failure. The native adapter uploads temporary G-code, streams larger files through the desktop chunk protocol, and asks for confirmation before opening the browser import for the uploaded file. Printer selection and queueing take place in SimplyPrint. Live service acceptance remains open. |
| `htElegooLink` | `elegoolink` | `ElegooLink` | `elegooLink`, `elegooLinkCC2` | Elegoo SDCP checks the printer and uploads acknowledged multipart chunks. Confirmed starts wait for file verification, use WebSocket port 3030, and expose bed leveling, time-lapse and plate side. Centauri Carbon 2 uses Keychain access codes and authenticated ranged uploads, with start at the printer. The existing OctoPrint route covers OctoPrint-compatible devices. Live status, cancel, the CC2 vendor web panel and hardware acceptance remain open. |
| `ht3DPrinterOS` | `3dprinteros` | `C3DPrinterOS` | `printerOS` | Browser-approved accounts use Keychain sessions scoped to the HTTPS service and account. The native client lists projects and printer types, uploads a standalone file or an existing or new project file, and assigns the selected printer type. Confirmed Quick Print opens the returned file in the browser, where printer selection, start and queue are handled. Live service acceptance remains open. |
| `htMoonraker` | `moonraker` | `Moonraker` | `moonraker` | `connectMoonraker` and the Moonraker upload, print, status and heater actions. Since `7ce8734b1`, a failed upload stops the command and Start uses the confirmed file path. Hardware acceptance remains open. |
| `ptSLA` | — | `SL1Host` | — | Desktop selects a separate factory route for resin printers. Mobile SLA slicing and SL1 host delivery are missing. |

`PrinterConnectionsPanel` adds saved printers, device-only Keychain credentials, and alternate local/VPN/relay addresses. Bonjour discovery covers advertised services. The web interface opens in Safari with its own browser session. `OrcaCloudAccount` covers Orca preset sync, cloud printer inventory, and plugin inventory. A saved link to a cloud printer does not provide native job dispatch, tunneling, or arbitrary plugin execution. The optional [bundled interpreter](ios-plugin-runtime.md) runs the G-code Stamp post-processor. Other desktop plugin APIs require separate implementation and tests. [Connections panel](../../ios/OrcaSlicerApp/ConnectionsPanel.swift) · [Connection storage and adapters](../../ios/OrcaSlicerApp/PrinterConnections.swift) · [Native cloud boundaries](ios-native-import-and-cloud.md)

Desktop vendor monitoring and fleet paths are outside the `PrintHost` switch. The mobile workspace has no equivalent of the Bambu vendor session and Device/Multi-device pages for live monitoring, cameras, AMS management, or queueing jobs across a fleet. The desktop app also has a print-host queue dialog and multi-plate send workflow. Mobile exposes individual host operations and a job history. [Desktop tab and send actions](../../src/slic3r/GUI/MainFrame.cpp) · [Desktop fleet page](../../src/slic3r/GUI/MultiMachinePage.cpp)
