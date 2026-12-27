# Desktop application menus on iOS

The baseline is OrcaSlicer desktop `v2.5.4` at `74449c731fb5ebcbb13dd950aa2016feef83a76c` and iOS at `de9576f3288eb99e1062c94ad4d6fc03648d0ae7`. **Available** means the corresponding operation is reachable in the iOS source. **Partial** identifies a reachable subset or a different document or selection scope. **Missing** means the desktop operation has no app action. These findings describe registered paths, including actions gated by selection, preview, platform or account state. They do not establish runtime or hardware acceptance. [Desktop MainFrame at v2.5.4](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/MainFrame.cpp#L2910) · [iOS workspace](../../ios/OrcaSlicerApp/OrcaSlicerApp.swift)

Run `python3 scripts/tests/test_ios_desktop_menus.py` to check the comparison against the working tree and the pinned revisions when available. Add `--inventory` to print the pinned desktop commands for each platform. The check ignores comments and inactive preprocessor branches, verifies the desktop menu attachment paths, and checks representative iOS entry points. [Inventory check](../../scripts/tests/test_ios_desktop_menus.py)

## Menu placement

macOS uses the native **OrcaSlicer**, **File**, **Edit**, **View**, **Calibration**, and **Help** menus. The app supplies About and Preferences to the system application menu. The standard Quit item uses `wxID_EXIT` and is handled there. On Windows and Linux, `BBLTopbar` opens **File** and **Calibration** as separate popups. Its unlabeled dropdown contains **Edit**, **View** and **Help** submenus and the five application actions listed below. Four of those actions move to **File** on macOS. Each platform registers 76 command paths, counting the dynamic Recent files entry once. [Desktop menu registration](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/MainFrame.cpp#L3596) · [Topbar popups](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/BBLTopbar.cpp#L648)

iOS places the corresponding actions in **Files**, the header overflow, the plate selector, **Objects and tools**, and **Preview**. Desktop's illustrated 3D Models publish menu and standalone G-code Viewer menu are disabled in the source. The editor's **Export toolpaths as OBJ** remains active. On iOS, **Open model** also opens G-code in Preview. The canvas View controls, Slice and Print dropdowns, and gizmos are covered in the toolbar inventory. [Disabled Viewer menu](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/MainFrame.cpp#L3922) · [Toolbar inventory](ios-desktop-coverage.md)

## File

Desktop `init_menubar_as_editor` builds the Recent files, Import and Export submenus. Its Open Project and Save Project commands work with the whole editing project. The iOS document pipeline stages Files provider URLs and then opens or appends to the current native session. [Desktop File menu](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/MainFrame.cpp#L3030) · [iOS file staging](../../ios/OrcaSlicerApp/DocumentImport.swift) · [iOS native session and plate snapshots](../../ios/OrcaSlicerApp/OrcaEngine.swift)

| Desktop command | Desktop builds | iOS action and gap |
| --- | --- | --- |
| `File → New Window` | macOS | Missing. No app command starts a second independent slicer workspace or exposes the single-instance preference. |
| `File → New Project` | All | Available. **Files → New project**. Save the project, discard, or cancel. Existing presets remain selected. |
| `File → Open Project` | All | Partial. **Files → Open model** offers to save occupied plates before replacement. Desktop 3MF projects reopen up to 36 slots, including empty plates and linked copies. The first occupied plate opens. Each inactive plate uses a separate snapshot, so cross-plate edits to shared objects do not propagate. Other formats replace the active plate only. |
| `File → Recent files` | All | Partial. **Files → Recent files**. Reopen up to 12 models, projects, or toolpaths. Visible rows load embedded 3MF or G-code PNG/JPEG covers, with dates, sizes, and available published, plate, or layer details. Swipe to remove or clear history without deleting the files. |
| `File → Save Project` | All | Partial. **Files → Save project** writes a named multi-plate 3MF in Documents/OrcaSlicer/Projects. If plate settings cannot share a desktop project configuration, Save stores one 3MF per occupied plate. Share includes every file from the save. |
| `File → Save Project as` | All | Partial. **Files → Save project as…**, Speed Dial or ⇧⌘S writes a fresh, named local project and opens the native Files destination picker with every resulting 3MF. Cancelling Files keeps the local copy in Recent files. ⌘S saves locally. Later saves do not silently overwrite the provider’s copy. |
| `File → Publish 3MF` | All | Partial. **Files → Publish 3MF** exports the current plate with selected process, printer and filament settings, including full filaments, type, color and mixed-filament dependencies. The chooser supports search and group selection, asks for confirmation when the selection may contain custom G-code, and offers a Files destination for the export. Open reads desktop published metadata into the current project. Custom G-code and scripts are excluded from the published overlay. Without a vendor bundle only scalar process values apply. |
| `File → Import → Import 3MF/STL/STEP/SVG/OBJ/AMF` | All | Partial. **Files → Add model** reads all six formats and arranges geometry on the active plate. Open and Add stage multiple selected models together. Only the first can supply plate settings. Later files append geometry. Imported 3MF project plate metadata does not create separate editable slots. |
| `File → Import → Import ZIP Archive` | All | Available. **Files → Import ZIP Archive** lists supported models for multi-selection. The importer adds geometry only. Open model keeps the preset ZIP route. The mobile limits are 2 GiB per archive and 1 GiB of selected models. |
| `File → Import → Import Configs` | All | Partial. **Files → Import configuration**, **Import process preset** and **Import filament preset** handle a single JSON or preset archive at a time. Desktop lets the user choose multiple files and confirm conflicts across them. |
| `File → Export → Export all objects as one STL` | All | Available. **Files → Export models** merges the transformed objects and copies across saved plates into one STL. The native mesh path applies the desktop Boolean fallback and surfaces its warning. |
| `File → Export → Export all objects as STLs` | All | Available. **Files → Export models** provides one STL per object, including its copies, using the iOS share sheet for the group. |
| `File → Export → Export all objects as one DRC` | All | Available. **Files → Export models** writes one transformed Draco mesh. **Preferences → Draco export quality** defaults to Lossless and also offers the desktop range of 8–30 quantization bits. |
| `File → Export → Export all objects as DRCs` | All | Available. **Files → Export models** shares one Draco mesh per object, including copies, using the same quality preference. |
| `File → Export → Export Generic 3MF` | All | Available. **Files → Export models** uses the desktop single-model-document writer and retains object and plate membership. It uses the active printer settings and omits printer connection values and auxiliary files. |
| `File → Export → Export plate sliced file` | All | Available. Files or Preview exports a native `.gcode.3mf` from the locally sliced plate, with lit and flat mesh thumbnails, top and picking images, a small cover, and desktop first-layer bounding-box JSON. |
| `File → Export → Export all plate sliced file` | All | Available. After Slice all, Files or Preview packages finalized G-code, thumbnails, and first-layer bounds with original plate numbers. Different printer layouts require separate exports. |
| `File → Export → Export G-code` | All | Available. **Preview → Export G-code** shares the current finalized file. Other sliced plates have individual and group share actions in **Preview controls**. |
| `File → Export → Export toolpaths as OBJ` | All | Available. Files or Preview shares an OBJ and MTL pair from visible extrusion, using mobile Preview's layer, move, role, tool, filament and color settings. |
| `File → Export → Export Preset Bundle` | All | Partial. **Export user presets** writes a ZIP of the user catalog and **Export configuration** writes current settings as JSON. Desktop has printer and filament bundle formats, per-type and per-preset selection, and optional bed assets. |
| `File → Open Speed Dial` | macOS | Partial. Tap search in the title bar or press ⌘K to find workspace actions, pin favorites and repeat recent actions. The bundled Dock Panel Demo asks for confirmation. Plugin discovery, wiki results, parameters and deep settings search remain open. Process settings search covers configuration keys only. |
| `File → Preset Bundle` | macOS | Partial. Files handles preset bundle import and user-catalog export. There is no dedicated local and subscribed bundle manager with bundle-level removal. |
| `File → Sync Presets` | macOS | Available. **Device → Orca Cloud → Sync printers and presets** uses account sync and imports profiles into the native catalog. |
| `File → Plugins` | macOS | Partial. **Files → Plugins** and Speed Dial open a searchable manager. Configure and run bundled plugins or view Cloud subscriptions and release notes. Installation of downloaded code, its dependencies and desktop terminal access remain unavailable. |
| `File → Quit` | Windows, Linux | Missing. There is no in-app desktop Quit command. |
| `OrcaSlicer → Quit` | macOS | Missing. The iOS app uses system lifecycle controls. |

The desktop bundle UI and Publish 3MF have separate handlers. Publishing embeds the author's selected metadata and material settings. Export Generic 3MF and sharing a project use other writers. [Publish command](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/MainFrame.cpp#L2011) · [Bundle export modes](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/CreatePresetsDialog.cpp#L3606)

## Edit

Desktop commands work with the desktop model selection, which can span objects, copies and parts. The iOS workspace uses the active plate, a single selected object or **All**, and dedicated copy or part selectors for some operations. [Desktop Edit menu](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/MainFrame.cpp#L3195) · [iOS workspace](../../ios/OrcaSlicerApp/OrcaSlicerApp.swift)

| Desktop command | Desktop builds | iOS action and gap |
| --- | --- | --- |
| `Edit → Undo` | All | Available. Header Undo restores the active plate's editing snapshot, including its calibration state. iOS has no Design workspace history. |
| `Edit → Redo` | All | Available. Header Redo restores the next active-plate snapshot. |
| `Edit → Cut` | All | Available. **Edit → Cut** moves the selected object or all objects to the model clipboard. **Edit selection** also targets a linked copy or a solid part. Cut supports Undo. |
| `Edit → Copy` | All | Available. **Edit → Copy** retains model geometry, overrides and paint for pasting within the app, including across plates. Copy leaves the slice intact. |
| `Edit → Paste` | All | Available. **Edit → Paste** inserts independent objects or copies on the current plate. Pasting a part requires selecting a destination object. ⌘V respects the editing context. |
| `Edit → Delete Selected` | Windows, Linux | Partial. **Objects and tools → Delete** removes the selected object, or clears the active plate when **All** is selected. The desktop selection can delete a selected set of objects, copies or parts. |
| `Edit → Delete All` | All | Partial. **Objects and tools → Clear** removes objects from the active plate and can be undone. It does not delete objects from inactive plates. |
| `Edit → Clone Selected` | All | Available. **Edit → Clone Selected** adds 1–1000 independent repetitions of the selected object, one of its copies, or the active plate selection. Auto arrange uses the saved Arrange settings and the current plate's capacity. Fill adds linked instances of a selected object to the active plate. The operation has one Undo step. |
| `Edit → Duplicate Current Plate` | All | Available. The plate selector appends a plate copy including transforms, settings and calibration. Editing histories remain separate. |
| `Edit → Select All` | All | Partial. The **All** chip, Speed Dial and ⌘A select every active-plate object. Arbitrary object subsets and select-all across plates remain open. |
| `Edit → Deselect All` | All | Available. Tap empty space, choose **Deselect**, or use Escape. Deselect blocks clipboard cuts, duplication, Delete and transforms. The **All** chip reselects the plate. |

## View

The desktop uses `add_common_view_menu_items` for camera presets and adds display toggles in the editor. The iOS header and viewport share the same View menu body. [Desktop camera presets](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/MainFrame.cpp#L3006) · [Desktop View menu](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/MainFrame.cpp#L3440) · [iOS camera](../../ios/OrcaSlicerApp/PlateSceneView.swift)

| Desktop command | Desktop builds | iOS action and gap |
| --- | --- | --- |
| `View → Default View` | All | Available. **View → Fit plate** uses the plate camera angle and fits the active bed. |
| `View → Top` | All | Available. **Camera angle → Top view**. |
| `View → Bottom` | All | Available. **Camera angle → Bottom view**. |
| `View → Front` | All | Available. **Camera angle → Front view**. |
| `View → Rear` | All | Available. **Camera angle → Back view**. |
| `View → Left` | All | Available. **Camera angle → Left view**. |
| `View → Right` | All | Available. **Camera angle → Right view**. |
| `View → Use Perspective View` | All | Available. **Projection → Perspective**. |
| `View → Use Orthogonal View` | All | Available. **Projection → Orthographic**. |
| `View → Auto Perspective` | All | Available. **View → Auto Perspective** changes projection with the camera preset. |
| `View → Show G-code Window` | All | Available. In Preview, **View → Show G-code Window** or **C** toggles the overlay. The highlighted line follows the manual toolhead, playback or the last printable move on the selected layer. |
| `View → Show 3D Navigator` | All | Available. **View → 3D Navigator** toggles the interactive camera cube. |
| `View → Show Gridlines` | All | Available. **View → Gridlines** toggles the plate grid independently of the axes. |
| `View → Show IDEX/IQEX Toolhead` | All | Available. Native Preview toggle for the active carriages’ clearance boxes. Nozzle markers follow the scrubber using desktop’s Copy/Mirror zone layout and use the assigned colors in Filament view. Available for native slices and reopened G-code with embedded IMEX settings. Firmware-managed zones and older G-code without those settings use the single tool marker. |
| `View → Reset Window Layout` | All | Available. **View → Reset window layout** restores the regular-width sidebar, settings sheet height, camera, navigator and zoom control, and closes Preview controls. Models and settings are kept. |
| `View → Show 3Dconnexion Settings` | All | Missing. No 3Dconnexion device controller or settings dialog. |
| `View → Show Labels` | All | Partial. **View → Labels** shows object and copy names in Prepare. Labels hide while a gizmo is active and omit desktop sequential print order. |
| `View → Show all collision volumes` | All | Available. In **Prepare → View**, the persisted toggle shows full-height native collision prisms on empty and populated beds, with nozzle-colored outlines for nozzle-specific volumes. Automatic height-limited previews and red model intersections remain desktop features. |
| `View → Show Overhang` | All | Available. **Prepare → View → Overhangs** toggles overhang highlighting. |
| `View → Show Selected Outline (beta)` | All | Available. **Prepare → View → Outline** toggles the selected object's contour. |

## Calibration

Both desktop layouts use `MainFrame::run_calibration`. iOS **Files → Calibration** opens a sheet of native test-model preparation actions. [Desktop calibration dispatch](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/MainFrame.cpp#L4715) · [Desktop calibration dialogs](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/calib_dlg.cpp) · [iOS calibration engine](../../ios/OrcaSlicerApp/OrcaEngine.swift)

| Desktop command | Desktop builds | iOS action and gap |
| --- | --- | --- |
| `Calibration → Temperature` | All | Partial. The temperature test uses the desktop material defaults and engraved model. Set the start, end and step in multiples of 5 °C so the step divides the range exactly. The native slicer matches each section’s temperature to its engraving. The model can scale to the selected nozzle. Mobile supports the upright tower and desktop Standard belt specimens. The belt Overhang model remains open. |
| `Calibration → Max flowrate` | All | Available. **Calibration → Max flowrate** uses the bundled speed tower. The UI accepts volume per second and the engine converts to wall speed using the selected nozzle and extrusion geometry. |
| `Calibration → Pressure advance` | All | Partial. **Calibration → Pressure advance** uses the desktop Line, Tower and Pattern generators with direct-drive and Bowden defaults. Pattern accepts speed and acceleration batches that fit on the current plate. Belt profiles offer Tower, and Pattern uses one nozzle. The desktop’s automatic placement across multiple plates remains separate. |
| `Calibration → Flow ratio` | All | Partial. **Flow rate** loads linear or original pass 1 and pass 2 tests. No desktop flow-rate wizard or surface-pattern selector. |
| `Calibration → Retraction` | All | Available. **Retraction helper** prepares a tower with start, end and step. |
| `Calibration → Cornering` | All | Partial. **Calibration → Cornering** prepares a native sweep for Klipper, Marlin or Repetier. RepRapFirmware needs M566, while the current generic cornering emitter writes M205. The mobile control excludes that combination. |
| `Calibration → Input Shaping → Input Shaping Frequency` | All | Available. **Calibration → Input shaping** prepares a frequency sweep on Klipper, RepRapFirmware and supported Marlin 2 profiles. Review the firmware prerequisites before printing. |
| `Calibration → Input Shaping → Input Shaping Damping/zeta factor` | All | Available. **Calibration → Input shaping** can sweep damping at a configured frequency. RepRapFirmware shares one frequency. Tilted-belt towers keep the support wedge and omit the brim for vase-mode compatibility. |
| `Calibration → VFA` | All | Available. **Calibration → VFA** crops and scales the desktop tower. It can constrain the sweep to the selected filament and offers confirmation if the range needs adjustment. |
| `Calibration → Calibration Guide` | All | Available. **Calibration → Calibration guide** opens the desktop wiki. |

## Help and application commands

On macOS, About and Preferences live in the application menu. Other platforms place About in Help and Preferences and the four service actions in the topbar dropdown. iOS exposes its app help and settings in the header overflow and the account-dependent actions under **Device → Orca Cloud**. [Desktop Help menu](https://github.com/OrcaSlicer/OrcaSlicer/blob/74449c731fb5ebcbb13dd950aa2016feef83a76c/src/slic3r/GUI/MainFrame.cpp#L2910) · [iOS account and plugins](../../ios/OrcaSlicerApp/CloudAccountPanel.swift)

| Desktop command | Desktop builds | iOS action and gap |
| --- | --- | --- |
| `Help → Keyboard Shortcuts` | All | Partial. Header **Keyboard shortcuts** lists the active hardware-keyboard defaults for iPad and iPhone. Project, camera, and safe Prepare and Preview actions reuse workspace dispatch, with text editors, open sheets, and system navigation retaining their keys. iOS keeps ⌘K for Speed Dial, leaves printing, deletion, cut and app quit to explicit controls, and has no shortcut editor. |
| `Help → Setup Wizard` | All | Partial. **Setup Wizard** saves installed FFF variants by native vendor, model, and variant IDs. The printer picker offers Installed, My presets, and All, with the current and saved printers pinned. Language, region, preferred vendors, and installation choices are stored separately. The engine keeps the full bundled catalog available for existing projects. |
| `Help → Show Configuration Folder` | All | Partial. Opens the system folder picker at the app’s configuration directory and shows its location in Files. iOS controls the picker’s starting location. |
| `Help → Migrate Filament Presets` | All | Partial. Reviews compatibility changes using the desktop legacy-printer table and offers an explicit migration for local inherited filament presets. The engine takes the user-preset lock, backs up the catalog to a ZIP in the configuration folder and updates only the reviewed presets. Cloud presets, full-config overlays and startup reminders remain outside this command. |
| `Help → Troubleshoot Center` | All | Partial. Header **Help → Troubleshoot Center** shows app and iOS versions, the troubleshooting guide, and a redacted network report export. The desktop package of project files and logs remains separate. |
| `Help → Open Network Test` | All | Partial. Header **Help → Open Network Test** runs only selected checks of saved primary and remote routes, Orca Cloud authentication and API, and GitHub. Unauthenticated HTTP and relevant TCP probes report reachability and timing, with Local Network permission guidance where the OS identifies a denial. Reports include diagnostics without printer names, addresses, accounts or logs. |
| `Help → Benchmark 3D Scene` | All | Partial. **Help → Benchmark 3D Scene** times camera redraws for the current plate and available toolpaths through a bounded 640 × 480 offscreen Metal pass. The report provides frame count and latency percentiles. The desktop reference project, slicing pass, interactive layer-slider pass and display refresh timing are outside the iOS test. |
| `Help → Show Tip of the Day` | All | Available. Reads the bundled desktop tip catalog offline, rotates the initial tip daily and lets users browse all tips. Desktop controls have iOS notes where applicable. Wiki links open on request. |
| `Help → Check for Updates` | All | Partial. On request, compares public iOS CI source revisions on the installed build’s recorded branch and links to the GitHub workflow. Local builds have no recorded channel. The menu does not install unsigned artifacts or check desktop updates or profiles. |
| `Help → About OrcaSlicer` | Windows, Linux | Available. Header **Help → About OrcaSlicer** shows engine version, build revision and license. |
| `OrcaSlicer → About OrcaSlicer` | macOS | Available. Header **Help → About OrcaSlicer** opens the same sheet. |
| `OrcaSlicer → Preferences` | macOS | Partial. Header **Preferences** covers selected view, setup and slicing controls. Desktop-wide preferences, associations, shortcuts and per-format settings are absent. |
| `Topbar dropdown → Preferences` | Windows, Linux | Partial. The iOS Preferences sheet has the same scope as above. |
| `Topbar dropdown → Open Speed Dial` | Windows, Linux | Partial. Tap search in the title bar or press ⌘K to find workspace actions, pin favorites and repeat recent actions. The bundled Dock Panel Demo asks for confirmation. Plugin discovery, wiki results, parameters and deep settings search remain open. |
| `Topbar dropdown → Preset Bundle` | Windows, Linux | Partial. File import and user-catalog export substitute for the individual bundle manager. |
| `Topbar dropdown → Sync Presets` | Windows, Linux | Available. **Device → Orca Cloud → Sync printers and presets**. |
| `Topbar dropdown → Plugins` | Windows, Linux | Partial. **Files → Plugins** and Speed Dial open a searchable manager. Configure and run bundled plugins or view Cloud subscriptions and release notes. Installation of downloaded code, its dependencies and desktop terminal access remain unavailable. |
