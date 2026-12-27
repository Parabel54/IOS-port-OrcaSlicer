// Bridges SwiftUI to official orca_ios_api (libslic3r).

import Foundation
import Combine
import SceneKit
import Darwin
#if canImport(UIKit)
import UIKit
#endif

/// Thin ObservableObject around C ABI in `src/ios/orca_slice_c_api.h`.
final class OrcaEngine: ObservableObject {
    @Published var modelName: String?
    @Published var hasModel = false
    @Published private(set) var lastModelImportSucceeded = false
    @Published private(set) var sessionBusy = false
    private var optionReadCache: [String: String] = [:]
    private var filamentNameReadCache: [Int: String] = [:]
    @Published private(set) var sessionBusyMessage = "Importing…"
    @Published var gcodeURL: URL?
    @Published var lastMessage = ""
    @Published var lastSliceTimeSec: Float = 0
    @Published var lastSliceFilamentMm3: Float = 0
    @Published var lastSliceLayers: Int = 0
    @Published var lastSliceStatsText: String = ""
    /// Extended analysis (G15)
    @Published var lastInitialLayerTimeSec: Float = 0
    @Published var lastAvgLayerTimeSec: Float = 0
    @Published var lastSupportMm3: Float = 0
    @Published var lastWipeTowerMm3: Float = 0
    @Published var lastAvgLayerTimeText: String = ""
    @Published var mesh: MeshGeometry?
    /// Per-object meshes for plate hit-test / selection (same order as objectNames)
    @Published var objectMeshes: [MeshGeometry] = []
    @Published private(set) var paintedFilaments: [PaintedFilamentRegion] = []
    @Published private(set) var filamentPaintRevision = 0
    @Published private(set) var collisionVolumePreview: CollisionVolumePreview?
    private(set) var collisionVolumeRevision = 0
    private var collisionVolumesRequested = false

    @Published var gcodePathNode: SCNNode?
    @Published var gcodeGeometry: GCodePathGeometry? {
        didSet {
            resetPreviewSequence()
            if gcodeGeometry == nil {
                previewStatistics = nil
                previewSource = nil
                previewIMEXToolheads = nil
            }
        }
    }
    @Published private(set) var previewStatistics: GCodePreviewStatistics?
    @Published private(set) var previewIMEXToolheads: PreviewIMEXToolheads?
    @Published private(set) var previewSource: GCodePreviewJobSource?
    @Published var previewIsReduced = false
    @Published private(set) var previewFromFile = false
    @Published private(set) var previewBedSize: SIMD2<Float>?
    @Published var previewShowsRawBelt = false {
        didSet {
            guard oldValue != previewShowsRawBelt, gcodeGeometry?.beltFrame != nil else { return }
            if let cursor = previewToolheadMove, let geometry = displayedGCodeGeometry {
                previewToolheadPosition = geometry.position(atMove: cursor)
            }
            gcodePathNode = nil
            previewRefreshTask?.cancel()
            applyPreviewLayer()
        }
    }
    var displayedGCodeGeometry: GCodePathGeometry? {
        var geometry = gcodeGeometry
        geometry?.showRawBelt = previewShowsRawBelt
        return geometry
    }
    var previewBounds: (min: SIMD3<Float>, max: SIMD3<Float>)? { displayedGCodeGeometry?.displayBounds }
    var previewUpperLayerHeight: Float? {
        guard let belt = gcodeGeometry?.beltFrame else { return previewMaxZ }
        return belt.layerHeight(at: previewMaxZ)
    }
    @Published var objectCount: Int = 0
    @Published var objectNames: [String] = []
    @Published private(set) var objectInstanceCounts: [Int] = []
    // The C API uses -1 for the whole plate. A tap on the empty bed must
    // never turn a subsequent Delete, Cut or transform into a bulk edit.
    private enum ObjectSelection: Equatable {
        case none, all, one(Int)
    }
    @Published private var objectSelection = ObjectSelection.all

    var selectedObjectIndex: Int {
        get { if case .one(let index) = objectSelection { return index }; return -1 }
        set { objectSelection = newValue < 0 ? .all : .one(newValue) }
    }

    var allObjectsSelected: Bool { hasModel && objectSelection == .all }
    var hasObjectSelection: Bool {
        hasModel && (allObjectsSelected || objectNames.indices.contains(selectedObjectIndex))
    }

    func selectAllObjects() {
        guard hasModel else { return }
        objectSelection = .all
        lastMessage = String(localized: "Selected all objects on this plate")
    }

    private func requireObjectSelection(_ index: Int? = nil) -> Bool {
        guard index.map({ objectNames.indices.contains($0) || ($0 == -1 && allObjectsSelected) }) ?? hasObjectSelection else {
            lastMessage = String(localized: "Select an object or choose All on this plate.")
            return false
        }
        return true
    }
    @Published var boundsText: String = ""
    /// Model AABB Z (mm) for cut mid-height default
    @Published var modelMinZ: Float = 0
    @Published var modelMaxZ: Float = 0
    @Published var bedSize: SIMD2<Float> = SIMD2(220, 220)
    @Published var bedHeight: Float = 250
    /// Active process profile display name (system preset or bundled JSON id)
    @Published var activeProcessProfile: String = "process_0.20mm_Standard"
    /// Approximate solid volume from orca_session_model_info (mm³); 0 if unknown
    @Published var modelVolumeMm3: Float = 0
    /// Layer scrubber bounds in Z for Cartesian jobs and native layer IDs for belt jobs.
    @Published var previewMaxZ: Float = 100
    @Published var previewMinZ: Float = 0
    struct LayerEvent: Decodable, Identifiable, Sendable {
        let z: Double
        let kind: Int
        let filament: Int
        let text: String
        var id: Double { z }

        var title: String {
            switch kind {
            case 0: return String(localized: "Color change")
            case 1: return String(localized: "Pause")
            case 2: return String(localized: "Change to filament \(filament)")
            case 3: return String(localized: "Custom template")
            default: return String(localized: "Custom G-code")
            }
        }
    }

    @Published private(set) var layerEvents: [LayerEvent] = []

    struct LayerEditorContext: Identifiable {
        let id = UUID()
        let source: URL
        let plate: Int
        let layer: Int
        let height: Double
        let existing: LayerEvent?
        let pause: Bool
        let template: Bool
        let sequential: Bool
        let filaments: [Int]
    }

    func layerEditor(at existing: LayerEvent? = nil) -> LayerEditorContext? {
        guard let source = gcodeURL, !previewFromFile, hasModel, !sessionBusy, !sliceRunning, !presetsLoading,
              let height = previewUpperLayerHeight, height > 0 else { return nil }
        func configured(_ key: String) -> Bool {
            !(getOption(key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let selected = existing ?? layerEvents.first { abs($0.z - Double(height)) < 0.0001 }
        let z = selected?.z ?? Double(height)
        let layer = existing == nil ? previewLayers.upper + 1 : 0
        return LayerEditorContext(source: source, plate: currentPlateIndex, layer: layer, height: z, existing: selected,
            pause: configured("machine_pause_gcode"), template: configured("template_custom_gcode"),
            sequential: getOption("print_sequence") == "by object", filaments: physicalFilamentIndices)
    }

    @MainActor
    func updateLayerAction(_ context: LayerEditorContext, kind: Int, filament: Int, text: String) async -> Bool {
        #if ORCA_LINKED
        guard requireIdleSession(), let session, hasModel, !previewFromFile,
              gcodeURL == context.source, currentPlateIndex == context.plate, !text.utf8.contains(0) else {
            lastMessage = String(localized: "Reopen the layer on the current plate.")
            return false
        }
        let action: orca_layer_action_t
        switch kind {
        case -1: action = ORCA_LAYER_DELETE
        case 1: action = ORCA_LAYER_PAUSE
        case 2: action = ORCA_LAYER_FILAMENT
        case 3: action = ORCA_LAYER_TEMPLATE
        case 4: action = ORCA_LAYER_CUSTOM
        default: return false
        }
        let snapshot = undoDir().appendingPathComponent("undo_\(UUID().uuidString).3mf")
        let height = context.height
        let bits = UInt(bitPattern: session)
        sessionBusy = true
        sessionBusyMessage = String(localized: "Saving layer action…")
        defer { sessionBusy = false }
        let failure = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let s = OpaquePointer(bitPattern: bits),
                  snapshot.path.withCString({ orca_session_snapshot(s, $0) }) == 0,
                  let size = try? snapshot.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 64 else {
                return String(localized: "Could not save the Undo step. Check available storage.")
            }
            guard text.withCString({ orca_session_set_layer_action(s, height, action, Int32(filament), $0) }) == 0 else {
                return orca_session_last_error(s).map { String(cString: $0) } ?? String(localized: "Cannot edit this layer.")
            }
            return nil
        }.value
        if let failure {
            try? FileManager.default.removeItem(at: snapshot)
            lastMessage = failure
            return false
        }
        recordUndoSnapshot(snapshot, label: String(localized: "Layer action"))
        invalidateSlice()
        return true
        #else
        return false
        #endif
    }

    @Published var previewLayerHeights: [Float] = [] {
        didSet {
            previewLayers = PreviewLayerSelection(count: previewLayerHeights.count)
            previewMoveRange = nil
        }
    }
    @Published private(set) var previewLayers = PreviewLayerSelection()
    @Published private(set) var previewMoveRange: ClosedRange<Double>?

    func changePreviewLayers(_ edit: (inout PreviewLayerSelection) -> Void) {
        var next = previewLayers
        edit(&next)
        guard next != previewLayers, next.count > 0 else { return }
        // Invalidate immediately, including during the 60 ms coalescing interval.
        previewBuildTask?.cancel()
        previewGeneration = UUID()
        previewBuilding = true
        previewLayers = next
        previewMinZ = previewLayerHeights[next.lower]
        previewMaxZ = previewLayerHeights[next.upper]
        previewMoveRange = nil
        resetPreviewSequence()
        requestPreviewLayer()
    }
    @Published var gcodeZMin: Float = 0
    @Published var gcodeZMax: Float = 20
    /// Assembly explode factor (0 = collapsed layout)
    @Published var explodeFactor: Float = 0
    @Published var previewShowShell = false
    @Published var previewShowToolMarker = false {
        didSet { if !previewShowToolMarker { pauseToolheadPlayback() } }
    }
    @Published var previewShowCenterOfGravity = false
    @Published var previewHiddenTools: Set<Int> = []
    @Published var previewHiddenFilaments: Set<Int> = []
    @Published var previewHiddenFeatures: Set<String> = []
    @Published var previewEnabledMoves: Set<GCodePathGeometry.MoveKind> = [.extrude]
    @Published var previewColorMode: GCodePathGeometry.ColorMode = .feature
    @Published var previewThroughMove = Int.max
    @Published private(set) var previewBuilding = false
    @Published private(set) var previewLightweight = false
    private var previewAppearance = GCodePathGeometry.Appearance()

    func setPreviewAppearance(_ appearance: GCodePathGeometry.Appearance) {
        let previous = previewAppearance
        previewAppearance = appearance
        guard let geometry = gcodeGeometry,
              previous.glossy != appearance.glossy ||
              (previous.translucentFilaments != appearance.translucentFilaments &&
               geometry.hasTranslucentFilaments(in: previewColorMode)) else { return }
        previewRefreshTask?.cancel()
        applyPreviewLayer()
    }

    // MARK: System presets (all vendors / printers / process / filament)
    @Published private(set) var startupFinished = false
    @Published var presetsLoaded = false
    @Published var presetsLoading = false
    @Published var presetOrigins: [Int: [String: Int]] = [:]
    @Published var printerNames: [String] = []
    @Published private(set) var printerSetupCatalog = PrinterSetupCatalog()
    @Published private(set) var installedPrinterVariants = InstalledPrinterVariants.read()
    @Published var processNames: [String] = []
    @Published var filamentNames: [String] = []
    /// Parallel to printerNames
    @Published var printerVendors: [String] = []
    @Published var selectedPrinter: String = ""
    @Published var selectedProcess: String = ""
    @Published var selectedFilament: String = ""
    /// Only list process/filament marked compatible with the selected printer
    @Published var compatibleOnly: Bool = true
    /// User-saved process preset names (also in processNames after save)
    @Published var userProcessNames: [String] = []
    /// User-saved filament preset names
    @Published var userFilamentNames: [String] = []
    /// File path to machine cover / bed texture for plate logo
    @Published var bedTexturePath: String?
    @Published var printerCoverPath: String?
    /// Active calibration mode (Slic3r::CalibMode raw int); 0 = none
    @Published var calibMode: Int = 0
    @Published var calibSummary: String = ""
    /// Last mesh health report (open edges / manifold)
    @Published var meshHealthText: String = ""
    /// Painted facet overlay (support/seam/mmu/fuzzy) for SceneKit
    @Published var paintOverlayMesh: PaintMask?
    /// Facets painted in last brush stroke / fill
    @Published var lastPaintCount: Int = 0
    /// Running total for active paint kind (any non-NONE)
    @Published var paintStatsText: String = ""
    /// Brim ear count for active object (W1)
    @Published var brimEarCount: Int = 0
    /// Second object index for mesh boolean (W2); -1 = auto next/prev
    @Published var booleanOtherObjectIndex: Int = -1

    private var catalogOwner: String
    private let prefsCompatKey = "orca.compatibleOnly"
    static let prefsWizardDoneKey = "orca.configWizardDone"
    static let prefsPreferredVendorsKey = "orca.preferredVendors"
    static let prefsRegionKey = "orca.region"
    static let prefsLanguageKey = "orca.language"
    static let prefsJobHistoryKey = "orca.printHostJobHistory"

    /// Print host job history entries (host + filename + date ISO8601)
    struct JobHistoryEntry: Identifiable, Codable, Equatable {
        var id: String { "\(date)|\(host)|\(filename)" }
        var host: String
        var filename: String
        var date: String // ISO8601
        var hostType: String
    }
    @Published var jobHistory: [JobHistoryEntry] = OrcaEngine.loadJobHistory()

    // MARK: Multi-plate (slot-based; each plate stores model+config as 3MF)
    @Published private(set) var plateCount = 1
    @Published private(set) var currentPlateIndex = 0
    // Calibration is applied through Print::set_calib_params and is not a
    // print-config option. Carry it next to each native model snapshot.
    private struct CalibrationSweep {
        let mode: Int
        let start: Double
        let end: Double
        let step: Double
        var title: String? = nil
        var motion: MotionCalibrationRequest? = nil
        var pressureAdvance: PressureAdvanceRequest? = nil

        #if ORCA_LINKED
        func apply(to worker: OpaquePointer) -> Bool {
            if let motion { return motion.apply(to: worker, prepare: false) == 0 }
            if let pressureAdvance { return pressureAdvance.apply(to: worker, prepare: false).code == 0 }
            return orca_session_set_calib(worker, Int32(mode), start, end, step) == 0
        }
        #endif
    }
    private var calibration: CalibrationSweep? {
        didSet {
            calibMode = calibration?.mode ?? 0
            calibSummary = calibration.map {
                $0.title ?? Self.calibLabel(mode: $0.mode, start: $0.start, end: $0.end, step: $0.step)
            } ?? ""
        }
    }
    #if ORCA_LINKED
    private func restoreCalibration(_ saved: CalibrationSweep?, in worker: OpaquePointer) {
        if let saved, saved.apply(to: worker) {
            calibration = saved
        } else {
            _ = orca_session_clear_calib(worker)
            calibration = nil
        }
    }
    #endif
    private struct PlateSlot {
        var calibration: CalibrationSweep?
        var snapshot: URL?
        var name: String?
        var selection = ObjectSelection.all
        var undo: [UndoEntry] = []
        var redo: [UndoEntry] = []
    }
    private var plates = [PlateSlot()]

    /// Fallback bundled process JSONs if system presets fail to load
    static let bundledProcessProfiles: [(id: String, title: String)] = [
        ("process_0.20mm_Standard", "0.20 mm Standard"),
        ("process_0.16mm_Fine", "0.16 mm Fine"),
    ]

    private var session: OpaquePointer?

    var version: String {
        #if ORCA_LINKED
        if let c = orca_version_string() {
            return String(cString: c)
        }
        #endif
        return "OrcaSlicer host (engine not linked)"
    }

    var isLinked: Bool {
        #if ORCA_LINKED
        return session != nil
        #else
        return false
        #endif
    }

    let automaticProfileLoading: Bool

    init(loadSystemProfiles: Bool = true, catalogOwner: String = "") {
        automaticProfileLoading = loadSystemProfiles
        self.catalogOwner = catalogOwner
        #if ORCA_LINKED
        let res = Bundle.main.resourcePath
        session = orca_session_create(res)
        if let session, catalogOwner.withCString({ orca_session_set_catalog_owner(session, $0) }) != 0 {
            orca_session_destroy(session)
            self.session = nil
            startupFinished = true
            lastMessage = String(localized: "Could not open the printer and material catalog for this account.")
            StartupRecovery().finish()
        } else if session == nil {
            startupFinished = true
            lastMessage = "orca_session_create failed"
            StartupRecovery().finish()
        } else {
            lastMessage = "Engine ready (official libslic3r)"
            applyDefaultFFF()
            // Writable data dir for installed system vendor trees
            guard configureDataDir() else {
                startupFinished = true
                StartupRecovery().finish()
                return
            }
            if loadSystemProfiles {
                Task {
                    await loadAllSystemPresets()
                    await MainActor.run { self.startupFinished = true }
                }
            } else {
                startupFinished = true
                lastMessage = "Recovery mode: engine ready without system profiles"
                StartupRecovery().finish()
            }
        }
        // Free heavy preview caches under OS memory pressure (full profile tree is large).
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleMemoryWarning()
        }
        #else
        startupFinished = true
        lastMessage = "Build with ORCA_LINKED + liborca_engine.a"
        StartupRecovery().finish()
        #endif
    }

    // Public edits must honor worker ownership even when invoked by keyboard
    // commands or notifications rather than disabled SwiftUI controls.
    private func requireIdleSession() -> Bool {
        guard !sessionBusy, !sliceRunning, !presetsLoading else {
            lastMessage = String(localized: "Wait for the current operation to finish")
            return false
        }
        return true
    }

    #if targetEnvironment(simulator)
    /// Save and restore must run in different app processes. The restore
    /// branch only reads state established by the regular startup path.
    @MainActor
    func presetRelaunchSmokeTest(save: Bool) -> String {
        let printer = "Mobile relaunch AD5X"
        let process = "Mobile relaunch process"
        let filament = "Mobile relaunch filament"
        guard startupFinished, presetsLoaded, requireIdleSession() else { return "FAIL: presets not ready" }
        if save {
            guard selectPrinter("Flashforge AD5X 0.4 nozzle"),
                  applyConfigOption(key: "printable_height", value: "217"),
                  saveUserPrinter(name: printer),
                  applyConfigOption(key: "wall_loops", value: "5"),
                  saveUserProcess(name: process),
                  applyConfigOption(key: "filament_flow_ratio", value: "0.93"),
                  saveUserFilament(name: filament) else { return "FAIL: " + lastMessage }
        }
        guard presetOrigins[2]?[printer] == 1, selectedPrinter == printer,
              getOptionFirst("printable_height") == "217" else { return "FAIL: printer selection or printable height" }
        guard userProcessNames.contains(process), selectedProcess == process,
              getOptionFirst("wall_loops") == "5" else { return "FAIL: process selection or wall count" }
        guard userFilamentNames.contains(filament), selectedFilament == filament,
              let flow = getOptionFirst("filament_flow_ratio").flatMap(Double.init),
              abs(flow - 0.93) < 0.00001 else { return "FAIL: filament selection or flow ratio" }
        return save ? "PASS: saved personal printer, process and filament" :
            "PASS: personal printer, process, filament and edited values survived cold relaunch"
    }

    /// Run after the cold-launch preset check in a fresh simulator session.
    @MainActor
    func slicedProjectSmokeTest() async -> String {
        guard requireIdleSession(), !hasModel, plateCount == 1,
              addPrimitive(kind: 0, x: 8, y: 8, z: 8),
              await addPlate(), !hasModel, await addPlate(),
              addPrimitive(kind: 0, x: 12, y: 12, z: 12) else {
            return "FAIL: prepare batch plates · " + lastMessage
        }
        #if ORCA_BUNDLED_PLUGINS
        let defaults = UserDefaults.standard
        let insetKey = NativePostProcessing.insetEnabledKey
        let distanceKey = NativePostProcessing.insetDistanceKey
        let previousInset = defaults.object(forKey: insetKey)
        let previousDistance = defaults.object(forKey: distanceKey)
        let fuzzyKey = NativePostProcessing.fuzzyEnabledKey
        let previousFuzzy = defaults.object(forKey: fuzzyKey)
        defaults.set(false, forKey: insetKey)
        defaults.set(false, forKey: fuzzyKey)
        defer {
            defaults.set(previousInset, forKey: insetKey)
            defaults.set(previousDistance, forKey: distanceKey)
            defaults.set(previousFuzzy, forKey: fuzzyKey)
        }
        #endif
        let report = await slice(allPlates: true)
        guard slicedPlates.map(\.id) == [0, 2], slicedPlates[0].url != slicedPlates[1].url,
              slicedPlates[0].layers > 0, slicedPlates[1].layers > slicedPlates[0].layers,
              allPlateTotals.seconds > slicedPlates[1].totals.seconds,
              allPlateTotals.meters > 0, allPlateTotals.grams > slicedPlates[1].totals.grams,
              let current = gcodeURL, current == slicedPlates[1].url, !previewFromFile,
              currentPlateIndex == 2, canUndo, abs(modelVolumeMm3 - 1728) < 0.5 else {
            return "FAIL: batch outputs or active plate · " + report
        }
        #if ORCA_BUNDLED_PLUGINS
        let originalLengths = slicedPlates.map { $0.totals.meters }
        #endif
        let firstPlate = slicedPlates[0].url
        guard await loadGCode(url: firstPlate), previewFromFile, slicedPlates.count == 2,
              let allPlates = await exportAllSlicedPlates(),
              await loadGCode(url: current), !previewFromFile, let archive = await exportSlicedProject(),
              await loadSlicedArchive(url: archive), previewArchive?.plateIDs == [1],
              previewFromFile, let extracted = gcodeURL, gcodeGeometry != nil,
              FileManager.default.contentsEqual(atPath: current.path, andPath: extracted.path),
              currentPlateIndex == 2, canUndo, abs(modelVolumeMm3 - 1728) < 0.5 else {
            return "FAIL: sliced project round trip · " + lastMessage
        }
        guard await loadSlicedArchive(url: allPlates), previewArchive?.plateIDs == [1, 3],
              let extractedFirst = gcodeURL, FileManager.default.contentsEqual(atPath: firstPlate.path, andPath: extractedFirst.path),
              await loadSlicedArchive(url: allPlates, plateID: 3), previewArchive?.selectedID == 3,
              let extractedLast = gcodeURL, FileManager.default.contentsEqual(atPath: current.path, andPath: extractedLast.path)
              else { return "FAIL: all-plates archive did not preserve plate IDs and contents · " + lastMessage }
        undo()
        guard !hasModel, gcodeURL == nil, previewArchive == nil else { return "FAIL: stale preview after Undo" }
        redo()
        guard hasModel, canUndo else { return "FAIL: cannot redo after archive preview" }
        #if ORCA_BUNDLED_PLUGINS
        defaults.set(1.0, forKey: distanceKey)
        defaults.set(true, forKey: insetKey)
        #endif
        let secondReport = await slice(allPlates: true)
        guard slicedPlates.count == 2, gcodeGeometry != nil else { return "FAIL: cannot reslice after Redo · " + secondReport }
        #if ORCA_BUNDLED_PLUGINS
        guard zip(originalLengths, slicedPlates).allSatisfy({ before, plate in
            plate.totals.meters > 0 && plate.totals.meters < before
        }), abs(modelVolumeMm3 - 1728) < 0.5 else {
            return "FAIL: Inset Every Slice must reduce both cube toolpaths and preserve the source mesh"
        }
        defaults.set(false, forKey: insetKey)
        defaults.set(true, forKey: fuzzyKey)
        let fuzzyReport = await slice()
        guard let fuzzy = slicedPlates.first, fuzzy.id == 2, fuzzy.layers >= 2, gcodeGeometry != nil,
              abs(fuzzy.totals.meters - originalLengths[1]) > 0.001, abs(modelVolumeMm3 - 1728) < 0.5 else {
            return "FAIL: Fuzzy Slices must change toolpaths while preserving the source cube · " + fuzzyReport
        }
        #endif
        return "PASS: distinct batch plates, skipped empty plate, preview switch, exact sliced 3MF bytes, preserved edit history and reslice"
    }
    #endif

    /// Integration fixture only: exercise public commands under each worker
    /// owner without scheduling concurrent native access in the test itself.
    @MainActor
    func sessionGateSmokeTest() async -> String {
        #if ORCA_LINKED
        guard requireIdleSession(), let session, hasModel, objectCount > 0 else {
            return "FAIL: session ownership fixture needs a loaded, idle model"
        }
        let message = lastMessage
        defer { sessionBusy = false; sliceRunning = false; presetsLoading = false; lastMessage = message }
        func longOptionRoundTrip() -> Bool {
            let key = "machine_start_gcode"
            guard let original = readOption(key) else { return false }
            defer {
                _ = original.withCString { orca_session_set_option(session, key, $0) }
                _ = readOption(key)
            }
            let large = String(repeating: "; native option Ω ", count: 512)
            guard large.withCString({ orca_session_set_option(session, key, $0) }) == 0 else { return false }
            var expected = [CChar](repeating: 0, count: 65_536)
            guard orca_session_get_option(session, key, &expected, expected.count) == 0 else { return false }
            let serialized = String(cString: expected)
            return serialized.utf8.count > 4096 && getOption(key) == serialized
        }
        guard longOptionRoundTrip() else { return "FAIL: native long setting was truncated or could not be read" }
        func fingerprint() -> String {
            var bounds = [Float](repeating: 0, count: 6)
            let code = bounds.withUnsafeMutableBufferPointer { values in
                orca_session_model_bounds(session, values.baseAddress, values.baseAddress! + 1,
                    values.baseAddress! + 2, values.baseAddress! + 3, values.baseAddress! + 4, values.baseAddress! + 5)
            }
            var support: Int32 = 0, mmu: Int32 = 0
            _ = orca_session_paint_stats(session, 0, 0, -1, &support)
            _ = orca_session_paint_stats(session, 0, 2, -1, &mmu)
            return "\(code)|\(bounds)|\(orca_session_object_count(session))|\(hasModel)|\(meshRevision)|" +
                "\(readOption("layer_height") ?? "")|\(bedSize)|\(bedHeight)|\(support)|\(mmu)|" +
                "\(plateCount)|\(currentPlateIndex)|\(undoStack.count)|\(redoStack.count)|\(calibMode)"
        }
        let before = fingerprint()
        let height = getOption("layer_height") ?? "0.2"
        let actions: [(String, () async -> Void)] = [
            ("translate", { self.translate(dx: 100, dy: 100) }),
            ("arrange", { _ = await self.arrange(spacing: 6, allowRotation: true, alignToY: false) }),
            ("rotate", { self.rotate(axis: 2, degrees: 45) }),
            ("scale", { self.scale(factor: 2) }),
            ("mirror", { self.mirror(axis: 0) }),
            ("part", { _ = await self.editMesh(.overrideValue(object: 0, target: .part(0), key: "wall_loops", value: "7")) }),
            ("range", { _ = await self.editMesh(.heightRange(object: 0, index: -1, bounds: .init(low: 1, high: 3))) }),
            ("duplicate", { _ = await self.duplicateObject(at: 0) }),
            ("delete", { _ = await self.deleteObject(at: 0) }),
            ("clear", { self.clearPlate() }),
            ("clear with undo", { _ = await self.clearPlateWithUndo() }),
            ("primitive", { _ = self.addPrimitive(kind: 0, x: 10, y: 10, z: 10) }),
            ("text", { _ = await self.addText("Orca", fontHeight: 10, thickness: 2) }),
            ("grid", { _ = self.cloneGrid(nx: 2, ny: 2) }),
            ("config", { _ = self.applyConfigOption(key: "layer_height", value: "0.6") }),
            ("option", { self.setOption("layer_height", value: "0.6") }),
            ("bed", { self.setBedSize(width: 100, depth: 100) }),
            ("calibration", { _ = self.setCalib(mode: 6, start: 200, end: 220, step: 5) }),
            ("painting", { _ = self.paintFill(kind: .support, state: 1) }),
            ("plate", { _ = await self.addPlate() }),
            ("duplicate plate", { _ = await self.duplicateCurrentPlate() }),
            ("snapshot", { self.pushUndoSnapshot(label: "blocked-test-edit") }),
            ("undo", { self.undo() }),
            ("redo", { self.redo() })
        ]
        for owner in 0..<3 {
            sessionBusy = owner == 0; sliceRunning = owner == 1; presetsLoading = owner == 2
            guard orca_session_set_option(session, "layer_height", "0.31") == 0,
                  getOption("layer_height") == height else { return "FAIL: owned UI read entered the native configuration" }
            guard height.withCString({ orca_session_set_option(session, "layer_height", $0) }) == 0 else {
                return "FAIL: could not restore the read-isolation fixture"
            }
            for (name, action) in actions {
                await action()
                guard fingerprint() == before else { return "FAIL: \(name) modified a session owned by worker \(owner)" }
            }
        }
        sessionBusy = false; sliceRunning = false; presetsLoading = false
        guard applyConfigOption(key: "layer_height", value: height) else { return "FAIL: idle session rejects a valid edit" }
        return "PASS: public model/config/paint/plate/undo edits respect import, slice and preset ownership"
        #else
        return "FAIL: native engine is not linked"
        #endif
    }

    /// Results belong to one exact model/configuration and cannot survive an edit.
    private func invalidateSlice() {
        previewRefreshTask?.cancel()
        previewBuildTask?.cancel()
        previewGeneration = UUID()
        previewBuilding = false
        gcodeURL = nil
        slicedPlates = []
        layerEvents = []
        previewArchive = nil
        gcodeGeometry = nil
        previewLayerHeights = []
        gcodePathNode = nil
        previewIsReduced = false
        previewFromFile = false
        previewBedSize = nil
        lastSliceStatsText = ""
        lastAvgLayerTimeText = ""
        lastSliceTimeSec = 0
        lastSliceFilamentMm3 = 0
        lastSliceLayers = 0
        lastInitialLayerTimeSec = 0
        lastAvgLayerTimeSec = 0
        lastSupportMm3 = 0
        lastWipeTowerMm3 = 0
    }

    func layerPluginChanged() {
        guard requireIdleSession() else { return }
        if !previewFromFile { invalidateSlice() }
    }

    /// A memory warning must not turn a successful slice into an unsliced plate.
    /// Retain paths/file/statistics; rebuild compact lines with every move intact.
    func handleMemoryWarning() {
        pauseToolheadPlayback()
        #if ORCA_LINKED
        if let s = session, !presetsLoading, !sliceRunning, !sessionBusy {
            orca_session_purge_option_caches(s)
        }
        #endif
        let wasLightweight = previewLightweight
        previewLightweight = true
        if !wasLightweight && gcodeGeometry != nil { applyPreviewLayer() }
        lastMessage = "Memory-saving preview: all toolpaths retained"
    }

    /// Approximate app footprint (MB) for status after profile load.
    func reportMemoryMB() -> Double {
        #if canImport(UIKit)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
        #else
        return 0
        #endif
    }

    #if ORCA_LINKED
    private func configureDataDir() -> Bool {
        guard let s = session else { return false }
        let data = StartupRecovery().dataDirectory
        do {
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            guard data.path.withCString({ orca_session_set_data_dir(s, $0) }) == 0 else {
                lastMessage = "Could not configure writable engine storage"
                return false
            }
            return true
        } catch {
            lastMessage = "Could not create engine storage: \(error.localizedDescription)"
            return false
        }
    }
    #endif

    /// Install + load every vendor under Bundle/profiles via official PresetBundle.
    @MainActor
    func loadAllSystemPresets() async {
        #if ORCA_LINKED
        guard let s = session else { return }
        if presetsLoaded || presetsLoading { return }
        guard !sessionBusy, !sliceRunning else { return }
        presetsLoading = true
        let recovery = StartupRecovery()
        recovery.begin()
        defer {
            if presetsLoaded {
                do { try recovery.profilesLoaded() }
                catch { lastMessage = "Profiles loaded, but cache metadata could not be saved: \(error.localizedDescription)" }
            }
            recovery.finish()
        }
        lastMessage = "Loading all system profiles…"
        let sessionBits = UInt(bitPattern: s)
        let rc = await Task.detached(priority: .userInitiated) {
            let sess = OpaquePointer(bitPattern: sessionBits)!
            return orca_session_load_all_presets(sess)
        }.value
        if rc != 0 {
            let err = orca_session_last_error(s).map { String(cString: $0) } ?? "load failed"
            lastMessage = "System profiles rc=\(rc): \(err) — using bundled process"
            presetsLoading = false
            loadBundledProfileIfAvailable()
            return
        }
        if let variants = orca_session_printer_variants_json(s),
           let rows = try? JSONDecoder().decode([PrinterSetupCatalog.Record].self, from: Data(String(cString: variants).utf8)) {
            printerSetupCatalog = PrinterSetupCatalog(records: rows)
        }
        refreshPresetLists()
        presetsLoaded = orca_session_presets_loaded(s) != 0
        presetsLoading = false
        // Restore compatible-only filter preference
        if UserDefaults.standard.object(forKey: prefsCompatKey) != nil {
            compatibleOnly = UserDefaults.standard.bool(forKey: prefsCompatKey)
            setCompatibleOnly(compatibleOnly)
        }
        // Apply available saved profiles or runtime defaults without replacing saved names.
        let saved = PresetSelection.read(owner: catalogOwner)
        let savedPrinter = saved.printer
        var picked = false
        if !savedPrinter.isEmpty, printerNames.contains(savedPrinter) {
            picked = selectPrinter(savedPrinter, rememberSelection: false)
        }
        if !picked {
            let preferred = [
                "Voron 2.4 300 0.4 nozzle",
                "Voron 2.4 250 0.4 nozzle",
                "Bambu Lab X1 Carbon 0.4 nozzle",
                "Generic Klipper Printer 0.4 nozzle",
            ]
            for name in preferred where printerNames.contains(name) {
                if selectPrinter(name, rememberSelection: false) { picked = true; break }
            }
        }
        if !picked, let first = printerNames.first {
            _ = selectPrinter(first, rememberSelection: false)
        }
        // Restore process/filament if still in (filtered) lists
        if !saved.process.isEmpty, processNames.contains(saved.process) || userProcessNames.contains(saved.process) {
            _ = selectProcess(saved.process, rememberSelection: false)
        }
        if !saved.filament.isEmpty, filamentNames.contains(saved.filament) || userFilamentNames.contains(saved.filament) {
            _ = selectFilament(saved.filament, rememberSelection: false)
        }
        let mem = reportMemoryMB()
        lastMessage = String(
            format: "Loaded %d printers · %d process · %d filament (compat %@) · ~%.0f MB",
            printerNames.count, processNames.count, filamentNames.count,
            compatibleOnly ? "on" : "off",
            mem
        )
        #endif
    }

    #if ORCA_LINKED
    private func refreshPresetLists() {
        guard let s = session else { return }
        let pc = Int(orca_session_printer_count(s))
        var printers: [String] = []
        var vendors: [String] = []
        printers.reserveCapacity(pc)
        vendors.reserveCapacity(pc)
        for i in 0..<pc {
            if let c = orca_session_printer_name(s, Int32(i)) {
                printers.append(String(cString: c))
            }
            if let v = orca_session_printer_vendor(s, Int32(i)) {
                vendors.append(String(cString: v))
            } else {
                vendors.append("")
            }
        }
        printerNames = printers
        printerVendors = vendors

        let prc = Int(orca_session_process_count(s))
        var procs: [String] = []
        procs.reserveCapacity(prc)
        for i in 0..<prc {
            if let c = orca_session_process_name(s, Int32(i)) {
                procs.append(String(cString: c))
            }
        }
        processNames = procs

        let fc = Int(orca_session_filament_count(s))
        var fils: [String] = []
        fils.reserveCapacity(fc)
        for i in 0..<fc {
            if let c = orca_session_filament_name(s, Int32(i)) {
                fils.append(String(cString: c))
            }
        }
        filamentNames = fils

        if let c = orca_session_selected_printer(s) {
            selectedPrinter = String(cString: c)
        }
        if let c = orca_session_selected_process(s) {
            selectedProcess = String(cString: c)
            if !selectedProcess.isEmpty { activeProcessProfile = selectedProcess }
        }
        if let c = orca_session_selected_filament(s) {
            selectedFilament = String(cString: c)
        }

        let uc = Int(orca_session_user_process_count(s))
        var users: [String] = []
        users.reserveCapacity(uc)
        for i in 0..<uc {
            if let c = orca_session_user_process_name(s, Int32(i)) {
                users.append(String(cString: c))
            }
        }
        userProcessNames = users
        let ufc = Int(orca_session_user_filament_count(s))
        var ufils: [String] = []
        ufils.reserveCapacity(ufc)
        for i in 0..<ufc {
            if let c = orca_session_user_filament_name(s, Int32(i)) {
                ufils.append(String(cString: c))
            }
        }
        userFilamentNames = ufils
        var origins: [Int: [String: Int]] = [:]
        for (scope, names) in [0: procs, 1: fils, 2: printers] {
            origins[scope] = Dictionary(uniqueKeysWithValues: names.map { name in
                (name, Int(name.withCString { orca_session_preset_origin(s, Int32(scope), $0) }))
            })
        }
        presetOrigins = origins
        compatibleOnly = orca_session_get_compatible_only(s) != 0
        refreshObjectFilamentColors()
    }

    private func refreshCoverAndBedTexture() {
        guard let s = session else { return }
        var buf = [CChar](repeating: 0, count: 2048)
        if orca_session_printer_cover_path(s, &buf, buf.count) == 0 {
            printerCoverPath = String(cString: buf)
        } else {
            printerCoverPath = nil
        }
        buf = [CChar](repeating: 0, count: 2048)
        if orca_session_printer_bed_texture_path(s, &buf, buf.count) == 0 {
            bedTexturePath = String(cString: buf)
        } else {
            bedTexturePath = printerCoverPath
        }
    }
    #endif

    @discardableResult
    func selectPrinter(_ name: String, rememberSelection: Bool = true) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session, presetsLoaded else { return false }
        let rc = name.withCString { orca_session_select_printer(s, $0) }
        if rc != 0 {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "select_printer failed"
            return false
        }
        // Apply machine+process+filament → session config + bed size
        let arc = orca_session_apply_presets(s)
        if arc != 0 {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "apply_presets failed"
            return false
        }
        // Compatible process/filament lists rebuilt in C after update_compatible
        invalidateSlice()
        optionReadCache.removeAll()
        refreshPresetLists()
        selectedPrinter = name
        if let c = orca_session_selected_process(s) {
            selectedProcess = String(cString: c)
            activeProcessProfile = selectedProcess
        }
        if let c = orca_session_selected_filament(s) {
            selectedFilament = String(cString: c)
        }
        readBedSize()
        refreshCoverAndBedTexture()
        PresetSelection.remember(rememberSelection ? selectedPrinter : nil, for: .printer, owner: catalogOwner)
        lastMessage = String(
            format: "Printer: %@ · bed %d×%d · %d process · %d filament",
            name, Int(bedSize.x), Int(bedSize.y), processNames.count, filamentNames.count
        )
        return true
        #else
        return false
        #endif
    }

    @discardableResult
    func selectProcess(_ name: String, rememberSelection: Bool = true) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session, presetsLoaded else { return false }
        let rc = name.withCString { orca_session_select_process(s, $0) }
        if rc != 0 {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "select_process failed"
            return false
        }
        guard orca_session_apply_presets(s) == 0 else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "Cannot apply preset"
            return false
        }
        optionReadCache.removeAll()
        invalidateSlice()
        selectedProcess = name
        activeProcessProfile = name
        refreshPresetLists()
        readBedSize()
        PresetSelection.remember(rememberSelection ? selectedProcess : nil, for: .process, owner: catalogOwner)
        lastMessage = "Process: \(name)"
        return true
        #else
        return false
        #endif
    }

    @discardableResult
    func selectFilament(_ name: String, rememberSelection: Bool = true) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session, presetsLoaded else { return false }
        let rc = name.withCString { orca_session_select_filament(s, $0) }
        if rc != 0 {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "select_filament failed"
            return false
        }
        guard orca_session_apply_presets(s) == 0 else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "Cannot apply preset"
            return false
        }
        optionReadCache.removeAll()
        invalidateSlice()
        selectedFilament = name
        refreshObjectFilamentColors()
        PresetSelection.remember(rememberSelection ? selectedFilament : nil, for: .filament, owner: catalogOwner)
        lastMessage = "Filament: \(name)"
        return true
        #else
        return false
        #endif
    }

    func setCompatibleOnly(_ on: Bool) {
        guard requireIdleSession() else { return }
        #if ORCA_LINKED
        guard let s = session else { return }
        compatibleOnly = on
        orca_session_set_compatible_only(s, on ? 1 : 0)
        UserDefaults.standard.set(on, forKey: prefsCompatKey)
        refreshPresetLists()
        lastMessage = on
            ? "Compatible process/filament only"
            : "Showing all process/filament profiles"
        #endif
    }

    /// Save the current printer settings in the native preset catalog.
    @discardableResult
    func saveUserPrinter(name: String) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let session, presetsLoaded else {
            lastMessage = String(localized: "Load the printer catalog before saving a preset.")
            return false
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let rc = trimmed.withCString { orca_session_save_user_printer(session, $0) }
        guard rc == 0 else {
            lastMessage = orca_session_last_error(session).map { String(cString: $0) }
                ?? String(localized: "Could not save the printer preset.")
            return false
        }
        invalidateSlice()
        refreshPresetLists()
        readBedSize()
        refreshCoverAndBedTexture()
        PresetSelection.remember(selectedPrinter, for: .printer, owner: catalogOwner)
        lastMessage = String(localized: "Saved printer preset “\(selectedPrinter)”.")
        return true
        #else
        return false
        #endif
    }

    /// Persist current process settings as a user preset (Documents/…/user_presets/process).
    @discardableResult
    func saveUserProcess(name: String) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastMessage = "Enter a name for the user process"
            return false
        }
        let rc = trimmed.withCString { orca_session_save_user_process(s, $0) }
        if rc != 0 {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "save user process failed"
            return false
        }
        invalidateSlice()
        refreshPresetLists()
        activeProcessProfile = selectedProcess
        PresetSelection.remember(selectedProcess, for: .process, owner: catalogOwner)
        lastMessage = "Saved user process “\(trimmed)”"
        return true
        #else
        return false
        #endif
    }

    /// Persist current filament settings as user preset (Documents/…/user_presets/filament).
    @discardableResult
    func saveUserFilament(name: String) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            lastMessage = "Enter a name for the user filament"
            return false
        }
        let rc = trimmed.withCString { orca_session_save_user_filament(s, $0) }
        if rc != 0 {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "save user filament failed"
            return false
        }
        invalidateSlice()
        refreshPresetLists()
        PresetSelection.remember(selectedFilament, for: .filament, owner: catalogOwner)
        lastMessage = "Saved user filament “\(trimmed)”"
        return true
        #else
        return false
        #endif
    }

    /// Export current DynamicPrintConfig to Documents (or given URL) as JSON.
    @discardableResult
    func exportConfigJSON(to url: URL? = nil) -> URL? {
        guard requireIdleSession() else { return nil }
        #if ORCA_LINKED
        guard let s = session else {
            lastMessage = "No session"
            return nil
        }
        let dest: URL
        if let url {
            dest = url
        } else {
            let name = selectedProcess.isEmpty ? "OrcaConfig" : selectedProcess
                .replacingOccurrences(of: "/", with: "-")
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            dest = docs.appendingPathComponent("OrcaSlicer/exports/\(name).json")
            try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let rc = dest.path.withCString { orca_session_export_config(s, $0) }
        if rc != 0 {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "export config failed"
            return nil
        }
        lastMessage = "Exported config → \(dest.lastPathComponent)"
        return dest
        #else
        lastMessage = "Not linked"
        return nil
        #endif
    }

    @MainActor
    func importCloudProfiles(_ profiles: [OrcaCloudProfile], owner: String, adoptedIDs: Set<String> = []) async -> Bool {
        guard !owner.isEmpty, owner == catalogOwner else { return false }
        guard !sessionBusy, !presetsLoading, !sliceRunning, startupFinished else { return false }
        #if ORCA_LINKED
        guard let session else { return false }
        sessionBusyMessage = "Importing…"
        sessionBusy = true
        defer { sessionBusy = false }
        do {
            let records = try profiles.map { profile -> [String: Any] in
                var record = try profile.record()
                if !profile.ownerID.isEmpty { record["user_id"] = profile.ownerID }
                record["adopt_local"] = adoptedIDs.contains(profile.id)
                return record
            }
            let data = try JSONSerialization.data(withJSONObject: records)
            let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
            try data.write(to: path, options: .atomic)
            defer { try? FileManager.default.removeItem(at: path) }
            let bits = UInt(bitPattern: session)
            let result = await Task.detached(priority: .userInitiated) {
                path.path.withCString { path in owner.withCString { owner in
                    orca_session_import_cloud_presets(OpaquePointer(bitPattern: bits)!, path, owner)
                } }
            }.value
            let diagnostic = orca_session_last_error(session).flatMap { error -> String? in
                let text = String(cString: error)
                return text.isEmpty ? nil : text
            }
            refreshPresetLists()
            guard result >= 0 else {
                lastMessage = diagnostic ?? "Cloud preset import failed"
                return false
            }
            let imported = String(localized: "Imported \(result) cloud printer, filament and process presets.")
            lastMessage = diagnostic.map { imported + " " + $0 } ?? imported
            return true
        } catch { lastMessage = error.localizedDescription; return false }
        #else
        return false
        #endif
    }

    func exportLocalCloudProfiles(owner: String) throws -> [OrcaCloudProfile] {
        #if ORCA_LINKED
        guard !owner.isEmpty, owner == catalogOwner,
              let session, !sessionBusy, !presetsLoading, !sliceRunning else { throw OrcaCloudError.unavailable }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: path) }
        guard path.path.withCString({ orca_session_export_user_profiles(session, $0) }) >= 0,
              let records = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [[String: Any]] else {
            throw OrcaCloudError.invalidResponse
        }
        return try records.map(OrcaCloudProfile.init(record:))
        #else
        throw OrcaCloudError.unavailable
        #endif
    }

    /// Catalog imports preserve preset type/inheritance. Untyped session JSON is
    /// a settings overlay; it must not become a printer merely because it has IDs.
    @MainActor
    @discardableResult
    func importConfigJSON(url: URL, asUserPreset kind: Int? = nil) async -> Bool {
        guard !sessionBusy, !presetsLoading, !sliceRunning else { return false }
        #if ORCA_LINKED
        guard let s = session else { return false }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let dest = copyToTemp(url) else { return false }
        sessionBusyMessage = "Importing…"
        sessionBusy = true
        defer { sessionBusy = false }
        let bits = UInt(bitPattern: s)
        do {
            let (result, catalog) = try await Task.detached(priority: .userInitiated) { () throws -> (Int32, Bool) in
                let session = OpaquePointer(bitPattern: bits)!
                let catalog = try DocumentImportStore.isPresetCatalog(dest)
                let result = dest.path.withCString { path -> Int32 in
                    if catalog { return orca_session_import_preset_catalog(session, path) }
                    if let kind { return orca_session_import_user_preset(session, path, Int32(kind)) }
                    return orca_session_import_config(session, path)
                }
                return (result, catalog)
            }.value
            guard catalog ? result > 0 : result == 0 else {
                lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "Settings import failed"
                return false
            }
            refreshPresetLists()
            if catalog {
                lastMessage = String(localized: "Imported \(result) presets. Select them in Process settings.")
            } else if let kind {
                if kind == 0, let selected = orca_session_selected_process(s) {
                    selectedProcess = String(cString: selected)
                    activeProcessProfile = selectedProcess
                    PresetSelection.remember(selectedProcess, for: .process, owner: catalogOwner)
                } else if kind == 1, let selected = orca_session_selected_filament(s) {
                    selectedFilament = String(cString: selected)
                    PresetSelection.remember(selectedFilament, for: .filament, owner: catalogOwner)
                }
                lastMessage = String(localized: "Imported user preset from \(url.lastPathComponent).")
            } else {
                invalidateSlice()
                readBedSize()
                lastMessage = String(localized: "Imported settings from \(url.lastPathComponent).")
            }
            return true
        } catch { lastMessage = error.localizedDescription; return false }
        #else
        return false
        #endif
    }

    // MARK: - Mesh / object ops (G14)

    @discardableResult
    func cloneGrid(nx: Int, ny: Int, spacingMm: Float = 15) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return false }
        let idx = selectedObjectIndex >= 0 ? selectedObjectIndex : 0
        let rc = orca_session_clone_grid(s, Int32(idx), Int32(nx), Int32(ny), spacingMm)
        if rc < 0 {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "clone_grid failed"
            return false
        }
        refreshObjectList()
        refreshMesh()
        refreshBounds()
        refreshModelInfo()
        lastMessage = "Clone grid \(nx)×\(ny) → \(objectCount) objects"
        return true
        #else
        return false
        #endif
    }

    @discardableResult
    func refreshMeshHealth() -> Bool {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return false }
        return readMeshHealth()
    }

    private func readMeshHealth() -> Bool {
        #if ORCA_LINKED
        guard let s = session, hasModel else {
            meshHealthText = ""
            return false
        }
        let idx = selectedObjectIndex >= 0 ? Int32(selectedObjectIndex) : Int32(-1)
        var facets: Int32 = 0, openEdges: Int32 = 0, parts: Int32 = 0
        var vol: Float = 0
        let rc = orca_session_mesh_stats(s, idx, &facets, &openEdges, &parts, &vol)
        if rc != 0 {
            meshHealthText = orca_session_last_error(s).map { String(cString: $0) } ?? "stats failed"
            return false
        }
        if openEdges == 0 {
            meshHealthText = "Manifold · \(facets) facets · \(parts) part(s)"
        } else {
            meshHealthText = "Non-manifold · \(openEdges) open edges · \(facets) facets"
        }
        lastMessage = meshHealthText
        return true
        #else
        return false
        #endif
    }

    var showsInstalledPrinterVariants: Bool {
        installedPrinterVariants != nil && !printerSetupCatalog.vendors.isEmpty
    }

    var savedPrinterName: String? {
        let name = PresetSelection.read(owner: catalogOwner).printer
        return printerNames.contains(name) ? name : nil
    }

    func updateCatalogOwner(_ owner: String) -> Bool {
        guard startupFinished, !sessionBusy, !sliceRunning, !presetsLoading else { return false }
        if owner == catalogOwner { return true }
        #if ORCA_LINKED
        guard let session, owner.withCString({ orca_session_set_catalog_owner(session, $0) }) == 0 else {
            lastMessage = String(localized: "Could not switch the preset catalog.")
            return false
        }
        #endif
        catalogOwner = owner
        filamentNameReadCache.removeAll()
        #if ORCA_LINKED
        if presetsLoaded {
            // Do not reapply unrelated print settings to a project already on the bed.
            refreshPresetLists()
            activeProcessProfile = selectedProcess
            refreshCoverAndBedTexture()
        }
        #endif
        return true
    }

    func saveInstalledPrinterVariants(_ keys: Set<PrinterVariantKey>?) {
        InstalledPrinterVariants.write(keys)
        installedPrinterVariants = keys
    }

    /// Printers for a vendor (empty vendor = all). Optional search filter.
    func filteredPrinters(vendor: String?, search: String) -> [String] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return printerNames.enumerated().compactMap { idx, name in
            if let vendor, !vendor.isEmpty {
                let v = idx < printerVendors.count ? printerVendors[idx] : ""
                if v.caseInsensitiveCompare(vendor) != .orderedSame { return nil }
            }
            if !q.isEmpty && !name.lowercased().contains(q) { return nil }
            return name
        }
    }

    func filteredProcesses(search: String) -> [String] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return processNames }
        return processNames.filter { $0.lowercased().contains(q) }
    }

    func filteredFilaments(search: String) -> [String] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return filamentNames }
        return filamentNames.filter { $0.lowercased().contains(q) }
    }

    deinit {
        previewPlaybackTask?.cancel()
        #if ORCA_LINKED
        if let s = session { orca_session_destroy(s) }
        #endif
    }

    #if ORCA_LINKED
    @discardableResult
    private func setOptionRaw(_ key: String, _ value: String) -> Int32 {
        guard let s = session else { return -1 }
        let rc = key.withCString { k in
            value.withCString { v in
                orca_session_set_option(s, k, v)
            }
        }
        if rc == 0 { invalidateSlice() }
        return rc
    }
    #endif

    private func applyDefaultFFF() {
        #if ORCA_LINKED
        // Minimal printer defaults must agree with upstream's extrusion-mode validation.
        _ = setOptionRaw("use_relative_e_distances", "1")
        _ = setOptionRaw("layer_change_gcode", "G92 E0")
        _ = setOptionRaw("layer_height", "0.2")
        _ = setOptionRaw("wall_loops", "2")
        _ = setOptionRaw("sparse_infill_density", "15%")
        _ = setOptionRaw("filament_diameter", "1.75")
        _ = setOptionRaw("nozzle_diameter", "0.4")
        _ = setOptionRaw("printable_area", "0x0,220x0,220x220,0x220")
        _ = setOptionRaw("printable_height", "250")
        bedSize = SIMD2(220, 220)
        bedHeight = 250
        readBedSize()
        #endif
    }

    func refreshBedSize() {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return }
        readBedSize()
    }

    func setCollisionVolumesRequested(_ requested: Bool) {
        collisionVolumesRequested = requested
        if !requested {
            publishCollisionVolumePreview(nil)
        } else if !sessionBusy && !sliceRunning && !presetsLoading {
            refreshCollisionVolumePreview()
        }
    }

    private func publishCollisionVolumePreview(_ preview: CollisionVolumePreview?) {
        guard preview != collisionVolumePreview else { return }
        collisionVolumeRevision += 1
        collisionVolumePreview = preview
    }

    private func refreshCollisionVolumePreview() {
        #if ORCA_LINKED
        guard collisionVolumesRequested else { return }
        guard let session, let raw = orca_session_collision_volume_preview_json(session),
              let preview = try? JSONDecoder().decode(CollisionVolumePreview.self, from: Data(String(cString: raw).utf8)),
              !preview.indices.isEmpty else {
            publishCollisionVolumePreview(nil)
            return
        }
        publishCollisionVolumePreview(preview)
        #endif
    }

    private func readBedSize() {
        #if ORCA_LINKED
        guard let s = session else { return }
        var w: Float = 220, d: Float = 220, h: Float = 250
        if orca_session_bed_size(s, &w, &d, &h) == 0 {
            bedSize = SIMD2(w, d)
            bedHeight = h
        }
        refreshCollisionVolumePreview()
        #endif
    }

    func refreshObjectList() {
        #if ORCA_LINKED
        guard let s = session, hasModel else {
            objectNames = []
            objectCount = 0
            objectInstanceCounts = []
            return
        }
        let n = Int(orca_session_object_count(s))
        objectCount = n
        var names: [String] = []
        for i in 0..<n {
            if let c = orca_session_object_name(s, Int32(i)) {
                let name = String(cString: c)
                names.append(name.isEmpty ? "Object \(i + 1)" : name)
            } else {
                names.append("Object \(i + 1)")
            }
        }
        objectNames = names
        objectInstanceCounts = (0..<n).map { max(0, Int(orca_session_object_instance_count(s, Int32($0)))) }
        if selectedObjectIndex >= n {
            selectedObjectIndex = n > 0 ? 0 : -1
        }
        #endif
    }

    /// Load first available bundled process profile (Standard preferred, then Fine).
    func loadBundledProfileIfAvailable() {
        let candidates = Self.bundledProcessProfiles.map(\.id) + [
            "0.20mm Standard",
            "0.16mm Fine",
        ]
        for name in candidates {
            if loadProcessProfile(name) {
                return
            }
        }
    }

    /// Load a bundled process JSON by resource name (no extension).
    /// Re-applies bed defaults after load because process profiles omit printable_area.
    @discardableResult
    func loadProcessProfile(_ resourceName: String) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session else { return false }
        guard let url = Bundle.main.url(forResource: resourceName, withExtension: "json") else {
            return false
        }
        let rc = url.path.withCString { orca_session_load_config(s, $0) }
        if rc == 0 {
            // Preserve current bed if already set; otherwise apply FFF defaults including bed
            let w = bedSize.x, d = bedSize.y, h = bedHeight
            // Process profiles may wipe unrelated keys — reassert nozzle/filament + bed
            _ = setOptionRaw("filament_diameter", "1.75")
            _ = setOptionRaw("nozzle_diameter", "0.4")
            setBedSize(width: w, depth: d, height: h)
            activeProcessProfile = resourceName
            // setBedSize updates lastMessage — restore profile load status
            lastMessage = "Loaded process profile: \(resourceName)"
            return true
        } else {
            let err = orca_session_last_error(s).map { String(cString: $0) } ?? "?"
            lastMessage = "Profile \(resourceName) rc=\(rc): \(err)"
            return false
        }
        #else
        return false
        #endif
    }

    func loadConfig(url: URL) -> String {
        guard requireIdleSession() else { return lastMessage }
        #if ORCA_LINKED
        guard let s = session else { return "No session" }
        let rc = url.path.withCString { orca_session_load_config(s, $0) }
        if rc != 0 {
            let err = orca_session_last_error(s).map { String(cString: $0) } ?? "error"
            lastMessage = "load_config rc=\(rc): \(err)"
            return lastMessage
        }
        invalidateSlice()
        readBedSize()
        lastMessage = "Loaded config \(url.lastPathComponent)"
        return lastMessage
        #else
        return "Not linked"
        #endif
    }

    /// Copy security-scoped URL into temp for the C engine.
    private func copyToTemp(_ url: URL) -> URL? {
        do {
            if DocumentImportStore.models.owns(url) { return url }
            return try DocumentImportStore.temporary.copy(url)
        } catch {
            lastMessage = "Copy failed: \(error.localizedDescription)"
            return nil
        }
    }

    /// Load model, replacing the plate (default).
    func loadModel(url: URL) -> String {
        loadModel(url: url, append: false)
    }

    /// Add model onto the plate without clearing existing objects.
    func addModel(url: URL) -> String {
        loadModel(url: url, append: true)
    }

    func loadModel(url: URL, append: Bool) -> String {
        guard requireIdleSession() else { return lastMessage }
        lastModelImportSucceeded = false
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard let dest = copyToTemp(url) else { return lastMessage }

        #if ORCA_LINKED
        guard let s = session else {
            lastMessage = "No session"
            return lastMessage
        }
        let rc: Int32 = dest.path.withCString { path in
            if append {
                return orca_session_add_model(s, path)
            } else {
                return orca_session_load_model(s, path)
            }
        }
        return finishModelImport(url: url, append: append, rc: rc)
        #else
        modelName = url.lastPathComponent + " (engine not linked)"
        hasModel = false
        lastMessage = "Engine not linked"
        return lastMessage
        #endif
    }

    /// The document inbox owns these files, so native parsing can run off the UI
    /// thread while controls and memory-pressure native cache mutation are paused.
    @MainActor
    func loadDocumentModel(url: URL, append: Bool, includeSettings: Bool = true) async -> Bool {
        guard !sessionBusy, !presetsLoading, !sliceRunning else { return false }
        sessionBusyMessage = "Importing…"
        sessionBusy = true
        lastModelImportSucceeded = false
        defer { sessionBusy = false }
        #if ORCA_LINKED
        guard let session else { lastMessage = "No session"; return false }
        let openProject = !append && includeSettings && url.pathExtension.lowercased() == "3mf"
        let directory = openProject ? platesDir.appendingPathComponent("open-" + UUID().uuidString, isDirectory: true) : nil
        let bits = UInt(bitPattern: session)
        let result: (Int32, OpenedProjectPlates?)
        do {
            result = try await Task.detached(priority: .userInitiated) { () throws -> (Int32, OpenedProjectPlates?) in
                let worker = OpaquePointer(bitPattern: bits)!
                if let directory {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    let code = url.path.withCString { input in
                        directory.path.withCString { orca_session_open_project(worker, input, $0) }
                    }
                    guard code == 0, let text = orca_session_opened_plates_json(worker) else { return (code, nil) }
                    let opened = try JSONDecoder().decode(OpenedProjectPlates.self, from: Data(String(cString: text).utf8))
                    return (code, opened)
                }
                let code = url.path.withCString {
                    if append && !includeSettings { return orca_session_add_model_geometry(worker, $0) }
                    return append ? orca_session_add_model(worker, $0) : orca_session_load_model(worker, $0)
                }
                return (code, nil)
            }.value
        } catch {
            if let directory { discardProjectFiles([directory]) }
            lastMessage = error.localizedDescription
            return false
        }
        if result.0 == 0 && !append {
            // Only drop the old history after native loading succeeds. A
            // rejected archive must leave the current project editable.
            replaceImportedSlots(directory: directory, layout: result.1)
        }
        if let directory, result.1 == nil { discardProjectFiles([directory]) }
        _ = finishModelImport(url: url, append: append, rc: result.0)
        if let layout = result.1 {
            let name = layout.plates[layout.active].name
            if !name.isEmpty { modelName = name }
            lastMessage = String(localized: "Opened \(plateCount) plates from \(url.lastPathComponent). Showing plate \(currentPlateIndex + 1).")
        }
        return lastModelImportSucceeded
        #else
        lastMessage = "Engine not linked"
        return false
        #endif
    }

    #if ORCA_LINKED
    private func finishModelImport(url: URL, append: Bool, rc: Int32) -> String {
        guard let s = session else { return "No session" }
        if rc != 0 {
            let err = orca_session_last_error(s).map { String(cString: $0) } ?? "error"
            lastMessage = "\(append ? "add" : "load")_model rc=\(rc): \(err)"
            return lastMessage
        }
        lastModelImportSucceeded = true
        if !append { restoreCalibration(nil, in: s) }
        modelName = append
            ? "\(objectCount + 1) objects · last \(url.lastPathComponent)"
            : url.lastPathComponent
        hasModel = true
        let is3MF = url.pathExtension.lowercased() == "3mf"
        // 3MF projects already store world transforms + print config — do not re-center.
        if append {
            _ = orca_session_arrange(s)
        } else if !is3MF {
            _ = orca_session_center_on_bed(s)
        }
        refreshObjectList()
        refreshMesh()
        refreshBounds()
        refreshModelInfo()
        readBedSize()
        gcodeURL = nil
        gcodePathNode = nil
        gcodeGeometry = nil
        previewLayerHeights = []
        if let notice = orca_session_import_notice(s) {
            lastMessage = String(cString: notice)
        } else if is3MF && !append {
            lastMessage = "Opened project \(url.lastPathComponent) · \(objectCount) object(s) · config restored"
        } else {
            lastMessage = "Loaded \(url.lastPathComponent) · \(objectCount) object(s) · mesh ready"
        }
        return lastMessage
    }
    #endif

    @Published var previewToolheadPosition: SCNVector3?
    @Published var smoothToolheadMovement = true
    @Published private(set) var previewToolheadMove: Double?
    @Published private(set) var previewPlaybackRunning = false
    @Published var previewPlaybackRate = 1.0
    private var previewPlaybackTask: Task<Void, Never>?

    func resetPreviewSequence() {
        pauseToolheadPlayback()
        previewThroughMove = .max
        previewToolheadMove = nil
        previewToolheadPosition = nil
    }

    func pauseToolheadPlayback() {
        previewPlaybackTask?.cancel()
        previewPlaybackTask = nil
        previewPlaybackRunning = false
    }

    func playToolhead() {
        guard let range = previewMoveRange, range.lowerBound < range.upperBound else { return }
        pauseToolheadPlayback()
        let start = range.lowerBound, end = range.upperBound
        let cursor = previewToolheadMove ?? start
        updateToolhead(to: cursor < start || cursor >= end ? start : cursor)
        previewPlaybackRunning = true
        previewPlaybackTask = Task { @MainActor [weak self] in
            var timestamp = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
                guard let self, self.previewPlaybackRunning, let geometry = self.gcodeGeometry else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if self.previewBuilding { timestamp = now; continue }
                let elapsed = min(0.25, max(0, now - timestamp))
                timestamp = now
                let next = min(end, geometry.advanceToolhead(from: self.previewToolheadMove ?? start,
                    seconds: elapsed * self.previewPlaybackRate))
                self.updateToolhead(to: next)
                if next >= end { self.pauseToolheadPlayback(); return }
            }
        }
    }

    private func updateToolhead(to value: Double) {
        guard let geometry = displayedGCodeGeometry, value.isFinite else { return }
        guard let range = previewMoveRange else { return }
        let cursor = max(range.lowerBound, min(value, range.upperBound))
        previewThroughMove = max(0, Int(cursor))
        previewToolheadMove = cursor
        previewShowToolMarker = true
        previewToolheadPosition = geometry.position(atMove: cursor)
    }

    func scrubToolhead(to value: Double) {
        pauseToolheadPlayback()
        updateToolhead(to: value)
    }

    func setToolheadScrubbing(_ editing: Bool) {
        if editing { pauseToolheadPlayback() }
    }

    func stepToolhead(_ direction: Int) {
        guard let range = previewMoveRange else { return }
        let cursor = previewToolheadMove ?? range.upperBound
        scrubToolhead(to: max(-1, direction > 0 ? floor(cursor) + 1 : ceil(cursor) - 1))
    }

    private var previewFirstExtrusionPosition: Double?

    var canExportPreviewToolpaths: Bool {
        guard let first = previewFirstExtrusionPosition else { return false }
        return gcodeURL != nil && !previewBuilding && previewEnabledMoves.contains(.extrude) &&
            (previewToolheadMove ?? .infinity) > first
    }

    @MainActor
    func exportPreviewToolpaths() async throws -> [URL] {
        guard canExportPreviewToolpaths, let geometry = displayedGCodeGeometry, let url = gcodeURL else {
            throw ToolpathOBJExport.ExportError.noExtrusions
        }
        let plate = slicedPlates.first { $0.url == url }
        let name: String
        if let archive = previewArchive {
            let title = archive.url.deletingPathExtension().deletingPathExtension().lastPathComponent
            name = "\(title)_plate_\(archive.selectedID)_toolpaths"
        } else if !previewFromFile || plate != nil {
            name = "plate_\((plate?.id ?? currentPlateIndex) + 1)_toolpaths"
        } else {
            name = "\(url.deletingPathExtension().lastPathComponent)_toolpaths"
        }
        let lower = min(previewMinZ, previewMaxZ), upper = max(previewMinZ, previewMaxZ)
        let hidden = previewHiddenFeatures, tools = previewHiddenTools, filaments = previewHiddenFilaments
        let cursor = previewToolheadMove, through = cursor == nil ? previewThroughMove : Int.max
        let mode = previewColorMode
        return try await Task.detached(priority: .userInitiated) {
            try geometry.exportToolpaths(named: name, minZ: lower, maxZ: upper,
                hiddenFeatures: hidden, hiddenTools: tools, hiddenFilaments: filaments,
                throughMove: through, cursor: cursor, colorMode: mode)
        }.value
    }

    private var previewRefreshTask: Task<Void, Never>?

    func requestPreviewLayer() {
        previewRefreshTask?.cancel()
        previewRefreshTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 60_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            self?.applyPreviewLayer()
        }
    }

    private var previewBuildTask: Task<(SCNNode, ClosedRange<Double>?, Double?), Never>?
    private var previewGeneration = UUID()

    /// Build CPU geometry away from UIKit's event/termination thread. A cancelled
    /// slider build must never replace a newer result or a different project's slice.
    func applyPreviewLayer() {
        previewBuildTask?.cancel()
        let generation = UUID()
        previewGeneration = generation
        guard let geo = displayedGCodeGeometry else {
            previewFirstExtrusionPosition = nil
            gcodePathNode = nil
            previewBuilding = false
            return
        }
        let lo = min(previewMinZ, previewMaxZ), hi = max(previewMinZ, previewMaxZ)
        let hidden = previewHiddenFeatures, moves = previewEnabledMoves
        let tools = previewHiddenTools, filaments = previewHiddenFilaments
        let through = previewToolheadMove != nil ? Int.max : previewThroughMove
        let mode = previewColorMode
        let toolMarker = previewShowToolMarker && previewIMEXToolheads?.hasParallelCarriages != true
        let cog = previewShowCenterOfGravity
        let lightweight = previewLightweight || geo.moveCount > 250_000
        let appearance = previewAppearance
        previewBuilding = true
        let work = Task.detached(priority: .userInitiated) {
            let filtered = geo.filtered(minZ: lo, maxZ: hi, hiddenFeatures: hidden,
                enabledMoves: moves, hiddenTools: tools, hiddenFilaments: filaments, throughMove: through, cancelled: { Task.isCancelled })
            // Derive the physical cursor range on the worker, independent of visibility
            // filters. A single layer must be scrubbable across the entire slider.
            let range = geo.moveRange(minZ: lo, maxZ: hi, cancelled: { Task.isCancelled })
            let node = filtered.makeNode(color: .white, colorMode: mode, showToolMarker: toolMarker,
                showCenterOfGravity: cog, lightweight: lightweight, glossy: appearance.glossy,
                translucentFilaments: appearance.translucentFilaments, trackCursor: true,
                cursorSource: geo, cancelled: { Task.isCancelled })
            return (node, range, filtered.firstSolidExtrusionPosition(cancelled: { Task.isCancelled }))
        }
        previewBuildTask = work
        Task { @MainActor [weak self] in
            let (node, range, firstExtrusion) = await work.value
            guard let self, self.previewGeneration == generation, !work.isCancelled else { return }
            self.previewMoveRange = range
            self.previewFirstExtrusionPosition = firstExtrusion
            self.gcodePathNode = node
            self.previewBuilding = false
        }
    }

    #if targetEnvironment(simulator) && !ORCA_LINKED && ORCA_LAYOUT_SMOKE
    @MainActor
    func installLayoutSmokeModel(_ model: MeshGeometry) {
        modelName = "Synthetic overhang"
        objectNames = ["Synthetic overhang"]
        objectInstanceCounts = [1]
        objectCount = 1
        mesh = model
        objectMeshes = [model]
        hasModel = true
        selectedObjectIndex = 0
        modelMinZ = model.min.z
        modelMaxZ = model.max.z
        meshRevision += 1
    }
    #endif

    @Published private(set) var meshRevision = 0
    private var prepareObjectLabelCache: [PrepareObjectLabel]?

    var prepareObjectLabels: [PrepareObjectLabel] {
        if let prepareObjectLabelCache { return prepareObjectLabelCache }
        #if ORCA_LINKED
        guard let session, hasModel, !sessionBusy, !sliceRunning, !presetsLoading else { return [] }
        var labels: [PrepareObjectLabel] = []
        var xyz = [Float](repeating: 0, count: 3)
        for (objectIndex, name) in objectNames.enumerated() {
            guard objectMeshes.indices.contains(objectIndex), objectMeshes[objectIndex].vertexCount > 0,
                  objectInstanceCounts.indices.contains(objectIndex) else { continue }
            let copies = objectInstanceCounts[objectIndex]
            for instanceIndex in 0..<copies {
                guard orca_session_object_instance_center(session, Int32(objectIndex), Int32(instanceIndex), &xyz) == 0 else { continue }
                let title = copies > 1
                    ? String(localized: "\(name) (\(instanceIndex + 1))", comment: "Name and copy number of a model on the plate")
                    : name
                labels.append(PrepareObjectLabel(objectIndex: objectIndex, instanceIndex: instanceIndex,
                    title: title, center: SIMD3(xyz[0], xyz[1], xyz[2])))
            }
        }
        prepareObjectLabelCache = labels
        return labels
        #else
        return []
        #endif
    }

    func refreshMesh() {
        prepareObjectLabelCache = nil
        meshRevision += 1
        invalidateSlice()
        // Imported projects, undo, mesh edits and instance transforms can all
        // change the world-space annotation geometry.
        defer { refreshFilamentPaint() }
        #if ORCA_LINKED
        guard let s = session, hasModel else {
            mesh = nil
            objectMeshes = []
            return
        }
        // SceneKit draws per-object geometry. Avoid a second combined
        // export of every vertex and triangle just to frame the camera.
        let n = Int(orca_session_object_count(s))
        var per: [MeshGeometry] = []
        per.reserveCapacity(max(n, 0))
        for oi in 0..<n {
            var oPos: UnsafeMutablePointer<Float>?
            var oIdx: UnsafeMutablePointer<UInt32>?
            var ov: Int = 0, oiCount: Int = 0
            let orc = orca_session_export_object_mesh(s, Int32(oi), &oPos, &ov, &oIdx, &oiCount)
            defer {
                if let p = oPos { orca_free(p) }
                if let i = oIdx { orca_free(i) }
            }
            guard orc == 0, let oPos, let oIdx, ov > 0, oiCount > 0 else {
                per.append(MeshGeometry(positions: [], indices: [], min: .zero, max: .zero))
                continue
            }
            let pos = Array(UnsafeBufferPointer(start: oPos, count: ov * 3))
            let ind = Array(UnsafeBufferPointer(start: oIdx, count: oiCount))
            var omin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var omax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
            for i in 0..<ov {
                let p = SIMD3(pos[i * 3], pos[i * 3 + 1], pos[i * 3 + 2])
                omin = min(omin, p)
                omax = max(omax, p)
            }
            per.append(MeshGeometry(positions: pos, indices: ind, min: omin, max: omax))
        }
        objectMeshes = per
        if per.count == 1 {
            mesh = per[0].vertexCount > 0 ? per[0] : nil
        } else if let first = per.first(where: { $0.vertexCount > 0 }) {
            var low = first.min, high = first.max
            for part in per where part.vertexCount > 0 {
                low = min(low, part.min)
                high = max(high, part.max)
            }
            mesh = MeshGeometry(positions: [], indices: [], min: low, max: high)
        } else {
            mesh = nil
        }
        refreshObjectFilamentColors()
        #endif
    }

    func selectObject(at index: Int) {
        let count = max(objectCount, objectMeshes.count)
        guard index >= 0, index < count else {
            clearSelection()
            return
        }
        // Keep selection if already selected (re-tap empty bed or Deselect chip to clear).
        // Do NOT toggle-off on re-tap — iOS fires a tap after drag and was wiping selection.
        selectedObjectIndex = index
        let name = objectNames.indices.contains(index) ? objectNames[index] : "Object \(index + 1)"
        lastMessage = "Selected \(name) · tap empty plate or Deselect to clear"
    }

    func clearSelection() {
        objectSelection = .none
        lastMessage = "Nothing selected · tap an object to select"
    }

    func refreshBounds() {
        #if ORCA_LINKED
        guard let s = session, hasModel else {
            boundsText = ""
            modelMinZ = 0
            modelMaxZ = 0
            return
        }
        var minx: Float = 0, miny: Float = 0, minz: Float = 0
        var maxx: Float = 0, maxy: Float = 0, maxz: Float = 0
        if orca_session_model_bounds(s, &minx, &miny, &minz, &maxx, &maxy, &maxz) == 0 {
            modelMinZ = minz
            modelMaxZ = maxz
            boundsText = String(
                format: "BB %.1f×%.1f×%.1f mm",
                maxx - minx, maxy - miny, maxz - minz
            )
        }
        #endif
    }

    /// object count + optional volume via orca_session_model_info
    func refreshModelInfo() {
        #if ORCA_LINKED
        guard let s = session, hasModel else {
            modelVolumeMm3 = 0
            return
        }
        var count: Int32 = 0
        var vol: Float = 0
        if orca_session_model_info(s, &count, &vol) == 0 {
            objectCount = Int(count)
            modelVolumeMm3 = vol
        } else {
            modelVolumeMm3 = 0
        }
        #endif
    }

    func setOption(_ key: String, value: String) {
        guard requireIdleSession() else { return }
        #if ORCA_LINKED
        guard let s = session else { return }
        let rc = key.withCString { k in
            value.withCString { v in
                orca_session_set_option(s, k, v)
            }
        }
        if rc == 0 {
            invalidateSlice()
            switch key {
            case "bed_exclude_volumes", "bed_exclude_volume_mode", "extruder_bed_exclude_volumes",
                 "extruder_offset", "master_extruder_id", "nozzle_diameter", "printable_height",
                 "extruder_colour", "filament_colour", "filament_map", "filament_map_mode":
                refreshCollisionVolumePreview()
            default: break
            }
            lastMessage = "set \(key)=\(value)"
        } else {
            let err = orca_session_last_error(s).map { String(cString: $0) } ?? "unknown"
            lastMessage = "Failed to set \(key)=\(value): \(err)"
        }
        #else
        lastMessage = "Not linked"
        #endif
    }

    /// index -1 = all objects; default uses selectedObjectIndex
    func translate(dx: Float, dy: Float, dz: Float = 0, index: Int? = nil, recordUndo: Bool = true) {
        guard requireIdleSession(), requireObjectSelection(index) else { return }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return }
        // Prefer explicit index from drag; fall back to selection. Never silently no-op on bad index.
        var idx = index ?? selectedObjectIndex
        if idx < 0 {
            // The user targets the whole plate.
            idx = -1
        } else if idx >= objectCount && objectCount > 0 {
            idx = 0
        }
        if recordUndo { pushUndoSnapshot(label: "move") }
        let rc = orca_session_translate_object(s, Int32(idx), dx, dy, dz)
        if rc == 0 {
            // Keep selection on the moved object
            if idx >= 0 { selectedObjectIndex = idx }
            refreshMesh()
            refreshBounds()
            refreshModelInfo()
            lastMessage = String(format: "Moved Δ(%.1f, %.1f) mm · obj %@", dx, dy,
                                 idx < 0 ? "all" : "\(idx + 1)")
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "translate failed"
        }
        #endif
    }

    enum TransformTarget: Hashable {
        case object, copy(Int), part(Int)

        var isCopy: Bool {
            if case .copy = self { return true }
            return false
        }
    }

    enum NumericTransform {
        case move(Float, Float, Float), rotate(Int, Float), scale(Float, Float, Float)
    }

    /// One Undo step for one numeric edit. Linked copies share solid volumes.
    @MainActor
    func applyTransform(_ operation: NumericTransform, target: TransformTarget) -> Bool {
        guard requireIdleSession(), requireObjectSelection(), hasModel else { return false }
        #if ORCA_LINKED
        guard let session else { return false }
        let object = selectedObjectIndex
        if target == .object {
            let revision = meshRevision
            switch operation {
            case let .move(x, y, z): translate(dx: x, dy: y, dz: z)
            case let .rotate(axis, angle): rotate(axis: axis, degrees: angle)
            case let .scale(x, y, z): scale(x: x, y: y, z: z)
            }
            return meshRevision != revision
        }
        guard objectNames.indices.contains(object) else {
            lastMessage = String(localized: "Select an object first.")
            return false
        }
        let copy: Int, part: Int
        switch target {
        case .object: return false
        case .copy(let i): (copy, part) = (i, -1)
        case .part(let i): (copy, part) = (-1, i)
        }
        let kind: orca_transform_operation_t, axis: Int, values: (Float, Float, Float)
        switch operation {
        case let .move(x, y, z): (kind, axis, values) = (ORCA_TRANSFORM_MOVE, 0, (x, y, z))
        case let .rotate(a, angle): (kind, axis, values) = (ORCA_TRANSFORM_ROTATE, a, (angle, 0, 0))
        case let .scale(x, y, z): (kind, axis, values) = (ORCA_TRANSFORM_SCALE, 0, (x, y, z))
        }
        guard let snapshot = writeSnapshotFile(session: session, prefix: "undo") else {
            lastMessage = String(localized: "Could not save the Undo step. Check available storage.")
            return false
        }
        let status = orca_session_transform_selection(session, Int32(object), Int32(copy), Int32(part), kind,
                                                       Int32(axis), Double(values.0), Double(values.1), Double(values.2))
        guard status == 0 else {
            try? FileManager.default.removeItem(at: snapshot)
            lastMessage = orca_session_last_error(session).map { String(cString: $0) } ?? String(localized: "Transform failed.")
            return false
        }
        let label = copy >= 0 ? String(localized: "Copy \(copy + 1)") : String(localized: "Part \(part + 1)")
        recordUndoSnapshot(snapshot, label: label)
        clearPaintOverlay()
        refreshMesh()
        refreshBounds()
        refreshModelInfo()
        lastMessage = String(localized: "Transformed \(label)")
        return true
        #else
        return false
        #endif
    }

    func rotateZ(degrees: Float, index: Int? = nil) {
        rotate(axis: 2, degrees: degrees, index: index)
    }

    /// axis: 0=X, 1=Y, 2=Z
    func rotate(axis: Int, degrees: Float, index: Int? = nil) {
        guard requireIdleSession(), requireObjectSelection(index) else { return }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return }
        pushUndoSnapshot(label: "rotate")
        let idx = Int32(index ?? selectedObjectIndex)
        let rc = orca_session_rotate_object_axis(s, idx, Int32(axis), degrees)
        if rc == 0 {
            refreshMesh(); refreshBounds(); refreshModelInfo()
            let ax = ["X", "Y", "Z"][max(0, min(2, axis))]
            lastMessage = String(format: "Rotated %@ %.0f°", ax, degrees)
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "rotate failed"
        }
        #endif
    }

    /// axis: 0=X, 1=Y, 2=Z
    func mirror(axis: Int, index: Int? = nil) {
        guard requireIdleSession(), requireObjectSelection(index) else { return }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return }
        pushUndoSnapshot(label: "mirror")
        let idx = Int32(index ?? selectedObjectIndex)
        let rc = orca_session_mirror_object(s, idx, Int32(axis))
        if rc == 0 {
            refreshMesh(); refreshBounds(); refreshModelInfo()
            let ax = ["X", "Y", "Z"][max(0, min(2, axis))]
            lastMessage = "Mirrored \(ax)"
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "mirror failed"
        }
        #endif
    }

    func scale(x: Float, y: Float, z: Float, index: Int? = nil) {
        guard requireIdleSession(), requireObjectSelection(index) else { return }
        #if ORCA_LINKED
        guard let s = session, hasModel, [x, y, z].allSatisfy({ $0.isFinite && $0 > 0 }) else { return }
        pushUndoSnapshot(label: "scale")
        let rc = orca_session_scale_object_axes(s, Int32(index ?? selectedObjectIndex), x, y, z)
        if rc == 0 {
            refreshMesh(); refreshBounds(); refreshModelInfo()
            lastMessage = "Scaled selection"
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "Scale failed"
        }
        #endif
    }

    @discardableResult
    func addPrimitive(kind: Int, x: Float, y: Float, z: Float) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session else { return false }
        pushUndoSnapshot(label: "add-primitive")
        let index = orca_session_add_primitive(s, Int32(kind), x, y, z)
        guard index >= 0 else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "Invalid primitive dimensions"
            return false
        }
        hasModel = true
        selectedObjectIndex = Int(index)
        explodeFactor = 0
        refreshObjectList(); refreshMesh(); refreshBounds(); refreshModelInfo()
        lastMessage = "Added primitive"
        return true
        #else
        return false
        #endif
    }

    func scale(factor: Float, index: Int? = nil) {
        guard requireIdleSession(), requireObjectSelection(index) else { return }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return }
        pushUndoSnapshot(label: "scale")
        let idx = Int32(index ?? selectedObjectIndex)
        let rc = orca_session_scale_object(s, idx, factor)
        if rc == 0 {
            refreshMesh(); refreshBounds(); refreshModelInfo()
            lastMessage = String(format: "Scaled ×%.2f", factor)
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "scale failed"
        }
        #endif
    }

    func scaleToFit(marginMm: Float = 5, index: Int? = nil) {
        guard requireIdleSession(), requireObjectSelection(index) else { return }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return }
        pushUndoSnapshot(label: "scale-to-fit")
        let idx = Int32(index ?? selectedObjectIndex)
        let rc = orca_session_scale_to_fit(s, idx, marginMm)
        if rc == 0 {
            refreshMesh(); refreshBounds(); refreshModelInfo()
            lastMessage = "Scaled to fit bed"
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "scale_to_fit failed"
        }
        #endif
    }

    func autoOrient(index: Int? = nil) {
        guard requireIdleSession(), requireObjectSelection(index) else { return }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return }
        pushUndoSnapshot(label: "auto-orient")
        let idx = Int32(index ?? selectedObjectIndex)
        let rc = orca_session_orient_object(s, idx)
        if rc == 0 {
            refreshMesh(); refreshBounds(); refreshModelInfo()
            lastMessage = "Auto-oriented"
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "orient failed"
        }
        #endif
    }

    func centerOnBed() {
        guard requireIdleSession() else { return }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return }
        if orca_session_center_on_bed(s) == 0 {
            refreshMesh(); refreshBounds(); refreshModelInfo()
            lastMessage = "Centered on bed"
        }
        #endif
    }

    @MainActor
    func arrange(spacing: Float, allowRotation: Bool, alignToY: Bool) async -> Bool {
        guard requireIdleSession() else { return false }
        return await editMesh(.arrange(spacing: spacing, allowRotation: allowRotation, alignToY: alignToY))
    }

    /// factor 0 = collapse, 1+ = explode (wx assembly explode lite)
    func explode(factor: Float, spacingMm: Float = 25) {
        _ = explodeObjects(factor: factor, spacingMm: spacingMm)
    }

    // MARK: Host job history (wx send queue lite)
    private static let hostHistoryKey = "orca.host.jobHistory"
    @Published var hostJobHistory: [String] = UserDefaults.standard.stringArray(forKey: OrcaEngine.hostHistoryKey) ?? []

    func recordHostJob(host: String, file: String, hostType: String = "") {
        let line = "\(ISO8601DateFormatter().string(from: Date())) · \(host) · \(file)"
        var h = hostJobHistory
        h.insert(line, at: 0)
        if h.count > 40 { h = Array(h.prefix(40)) }
        hostJobHistory = h
        UserDefaults.standard.set(h, forKey: Self.hostHistoryKey)
        // Also structured history for Device tab detail
        appendJobHistory(host: host, filename: file, hostType: hostType)
    }

    func clearHostJobHistory() {
        hostJobHistory = []
        UserDefaults.standard.removeObject(forKey: Self.hostHistoryKey)
        clearJobHistory()
    }

    // MARK: First-run wizard prefs (language / region / vendors / last printer)
    static let wizardDoneKey = "orca.wizard.done"
    static var wizardCompleted: Bool {
        get {
            UserDefaults.standard.bool(forKey: wizardDoneKey)
                || UserDefaults.standard.bool(forKey: prefsWizardDoneKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: wizardDoneKey)
            UserDefaults.standard.set(newValue, forKey: prefsWizardDoneKey)
        }
    }

    static var preferredVendors: [String] {
        get {
            UserDefaults.standard.stringArray(forKey: prefsPreferredVendorsKey)
                ?? UserDefaults.standard.stringArray(forKey: "orca.wizard.vendors")
                ?? []
        }
        set {
            UserDefaults.standard.set(newValue, forKey: prefsPreferredVendorsKey)
            UserDefaults.standard.set(newValue, forKey: "orca.wizard.vendors")
        }
    }

    static var appLanguage: String {
        get { UserDefaults.standard.string(forKey: prefsLanguageKey) ?? "en" }
        set { UserDefaults.standard.set(newValue, forKey: prefsLanguageKey) }
    }

    static var appRegion: String {
        get { UserDefaults.standard.string(forKey: prefsRegionKey) ?? "International" }
        set { UserDefaults.standard.set(newValue, forKey: prefsRegionKey) }
    }

    var maximumProjectFilaments: Int {
        #if ORCA_LINKED
        return Int(orca_max_project_filaments())
        #else
        return 64
        #endif
    }

    var maximumPaintFilaments: Int {
        #if ORCA_LINKED
        return Int(orca_max_paint_filaments())
        #else
        return 32
        #endif
    }

    private static func filamentColors(from text: String?) -> [String] {
        let colors = (text ?? "#009688").split(separator: ";").map(String.init)
        return colors.isEmpty ? ["#009688"] : colors
    }

    var projectFilamentColors: [String] { Self.filamentColors(from: getOption("filament_colour")) }

    @discardableResult
    func setProjectFilamentColor(_ index: Int, hex: String) -> Bool {
        var colors = projectFilamentColors
        guard colors.indices.contains(index) else { return false }
        colors[index] = hex
        let ok = applyConfigOption(key: "filament_colour", value: colors.joined(separator: ";"))
        if ok { refreshObjectFilamentColors() }
        return ok
    }

    @discardableResult
    func addProjectFilament() -> Bool {
        #if ORCA_LINKED
        guard let session, !sessionBusy, !sliceRunning, !presetsLoading else { return false }
        let result = orca_session_add_project_filament(session)
        lastMessage = result == 0 ? "Filament added" :
            (orca_session_last_error(session).map { String(cString: $0) } ?? "Cannot add filament")
        if result == 0 { refreshObjectFilamentColors(); invalidateSlice() }
        return result == 0
        #else
        return false
        #endif
    }

    @Published private(set) var objectFilamentColors: [UIColor] = []
    @Published private(set) var projectDisplayColors: [UIColor] = []
    @Published private(set) var projectGradientSwatches: [[String]] = []
    private var gradientSwatchConfig: [String?] = []

    func filamentSwatch(_ index: Int, colors: [String]) -> [String] {
        if projectGradientSwatches.indices.contains(index), !projectGradientSwatches[index].isEmpty {
            return projectGradientSwatches[index]
        }
        return [colors.indices.contains(index) ? colors[index] : "#009688"]
    }

    static func previewMixedFilamentSwatch(colors: [String], weights: [Int], range: String?, curve: String) -> [String] {
        #if ORCA_LINKED
        guard colors.count == weights.count else { return [] }
        let ratios = weights.map(Int32.init)
        let encoded = colors.joined(separator: ";")
        return ratios.withUnsafeBufferPointer { ratios in
            encoded.withCString { colors in
                curve.withCString { curve in
                    func decode(_ range: UnsafePointer<CChar>?) -> [String] {
                        guard let raw = orca_mixed_filament_swatch_json(colors, ratios.baseAddress, ratios.count, range, curve) else {
                            return []
                        }
                        return (try? JSONDecoder().decode([String].self, from: Data(String(cString: raw).utf8))) ?? []
                    }
                    if let range { return range.withCString(decode) }
                    return decode(nil)
                }
            }
        }
        #else
        return []
        #endif
    }

    private func refreshFilamentGradientSwatches() {
        #if ORCA_LINKED
        guard let session else { return }
        let keys = ["filament_colour", "filament_is_mixed", "filament_mixed_components", "filament_mixed_gradient",
                    "filament_mixed_gradient_curve", "filament_mixed_gradient_range"]
        let config = keys.map(readOption)
        guard config != gradientSwatchConfig,
              let raw = orca_session_filament_gradient_swatches_json(session),
              let swatches = try? JSONDecoder().decode([[String]].self, from: Data(String(cString: raw).utf8)) else { return }
        gradientSwatchConfig = config
        projectGradientSwatches = swatches
        #endif
    }


    private func refreshObjectFilamentColors() {
        let colors = Self.filamentColors(from: readOption("filament_colour"))
        projectDisplayColors = colors.map(FilamentColor.uiColor)
        refreshFilamentGradientSwatches()
        refreshCollisionVolumePreview()
        filamentPaintRevision += 1
        objectFilamentColors = objectNames.indices.map { index in
            let slot = max(0, (Int(readObjectOption(index: index, key: "extruder") ?? "1") ?? 1) - 1)
            return FilamentColor.uiColor(colors[min(slot, colors.count - 1)])
        }
    }

    var physicalFilamentIndices: [Int] {
        let flags = (getOption("filament_is_mixed") ?? "").split(separator: ",").map(String.init)
        return projectFilamentColors.indices.filter { $0 >= flags.count || flags[$0] != "1" }
    }

    struct MixedGradientEdit {
        let enabled: Bool
        let range: String
        let curve: String
        let perPart: Bool
    }

    struct GradientAnchor: Decodable, Equatable {
        var x: Double
        var y: Double
        var incoming: Double?
        var outgoing: Double?
    }

    struct GradientCurve: Decodable {
        let points: [GradientAnchor]
        let samples: [Double]
    }

    func gradientCurve(_ encoded: String) -> GradientCurve? {
        #if ORCA_LINKED
        guard let raw = encoded.withCString({ orca_gradient_curve_json($0) }) else { return nil }
        return try? JSONDecoder().decode(GradientCurve.self, from: Data(String(cString: raw).utf8))
        #else
        return nil
        #endif
    }

    func gradientCurveString(_ points: [GradientAnchor]) -> String? {
        #if ORCA_LINKED
        let anchors = points.map { orca_gradient_anchor_t(x: $0.x, y: $0.y,
            m_in: $0.incoming ?? .nan, m_out: $0.outgoing ?? .nan) }
        guard let raw = anchors.withUnsafeBufferPointer({ orca_gradient_curve_encode($0.baseAddress, $0.count) }) else { return nil }
        return String(cString: raw)
        #else
        return nil
        #endif
    }

    func gradientCurveSample(_ encoded: String, at position: Double) -> Double? {
        #if ORCA_LINKED
        let value = encoded.withCString { orca_gradient_curve_sample($0, position) }
        return value.isFinite ? value : nil
        #else
        return nil
        #endif
    }

    var mixedGradientBounds: ClosedRange<Double> {
        #if ORCA_LINKED
        var lower = 0.1, upper = 0.9
        orca_mixed_gradient_limits(&lower, &upper)
        return lower...upper
        #else
        return 0.1...0.9
        #endif
    }

    func addMixedFilament(components: [Int], ratios: [Int], gradient: Bool, reverse: Bool, perPart: Bool,
                          gradientEdit: MixedGradientEdit? = nil) -> Bool {
        #if ORCA_LINKED
        guard let session, !sessionBusy, !sliceRunning, !presetsLoading, components.count == ratios.count else { return false }
        let ids = components.map { Int32($0 + 1) }, weights = ratios.map(Int32.init)
        let result = ids.withUnsafeBufferPointer { ids in
            weights.withUnsafeBufferPointer { weights in
                if let gradientEdit {
                    return gradientEdit.range.withCString { range in gradientEdit.curve.withCString { curve in
                        orca_session_add_mixed_gradient(session, ids.baseAddress, weights.baseAddress, ids.count,
                            gradientEdit.enabled ? 1 : 0, range, curve, gradientEdit.perPart ? 1 : 0)
                    } }
                }
                return orca_session_add_mixed_filament(session, ids.baseAddress, weights.baseAddress, ids.count,
                    gradient ? 1 : 0, reverse ? 1 : 0, perPart ? 1 : 0)
            }
        }
        lastMessage = result == 0 ? "Mixed filament added" :
            (orca_session_last_error(session).map { String(cString: $0) } ?? "Cannot add mixed filament")
        if result == 0 { refreshObjectFilamentColors(); invalidateSlice() }
        return result == 0
        #else
        return false
        #endif
    }

    struct MixedFilamentInfo: Decodable {
        let components: [Int]
        let ratios: [Double]
        let gradient: Bool
        let range: String
        let curve: String
        let perPart: Bool
    }

    func mixedFilamentInfo(_ slot: Int) -> MixedFilamentInfo? {
        #if ORCA_LINKED
        guard let session, !sessionBusy, !sliceRunning, !presetsLoading else { return nil }
        guard let text = orca_session_mixed_filament_json(session, Int32(slot)) else {
            lastMessage = orca_session_last_error(session).map { String(cString: $0) } ?? "Cannot read mixed filament"
            return nil
        }
        do { return try JSONDecoder().decode(MixedFilamentInfo.self, from: Data(String(cString: text).utf8)) }
        catch { lastMessage = error.localizedDescription; return nil }
        #else
        return nil
        #endif
    }

    func updateMixedFilament(_ slot: Int, components: [Int]? = nil, ratios: [Int], gradientMode: Int, perPart: Bool,
                             gradientEdit: MixedGradientEdit? = nil) -> Bool {
        #if ORCA_LINKED
        guard let session, !sessionBusy, !sliceRunning, !presetsLoading else { return false }
        let weights = ratios.map(Int32.init)
        let result = weights.withUnsafeBufferPointer { weights in
            if let gradientEdit {
                let ids = (components ?? []).map { Int32($0 + 1) }
                return ids.withUnsafeBufferPointer { ids in
                    gradientEdit.range.withCString { range in gradientEdit.curve.withCString { curve in
                        orca_session_edit_mixed_gradient(session, Int32(slot), components == nil ? nil : ids.baseAddress,
                            ids.count, weights.baseAddress, weights.count, gradientEdit.enabled ? 1 : 0,
                            range, curve, gradientEdit.perPart ? 1 : 0)
                    } }
                }
            }
            if let components {
                let ids = components.map { Int32($0 + 1) }
                return ids.withUnsafeBufferPointer {
                    orca_session_replace_mixed_components(session, Int32(slot), $0.baseAddress, $0.count,
                        weights.baseAddress, weights.count, Int32(gradientMode), perPart ? 1 : 0)
                }
            }
            return orca_session_update_mixed_filament(session, Int32(slot), weights.baseAddress, weights.count,
                Int32(gradientMode), perPart ? 1 : 0)
        }
        if result == 0 {
            refreshObjectFilamentColors(); invalidateSlice()
            lastMessage = "Updated mixed filament \(slot + 1)"
        } else { lastMessage = orca_session_last_error(session).map { String(cString: $0) } ?? "Cannot update mixed filament" }
        return result == 0
        #else
        return false
        #endif
    }

    var extruderCount: Int {
        max(1, (getOption("nozzle_diameter") ?? "0.4").split(separator: ",").count)
    }

    func filamentSlotName(_ slot: Int) -> String {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return filamentNameReadCache[slot] ?? "" }
        #if ORCA_LINKED
        guard let s = session, let c = orca_session_filament_slot_name(s, Int32(slot)) else { return "" }
        let name = String(cString: c)
        filamentNameReadCache[slot] = name
        return name
        #else
        return ""
        #endif
    }

    @discardableResult
    func setFilamentSlot(_ slot: Int, name: String) -> Bool {
        #if ORCA_LINKED
        guard let s = session, !sessionBusy, !sliceRunning, !presetsLoading else { return false }
        let rc = name.withCString { orca_session_set_filament_slot(s, Int32(slot), $0) }
        if rc == 0 {
            if slot == 0 { selectedFilament = name }
            invalidateSlice()
            refreshPresetLists()
            if slot == 0 { PresetSelection.remember(selectedFilament, for: .filament, owner: catalogOwner) }
            lastMessage = "Slot \(slot + 1): \(name)"
            return true
        }
        lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "set filament slot failed"
        return false
        #else
        return false
        #endif
    }

    // MARK: Recent files
    private static let recentKey = "orca.recent.models"
    @Published private(set) var recentModelPaths = RecentProjectFiles.shared.entries(
        UserDefaults.standard.stringArray(forKey: OrcaEngine.recentKey) ?? [])

    func rememberRecent(url: URL) {
        guard let key = RecentProjectFiles.shared.key(for: url) else { return }
        let list = RecentProjectFiles.shared.entries([key] + recentModelPaths)
        recentModelPaths = list
        UserDefaults.standard.set(list, forKey: Self.recentKey)
    }

    func forgetRecent(_ key: String? = nil) {
        if let key { recentModelPaths.removeAll { $0 == key } }
        else { recentModelPaths = [] }
        UserDefaults.standard.set(recentModelPaths, forKey: Self.recentKey)
    }

    @discardableResult
    func duplicateObject(at index: Int) async -> Bool {
        guard requireIdleSession() else { return false }
        return await editMesh(.duplicate(index))
    }

    @discardableResult
    func duplicateSelected() async -> Bool {
        guard requireIdleSession(), requireObjectSelection() else { return false }
        return await editMesh(.duplicate(selectedObjectIndex >= 0 ? selectedObjectIndex : nil))
    }

    enum ModelClipboardAction: Sendable {
        case cut, copy, paste
    }

    private enum ModelClipboardContents { case objects, part }
    @Published private var modelClipboardContents: ModelClipboardContents?

    var canPasteModel: Bool {
        switch modelClipboardContents {
        case .objects: true
        case .part: objectNames.indices.contains(selectedObjectIndex)
        case nil: false
        }
    }

    /// The persistent native session owns copied geometry across plates. Only
    /// Cut and Paste edit the destination and need an Undo snapshot.
    @MainActor
    @discardableResult
    func editModelClipboard(_ action: ModelClipboardAction, target: TransformTarget = .object) async -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let session else { return false }
        guard action == .paste ? canPasteModel : hasObjectSelection else {
            lastMessage = String(localized: "Select model geometry to edit the clipboard.")
            return false
        }

        let selection: (copy: Int, part: Int)
        switch target {
        case .object: selection = (-1, -1)
        case .copy(let index): selection = (index, -1)
        case .part(let index): selection = (-1, index)
        }
        guard let object = Int32(exactly: selectedObjectIndex), let instance = Int32(exactly: selection.copy),
              let part = Int32(exactly: selection.part) else {
            lastMessage = String(localized: "The selected model geometry is unavailable.")
            return false
        }
        let snapshot = action == .copy ? nil : undoSnapshotURL(prefix: "clipboard")
        let bits = UInt(bitPattern: session)
        sessionBusy = true
        sessionBusyMessage = String(localized: "Updating model clipboard…")
        defer { sessionBusy = false }

        let result = await Task.detached(priority: .userInitiated) {
            let worker = OpaquePointer(bitPattern: bits)!
            if let snapshot, !Self.writeUndoSnapshot(session: worker, to: snapshot) {
                return (code: Int32(-1), error: String(localized: "Could not save an Undo step. Check available storage."))
            }
            let code: Int32
            if action == .paste {
                code = orca_session_paste_model_selection(worker, object)
            } else {
                code = orca_session_capture_model_selection(worker, object, instance, part, action == .cut ? 1 : 0)
            }
            if code < 0, let snapshot { try? FileManager.default.removeItem(at: snapshot) }
            let error = orca_session_last_error(worker).map { String(cString: $0) } ?? ""
            return (code: code, error: error)
        }.value

        guard result.code >= 0 else {
            lastMessage = result.error.isEmpty ? String(localized: "Could not edit the model clipboard.") : result.error
            return false
        }
        if action != .paste { modelClipboardContents = part >= 0 ? .part : .objects }
        if let snapshot {
            let label = action == .cut ? String(localized: "Cut model selection") : String(localized: "Paste model selection")
            recordUndoSnapshot(snapshot, label: label)
            selectedObjectIndex = action == .paste ? Int(result.code) : -1
            refreshObjectList()
            hasModel = objectCount > 0
            if hasModel {
                if modelName == nil { modelName = objectNames.first }
            } else {
                modelName = nil
                restoreCalibration(nil, in: session)
            }
            explodeFactor = 0
            clearPaintOverlay()
            refreshMesh()
            refreshBounds()
            refreshModelInfo()
        }
        switch action {
        case .cut: lastMessage = String(localized: "Cut model selection")
        case .copy: lastMessage = String(localized: "Copied model selection")
        case .paste: lastMessage = String(localized: "Pasted model selection")
        }
        return true
        #else
        return false
        #endif
    }

    @discardableResult
    func deleteObject(at index: Int) async -> Bool {
        guard requireIdleSession() else { return false }
        return await editMesh(.delete(index))
    }

    @discardableResult
    func deleteSelected() async -> Bool {
        guard requireIdleSession(), requireObjectSelection() else { return false }
        if selectedObjectIndex >= 0 { return await editMesh(.delete(selectedObjectIndex)) }
        return await clearPlateWithUndo()
    }

    @discardableResult
    func clearPlateWithUndo() async -> Bool {
        guard requireIdleSession() else { return false }
        if !hasModel { return true }
        return await editMesh(.clearPlate)
    }

    func clearPlate() {
        guard requireIdleSession() else { return }
        #if ORCA_LINKED
        guard let s = session else { return }
        _ = orca_session_clear_model(s)
        restoreCalibration(nil, in: s)
        hasModel = false
        modelName = nil
        objectNames = []
        objectCount = 0
        objectInstanceCounts = []
        modelVolumeMm3 = 0
        selectedObjectIndex = -1
        refreshMesh()
        clearPaintOverlay()
        refreshBounds()
        lastMessage = "Plate cleared"
        #endif
    }

    /// Common bed sizes (mm) — prefers orca_session_set_printable_area, falls back to options
    func setBedSize(width: Float, depth: Float, height: Float = 250) {
        guard requireIdleSession() else { return }
        #if ORCA_LINKED
        guard let s = session else { return }
        let rc = orca_session_set_printable_area(s, width, depth, height)
        if rc != 0 {
            // Fallback for older engine binaries without set_printable_area
            let area = String(format: "0x0,%.0fx0,%.0fx%.0f,0x%.0f", width, width, depth, depth)
            _ = setOptionRaw("printable_area", area)
            _ = setOptionRaw("printable_height", String(format: "%.0f", height))
        }
        invalidateSlice()
        readBedSize()
        lastMessage = String(
            format: "Bed %.0f×%.0f×%.0f mm",
            bedSize.x, bedSize.y, bedHeight
        )
        #endif
    }

    func getOption(_ key: String) -> String? {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return optionReadCache[key] }
        return readOption(key)
    }

    // Call only while idle or after this owner's native task has completed.
    private func readOption(_ key: String) -> String? {
        #if ORCA_LINKED
        guard let s = session else { return nil }
        let value = key.withCString { k in
            NativeOptionReader.read { buffer, count in orca_session_get_option(s, k, buffer, count) }
        }
        guard let value else { return nil }
        optionReadCache[key] = value
        return value
        #else
        return nil
        #endif
    }

    // MARK: - Full settings browser (print_config_def + session values)

    func postProcessingScripts() -> [String] {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return [] }
        #if ORCA_LINKED
        guard let session else { return [] }
        return (0..<orca_session_post_process_count(session)).compactMap { index in
            orca_session_post_process_script(session, index).map { String(cString: $0) }
        }
        #else
        return []
        #endif
    }

    /// Snapshot of DynamicPrintConfig keys for the searchable browser.
    /// Enum choice lists are loaded lazily via `enumChoices(for:)` to save RAM.
    func allConfigOptions() -> [ConfigOptionEntry] {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return [] }
        #if ORCA_LINKED
        guard let s = session else { return [] }
        let n = Int(orca_session_option_count(s))
        guard n > 0 else { return [] }
        var out: [ConfigOptionEntry] = []
        out.reserveCapacity(n)
        for i in 0..<n {
            guard let ck = orca_session_option_key(s, Int32(i)) else { continue }
            let key = String(cString: ck)
            var scope: Int32 = -1
            let mode = key.withCString { orca_session_option_presentation($0, &scope) }
            guard mode >= 0, mode <= 2, scope >= 0 else { continue }
            var type: Int32 = 6
            var labelBuf = [CChar](repeating: 0, count: 256)
            var catBuf = [CChar](repeating: 0, count: 128)
            var sideBuf = [CChar](repeating: 0, count: 64)
            _ = key.withCString { k in
                orca_session_option_info(
                    s, k, &type,
                    &labelBuf, labelBuf.count,
                    &catBuf, catBuf.count,
                    &sideBuf, sideBuf.count
                )
            }
            let label = String(cString: labelBuf)
            let category = String(cString: catBuf)
            let sidetext = String(cString: sideBuf)
            let value = getOption(key) ?? ""
            // Defer enum choice materialization — hundreds of keys × N labels was costly
            out.append(ConfigOptionEntry(
                key: key,
                scope: Int(scope),
                mode: Int(mode),
                label: label.isEmpty ? key : label,
                category: category,
                sidetext: sidetext,
                type: ConfigOptionEntry.Kind(rawValue: Int(type)) ?? .other,
                value: value,
                enumChoices: [],
                supportsObjectOverride: key.withCString { orca_object_option_supported($0) == 1 },
                supportsPartOverride: key.withCString { orca_override_supported(1, $0) == 1 }
            ))
        }
        return out
        #else
        return []
        #endif
    }

    /// Read help lazily instead of retaining every desktop tooltip in the catalog.
    func optionHelp(_ key: String) -> String? {
        #if ORCA_LINKED
        return key.withCString { orca_option_tooltip($0).map { String(cString: $0) } }
        #else
        return nil
        #endif
    }

    /// Load enum serialize keys for one option (call when user expands an enum row).
    func enumChoices(for key: String) -> [ProcessEnumChoice] {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return [] }
        #if ORCA_LINKED
        guard let s = session else { return [] }
        let ec = Int(key.withCString { orca_session_option_enum_count(s, $0) })
        guard ec > 0 else { return [] }
        var enums: [ProcessEnumChoice] = []
        enums.reserveCapacity(ec)
        for j in 0..<ec {
            let vk = key.withCString { orca_session_option_enum_value(s, $0, Int32(j)) }
                .map { String(cString: $0) } ?? ""
            let lb = key.withCString { orca_session_option_enum_label(s, $0, Int32(j)) }
                .map { String(cString: $0) } ?? vk
            if !vk.isEmpty {
                enums.append(ProcessEnumChoice(key: vk, label: lb.isEmpty ? vk : lb))
            }
        }
        return enums
        #else
        return []
        #endif
    }

    /// Apply option; returns true on success. Updates lastMessage with engine error text.
    @discardableResult
    func applyConfigOption(key: String, value: String) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session else {
            lastMessage = "No session"
            return false
        }
        let rc = key.withCString { k in
            value.withCString { v in
                orca_session_set_option(s, k, v)
            }
        }
        if rc == 0 {
            invalidateSlice()
            lastMessage = "set \(key)=\(value)"
            return true
        }
        let err = orca_session_last_error(s).map { String(cString: $0) } ?? "unknown"
        lastMessage = "Failed to set \(key)=\(value): \(err)"
        return false
        #else
        lastMessage = "Not linked"
        return false
        #endif
    }

    // MARK: - Calibration (official CalibMode via Print::set_calib_params)

    /// Set calibration sweep for next slice. mode matches CalibMode enum.
    @discardableResult
    func setCalib(mode: Int, start: Double, end: Double, step: Double) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session else {
            lastMessage = "No session"
            return false
        }
        let rc = orca_session_set_calib(s, Int32(mode), start, end, step)
        if rc != 0 {
            let err = orca_session_last_error(s).map { String(cString: $0) } ?? "error"
            lastMessage = "set_calib rc=\(rc): \(err)"
            return false
        }
        invalidateSlice()
        calibration = CalibrationSweep(mode: mode, start: start, end: end, step: step)
        lastMessage = "Calibration: \(calibSummary)"
        return true
        #else
        lastMessage = "Not linked"
        return false
        #endif
    }

    @discardableResult
    func clearCalib() -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session else { return false }
        _ = orca_session_clear_calib(s)
        invalidateSlice()
        calibration = nil
        lastMessage = "Calibration cleared"
        return true
        #else
        return false
        #endif
    }

    private static func calibLabel(mode: Int, start: Double, end: Double, step: Double) -> String {
        let name: String
        switch mode {
        case 1: name = "PA Line"
        case 2: name = "PA Pattern"
        case 3: name = "PA Tower"
        case 5: name = "Flow Rate"
        case 6: name = "Temp Tower"
        case 9: name = "Retraction"
        default: name = "Mode \(mode)"
        }
        if mode == 5 { return name }
        return String(format: "%@ %.3g→%.3g step %.3g", name, start, end, step)
    }

    enum CalibrationTowerKind: Sendable {
        case maxFlow, vfa

        var title: String {
            switch self {
            case .maxFlow: String(localized: "Max flowrate")
            case .vfa: String(localized: "VFA")
            }
        }

        var unit: String { self == .vfa ? "mm/s" : "mm³/s" }
    }

    struct CalibrationTowerRequest: Sendable {
        let kind: CalibrationTowerKind
        let start: Double
        let end: Double
        let step: Double
        let resize: Bool
        let autoAdjust: Bool
    }

    enum CalibrationTowerOutcome {
        case prepared, confirm(String), failed
    }

    /// Leave the previous plate and calibration settings available in Undo
    /// until the native model, shape and print configuration commit together.
    @MainActor
    func prepareCalibrationTower(_ request: CalibrationTowerRequest, acceptAdjustment: Bool = false) async -> CalibrationTowerOutcome {
        guard requireIdleSession() else { return .failed }
        #if ORCA_LINKED
        guard let session else { return .failed }
        let beforeModel = hasModel
        let snapshot = undoDir().appendingPathComponent("calibration_\(UUID().uuidString)")
            .appendingPathExtension(beforeModel ? "3mf" : "json")
        let bits = UInt(bitPattern: session)
        sessionBusy = true
        sessionBusyMessage = String(localized: "Preparing calibration tower…")
        defer { sessionBusy = false }
        let (code, result, message) = await Task.detached(priority: .userInitiated) {
            let s = OpaquePointer(bitPattern: bits)!
            var result = orca_tower_result_t()
            let saved = snapshot.path.withCString {
                beforeModel ? orca_session_snapshot(s, $0) : orca_session_export_config(s, $0)
            }
            guard saved == 0, let size = try? snapshot.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 64 else {
                try? FileManager.default.removeItem(at: snapshot)
                return (Int32(-1), result, String(localized: "Could not save an Undo step. Check available storage."))
            }
            let kind = request.kind == .vfa ? ORCA_TOWER_VFA : ORCA_TOWER_MAX_FLOW
            let code = orca_session_prepare_tower(s, kind, request.start, request.end, request.step,
                                                  request.resize ? 1 : 0, request.autoAdjust ? 1 : 0,
                                                  acceptAdjustment ? 1 : 0, &result)
            if code != 0 { try? FileManager.default.removeItem(at: snapshot) }
            let error = orca_session_last_error(s).map { String(cString: $0) } ?? ""
            return (code, result, error)
        }.value
        if code == 1 {
            if result.adjustment == ORCA_TOWER_LOWER_END_SPEED {
                return .confirm(String.localizedStringWithFormat(
                    String(localized: "At a %.2f mm layer height, the filament limits outer walls to about %.0f mm/s. Continue with the end speed lowered to %.0f mm/s?"),
                    result.layer_height, result.wall_speed_limit, result.end))
            }
            return .confirm(String.localizedStringWithFormat(
                String(localized: "The filament limits outer walls to about %.0f mm/s at this layer height. Upper blocks may print at the same speed. Continue?"),
                result.wall_speed_limit))
        }
        guard code == 0 else {
            lastMessage = message.isEmpty ? String(localized: "Could not prepare the calibration tower.") : message
            return .failed
        }

        let mode = request.kind == .vfa ? Int(ORCA_TOWER_VFA.rawValue) : Int(ORCA_TOWER_MAX_FLOW.rawValue)
        let title = String.localizedStringWithFormat(
            String(localized: "%@ %.3g–%.3g %@, step %.3g, %.2f mm layer height"),
            request.kind.title, request.start, result.end, request.kind.unit, request.step, result.layer_height)
        let sweep = CalibrationSweep(mode: mode, start: result.engine_start, end: result.engine_end,
                                     step: result.engine_step, title: title)
        finishCalibrationTower(sweep, snapshot: snapshot, name: request.kind.title)
        return .prepared
        #else
        lastMessage = "Engine not linked"
        return .failed
        #endif
    }

    private func finishCalibrationTower(_ sweep: CalibrationSweep, snapshot: URL, name: String) {
        recordUndoSnapshot(snapshot, label: name)
        calibration = sweep
        hasModel = true
        modelName = name
        selectedObjectIndex = 0
        explodeFactor = 0
        optionReadCache.removeAll()
        filamentNameReadCache.removeAll()
        clearPaintOverlay()
        refreshObjectList()
        refreshMesh()
        refreshBounds()
        refreshModelInfo()
        lastMessage = sweep.title ?? name
    }

    enum MotionCalibrationKind: Int, CaseIterable, Sendable {
        case frequency = 10, damping = 11, cornering = 12

        var title: String {
            switch self {
            case .frequency: String(localized: "Input shaping frequency")
            case .damping: String(localized: "Input shaping damping")
            case .cornering: String(localized: "Cornering")
            }
        }
    }

    enum CorneringKind {
        case classicJerk, squareCornerVelocity, junctionDeviation

        var title: String {
            switch self {
            case .classicJerk: String(localized: "Classic jerk")
            case .squareCornerVelocity: String(localized: "Square corner velocity")
            case .junctionDeviation: String(localized: "Junction deviation")
            }
        }

        var unit: String { self == .junctionDeviation ? "mm" : "mm/s" }
        var warningLimit: Double { self == .junctionDeviation ? 0.25 : 20 }
    }

    struct MotionCalibrationCapabilities {
        var shapers: [String] = []
        var firmware = ""
        var cornering: CorneringKind?

        var sharedFrequency: Bool { firmware == "reprapfirmware" }
    }

    func motionCalibrationCapabilities() -> MotionCalibrationCapabilities {
        #if ORCA_LINKED
        guard !sessionBusy, !sliceRunning, !presetsLoading, let session else { return .init() }
        let shapers = String(cString: orca_session_motion_shapers(session))
            .split(separator: " ").map(String.init)
        let cornering: CorneringKind?
        switch orca_session_cornering_kind(session) {
        case ORCA_CORNERING_CLASSIC_JERK: cornering = .classicJerk
        case ORCA_CORNERING_SQUARE_CORNER_VELOCITY: cornering = .squareCornerVelocity
        case ORCA_CORNERING_JUNCTION_DEVIATION: cornering = .junctionDeviation
        default: cornering = nil
        }
        return .init(shapers: shapers, firmware: getOption("gcode_flavor") ?? "", cornering: cornering)
        #else
        return .init()
        #endif
    }

    struct MotionCalibrationRequest: Sendable {
        let kind: MotionCalibrationKind
        var model: Int32 = 0
        var shaper = ""
        var start: Double = 0
        var end: Double = 0
        var xStart: Double = 0
        var xEnd: Double = 0
        var yStart: Double = 0
        var yEnd: Double = 0

        #if ORCA_LINKED
        func apply(to worker: OpaquePointer, prepare: Bool) -> Int32 {
            shaper.withCString { shaper in
                var request = orca_motion_calibration_t(kind: orca_motion_calibration_kind_t(rawValue: UInt32(kind.rawValue)),
                    model: model, shaper: shaper, start: start, end: end,
                    x_start: xStart, x_end: xEnd, y_start: yStart, y_end: yEnd)
                return prepare ? orca_session_prepare_motion_calibration(worker, &request)
                    : orca_session_restore_motion_calibration(worker, &request)
            }
        }
        #endif
    }

    @MainActor
    func prepareMotionCalibration(_ request: MotionCalibrationRequest) async -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let session else { return false }
        let unit = request.kind == .cornering ? motionCalibrationCapabilities().cornering?.unit : nil
        let snapshot = undoSnapshotURL(prefix: "calibration")
        let bits = UInt(bitPattern: session)
        sessionBusy = true
        sessionBusyMessage = String(localized: "Preparing calibration tower…")
        defer { sessionBusy = false }
        let error = await Task.detached(priority: .userInitiated) { () -> String? in
            let worker = OpaquePointer(bitPattern: bits)!
            guard Self.writeUndoSnapshot(session: worker, to: snapshot) else {
                return String(localized: "Could not save an Undo step. Check available storage.")
            }
            guard request.apply(to: worker, prepare: true) == 0 else {
                try? FileManager.default.removeItem(at: snapshot)
                return orca_session_last_error(worker).map { String(cString: $0) } ?? ""
            }
            return nil
        }.value
        if let error {
            lastMessage = error.isEmpty ? String(localized: "Could not prepare the calibration tower.") : error
            return false
        }
        let title: String
        switch request.kind {
        case .frequency:
            title = String.localizedStringWithFormat(
                String(localized: "%@ · X %.3g–%.3g Hz · Y %.3g–%.3g Hz · damping %.3g"),
                request.kind.title, request.xStart, request.xEnd, request.yStart, request.yEnd, request.start)
        case .damping:
            title = String.localizedStringWithFormat(
                String(localized: "%@ %.3g–%.3g · X %.3g Hz · Y %.3g Hz"),
                request.kind.title, request.start, request.end, request.xStart, request.yStart)
        case .cornering:
            title = String.localizedStringWithFormat(
                String(localized: "%@ %.3g–%.3g %@"), request.kind.title, request.start, request.end, unit ?? "")
        }
        let sweep = CalibrationSweep(mode: request.kind.rawValue, start: request.start, end: request.end, step: 0,
                                     title: title, motion: request)
        finishCalibrationTower(sweep, snapshot: snapshot, name: request.kind.title)
        return true
        #else
        lastMessage = "Engine not linked"
        return false
        #endif
    }

    /// Load official bundled calib mesh under Resources/calib/…
    @discardableResult
    func loadBundledCalib(relativePath: String) -> Bool {
        guard requireIdleSession() else { return false }
        // Try folder-reference layout (Resources/calib/…) then flat lookup
        let candidates: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("calib").appendingPathComponent(relativePath),
            Bundle.main.url(forResource: (relativePath as NSString).deletingPathExtension,
                            withExtension: (relativePath as NSString).pathExtension,
                            subdirectory: "calib/" + ((relativePath as NSString).deletingLastPathComponent)),
            Bundle.main.url(forResource: (relativePath as NSString).lastPathComponent.replacingOccurrences(of: ".\((relativePath as NSString).pathExtension)", with: ""),
                            withExtension: (relativePath as NSString).pathExtension,
                            subdirectory: "calib"),
        ]
        for case let url? in candidates {
            if FileManager.default.fileExists(atPath: url.path) {
                let msg = loadModel(url: url, append: false)
                lastMessage = "Calib model: \(url.lastPathComponent) · \(msg)"
                return hasModel
            }
        }
        lastMessage = "Bundled calib missing: calib/\(relativePath)"
        return false
    }

    @MainActor
    func prepareTemperatureTower(start: Int32, end: Int32, step: Int32, resize: Bool) async -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let session else { return false }
        let snapshot = undoSnapshotURL(prefix: "calibration")
        let bits = UInt(bitPattern: session)
        sessionBusy = true
        sessionBusyMessage = String(localized: "Preparing temperature tower…")
        defer { sessionBusy = false }
        let error = await Task.detached(priority: .userInitiated) { () -> String? in
            let worker = OpaquePointer(bitPattern: bits)!
            guard Self.writeUndoSnapshot(session: worker, to: snapshot) else {
                return String(localized: "Could not save an Undo step. Check available storage.")
            }
            guard orca_session_prepare_temperature_tower(worker, start, end, step, resize ? 1 : 0) == 0 else {
                try? FileManager.default.removeItem(at: snapshot)
                return orca_session_last_error(worker).map { String(cString: $0) } ?? ""
            }
            return nil
        }.value
        if let error {
            lastMessage = error.isEmpty ? String(localized: "Could not prepare the temperature tower.") : error
            return false
        }
        let title = String(localized: "Temperature tower from \(start) to \(end) °C in \(step) °C steps")
        let sweep = CalibrationSweep(mode: 6, start: Double(start), end: Double(end), step: Double(step), title: title)
        finishCalibrationTower(sweep, snapshot: snapshot, name: String(localized: "Nozzle temperature test"))
        return true
        #else
        lastMessage = "Engine not linked"
        return false
        #endif
    }

    /// Flow rate pass 1 or 2 (official multi-object 3MF with per-object flow modifiers).
    @discardableResult
    func prepareFlowRate(pass: Int = 1, linear: Bool = true) -> Bool {
        let path: String
        if linear {
            path = pass == 2
                ? "filament_flow/Orca-LinearFlow_fine.3mf"
                : "filament_flow/Orca-LinearFlow.3mf"
        } else {
            path = pass == 2
                ? "filament_flow/flowrate-test-pass2.3mf"
                : "filament_flow/flowrate-test-pass1.3mf"
        }
        guard loadBundledCalib(relativePath: path) else { return false }
        setOption("enable_support", value: "0")
        return setCalib(mode: 5, start: 0, end: 0, step: 0)
    }

    enum PressureAdvanceKind: Int, CaseIterable, Sendable {
        case line = 1, pattern = 2, tower = 3

        var title: String {
            switch self {
            case .line: String(localized: "Line")
            case .pattern: String(localized: "Pattern")
            case .tower: String(localized: "Tower")
            }
        }
    }

    struct PressureAdvanceRequest: Sendable {
        let kind: PressureAdvanceKind
        let start: Double
        let end: Double
        let step: Double
        let printNumbers: Bool
        let speeds: [Double]
        let accelerations: [Double]

        #if ORCA_LINKED
        func apply(to worker: OpaquePointer, prepare: Bool) -> (code: Int32, end: Double) {
            speeds.withUnsafeBufferPointer { speeds in
                accelerations.withUnsafeBufferPointer { accelerations in
                    var request = orca_pa_calibration_t(kind: orca_pa_calibration_kind_t(rawValue: UInt32(kind.rawValue)),
                        start: start, end: end, step: step, print_numbers: printNumbers ? 1 : 0,
                        speeds: speeds.baseAddress, speed_count: speeds.count,
                        accelerations: accelerations.baseAddress, acceleration_count: accelerations.count)
                    var resolved = end
                    let code = prepare ? orca_session_prepare_pressure_advance(worker, &request, &resolved)
                        : orca_session_restore_pressure_advance(worker, &request)
                    return (code, resolved)
                }
            }
        }
        #endif
    }

    @MainActor
    func preparePressureAdvance(_ request: PressureAdvanceRequest) async -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let session else { return false }
        let snapshot = undoSnapshotURL(prefix: "calibration")
        let bits = UInt(bitPattern: session)
        sessionBusy = true
        sessionBusyMessage = String(localized: "Preparing pressure advance test…")
        defer { sessionBusy = false }

        let result = await Task.detached(priority: .userInitiated) {
            let worker = OpaquePointer(bitPattern: bits)!
            guard Self.writeUndoSnapshot(session: worker, to: snapshot) else {
                return (code: Int32(-1), end: request.end,
                        error: String(localized: "Could not save an Undo step. Check available storage."))
            }
            let result = request.apply(to: worker, prepare: true)
            if result.code != 0 { try? FileManager.default.removeItem(at: snapshot) }
            let error = orca_session_last_error(worker).map { String(cString: $0) } ?? ""
            return (code: result.code, end: result.end, error: error)
        }.value
        guard result.code == 0 else {
            lastMessage = result.error.isEmpty ? String(localized: "Could not prepare the pressure advance test.") : result.error
            return false
        }
        let name = String(localized: "Pressure advance · \(request.kind.title)")
        let title = String.localizedStringWithFormat(String(localized: "%@ %.3g–%.3g, step %.3g"),
                                                     name, request.start, result.end, request.step)
        let sweep = CalibrationSweep(mode: request.kind.rawValue, start: request.start, end: result.end,
                                     step: request.step, title: title, pressureAdvance: request)
        finishCalibrationTower(sweep, snapshot: snapshot, name: name)
        return true
        #else
        lastMessage = "Engine not linked"
        return false
        #endif
    }

    /// Retraction tower (length increases with Z).
    @discardableResult
    func prepareRetraction(start: Double = 0, end: Double = 2, step: Double = 0.1) -> Bool {
        guard loadBundledCalib(relativePath: "retraction/retraction_tower.drc") else {
            return false
        }
        setOption("enable_support", value: "0")
        return setCalib(mode: 9, start: start, end: end, step: max(0.01, step))
    }

    @Published var slicePercent: Int = 0
    @Published var slicePhase: String = ""

    @MainActor
    func cancelSlice() {
        #if ORCA_LINKED
        guard sliceRunning, let s = session else { return }
        sliceCancelRequested = true
        postProcessingTask?.cancel()
        orca_session_cancel_slice(sliceWorkerSession ?? s)
        slicePhase = "Cancelling…"
        #endif
    }

    @Published private(set) var sliceRunning = false
    private var postProcessingTask: Task<ProcessedPreview?, Error>?
    private var sliceCancelRequested = false

    #if ORCA_LINKED
    // Immutable metadata survives disposal of an inactive plate's slicing worker.
    // Only the native writer receives the handle. Keep the owner through the call.
    final class PlateExportRecord: @unchecked Sendable {
        let handle: OpaquePointer
        init?(_ session: OpaquePointer, index: Int) {
            guard let snapshot = orca_session_retain_sliced_plate(session, Int32(index)) else { return nil }
            handle = snapshot
        }
        deinit { orca_sliced_plate_release(handle) }
    }
    #endif

    struct PlateTotals {
        var seconds: Double = 0
        var meters: Double = 0
        var grams: Double = 0
        var cost: Double = 0

        mutating func add(_ plate: PlateTotals) {
            seconds += plate.seconds
            meters += plate.meters
            grams += plate.grams
            cost += plate.cost
        }
    }

    var allPlateTotals: PlateTotals {
        slicedPlates.reduce(into: PlateTotals()) { $0.add($1.totals) }
    }

    struct SlicedPlate: Identifiable {
        let id: Int
        let url: URL
        let totals: PlateTotals
        let layers: Int
        let printerModel: String
        let gcodeFlavor: String
        #if ORCA_LINKED
        let record: PlateExportRecord?
        #endif
    }
    @Published private(set) var slicedPlates: [SlicedPlate] = []
    @Published private(set) var slicingPlate: Int?
    private var sliceWorkerSession: OpaquePointer?
    private var sliceProgressTicket: UUID?
    private struct SliceError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Process saved plates one at a time. The active plate stays resident and
    /// runs last, so Preview can take its native move buffer without re-parsing.
    @MainActor
    func slice(allPlates: Bool = false) async -> String {
        #if ORCA_LINKED
        guard let s = session else { return "No session" }
        guard requireIdleSession() else { return lastMessage }
        var queue = allPlates ? plates.indices.filter {
            $0 != currentPlateIndex && plates[$0].snapshot?.pathExtension == "3mf"
        } : []
        if hasModel { queue.append(currentPlateIndex) }
        invalidateSlice()
        guard !queue.isEmpty else {
            slicePhase = "Failed"
            return String(localized: "Add a model to a plate before slicing.")
        }
        let defaultWidth: Float = {
            if let width = getOptionFirst("line_width").flatMap(Float.init), width > 0.05 { return width }
            return (getOptionFirst("nozzle_diameter").flatMap(Float.init) ?? 0.4) * 1.1
        }()
        let densities = (getOption("filament_density") ?? "1.24").split(separator: ",").compactMap { Float($0.trimmingCharacters(in: .whitespaces)) }
        sliceCancelRequested = false
        sliceRunning = true
        defer { sliceRunning = false; slicingPlate = nil; sliceProgressTicket = nil }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var results: [SlicedPlate] = []
        do {
            // Capture a single app-approved plugin setting for the whole job.
            // No imported printer or project may select an interpreter module.
            let inset: Double?
            let fuzzy: orca_fuzzy_settings_t?
            let twistify: orca_twistify_settings_t?
            #if ORCA_BUNDLED_PLUGINS
            if UserDefaults.standard.bool(forKey: NativePostProcessing.insetEnabledKey) {
                let mm = UserDefaults.standard.object(forKey: NativePostProcessing.insetDistanceKey) as? Double ?? 1.0
                guard (0.01...10.0).contains(mm) else {
                    throw SliceError(message: String(localized: "Choose an inset between 0.01 and 10 mm."))
                }
                inset = mm
            } else { inset = nil }
            let defaults = UserDefaults.standard
            if defaults.bool(forKey: NativePostProcessing.fuzzyEnabledKey) {
                let thickness = defaults.object(forKey: NativePostProcessing.fuzzyThicknessKey) as? Double ?? 0.3
                let distance = defaults.object(forKey: NativePostProcessing.fuzzyDistanceKey) as? Double ?? 0.8
                guard (0.01...1.0).contains(thickness), (0.1...10.0).contains(distance) else {
                    throw SliceError(message: String(localized: "Choose a thickness from 0.01 to 1 mm and distance from 0.1 to 10 mm."))
                }
                fuzzy = orca_fuzzy_settings_t(thickness_mm: thickness, point_distance_mm: distance,
                    fuzz_holes: (defaults.object(forKey: NativePostProcessing.fuzzyHolesKey) as? Bool ?? true) ? 1 : 0,
                    skip_first_layer: (defaults.object(forKey: NativePostProcessing.fuzzySkipFirstKey) as? Bool ?? true) ? 1 : 0)
            } else { fuzzy = nil }
            if defaults.bool(forKey: NativePostProcessing.twistifyEnabledKey) {
                twistify = orca_twistify_settings_t(
                    twist_deg_per_mm: defaults.object(forKey: NativePostProcessing.twistifyTwistKey) as? Double ?? 1.0,
                    taper_per_mm: defaults.object(forKey: NativePostProcessing.twistifyTaperKey) as? Double ?? 0.0,
                    wobble_ampl_mm: defaults.object(forKey: NativePostProcessing.twistifyWobbleKey) as? Double ?? 0.0,
                    wobble_period_mm: defaults.object(forKey: NativePostProcessing.twistifyPeriodKey) as? Double ?? 20.0,
                    min_scale: defaults.object(forKey: NativePostProcessing.twistifyScaleKey) as? Double ?? 0.05)
            } else { twistify = nil }
            #else
            inset = nil
            fuzzy = nil
            twistify = nil
            #endif
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for index in queue {
                try Task.checkCancellation()
                guard !sliceCancelRequested else { throw CancellationError() }
                slicingPlate = allPlates ? index : nil
                slicePhase = "Starting"
                slicePercent = 0
                // Keep a unique basename as well as a unique directory. Saved
                // printer jobs may use the basename as their remote identity.
                let out = directory.appendingPathComponent("plate_\(index + 1)_\(directory.lastPathComponent).gcode")
                let active = index == currentPlateIndex
                let worker: OpaquePointer
                if active {
                    worker = s
                } else {
                    guard let snapshot = plates[index].snapshot else { throw SliceError(message: "Missing snapshot") }
                    slicePhase = String(localized: "Reading plate…")
                    let sweep = plates[index].calibration
                    let bits = try await Task.detached(priority: .userInitiated) {
                        // Resources were initialized once by the main session.
                        guard let other = orca_session_create(nil) else { throw SliceError(message: "Cannot create a slicing session") }
                        guard snapshot.path.withCString({ orca_session_restore_snapshot(other, $0) }) == 0 else {
                            let message = orca_session_last_error(other).map { String(cString: $0) } ?? "Cannot read plate"
                            orca_session_destroy(other)
                            throw SliceError(message: message)
                        }
                        if let sweep, !sweep.apply(to: other) {
                            orca_session_destroy(other)
                            throw SliceError(message: "Cannot restore plate calibration")
                        }
                        return UInt(bitPattern: other)
                    }.value
                    worker = OpaquePointer(bitPattern: bits)!
                }
                sliceWorkerSession = worker
                let result: Result<SlicedPlate, Error>
                do {
                    guard !sliceCancelRequested, !Task.isCancelled else { throw CancellationError() }
                    result = .success(try await slicePlate(worker, index: index, out: out, previewPlate: active,
                                                          defaultWidth: defaultWidth, densities: densities, inset: inset, fuzzy: fuzzy,
                                                          twistify: twistify))
                } catch {
                    result = .failure(error)
                }
                sliceWorkerSession = nil
                if !active {
                    let bits = UInt(bitPattern: worker)
                    await Task.detached { orca_session_destroy(OpaquePointer(bitPattern: bits)) }.value
                }
                results.append(try result.get())
            }
            // An empty selected plate stays empty. Show the first completed
            // plate as a file preview without replacing the editing session.
            if !hasModel, let first = results.first {
                guard !sliceCancelRequested, !Task.isCancelled else { throw CancellationError() }
                sliceRunning = false
                guard await loadGCode(url: first.url) else { throw SliceError(message: lastMessage) }
            }
            if allPlates {
                slicedPlates = results.sorted { $0.id < $1.id }
                return String(localized: "Sliced \(results.count) plates. Open Preview controls for the files.")
            }
            return lastSliceStatsText.isEmpty ? "G-code written" : "Sliced · \(lastSliceStatsText)"
        } catch {
            try? FileManager.default.removeItem(at: directory)
            invalidateSlice()
            if error is CancellationError || sliceCancelRequested {
                slicePhase = "Cancelled"
                return "Cancelled"
            }
            slicePhase = "Failed"
            let prefix = slicingPlate.map { "Plate \($0 + 1) · " } ?? ""
            return prefix + error.localizedDescription
        }
        #else
        return "Link orca_ios_api + libslic3r to slice"
        #endif
    }

    #if ORCA_LINKED
    @MainActor
    private func slicePlate(_ s: OpaquePointer, index: Int, out: URL, previewPlate: Bool,
                            defaultWidth: Float, densities: [Float], inset: Double?,
                            fuzzy: orca_fuzzy_settings_t?,
                            twistify: orca_twistify_settings_t?) async throws -> SlicedPlate {
        // Progress bridge: C callback → main-thread published fields
        final class ProgressBox: @unchecked Sendable {
            weak var engine: OrcaEngine?
            let ticket: UUID
            init(_ e: OrcaEngine, ticket: UUID) {
                engine = e
                self.ticket = ticket
            }
        }
        let ticket = UUID()
        sliceProgressTicket = ticket
        let box = ProgressBox(self, ticket: ticket)
        let boxPtr = Unmanaged.passRetained(box).toOpaque()
        orca_session_set_progress_callback(s, { pct, msg, user in
            guard let user else { return }
            let b = Unmanaged<ProgressBox>.fromOpaque(user).takeUnretainedValue()
            let phase = msg.map { String(cString: $0) } ?? ""
            DispatchQueue.main.async {
                guard let engine = b.engine, engine.sliceProgressTicket == b.ticket,
                      !engine.sliceCancelRequested else { return }
                engine.slicePercent = Int(pct)
                engine.slicePhase = phase
            }
        }, boxPtr)
        defer {
            orca_session_set_progress_callback(s, nil, nil)
            Unmanaged<ProgressBox>.fromOpaque(boxPtr).release()
        }
        // OpaquePointer is not Sendable; pass as bitPattern across Task.detached (Swift 6).
        let sessionBits = UInt(bitPattern: s)
        let outPath = out.path
        #if ORCA_BUNDLED_PLUGINS
        let library = Bundle.main.url(forResource: "OrcaPython", withExtension: nil)?.path
        if (inset != nil || fuzzy != nil || twistify != nil) && library == nil {
            throw SliceError(message: String(localized: "The bundled slicing plugin is missing."))
        }
        #endif
        let rc = await Task.detached {
            let sess = OpaquePointer(bitPattern: sessionBits)!
            #if ORCA_BUNDLED_PLUGINS
            if let library, inset != nil || fuzzy != nil || twistify != nil {
                return outPath.withCString { dest in
                    library.withCString { modules in
                        if var twistSettings = twistify {
                            let insetRunner: orca_inset_runner = orca_run_bundled_inset
                            let fuzzyRunner: orca_fuzzy_runner = orca_run_bundled_fuzzy
                            if var fuzzySettings = fuzzy {
                                return orca_session_slice_with_layer_plugins_v2(sess, dest, modules, inset ?? 0,
                                    inset == nil ? nil : insetRunner, &fuzzySettings, fuzzyRunner,
                                    &twistSettings, orca_run_bundled_twistify)
                            }
                            return orca_session_slice_with_layer_plugins_v2(sess, dest, modules, inset ?? 0,
                                inset == nil ? nil : insetRunner, nil, nil, &twistSettings, orca_run_bundled_twistify)
                        }
                        if var settings = fuzzy {
                            // Swift needs a concrete C function reference before conditional selection.
                            let insetRunner: orca_inset_runner = orca_run_bundled_inset
                            return orca_session_slice_with_layer_plugins(sess, dest, modules, inset ?? 0,
                                inset == nil ? nil : insetRunner, &settings, orca_run_bundled_fuzzy)
                        }
                        return orca_session_slice_with_inset(sess, dest, modules, inset ?? 0, orca_run_bundled_inset)
                    }
                }
            }
            #endif
            return outPath.withCString { orca_session_slice_to_gcode(sess, $0) }
        }.value
        sliceProgressTicket = nil
        guard !sliceCancelRequested, !Task.isCancelled else { throw CancellationError() }
        if rc != 0 {
            if rc == -7 { throw CancellationError() }
            let err = orca_session_last_error(s).map { String(cString: $0) } ?? "slice failed"
            throw SliceError(message: err)
        }
        let commands = (0..<orca_session_post_process_count(s)).compactMap { index in
            orca_session_post_process_script(s, index).map { String(cString: $0) }
        }
        // The engine's line IDs refer to its original output. Post-processing
        // replaces the file and may insert lines, so map the original inode first.
        do {
            guard !sliceCancelRequested, !Task.isCancelled else { throw CancellationError() }
            slicePhase = "Post-processing"
            let processing = Task.detached(priority: .userInitiated) { () throws -> ProcessedPreview? in
                let source = previewPlate ? GCodePreviewSource(url: out) : nil
                try Task.checkCancellation()
                try NativePostProcessing.run(file: out, commands: commands)
                try Task.checkCancellation()
                guard previewPlate else { return nil }
                await MainActor.run { if !self.sliceCancelRequested { self.slicePhase = "Preparing preview" } }
                return Self.processedPreview(sessionBits: sessionBits, defaultWidth: defaultWidth, densities: densities, source: source)
            }
            postProcessingTask = processing
            defer { postProcessingTask = nil }
            let preview = try await withTaskCancellationHandler {
                try await processing.value
            } onCancel: {
                processing.cancel()
            }
            guard !processing.isCancelled, !sliceCancelRequested, !Task.isCancelled else { throw CancellationError() }
            if previewPlate { publishPreview(preview, url: out) }
        }
        var seconds: Float = 0
        var layers: Int32 = 0
        var meters = 0.0, grams = 0.0, cost = 0.0
        guard orca_session_last_slice_stats(s, &seconds, nil, &layers) == 0,
              orca_session_last_slice_totals(s, &meters, &grams, &cost) == 0 else {
            throw SliceError(message: "The slicing engine did not return plate statistics.")
        }
        let totals = PlateTotals(seconds: Double(seconds), meters: meters, grams: grams, cost: cost)
        let record = slicingPlate == nil ? nil : PlateExportRecord(s, index: index)
        func option(_ key: String) -> String {
            key.withCString { name in
                NativeOptionReader.read { buffer, count in orca_session_get_option(s, name, buffer, count) } ?? ""
            }
        }
        return SlicedPlate(id: index, url: out, totals: totals, layers: Int(layers),
                           printerModel: option("printer_model"), gcodeFlavor: option("gcode_flavor"), record: record)
    }
    #endif

    private typealias ProcessedPreview = (geometry: GCodePathGeometry, layers: [Float], reduced: Bool,
        bed: SIMD2<Float>?, statistics: GCodePreviewStatistics?, source: GCodePreviewJobSource?,
        imex: PreviewIMEXToolheads?)
    private struct PreviewMetadata: Decodable {
        let bedWidth: Float?
        let bedDepth: Float?
        let filamentDensities: [Float]
        let statistics: GCodePreviewStatistics?
        let plateCenters: [PreviewMassTimeline.Sample]?
        let belt: PreviewBeltFrame?
        let imex: PreviewIMEXToolheads?
        let translucentToolPalette: [UInt32]?
        let opaqueFilamentLayers: [UInt32]?
    }

    struct PreviewArchive {
        let url: URL
        let plateIDs: [Int]
        let selectedID: Int
    }
    @Published private(set) var previewArchive: PreviewArchive?

    /// A sliced Orca archive may have no model triangles, or a sparse set
    /// of plate numbers. Extract just the selected plate to an app-owned path.
    @MainActor
    func loadSlicedArchive(url: URL, plateID: Int? = nil) async -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        sessionBusy = true
        sessionBusyMessage = String(localized: "Reading sliced project…")
        do {
            let (archive, file) = try await Task.detached(priority: .userInitiated) { () throws -> (PreviewArchive, URL) in
                let count = url.path.withCString { orca_sliced_3mf_read($0, nil, 0) }
                guard count > 0 && count <= 1024 else {
                    throw SliceError(message: String(localized: "No readable G-code plates were found in this sliced file."))
                }
                var ids = [Int32](repeating: 0, count: Int(count))
                let read = url.path.withCString { orca_sliced_3mf_read($0, &ids, count) }
                let available = ids.map { Int($0) }
                let selected = plateID ?? available[0]
                guard read == count, available.contains(selected) else {
                    throw SliceError(message: String(localized: "The selected plate is no longer available."))
                }
                let file = FileManager.default.temporaryDirectory
                    .appendingPathComponent("plate_\(selected)_\(UUID().uuidString).gcode")
                let rc = url.path.withCString { path in
                    file.path.withCString { orca_sliced_3mf_extract(path, Int32(selected), $0) }
                }
                if rc == -5 { throw SliceError(message: String(localized: "Free more space before opening this plate.")) }
                guard rc == 0 else {
                    throw SliceError(message: String(localized: "Cannot extract plate \(selected). Check the archive and available storage."))
                }
                return (PreviewArchive(url: url, plateIDs: available, selectedID: selected), file)
            }.value
            sessionBusy = false
            guard await loadGCode(url: file) else {
                try? FileManager.default.removeItem(at: file)
                return false
            }
            previewArchive = archive
            lastMessage = String(localized: "Opened \(url.lastPathComponent) · Plate \(archive.selectedID)")
            return true
        } catch {
            sessionBusy = false
            lastMessage = error.localizedDescription
            return false
        }
        #else
        lastMessage = "Engine not linked"
        return false
        #endif
    }

    @MainActor
    func loadGCode(url: URL) async -> Bool {
        guard !sessionBusy, !presetsLoading, !sliceRunning else { return false }
        sessionBusy = true
        sessionBusyMessage = "Reading G-code…"
        defer { sessionBusy = false }
        #if ORCA_LINKED
        guard let session else { lastMessage = "No session"; return false }
        let member = slicedPlates.first { $0.url == url }
        // Loading external G-code replaces the session's native slice metadata.
        // Browse sibling outputs in a disposable reader so that returning to
        // the active plate still permits sliced-project export.
        let scratch = member == nil ? nil : orca_session_create(nil)
        if member != nil && scratch == nil { lastMessage = "Cannot create a preview session"; return false }
        defer { if let scratch { orca_session_destroy(scratch) } }
        let reader = scratch ?? session
        let bits = UInt(bitPattern: reader)
        let result = await Task.detached(priority: .userInitiated) {
            let session = OpaquePointer(bitPattern: bits)!
            let rc = url.path.withCString { orca_session_load_gcode(session, $0) }
            let preview = rc == 0 ? Self.processedPreview(sessionBits: bits, defaultWidth: 0.45, densities: [],
                source: GCodePreviewSource(url: url)) : nil
            return (rc, preview)
        }.value
        guard result.0 == 0, let preview = result.1 else {
            lastMessage = orca_session_last_error(reader).map { String(cString: $0) } ?? "G-code preview could not be loaded"
            return false
        }
        let batch = member != nil ? slicedPlates : []
        invalidateSlice()
        slicedPlates = batch
        previewFromFile = member?.id != currentPlateIndex
        previewShowShell = false
        previewBedSize = preview.bed
        publishPreview(preview, url: url, reader: reader)
        lastMessage = "Opened G-code \(url.lastPathComponent)"
        return true
        #else
        lastMessage = "Engine not linked"
        return false
        #endif
    }

    #if ORCA_LINKED
    @MainActor
    private func publishPreview(_ preview: ProcessedPreview?, url: URL, reader: OpaquePointer? = nil) {
        guard let sess = reader ?? session else { return }
        gcodeURL = url
        if !previewFromFile, let session, let json = orca_session_layer_actions_json(session) {
            layerEvents = (try? JSONDecoder().decode([LayerEvent].self, from: Data(String(cString: json).utf8))) ?? []
        }
        slicePercent = 100
        slicePhase = "Done"
        var t: Float = 0, fil: Float = 0
        var layers: Int32 = 0
        if orca_session_last_slice_stats(sess, &t, &fil, &layers) == 0 {
            self.lastSliceTimeSec = t
            self.lastSliceFilamentMm3 = fil
            self.lastSliceLayers = Int(layers)
            let time = GCodePreviewStatistics.duration(Double(t))
            if let filament = preview?.statistics?.totalFilament {
                self.lastSliceStatsText = String(localized: "\(time) · \(filament.weightText) · \(layers) layers")
            } else {
                self.lastSliceStatsText = String(localized: "\(time) · \(layers) layers")
            }
        } else {
            self.lastSliceStatsText = ""
        }
        // Extended analysis (layer times + role usage)
        var initT: Float = 0, avgT: Float = 0, sup: Float = 0, wipe: Float = 0
        var t2: Float = 0, fil2: Float = 0
        var layers2: Int32 = 0
        if orca_session_last_slice_analysis(sess, &t2, &initT, &avgT, &fil2, &sup, &wipe, &layers2) == 0 {
            self.lastInitialLayerTimeSec = initT
            self.lastAvgLayerTimeSec = avgT
            self.lastSupportMm3 = sup
            self.lastWipeTowerMm3 = wipe
            if avgT > 0 {
                let am = Int(avgT) / 60
                let as_ = Int(avgT) % 60
                let im = Int(initT) / 60
                let is_ = Int(initT) % 60
                self.lastAvgLayerTimeText = String(
                    format: "avg layer ~%dm %02ds · 1st ~%dm %02ds",
                    am, as_, im, is_
                )
            } else {
                self.lastAvgLayerTimeText = ""
            }
        } else {
            self.lastAvgLayerTimeText = ""
        }
        if let preview {
            // Filters belong to this job, not a previously opened project.
            self.previewHiddenFeatures = []
            self.previewHiddenTools = []
            self.previewHiddenFilaments = []
            self.previewEnabledMoves = [.extrude]
            self.previewThroughMove = .max
            self.previewToolheadPosition = nil
            self.previewIsReduced = preview.reduced
            self.previewLayerHeights = preview.layers
            self.gcodeGeometry = preview.geometry
            self.previewStatistics = preview.statistics
            self.previewIMEXToolheads = preview.imex
            self.previewSource = preview.source
            self.gcodeZMin = preview.geometry.zMin
            self.gcodeZMax = max(preview.geometry.zMax, preview.geometry.zMin)
            self.previewMinZ = self.gcodeZMin
            self.previewMaxZ = self.gcodeZMax
            self.applyPreviewLayer()
            if ProcessInfo.processInfo.arguments.contains("--test-preview-memory-warning") {
                handleMemoryWarning()
                handleMemoryWarning() // Repeated warnings must not restart the build.
            }
        } else {
            self.slicePhase = "G-code exported; preview unavailable"
        }
    }

    private static func processedPreview(sessionBits: UInt, defaultWidth: Float, densities: [Float], source: GCodePreviewSource?) ->
        ProcessedPreview? {
        guard let session = OpaquePointer(bitPattern: sessionBits) else { return nil }
        let metadata = orca_session_preview_metadata_json(session).flatMap { text -> PreviewMetadata? in
            let data = Data(String(cString: text).utf8)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try? decoder.decode(PreviewMetadata.self, from: data)
        }
        let opaqueFilamentLayers = Set(metadata?.opaqueFilamentLayers ?? [])
        let fileDensities = metadata?.filamentDensities ?? []
        let filamentDensities = fileDensities.isEmpty ? densities : fileDensities
        var segments: UnsafePointer<orca_preview_segment_t>?
        var count = 0
        var totalCount = 0
        if let owner = orca_session_take_preview(session, &segments, &count, &totalCount) {
            defer { orca_preview_buffer_destroy(owner) }
            guard let segments else { return nil }
            let defW = defaultWidth
            let records = UnsafeBufferPointer(start: segments, count: count)
            var paths: [GCodePathGeometry.Segment] = []
            paths.reserveCapacity(count)
            var roleLabels: [Int32: String] = [:]
            var layerZ: [UInt32: Float] = [:]
            var layerSourceLines: [UInt32: UInt32] = [:]
            var moveSourceLines: [UInt32]? = source == nil ? nil : []
            moveSourceLines?.reserveCapacity(count)
            var moveLayerRuns: [GCodePreviewJobSource.LayerRun] = []
            var minZ = Float.greatestFiniteMagnitude, maxZ = -Float.greatestFiniteMagnitude
            var minFeed = Float.greatestFiniteMagnitude, maxFeed: Float = 0
            var minWidth = Float.greatestFiniteMagnitude, maxWidth: Float = 0
            var minHeight = Float.greatestFiniteMagnitude, maxHeight: Float = 0
            for (ordinal, move) in records.enumerated() {
                if ordinal.isMultiple(of: 4096), Task.isCancelled { return nil }
                moveSourceLines?.append(move.gcode_id)
                if source != nil, moveLayerRuns.last?.layerID != move.layer_id {
                    moveLayerRuns.append(.init(firstMove: ordinal, layerID: move.layer_id))
                }
                let start = SCNVector3(move.start_x, move.start_y, move.start_z)
                let end = SCNVector3(move.end_x, move.end_y, move.end_z)
                let kind = GCodePathGeometry.MoveKind(rawValue: Int(move.move_type)) ?? .travel
                let beltLayer = metadata?.belt == nil ? nil : Float(move.layer_id)
                if kind == .extrude && roleLabels[move.role] == nil {
                    roleLabels[move.role] = String(cString: orca_preview_role_name(move.role))
                }
                let feature = kind == .extrude ? (roleLabels[move.role] ?? "Undefined") : kind.label
                if move.feedrate > 0 { minFeed = min(minFeed, move.feedrate); maxFeed = max(maxFeed, move.feedrate) }
                if kind == .extrude {
                    if move.width > 0 { minWidth = min(minWidth, move.width); maxWidth = max(maxWidth, move.width) }
                    if move.height > 0 { minHeight = min(minHeight, move.height); maxHeight = max(maxHeight, move.height) }
                    // Desktop Layers excludes startup/custom extrusion from layer
                    // stops: a purge at Z=10 must not replace the first layer's Z.
                    if feature != "Custom" {
                        let selection = beltLayer ?? move.end_z
                        minZ = min(minZ, selection); maxZ = max(maxZ, selection)
                        layerZ[move.layer_id] = max(layerZ[move.layer_id] ?? selection, selection)
                        if source != nil { layerSourceLines[move.layer_id] = move.gcode_id }
                    }
                }
                let tool = Int(move.extruder_id)
                let density = filamentDensities.indices.contains(tool) ? filamentDensities[tool] : (filamentDensities.first ?? 1.24)
                let massPerMM = move.feedrate > 0 ? move.volumetric_flow / (move.feedrate / 60) * density : 0
                let metrics = GCodePathGeometry.Metrics(massPerMM: massPerMM, actualSpeed: move.actual_speed,
                    flow: move.volumetric_flow, actualFlow: move.actual_volumetric_flow,
                    fan: move.fan_speed, temperature: move.temperature, pressureAdvance: move.pressure_advance,
                    acceleration: move.acceleration, jerk: move.jerk, layerTime: move.layer_duration,
                    tool: tool, colorID: Int(move.color_id), rgba: move.color_rgba,
                    opaqueFilamentLayer: !opaqueFilamentLayers.isEmpty && move.color_rgba & 255 < 255 &&
                        opaqueFilamentLayers.contains(move.layer_id))
                if !kind.isMarker, !paths.isEmpty {
                    let index = paths.count - 1
                    if let previousEnd = paths[index].points.last,
                       paths[index].feature == feature, paths[index].width == move.width, paths[index].height == move.height,
                       paths[index].feedrate == move.feedrate, paths[index].kind == kind,
                       paths[index].metrics == metrics, paths[index].beltLayer == beltLayer,
                       previousEnd.x == start.x, previousEnd.y == start.y, previousEnd.z == start.z {
                        paths[index].points.append(end)
                        paths[index].lastMove = ordinal
                        continue
                    }
                }
                paths.append(GCodePathGeometry.Segment(points: [start, end],
                    feature: feature, width: move.width, feedrate: move.feedrate, height: move.height,
                    kind: kind, metrics: metrics, firstMove: ordinal, lastMove: ordinal, beltLayer: beltLayer))
            }
            // Accumulate ranges in the conversion pass instead of copying large
            // arrays of bridge records with filter/map for each numeric field.
            var path = GCodePathGeometry(segments: paths,
                zMin: minZ.isFinite && minZ <= maxZ ? minZ : 0, zMax: maxZ >= minZ ? maxZ : 0.2,
                feedMin: minFeed <= maxFeed ? minFeed : 0, feedMax: maxFeed,
                widthRange: (minWidth <= maxWidth ? minWidth : defW)...(maxWidth > 0 ? maxWidth : defW),
                layerHeightRange: (minHeight <= maxHeight ? minHeight : 0.2)...(maxHeight > 0 ? maxHeight : 0.2),
                defaultWidth: defW, beltFrame: metadata?.belt)
            path.translucentToolPalette = metadata?.translucentToolPalette ?? []
            path.prepareColorRanges()
            if let centers = metadata?.plateCenters, !centers.isEmpty {
                let timeline = PreviewMassTimeline(centers, heights: layerZ)
                path.plateMass = timeline
                if let final = timeline.finished { path.centerOfGravity = SCNVector3(final.x, final.y, final.z) }
            }
            let layers = Array(Set(layerZ.values)).sorted()
            var jobSource: GCodePreviewJobSource?
            if let source, let moveSourceLines {
                let numberByHeight = Dictionary(uniqueKeysWithValues: layers.enumerated().map { ($0.element, $0.offset + 1) })
                var lastExtrusionByZ: [Float: UInt32] = [:]
                for (layer, line) in layerSourceLines {
                    if let z = layerZ[layer] { lastExtrusionByZ[z] = max(lastExtrusionByZ[z] ?? 0, line) }
                }
                jobSource = GCodePreviewJobSource(file: source, moveLineIDs: moveSourceLines, lastExtrusionByZ: lastExtrusionByZ,
                    moveLayerRuns: moveLayerRuns, layerNumbers: layerZ.compactMapValues { numberByHeight[$0] })
            }
            var bed: SIMD2<Float>?
            if let width = metadata?.bedWidth, let depth = metadata?.bedDepth, width > 0, depth > 0 {
                bed = SIMD2(width, depth)
            }
            return (path, layers, totalCount > count, bed, metadata?.statistics, jobSource, metadata?.imex)
        }
        return nil
    }
    #endif

    /// Keep the exact successfully post-processed bytes in the sliced project.
    @MainActor
    func exportSlicedProject() async -> URL? {
        guard requireIdleSession() else { return nil }
        #if ORCA_LINKED
        guard let session, hasModel, let gcodeURL, !previewFromFile else {
            lastMessage = String(localized: "Slice the current plate before exporting a sliced project.")
            return nil
        }
        sessionBusy = true
        sessionBusyMessage = String(localized: "Saving sliced project…")
        defer { sessionBusy = false }
        let output = gcodeURL.deletingPathExtension().appendingPathExtension("gcode.3mf")
        let bits = UInt(bitPattern: session)
        let code = await Task.detached(priority: .userInitiated) {
            gcodeURL.path.withCString { source in
                output.path.withCString { orca_session_export_sliced_3mf(OpaquePointer(bitPattern: bits), source, $0) }
            }
        }.value
        guard code == 0 else {
            lastMessage = orca_session_last_error(session).map { String(cString: $0) }
                ?? String(localized: "Unable to save sliced project.")
            return nil
        }
        lastMessage = String(localized: "Saved sliced project.")
        return output
        #else
        lastMessage = "Engine not linked"
        return nil
        #endif
    }

    @MainActor
    func exportAllSlicedPlates() async -> URL? {
        guard requireIdleSession() else { return nil }
        #if ORCA_LINKED
        let records = slicedPlates.compactMap(\.record)
        guard let session, let first = slicedPlates.first, records.count == slicedPlates.count else {
            lastMessage = String(localized: "Slice all plates again before exporting.")
            return nil
        }
        let directory = first.url.deletingLastPathComponent()
        let output = directory.appendingPathComponent("plates_\(directory.lastPathComponent).gcode.3mf")
        sessionBusy = true
        sessionBusyMessage = String(localized: "Saving sliced plates…")
        defer { sessionBusy = false }
        let bits = UInt(bitPattern: session)
        let code = await Task.detached(priority: .userInitiated) {
            withExtendedLifetime(records) {
                let pointers: [OpaquePointer?] = records.map { $0.handle }
                return pointers.withUnsafeBufferPointer { buffer in
                    orca_session_export_sliced_plates(OpaquePointer(bitPattern: bits), buffer.baseAddress,
                                                       Int32(buffer.count), output.path)
                }
            }
        }.value
        guard code == 0 else {
            lastMessage = orca_session_last_error(session).map { String(cString: $0) }
                ?? String(localized: "Unable to save sliced plates.")
            return nil
        }
        lastMessage = String(localized: "Saved all sliced plates.")
        return output
        #else
        lastMessage = "Engine not linked"
        return nil
        #endif
    }

    enum ModelExportFormat: CaseIterable, Sendable {
        case stl, stls, drc, drcs, generic3MF

        var title: String {
            switch self {
            case .stl: String(localized: "Export all objects as one STL…")
            case .stls: String(localized: "Export all objects as STLs…")
            case .drc: String(localized: "Export all objects as one DRC…")
            case .drcs: String(localized: "Export all objects as DRCs…")
            case .generic3MF: String(localized: "Export Generic 3MF…")
            }
        }

        var fileExtension: String {
            switch self {
            case .stl, .stls: "stl"
            case .drc, .drcs: "drc"
            case .generic3MF: "3mf"
            }
        }

        var separatesObjects: Bool { self == .stls || self == .drcs }

        #if ORCA_LINKED
        var native: orca_model_export_format_t {
            switch self {
            case .stl: ORCA_MODEL_EXPORT_STL
            case .stls: ORCA_MODEL_EXPORT_STLS
            case .drc: ORCA_MODEL_EXPORT_DRC
            case .drcs: ORCA_MODEL_EXPORT_DRCS
            case .generic3MF: ORCA_MODEL_EXPORT_GENERIC_3MF
            }
        }
        #endif
    }

    var hasInactivePlateHistory: Bool {
        plates.enumerated().contains { index, plate in
            index != currentPlateIndex && (!plate.undo.isEmpty || !plate.redo.isEmpty)
        }
    }

    var hasModelsToExport: Bool {
        hasModel || plates.enumerated().contains {
            $0.offset != currentPlateIndex && $0.element.snapshot?.pathExtension == "3mf"
        }
    }

    @MainActor
    func exportModels(_ format: ModelExportFormat, dracoBits: Int32 = 0) async -> (files: [URL], directory: URL, warning: String?)? {
        guard requireIdleSession() else { return nil }
        #if ORCA_LINKED
        guard let session, hasModelsToExport else {
            lastMessage = String(localized: "Add a model before exporting models.")
            return nil
        }
        let active = currentPlateIndex
        let snapshots: [URL?] = plates.enumerated().map { index, plate in
            index != active && plate.snapshot?.pathExtension == "3mf" ? plate.snapshot : nil
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bits = UInt(bitPattern: session)
        sessionBusy = true
        sessionBusyMessage = String(localized: "Exporting models…")
        defer { sessionBusy = false }
        do {
            return try await Task.detached(priority: .userInitiated) {
                let manager = FileManager.default
                do {
                    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                    let base = directory.appendingPathComponent("Models", isDirectory: format.separatesObjects)
                    let output = format.separatesObjects ? base : base.appendingPathExtension(format.fileExtension)
                    let allocated = snapshots.map { $0.flatMap { strdup($0.path) } }
                    defer { allocated.forEach { free($0) } }
                    guard zip(snapshots, allocated).allSatisfy({ $0.0 == nil || $0.1 != nil }) else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    let pointers: [UnsafePointer<CChar>?] = allocated.map { $0.map { UnsafePointer($0) } }
                    let worker = OpaquePointer(bitPattern: bits)
                    let code = pointers.withUnsafeBufferPointer { buffer in
                        orca_session_export_models_with_draco_bits(worker, format.native, buffer.baseAddress,
                                                                   Int32(buffer.count), Int32(active), output.path, dracoBits)
                    }
                    let message = orca_session_last_error(worker).map { String(cString: $0) }
                    guard code >= 0 else {
                        throw SliceError(message: message ?? String(localized: "Could not export the models."))
                    }
                    let files = format.separatesObjects
                        ? try manager.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
                            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                        : [output]
                    return (files, directory, code > 0 ? message : nil)
                } catch {
                    try? manager.removeItem(at: directory)
                    throw error
                }
            }.value
        } catch {
            lastMessage = error.localizedDescription
            return nil
        }
        #else
        lastMessage = "Engine not linked"
        return nil
        #endif
    }

    var canPublish3MF: Bool {
        #if ORCA_LINKED
        hasModel && presetsLoaded && !sessionBusy && !presetsLoading && !sliceRunning
        #else
        false
        #endif
    }

    @MainActor
    func published3MFOptions() async -> Publish3MFOptions? {
        #if ORCA_LINKED
        guard canPublish3MF, let session else {
            lastMessage = String(localized: "Load the preset catalog and add a model before publishing a 3MF.")
            return nil
        }
        sessionBusy = true
        sessionBusyMessage = String(localized: "Reading publishable settings…")
        defer { sessionBusy = false }
        let bits = UInt(bitPattern: session)
        let options = await Task.detached(priority: .userInitiated) {
            let worker = OpaquePointer(bitPattern: bits)
            guard let text = orca_session_publish_options(worker) else { return nil as Publish3MFOptions? }
            return try? JSONDecoder().decode(Publish3MFOptions.self, from: Data(String(cString: text).utf8))
        }.value
        if options == nil {
            lastMessage = orca_session_last_error(session).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
                ?? String(localized: "Could not read publishable settings.")
        }
        return options
        #else
        lastMessage = String(localized: "Published 3MF export requires the native engine.")
        return nil
        #endif
    }

    @MainActor
    func exportPublished3MF(name: String, request: Publish3MFSelection.Request) async -> URL? {
        #if ORCA_LINKED
        guard canPublish3MF, let session else {
            lastMessage = String(localized: "Wait for the current operation to finish before exporting a 3MF.")
            return nil
        }
        guard let stem = Publish3MFSelection.fileStem(name) else {
            lastMessage = String(localized: "Choose a shorter 3MF name without path separators or a .gcode ending.")
            return nil
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let output = directory.appendingPathComponent(stem).appendingPathExtension("3mf")
        let bits = UInt(bitPattern: session)
        sessionBusy = true
        sessionBusyMessage = String(localized: "Exporting published 3MF…")
        defer { sessionBusy = false }
        do {
            return try await Task.detached(priority: .userInitiated) {
                let manager = FileManager.default
                try manager.createDirectory(at: directory, withIntermediateDirectories: false)
                let selectionJSON = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
                let worker = OpaquePointer(bitPattern: bits)
                let code = output.path.withCString { path in
                    selectionJSON.withCString { orca_session_publish_3mf(worker, path, $0) }
                }
                guard code == 0 else {
                    let error = orca_session_last_error(worker).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
                    throw SliceError(message: error ?? String(localized: "Could not export the published 3MF."))
                }
                guard let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 64 else {
                    throw CocoaError(.fileWriteUnknown)
                }
                return output
            }.value
        } catch {
            try? FileManager.default.removeItem(at: directory)
            lastMessage = error.localizedDescription
            return nil
        }
        #else
        lastMessage = String(localized: "Published 3MF export requires the native engine.")
        return nil
        #endif
    }

    /// Desktop projects share a global configuration. If independent plates
    /// cannot be expressed by a single project, preserve every occupied slot in
    /// its own file. A failed write never replaces a previously saved project.
    @MainActor
    func saveProject3MF(allPlates: Bool = false, title: String? = nil) async -> [URL]? {
        #if ORCA_LINKED
        guard requireIdleSession(), let session else { return nil }
        let active = currentPlateIndex
        let sources: [(Int, URL?)] = plates.indices.compactMap { index in
            if index == active { return hasModel ? (index, nil) : nil }
            guard allPlates, let input = plates[index].snapshot, input.pathExtension == "3mf" else { return nil }
            return (index, input)
        }
        guard !sources.isEmpty else { lastMessage = String(localized: "Nothing to save"); return nil }
        let folder = RecentProjectFiles.shared.root.appendingPathComponent("Projects", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let name = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = name.lowercased().hasSuffix(".3mf") ? String(name.dropLast(4)) : name
        let base = stem.isEmpty ? "OrcaSlicer" : stem
        guard !base.lowercased().hasSuffix(".gcode") else {
            lastMessage = String(localized: "Choose a name without .gcode. That ending identifies a sliced file.")
            return nil
        }
        guard base.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/:\\"))) == nil,
              base.utf8.count <= 180 else {
            lastMessage = String(localized: "Choose a shorter name without path separators.")
            return nil
        }
        let bits = UInt(bitPattern: session)
        sessionBusy = true
        sessionBusyMessage = String(localized: "Saving project…")
        defer { sessionBusy = false }
        let snapshots: [String?] = plates.indices.map { index in
            guard index != active, let file = plates[index].snapshot, file.pathExtension == "3mf" else { return nil }
            return file.path
        }
        let names: [String] = plates.indices.map { index in
            let name = index == active ? modelName : plates[index].name
            return name ?? String(localized: "Plate \(index + 1)")
        }
        let combined = allPlates && plates.count > 1
        do {
            let files: [URL] = try await Task.detached(priority: .userInitiated) { () throws -> [URL] in
                let manager = FileManager.default
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                if combined {
                    let output = folder.appendingPathComponent(base).appendingPathExtension("3mf")
                    let worker = OpaquePointer(bitPattern: bits)
                    let paths = snapshots.map { $0.flatMap { strdup($0) } }
                    let titles = names.map { strdup($0) }
                    defer { paths.forEach { free($0) }; titles.forEach { free($0) } }
                    guard zip(snapshots, paths).allSatisfy({ $0.0 == nil || $0.1 != nil }),
                          titles.allSatisfy({ $0 != nil }) else { throw CocoaError(.fileWriteUnknown) }
                    let inputs: [UnsafePointer<CChar>?] = paths.map { $0.map { UnsafePointer($0) } }
                    let labels: [UnsafePointer<CChar>?] = titles.map { $0.map { UnsafePointer($0) } }
                    let code = inputs.withUnsafeBufferPointer { input in
                        labels.withUnsafeBufferPointer { names in
                            orca_session_save_project(worker, output.path, input.baseAddress, names.baseAddress,
                                                      Int32(input.count), Int32(active))
                        }
                    }
                    if code == 0 {
                        guard let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 64 else {
                            throw CocoaError(.fileWriteUnknown)
                        }
                        return [output]
                    }
                    // Only the native writer can determine whether a difference
                    // in settings is representable by a desktop plate override.
                    guard code == 1 else {
                        throw SliceError(message: orca_session_last_error(worker).map { String(cString: $0) } ??
                                         String(localized: "Could not save the project."))
                    }
                }
                var results: [URL] = []
                for (index, input) in sources {
                    let stem = combined ? "\(base) - Plate \(index + 1)" : base
                    let output = folder.appendingPathComponent(stem).appendingPathExtension("3mf")
                    if let input {
                        try manager.copyItem(at: input, to: output)
                    } else {
                        let s = OpaquePointer(bitPattern: bits)
                        guard output.path.withCString({ orca_session_save_3mf(s, $0) }) == 0 else {
                            throw SliceError(message: orca_session_last_error(s).map { String(cString: $0) } ??
                                             String(localized: "Could not save a plate."))
                        }
                    }
                    guard let size = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 64 else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    results.append(output)
                }
                return results
            }.value
            for file in files.reversed() { rememberRecent(url: file) }
            if combined && files.first?.lastPathComponent != base + ".3mf" {
                lastMessage = String(localized: "Different plate settings required separate 3MF files. All saved in OrcaSlicer/Projects.")
            } else {
                lastMessage = String(localized: "Saved \(base).3mf in OrcaSlicer/Projects")
            }
            return files
        } catch {
            try? FileManager.default.removeItem(at: folder)
            lastMessage = error.localizedDescription
            return nil
        }
        #else
        return nil
        #endif
    }

    @MainActor
    func startNewProject() async -> Bool {
        #if ORCA_LINKED
        guard requireIdleSession(), let session else { return false }
        sessionBusy = true
        sessionBusyMessage = String(localized: "Starting new project…")
        defer { sessionBusy = false }
        var discard = Set((undoStack + redoStack).map(\.url))
        for plate in plates {
            if let file = plate.snapshot { discard.insert(file) }
            discard.formUnion((plate.undo + plate.redo).map(\.url))
        }
        let bits = UInt(bitPattern: session)
        let cleared = await Task.detached(priority: .userInitiated) {
            orca_session_clear_model(OpaquePointer(bitPattern: bits)) == 0
        }.value
        guard cleared else { lastMessage = String(localized: "Could not clear the project."); return false }
        plates = [PlateSlot()]
        currentPlateIndex = 0
        plateCount = 1
        undoStack = []
        redoStack = []
        refreshUndoFlags()
        restoreCalibration(nil, in: session)
        explodeFactor = 0
        modelName = nil
        hasModel = false
        selectedObjectIndex = -1
        clearPaintOverlay()
        refreshObjectList()
        refreshMesh()
        refreshBounds()
        refreshModelInfo()
        lastMessage = String(localized: "New project")
        if let directory = openedPlateDirectory { discard.insert(directory) }
        openedPlateDirectory = nil
        discardProjectFiles(discard)
        return true
        #else
        return false
        #endif
    }

    // MARK: Multi-plate slots

    private var openedPlateDirectory: URL?

    private func discardProjectFiles(_ files: Set<URL>) {
        guard !files.isEmpty else { return }
        Task.detached(priority: .utility) {
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
    }

    @MainActor
    private func replaceImportedSlots(directory: URL?, layout: OpenedProjectPlates?) {
        var files = Set((undoStack + redoStack).map(\.url))
        for index in plates.indices where directory != nil || index == currentPlateIndex {
            let plate = plates[index]
            if let url = plate.snapshot { files.insert(url) }
            files.formUnion((plate.undo + plate.redo).map(\.url))
        }
        if let directory {
            if let old = openedPlateDirectory { files.insert(old) }
            openedPlateDirectory = layout == nil ? nil : directory
            if let layout {
                plates = layout.plates.indices.map { index in
                    let name = layout.plates[index].name
                    return PlateSlot(snapshot: layout.snapshot(for: index, in: directory),
                                     name: name.isEmpty ? String(localized: "Plate \(index + 1)") : name)
                }
                currentPlateIndex = layout.active
            } else {
                plates = [PlateSlot()]
                currentPlateIndex = 0
            }
            plateCount = plates.count
        } else {
            plates[currentPlateIndex] = PlateSlot()
        }
        undoStack = []
        redoStack = []
        refreshUndoFlags()
        selectedObjectIndex = -1
        explodeFactor = 0
        clearPaintOverlay()
        optionReadCache.removeAll()
        discardProjectFiles(files)
    }

    private var platesDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("OrcaSlicer/plates", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Use a fresh path for each write. Reusing numbered files after deleting
    /// a middle plate used to overwrite the next plate when another was added.
    private enum PlateChange { case select, add, duplicate, remove }

    @MainActor
    private func changePlate(to index: Int, action: PlateChange = .select) async -> Bool {
        let adding = action == .add || action == .duplicate
        let removing = action == .remove
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let session, plates.indices.contains(currentPlateIndex),
              adding ? index == plates.count : plates.indices.contains(index) else { return false }
        let old = currentPlateIndex
        if index == old { return !removing }
        let target: PlateSlot
        switch action {
        case .add: target = PlateSlot()
        case .duplicate:
            target = PlateSlot(calibration: calibration, name: modelName, selection: objectSelection)
        case .select, .remove: target = plates[index]
        }
        let dest = platesDir.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(hasModel ? "3mf" : "json")
        let model = hasModel
        let bits = UInt(bitPattern: session)
        let restore = target.snapshot
        sessionBusy = true
        sessionBusyMessage = action == .duplicate ? "Duplicating plate…" : (adding ? "Adding plate…" : "Switching plates…")
        let error = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let s = OpaquePointer(bitPattern: bits) else { return "No session" }
            if !removing {
                let rc = dest.path.withCString { model ? orca_session_snapshot(s, $0) : orca_session_export_config(s, $0) }
                guard rc == 0 else { return "Could not save the current plate. Check available storage." }
                // The snapshot now owns the source. Keep the current in-memory session
                // as the copy so large models need no second import or mesh allocation.
                if action == .duplicate { return nil }
            }
            if let restore {
                guard FileManager.default.fileExists(atPath: restore.path) else { return "The plate snapshot is unavailable." }
                if restore.pathExtension == "3mf" {
                    guard restore.path.withCString({ orca_session_restore_snapshot(s, $0) }) == 0 else {
                        return orca_session_last_error(s).map { String(cString: $0) } ?? "Cannot open the selected plate."
                    }
                    return nil
                }
                guard restore.path.withCString({ orca_session_load_config(s, $0) }) == 0 else {
                    return "Cannot restore the empty plate's settings."
                }
            }
            return orca_session_clear_model(s) == 0 ? nil : "Cannot clear the active plate."
        }.value
        sessionBusy = false
        if let error {
            if !removing { try? FileManager.default.removeItem(at: dest) }
            lastMessage = error
            return false
        }

        if let previous = plates[old].snapshot { try? FileManager.default.removeItem(at: previous) }
        if removing {
            for entry in undoStack + redoStack { try? FileManager.default.removeItem(at: entry.url) }
            plates.remove(at: old)
        } else {
            plates[old] = PlateSlot(calibration: calibration, snapshot: dest, name: modelName, selection: objectSelection,
                                    undo: undoStack, redo: redoStack)
        }
        if adding { plates.append(target) }
        currentPlateIndex = removing && index > old ? index - 1 : index
        plateCount = plates.count
        restoreCalibration(target.calibration, in: session)
        undoStack = target.undo
        redoStack = target.redo
        refreshUndoFlags()
        clearPaintOverlay()
        explodeFactor = 0
        hasModel = orca_session_object_count(session) > 0
        modelName = hasModel ? target.name : nil
        objectSelection = hasModel ? target.selection : .all
        optionReadCache.removeAll()
        readBedSize()
        refreshObjectList()
        refreshObjectFilamentColors()
        refreshMesh()
        refreshBounds()
        refreshModelInfo()
        lastMessage = "Plate \(currentPlateIndex + 1) · \(objectCount) object(s)"
        return true
        #else
        return false
        #endif
    }

    @MainActor
    @discardableResult
    func selectPlate(_ index: Int) async -> Bool {
        await changePlate(to: index)
    }

    @MainActor
    @discardableResult
    func addPlate() async -> Bool {
        await changePlate(to: plates.count, action: .add)
    }

    @MainActor
    @discardableResult
    func duplicateCurrentPlate() async -> Bool {
        await changePlate(to: plates.count, action: .duplicate)
    }

    @MainActor
    @discardableResult
    func removeCurrentPlate() async -> Bool {
        guard plates.count > 1 else {
            lastMessage = "Need at least one plate"
            return false
        }
        let neighbor = currentPlateIndex + 1 < plates.count ? currentPlateIndex + 1 : currentPlateIndex - 1
        return await changePlate(to: neighbor, action: .remove)
    }

    // MARK: - wx-parity: undo stack (3MF snapshots) + per-object settings

    private struct UndoEntry {
        var calibration: CalibrationSweep?
        let url: URL
        let label: String
    }
    private var undoStack: [UndoEntry] = []
    private var redoStack: [UndoEntry] = []
    private let maxUndo = 40
    @Published var canUndo = false
    @Published var canRedo = false
    /// How many undo steps are available (for UI)
    @Published var undoDepth: Int = 0
    @Published var redoDepth: Int = 0

    private func undoDir() -> URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("OrcaUndo", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func refreshUndoFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        undoDepth = undoStack.count
        redoDepth = redoStack.count
    }

    private func writeSnapshotFile(session s: OpaquePointer, prefix: String) -> URL? {
        #if ORCA_LINKED
        let url = undoSnapshotURL(prefix: prefix)
        return Self.writeUndoSnapshot(session: s, to: url) ? url : nil
        #else
        return nil
        #endif
    }

    private func undoSnapshotURL(prefix: String) -> URL {
        // Native 3MF saving requires a model. An empty plate still needs its
        // configuration in history, using the existing native JSON serializer.
        let suffix = hasModel ? "3mf" : "json"
        return undoDir().appendingPathComponent("\(prefix)_\(UUID().uuidString).\(suffix)")
    }

    #if ORCA_LINKED
    private static func writeUndoSnapshot(session: OpaquePointer, to url: URL) -> Bool {
        let rc = url.path.withCString {
            url.pathExtension == "3mf" ? orca_session_snapshot(session, $0) : orca_session_export_config(session, $0)
        }
        guard rc == 0, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 64 else {
            try? FileManager.default.removeItem(at: url)
            return false
        }
        return true
    }
    #endif

    private func applySnapshotFile(_ url: URL) -> Bool {
        #if ORCA_LINKED
        guard let s = session else { return false }
        if url.pathExtension == "json" {
            guard url.path.withCString({ orca_session_load_config(s, $0) }) == 0 else { return false }
            clearPlate()
            readBedSize()
            refreshObjectFilamentColors()
            return true
        }
        let rc = url.path.withCString { orca_session_restore_snapshot(s, $0) }
        guard rc == 0 else { return false }
        let n = Int(orca_session_object_count(s))
        hasModel = n > 0
        if hasModel {
            refreshObjectList()
            refreshMesh()
            refreshBounds()
            refreshModelInfo()
            readBedSize()
            // Keep selection if still valid
            if selectedObjectIndex >= n {
                selectedObjectIndex = n > 0 ? 0 : -1
            }
        } else {
            clearPlate()
        }
        return true
        #else
        return false
        #endif
    }

    /// Call before destructive/transform operations (desktop Edit → Undo stack).
    func pushUndoSnapshot(label: String = "edit") {
        guard requireIdleSession() else { return }
        #if ORCA_LINKED
        guard let s = session else { return }
        guard let url = writeSnapshotFile(session: s, prefix: "undo") else {
            // Don't wipe existing stack if this push fails
            return
        }
        recordUndoSnapshot(url, label: label)
        // Don't stomp lastMessage (caller sets "Moved…" etc.)
        #endif
    }

    private func recordUndoSnapshot(_ url: URL, label: String) {
        undoStack.append(UndoEntry(calibration: calibration, url: url, label: label))
        while undoStack.count > maxUndo {
            let old = undoStack.removeFirst()
            try? FileManager.default.removeItem(at: old.url)
        }
        // New edit branch invalidates redo
        for e in redoStack { try? FileManager.default.removeItem(at: e.url) }
        redoStack.removeAll()
        refreshUndoFlags()
    }

    func undo() {
        #if ORCA_LINKED
        guard !sessionBusy, !sliceRunning, !presetsLoading else {
            lastMessage = "Wait for the current operation to finish"
            return
        }
        guard let s = session, let entry = undoStack.last else {
            lastMessage = "Nothing to undo"
            refreshUndoFlags()
            return
        }
        // Commit stack changes only after capture and restore both succeed.
        guard let redoURL = writeSnapshotFile(session: s, prefix: "redo") else {
            lastMessage = String(localized: "Could not save the current state for Redo. The model was not changed.")
            return
        }
        let previousSweep = calibration
        if applySnapshotFile(entry.url) {
            restoreCalibration(entry.calibration, in: s)
            undoStack.removeLast()
            redoStack.append(UndoEntry(calibration: previousSweep, url: redoURL, label: entry.label))
            lastMessage = "Undo · \(entry.label) · \(undoStack.count) left"
            try? FileManager.default.removeItem(at: entry.url)
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "undo failed"
            try? FileManager.default.removeItem(at: redoURL)
        }
        refreshUndoFlags()
        #endif
    }

    func redo() {
        #if ORCA_LINKED
        guard !sessionBusy, !sliceRunning, !presetsLoading else {
            lastMessage = "Wait for the current operation to finish"
            return
        }
        guard let s = session, let entry = redoStack.last else {
            lastMessage = "Nothing to redo"
            refreshUndoFlags()
            return
        }
        guard let undoURL = writeSnapshotFile(session: s, prefix: "undo") else {
            lastMessage = String(localized: "Could not save the current state for Undo. The model was not changed.")
            return
        }
        let previousSweep = calibration
        if applySnapshotFile(entry.url) {
            restoreCalibration(entry.calibration, in: s)
            redoStack.removeLast()
            undoStack.append(UndoEntry(calibration: previousSweep, url: undoURL, label: entry.label))
            lastMessage = "Redo · \(entry.label)"
            try? FileManager.default.removeItem(at: entry.url)
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "redo failed"
            try? FileManager.default.removeItem(at: undoURL)
        }
        refreshUndoFlags()
        #endif
    }

    /// Full-app integration fixture using real native history snapshots.
    @MainActor
    func instanceHistorySmokeTest() async -> String {
        #if ORCA_LINKED
        guard requireIdleSession(), hasModel, objectCount == 1, undoStack.isEmpty, redoStack.isEmpty,
              let originalCopies = objectInstanceCounts.first else {
            return "FAIL: instance history fixture needs a fresh single-object plate"
        }
        let selection = objectSelection
        let message = lastMessage
        defer { objectSelection = selection; lastMessage = message }
        clearSelection()
        guard !hasObjectSelection, !allObjectsSelected, !(await deleteSelected()), !(await duplicateSelected()),
              !(await editModelClipboard(.cut)), !applyTransform(.scale(2, 2, 2), target: .object),
              !canUndo, objectCount == 1, objectInstanceCounts == [originalCopies] else {
            return "FAIL: Deselect allowed a whole-plate edit"
        }
        selectAllObjects()
        guard hasObjectSelection, allObjectsSelected else { return "FAIL: Select All did not restore the plate target" }
        selectedObjectIndex = 0
        let originalHeight = getOption("layer_height") ?? ""
        guard await editMesh(.copies(0)), !hasModel, canUndo else { return "FAIL: zero copies did not create undo" }
        setOption("layer_height", value: "0.31")
        undo()
        guard hasModel, objectInstanceCounts == [originalCopies], getOption("layer_height") == originalHeight, canRedo else {
            return "FAIL: Undo did not restore the deleted object/settings or preserve Redo"
        }
        redo()
        guard !hasModel, objectCount == 0, getOption("layer_height") == "0.31", canUndo else {
            return "FAIL: Redo did not restore the empty plate and its own settings"
        }
        guard addPrimitive(kind: 0, x: 5, y: 5, z: 5), objectCount == 1 else { return "FAIL: add on empty plate" }
        undo()
        guard !hasModel, canRedo else { return "FAIL: adding the first primitive is not undoable" }
        redo()
        guard hasModel, objectInstanceCounts == [1] else { return "FAIL: first primitive Redo" }
        translate(dx: 15, dy: -10, recordUndo: false)
        guard let displaced = mesh?.min,
              await arrange(spacing: 6, allowRotation: false, alignToY: false),
              let arranged = mesh?.min, simd_distance(displaced, arranged) > 1 else {
            return "FAIL: Arrange did not update the primitive's placement"
        }
        undo()
        guard let undone = mesh?.min, simd_distance(undone, displaced) < 0.001, canRedo else {
            return "FAIL: Arrange Undo did not restore the displaced placement"
        }
        redo()
        guard let redone = mesh?.min, simd_distance(redone, arranged) < 0.001 else {
            return "FAIL: Arrange Redo did not restore the arranged placement"
        }
        undo()
        undo()
        let textUndoDepth = undoDepth
        let textRedoDepth = redoDepth
        guard !(await addText("   ", fontHeight: 10, thickness: 2)),
              !hasModel, undoDepth == textUndoDepth, redoDepth == textRedoDepth else {
            return "FAIL: invalid text changed empty-plate history"
        }
        guard await addText("O O", fontHeight: 10, thickness: 2), objectCount == 1, !canRedo else {
            return "FAIL: add text on an empty plate"
        }
        undo()
        guard !hasModel, canRedo, getOption("layer_height") == "0.31" else { return "FAIL: Undo first text" }
        redo()
        guard hasModel, objectNames == ["O O"] else { return "FAIL: Redo first text" }
        undo()
        undo()
        guard hasModel, objectInstanceCounts == [originalCopies], getOption("layer_height") == originalHeight else {
            return "FAIL: history did not return to the imported model"
        }
        selectedObjectIndex = 0
        let textureFixture = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAAAAADhZOFXAAAAI0lEQVR4nGNgYDAw2LLl/38GOAOdz8AAoQwMEAwItWULnAEAP0QeMcCHa54AAAAASUVORK5CYII=")!
        guard let originalIndices = objectMeshes.first?.indices.count,
              await editMesh(.textureDisplacement(part: 0, png: textureFixture, depth: 0.4, tileSize: 6,
                refinement: 0.6, projection: .triplanar, invert: false)),
              let bakedIndices = objectMeshes.first?.indices.count, bakedIndices > originalIndices else {
            return "FAIL: texture bake did not refresh the tessellated model"
        }
        undo()
        guard objectMeshes.first?.indices.count == originalIndices, canRedo else { return "FAIL: texture bake Undo" }
        redo()
        guard objectMeshes.first?.indices.count == bakedIndices else { return "FAIL: texture bake Redo" }
        undo()
        selectedObjectIndex = 0
        let oldPartValue = getObjectOption(index: 0, key: "wall_loops", target: .part(0))
        guard heightRanges(object: 0).isEmpty,
              await editMesh(.heightRange(object: 0, index: -1, bounds: .init(low: 1, high: 3))),
              await editMesh(.overrideValue(object: 0, target: .range(0), key: "wall_loops", value: "6")),
              await editMesh(.overrideValue(object: 0, target: .part(0), key: "wall_loops", value: oldPartValue == "7" ? "8" : "7"))
        else { return "FAIL: part and height range edits" }
        undo()
        guard getObjectOption(index: 0, key: "wall_loops", target: .part(0)) == oldPartValue,
              getObjectOption(index: 0, key: "wall_loops", target: .range(0)) == "6" else {
            return "FAIL: part Undo changed the height range"
        }
        undo()
        undo()
        guard heightRanges(object: 0).isEmpty else { return "FAIL: height range Undo" }
        redo()
        guard heightRanges(object: 0) == [.init(low: 1, high: 3)] else { return "FAIL: height range Redo" }
        undo()
        selectedObjectIndex = 0
        let depths = (undoStack.count, redoStack.count)
        guard await editMesh(.copies(originalCopies)), await editMesh(.copies(-1)) == false,
              undoStack.count == depths.0, redoStack.count == depths.1 else {
            return "FAIL: unchanged/invalid copies changed history"
        }
        guard await duplicateSelected(), objectCount == 2, canUndo, !canRedo else {
            return "FAIL: public Duplicate did not create an independent undoable object"
        }
        undo()
        guard objectCount == 1, canRedo else { return "FAIL: Duplicate Undo" }
        redo()
        guard objectCount == 2, await deleteSelected(), objectCount == 1 else { return "FAIL: public Delete" }
        undo()
        guard objectCount == 2, await clearPlateWithUndo(), !hasModel else { return "FAIL: public Clear" }
        undo()
        guard objectCount == 2, canRedo else { return "FAIL: Clear Undo" }
        redo()
        guard !hasModel else { return "FAIL: Clear Redo" }
        undo()
        undo()
        guard objectCount == 1 else { return "FAIL: restore original before whole-plate actions" }
        selectedObjectIndex = -1
        guard await duplicateSelected(), objectCount == 2 else { return "FAIL: duplicate whole selection" }
        selectedObjectIndex = -1
        guard await duplicateSelected(), objectCount == 4 else { return "FAIL: duplicate all objects did not include every source" }
        guard await deleteSelected(), !hasModel else { return "FAIL: Delete with All selected did not clear the whole selection" }
        undo()
        guard objectCount == 4 else { return "FAIL: whole selection Delete Undo" }
        undo()
        guard objectCount == 2 else { return "FAIL: whole selection Duplicate Undo" }
        undo()
        guard objectCount == 1, objectInstanceCounts == [originalCopies] else { return "FAIL: original plate after bulk history" }
        for entry in undoStack + redoStack { try? FileManager.default.removeItem(at: entry.url) }
        undoStack.removeAll(); redoStack.removeAll(); refreshUndoFlags()
        let broken = undoDir().appendingPathComponent("invalid-history-\(UUID().uuidString).json")
        do { try Data("invalid config".utf8).write(to: broken) }
        catch { return "FAIL: cannot create history failure fixture" }
        defer { try? FileManager.default.removeItem(at: broken) }
        undoStack.append(UndoEntry(url: broken, label: "invalid-test")); refreshUndoFlags()
        let revision = meshRevision
        undo()
        guard undoStack.count == 1, redoStack.isEmpty, hasModel, meshRevision == revision,
              getOption("layer_height") == originalHeight, objectInstanceCounts == [originalCopies] else {
            return "FAIL: failed restore changed the model/settings/history"
        }
        undoStack.removeAll(); refreshUndoFlags()
        // Delete the middle plate, append another one and ensure that their
        // snapshots and Undo stacks cannot collide even after renumbering.
        guard await addPlate(), !hasModel, !canUndo, addPrimitive(kind: 0, x: 5, y: 5, z: 5),
              setCalib(mode: 6, start: 200, end: 220, step: 5),
              await duplicateCurrentPlate(), currentPlateIndex == 2, calibMode == 6, !canUndo,
              objectCount == 1, abs(modelVolumeMm3 - 125) < 0.5,
              addPrimitive(kind: 0, x: 3, y: 3, z: 3), objectCount == 2, canUndo,
              await selectPlate(1), objectCount == 1, canUndo, calibMode == 6,
              await selectPlate(2), objectCount == 2, canUndo,
              await removeCurrentPlate(), currentPlateIndex == 1, objectCount == 1, calibMode == 6,
              await addPlate(), calibMode == 0, !hasModel, !canUndo, addPrimitive(kind: 0, x: 8, y: 8, z: 8),
              await selectPlate(1), calibMode == 6, canUndo, abs(modelVolumeMm3 - 125) < 0.5,
              await removeCurrentPlate(), calibMode == 0, currentPlateIndex == 1, abs(modelVolumeMm3 - 512) < 0.5,
              await addPlate(), !canUndo, addPrimitive(kind: 0, x: 10, y: 10, z: 10),
              await selectPlate(1), canUndo, abs(modelVolumeMm3 - 512) < 0.5 else {
            return "FAIL: multiple plate snapshots or edit histories collided"
        }
        undo()
        guard !hasModel, canRedo, await selectPlate(2), abs(modelVolumeMm3 - 1000) < 0.5, !canRedo,
              await removeCurrentPlate(), !hasModel, canRedo, await removeCurrentPlate(),
              currentPlateIndex == 0, plateCount == 1, !canUndo, !canRedo,
              objectInstanceCounts == [originalCopies] else {
            return "FAIL: plate switch lost the original or crossed Undo histories"
        }
        selectedObjectIndex = 0
        guard await editModelClipboard(.copy), !canUndo, await addPlate(), !hasModel, canPasteModel else {
            return "FAIL: copying model geometry changed history or lost clipboard on plate switch"
        }
        setOption("layer_height", value: "0.31")
        guard await editModelClipboard(.paste), hasModel, canUndo, objectInstanceCounts == [originalCopies],
              getOption("layer_height") == "0.31" else {
            return "FAIL: paste did not preserve the empty destination plate's configuration and copy count"
        }
        undo()
        guard !hasModel, canRedo, canPasteModel, getOption("layer_height") == "0.31" else {
            return "FAIL: paste Undo lost empty-plate state or clipboard"
        }
        redo()
        guard hasModel, await editModelClipboard(.cut), !hasModel, canUndo, canPasteModel else {
            return "FAIL: paste Redo or cut"
        }
        undo()
        guard hasModel, canRedo, objectInstanceCounts == [originalCopies] else {
            return "FAIL: cut Undo did not recover geometry"
        }
        redo()
        guard !hasModel, await removeCurrentPlate(), currentPlateIndex == 0, plateCount == 1,
              objectInstanceCounts == [originalCopies], !canUndo, canPasteModel else {
            return "FAIL: cut Redo or source plate changed"
        }
        let previousRecents = recentModelPaths
        defer {
            recentModelPaths = previousRecents
            UserDefaults.standard.set(previousRecents, forKey: Self.recentKey)
        }
        guard await duplicateCurrentPlate(), await saveProject3MF(title: "../unsafe") == nil,
              let files = await saveProject3MF(allPlates: true, title: "Fixture.3mf"), files.count == 1,
              let saved = files.first else {
            return "FAIL: project save and path validation"
        }
        guard let exported = await exportModels(.generic3MF), let project = exported.files.first else {
            return "FAIL: export a single project containing two plates"
        }
        defer { try? FileManager.default.removeItem(at: exported.directory) }
        guard await loadDocumentModel(url: project, append: false), plateCount == 2, currentPlateIndex == 0,
              !canUndo, !canRedo, objectInstanceCounts == [originalCopies],
              await selectPlate(1), currentPlateIndex == 1, objectInstanceCounts == [originalCopies] else {
            return "FAIL: restore multiple project plates and their separate snapshots"
        }
        let missing = exported.directory.appendingPathComponent("missing.3mf")
        guard !(await loadDocumentModel(url: missing, append: false)), plateCount == 2, currentPlateIndex == 1,
              objectInstanceCounts == [originalCopies], await selectPlate(0), objectInstanceCounts == [originalCopies] else {
            return "FAIL: failed import must preserve active and inactive plates"
        }
        let savedFolder = saved.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: savedFolder) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: savedFolder.path))?.sorted()
        guard names == ["Fixture.3mf"],
              RecentProjectFiles.shared.reachable(saved), recentModelPaths.first == RecentProjectFiles.shared.key(for: saved),
              await startNewProject(), !hasModel, plateCount == 1, objectCount == 0, !canUndo, !canRedo,
              await loadDocumentModel(url: saved, append: false), plateCount == 2, currentPlateIndex == 0,
              objectInstanceCounts == [originalCopies], await selectPlate(1), objectInstanceCounts == [originalCopies] else {
            return "FAIL: save both plates, new project, and reopen saved project"
        }
        return "PASS: distinct plate histories and slots, clipboard Undo/Redo, save and reopen, Duplicate plate, native copies, empty-plate config/first primitive, Arrange, text and texture Undo/Redo, public/bulk Duplicate/Delete/Clear, no-op/invalid edits and failed restore"
        #else
        return "FAIL: engine not linked"
        #endif
    }

    @discardableResult
    func setObjectOption(index: Int, key: String, value: String) -> Bool {
        #if ORCA_LINKED
        guard let s = session, objectNames.indices.contains(index), !sessionBusy, !sliceRunning, !presetsLoading else {
            lastMessage = "Wait for the current operation to finish, then select an object"; return false
        }
        if getObjectOption(index: index, key: key) == value { return true }
        let snapshot = writeSnapshotFile(session: s, prefix: "undo")
        let rc = key.withCString { k in
            value.withCString { v in
                orca_session_set_object_option(s, Int32(index), k, v)
            }
        }
        if rc == 0 {
            if let snapshot { recordUndoSnapshot(snapshot, label: key) }
            invalidateSlice()
            if key == "extruder" { refreshObjectFilamentColors() }
            lastMessage = "Object \(index + 1): \(key)=\(value)"
            return true
        }
        if let snapshot { try? FileManager.default.removeItem(at: snapshot) }
        lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "object option failed"
        return false
        #else
        return false
        #endif
    }

    enum OverrideTarget: Hashable, Sendable {
        case object
        case part(Int)
        case range(Int)

        var scope: Int32 {
            switch self { case .object: return 0; case .part: return 1; case .range: return 2 }
        }
        var child: Int32 {
            switch self {
            case .object: return 0
            case .part(let i), .range(let i): return Int32(clamping: i)
            }
        }
    }

    struct HeightRange: Equatable, Sendable {
        let low: Double
        let high: Double
    }

    func heightRanges(object: Int) -> [HeightRange] {
        #if ORCA_LINKED
        guard let session, objectNames.indices.contains(object),
              !sessionBusy, !sliceRunning, !presetsLoading else { return [] }
        let index = Int32(object)
        return (0..<orca_session_range_count(session, index)).compactMap { range in
            var lo = 0.0, hi = 0.0
            guard orca_session_range_bounds(session, index, range, &lo, &hi) == 0 else { return nil }
            return HeightRange(low: lo, high: hi)
        }
        #else
        return []
        #endif
    }

    func getObjectOption(index: Int, key: String, target: OverrideTarget = .object) -> String? {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return nil }
        return readObjectOption(index: index, key: key, target: target)
    }

    // Internal refreshes run after the native task finishes, while the host's
    // busy flag remains set until its enclosing import/edit method returns.
    private func readObjectOption(index: Int, key: String, target: OverrideTarget = .object) -> String? {
        #if ORCA_LINKED
        guard let s = session, index >= 0 else { return nil }
        return key.withCString { k in
            NativeOptionReader.read { buffer, count in orca_session_get_override(s, Int32(index), target.scope, target.child, k, buffer, count) }
        }
        #else
        return nil
        #endif
    }

    @discardableResult
    func eraseObjectOption(index: Int, key: String) -> Bool {
        #if ORCA_LINKED
        guard let s = session, objectNames.indices.contains(index), !sessionBusy, !sliceRunning, !presetsLoading else {
            lastMessage = "Wait for the current operation to finish, then select an object"; return false
        }
        guard getObjectOption(index: index, key: key) != nil else { return true }
        let snapshot = writeSnapshotFile(session: s, prefix: "undo")
        let rc = key.withCString { orca_session_erase_object_option(s, Int32(index), $0) }
        if rc == 0 {
            if let snapshot { recordUndoSnapshot(snapshot, label: "Reset " + key) }
            invalidateSlice()
            if key == "extruder" { refreshObjectFilamentColors() }
        } else if let snapshot { try? FileManager.default.removeItem(at: snapshot) }
        lastMessage = rc == 0 ? "Object now uses global \(key)"
            : (orca_session_last_error(s).map { String(cString: $0) } ?? "Reset object setting failed")
        return rc == 0
        #else
        return false
        #endif
    }

    func setObjectExtruder(index: Int, extruder1Based: Int) {
        _ = setObjectOption(index: index, key: "extruder", value: String(extruder1Based))
    }

    // MARK: - wx-parity W1: facet painting (support / seam / MMU / fuzzy)

    /// paint_kind mirrors C API: 0 support, 1 seam, 2 mmu, 3 fuzzy
    enum PaintKind: Int, CaseIterable {
        case support = 0
        case seam = 1
        case mmu = 2
        case fuzzy = 3

        var label: String {
            switch self {
            case .support: return "Support"
            case .seam: return "Seam"
            case .mmu: return "MMU"
            case .fuzzy: return "Fuzzy"
            }
        }
    }

    enum SurfaceTool: Int, CaseIterable, Identifiable {
        case sphere, circle, triangle, smartFill, bucket
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .sphere: return String(localized: "Sphere")
            case .circle: return String(localized: "Circle")
            case .triangle: return String(localized: "Triangle")
            case .smartFill: return String(localized: "Smart fill")
            case .bucket: return String(localized: "Bucket fill")
            }
        }
        var isBrush: Bool { self == .sphere || self == .circle }
        var isFill: Bool { self == .smartFill || self == .bucket }
    }

    @discardableResult
    func paintSurface(_ hit: PlateSceneView.PaintHit, kind: PaintKind, state: Int,
                      tool: SurfaceTool, radius: Float, angle: Float, recordUndo: Bool,
                      highlight: Float, up: SIMD3<Float>) -> Int {
        guard requireIdleSession() else { return -1 }
        #if ORCA_LINKED
        guard let s = session, hasModel, objectMeshes.indices.contains(hit.object),
              let face = Int32(exactly: hit.face), face >= 0,
              hit.face < objectMeshes[hit.object].indices.count / 3 else { return -1 }
        if selectedObjectIndex != hit.object { selectedObjectIndex = hit.object }
        if recordUndo { pushUndoSnapshot(label: "paint-\(kind.label)") }
        let result = orca_session_paint_surface_filtered(s, Int32(hit.object), face,
            hit.point.x, hit.point.y, hit.point.z, hit.eye.x, hit.eye.y, hit.eye.z,
            Int32(kind.rawValue), Int32(state), Int32(tool.rawValue), radius, angle, highlight, up.x, up.y, up.z)
        if result > 0 {
            invalidateSlice()
            refreshPaintOverlay(kind: kind)
            refreshPaintStats(kind: kind)
            lastMessage = "\(tool.label) · \(paintStatsText)"
        } else if result < 0 {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "Surface paint failed"
        }
        return Int(result)
        #else
        return -1
        #endif
    }

    var paintTarget: Int? {
        if objectNames.indices.contains(selectedObjectIndex) { return selectedObjectIndex }
        return objectNames.count == 1 && allObjectsSelected ? 0 : nil
    }

    @discardableResult
    func paintFill(kind: PaintKind, state: Int) -> Int {
        guard requireIdleSession() else { return -1 }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return -1 }
        guard let idx = paintTarget else {
            lastMessage = String(localized: "Select an object to fill")
            return -1
        }
        pushUndoSnapshot(label: "paint-fill-\(kind.label)")
        let n = orca_session_paint_fill(s, Int32(idx), Int32(kind.rawValue), Int32(state))
        lastPaintCount = max(0, Int(n))
        if n >= 0 {
            invalidateSlice()
            refreshPaintOverlay(kind: kind)
            refreshPaintStats(kind: kind)
            lastMessage = "Fill \(kind.label) · \(n) facets"
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "paint fill failed"
        }
        return Int(n)
        #else
        return -1
        #endif
    }

    @discardableResult
    func paintClear(kind: PaintKind, allObjects: Bool = false) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return false }
        guard let target = allObjects ? -1 : paintTarget else {
            lastMessage = String(localized: "Select an object to clear")
            return false
        }
        pushUndoSnapshot(label: "paint-clear-\(kind.label)")
        let idx = Int32(target)
        let rc = orca_session_paint_clear(s, idx, Int32(kind.rawValue))
        if rc == 0 {
            invalidateSlice()
            if kind == .mmu && allObjects {
                refreshFilamentPaint()
                paintOverlayMesh = nil
            } else { refreshPaintOverlay(kind: kind) }
            refreshPaintStats(kind: kind)
            lastMessage = "Cleared \(kind.label) paint"
            return true
        }
        lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "paint clear failed"
        return false
        #else
        return false
        #endif
    }

    func refreshPaintStats(kind: PaintKind) {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return }
        #if ORCA_LINKED
        guard let s = session, hasModel else {
            paintStatsText = ""
            return
        }
        let idx = selectedObjectIndex >= 0 ? Int32(selectedObjectIndex) : Int32(-1)
        var count: Int32 = 0
        let rc = orca_session_paint_stats(s, idx, Int32(kind.rawValue), -1, &count)
        if rc == 0 {
            paintStatsText = "\(kind.label) · \(count) painted facet(s)"
        } else {
            paintStatsText = ""
        }
        #endif
    }

    /// Load world-space painted facets for SceneKit overlay (any non-NONE state).
    func refreshPaintOverlay(kind: PaintKind?) {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return }
        if kind == .mmu {
            // MMU paint is persistent material coloring, not a single brush mask.
            refreshFilamentPaint(objectIndex: selectedObjectIndex >= 0 ? selectedObjectIndex : nil)
            paintOverlayMesh = nil
            return
        }
        guard let kind else { paintOverlayMesh = nil; return }
        paintOverlayMesh = exportedPaintMesh(objectIndex: selectedObjectIndex, kind: kind, state: -1).map(PaintMask.init)
    }

    private func refreshFilamentPaint(objectIndex: Int? = nil) {
        var regions = objectIndex.map { index in paintedFilaments.filter { $0.objectIndex != index } } ?? []
        if hasModel {
            let objects = objectIndex.map { [$0] } ?? Array(objectMeshes.indices)
            for index in objects {
                for state in 1...maximumPaintFilaments {
                    if let mesh = exportedPaintMesh(objectIndex: index, kind: .mmu, state: state) {
                        regions.append(PaintedFilamentRegion(objectIndex: index, filamentIndex: state - 1, mesh: mesh))
                    }
                }
            }
        }
        paintedFilaments = regions
        filamentPaintRevision += 1
    }

    private func exportedPaintMesh(objectIndex: Int, kind: PaintKind, state: Int) -> MeshGeometry? {
        #if ORCA_LINKED
        guard let s = session, hasModel else { return nil }
        var posPtr: UnsafeMutablePointer<Float>?
        var idxPtr: UnsafeMutablePointer<UInt32>?
        var vcount: Int = 0
        var icount: Int = 0
        let rc = orca_session_export_paint_mesh(
            s, Int32(objectIndex), Int32(kind.rawValue), Int32(state),
            &posPtr, &vcount, &idxPtr, &icount
        )
        defer {
            if let p = posPtr { orca_free(p) }
            if let i = idxPtr { orca_free(i) }
        }
        guard rc == 0, let posPtr, let idxPtr, vcount > 0, icount > 0 else {
            return nil
        }
        let positions = Array(UnsafeBufferPointer(start: posPtr, count: vcount * 3))
        let indices = Array(UnsafeBufferPointer(start: idxPtr, count: icount))
        var bmin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var bmax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for i in 0..<vcount {
            let p = SIMD3(positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2])
            bmin = min(bmin, p)
            bmax = max(bmax, p)
        }
        return MeshGeometry(positions: positions, indices: indices, min: bmin, max: bmax)
        #else
        return nil
        #endif
    }

    func clearPaintOverlay() {
        paintOverlayMesh = nil
        paintStatsText = ""
        lastPaintCount = 0
        brimEarCount = 0
    }

    // MARK: - wx-parity W1: brim ears (point markers → ModelObject::brim_points)

    /// Place a brim ear at world XY (desktop GLGizmoBrimEars). radiusMm ≤ 0 → auto.
    @discardableResult
    func brimEarAdd(x: Float, y: Float, radiusMm: Float = 0, recordUndo: Bool = true) -> Int {
        guard requireIdleSession() else { return -1 }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return -1 }
        if recordUndo { pushUndoSnapshot(label: "brim-ear-add") }
        let idx = selectedObjectIndex >= 0 ? selectedObjectIndex : 0
        let n = orca_session_brim_ear_add(s, Int32(idx), x, y, radiusMm)
        if n >= 0 {
            brimEarCount = Int(n)
            // Ensure process uses painted ears
            setOption("brim_type", value: "painted")
            refreshBrimEarOverlay()
            lastMessage = "Brim ear #\(n) @ (\(String(format: "%.1f", x)), \(String(format: "%.1f", y)))"
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "brim ear add failed"
        }
        return Int(n)
        #else
        return -1
        #endif
    }

    /// Remove nearest brim ear within maxDistMm of world XY.
    @discardableResult
    func brimEarRemoveNearest(x: Float, y: Float, maxDistMm: Float = 8, recordUndo: Bool = true) -> Int {
        guard requireIdleSession() else { return -1 }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return -1 }
        if recordUndo { pushUndoSnapshot(label: "brim-ear-remove") }
        let idx = selectedObjectIndex >= 0 ? selectedObjectIndex : 0
        let n = orca_session_brim_ear_remove_nearest(s, Int32(idx), x, y, maxDistMm)
        if n >= 0 {
            brimEarCount = Int(n)
            refreshBrimEarOverlay()
            lastMessage = "Brim ears remaining: \(n)"
        } else {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "brim ear remove failed"
        }
        return Int(n)
        #else
        return -1
        #endif
    }

    @discardableResult
    func brimEarClear(allObjects: Bool = false) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session, hasModel else { return false }
        pushUndoSnapshot(label: "brim-ear-clear")
        let idx: Int32 = allObjects ? -1 : Int32(selectedObjectIndex >= 0 ? selectedObjectIndex : 0)
        let rc = orca_session_brim_ear_clear(s, idx)
        if rc == 0 {
            brimEarCount = 0
            paintOverlayMesh = nil
            lastMessage = "Cleared brim ears"
            return true
        }
        lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "brim ear clear failed"
        return false
        #else
        return false
        #endif
    }

    func refreshBrimEarCount() {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return }
        #if ORCA_LINKED
        guard let s = session, hasModel else {
            brimEarCount = 0
            return
        }
        let idx = selectedObjectIndex >= 0 ? Int32(selectedObjectIndex) : Int32(-1)
        var count: Int32 = 0
        if orca_session_brim_ear_count(s, idx, &count) == 0 {
            brimEarCount = Int(count)
            paintStatsText = "Brim ears · \(count) marker(s)"
        }
        #endif
    }

    func refreshBrimEarOverlay() {
        guard !sessionBusy, !sliceRunning, !presetsLoading else { return }
        #if ORCA_LINKED
        guard let s = session, hasModel else {
            paintOverlayMesh = nil
            return
        }
        let idx = selectedObjectIndex >= 0 ? Int32(selectedObjectIndex) : Int32(-1)
        var posPtr: UnsafeMutablePointer<Float>?
        var idxPtr: UnsafeMutablePointer<UInt32>?
        var vcount: Int = 0
        var icount: Int = 0
        let rc = orca_session_export_brim_ear_mesh(
            s, idx, &posPtr, &vcount, &idxPtr, &icount
        )
        defer {
            if let p = posPtr { orca_free(p) }
            if let i = idxPtr { orca_free(i) }
        }
        refreshBrimEarCount()
        guard rc == 0, let posPtr, let idxPtr, vcount > 0, icount > 0 else {
            paintOverlayMesh = nil
            return
        }
        var positions = [Float](repeating: 0, count: vcount * 3)
        var indices = [UInt32](repeating: 0, count: icount)
        for i in 0..<(vcount * 3) { positions[i] = posPtr[i] }
        for i in 0..<icount { indices[i] = idxPtr[i] }
        var bmin = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var bmax = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for i in 0..<vcount {
            let p = SIMD3(positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2])
            bmin = min(bmin, p)
            bmax = max(bmax, p)
        }
        paintOverlayMesh = PaintMask(MeshGeometry(positions: positions, indices: indices, min: bmin, max: bmax))
        #else
        paintOverlayMesh = nil
        #endif
    }

    struct LayerHeightProfile: Sendable {
        let minimum: Double
        let maximum: Double
        let objectHeight: Double
        let custom: Bool
        let points: [SIMD2<Double>]
    }

    enum LayerHeightBrush: CaseIterable, Hashable, Sendable {
        case thicker, thinner, restore, smooth

        #if ORCA_LINKED
        var nativeValue: Int32 {
            switch self {
            case .thicker: return Int32(ORCA_LAYER_BRUSH_THICKER.rawValue)
            case .thinner: return Int32(ORCA_LAYER_BRUSH_THINNER.rawValue)
            case .restore: return Int32(ORCA_LAYER_BRUSH_RESTORE.rawValue)
            case .smooth: return Int32(ORCA_LAYER_BRUSH_SMOOTH.rawValue)
            }
        }
        #endif
    }

    enum LayerHeightEdit: Sendable {
        case adaptive(Float)
        case smooth(radius: Int, keepMinimum: Bool)
        case reset
        case brush(LayerHeightBrush, width: Double, positions: [Double])
    }

    @MainActor
    func layerHeightProfile(object index: Int) async -> LayerHeightProfile? {
        #if ORCA_LINKED
        guard let session, objectNames.indices.contains(index), !sessionBusy, !sliceRunning, !presetsLoading else { return nil }
        sessionBusy = true
        sessionBusyMessage = String(localized: "Reading layer heights…")
        defer { sessionBusy = false }
        let bits = UInt(bitPattern: session)
        let result = await Task.detached(priority: .userInitiated) { () -> (LayerHeightProfile?, String) in
            guard let session = OpaquePointer(bitPattern: bits) else { return (nil, String(localized: "Engine unavailable")) }
            var info = orca_layer_profile_info_t()
            var points: UnsafeMutablePointer<orca_layer_height_point_t>?
            let code = orca_session_export_layer_profile(session, Int32(index), &info, &points)
            defer { orca_free(points) }
            guard code == 0, let points else {
                return (nil, orca_session_last_error(session).map { String(cString: $0) } ?? String(localized: "Cannot read layer heights"))
            }
            let values = UnsafeBufferPointer(start: points, count: info.point_count).map { SIMD2($0.z, $0.height) }
            return (LayerHeightProfile(minimum: info.min_height, maximum: info.max_height,
                objectHeight: info.object_height, custom: info.is_custom != 0, points: values), "")
        }.value
        if result.0 == nil { lastMessage = result.1 }
        return result.0
        #else
        return nil
        #endif
    }

    enum TextureProjection: Int32, CaseIterable, Identifiable, Sendable {
        case triplanar, cylindrical, spherical

        var id: Int32 { rawValue }

        var title: String {
            switch self {
            case .triplanar: return String(localized: "Triplanar")
            case .cylindrical: return String(localized: "Cylindrical")
            case .spherical: return String(localized: "Spherical")
            }
        }
    }

    enum SimplifyDetail: Int32, CaseIterable, Identifiable, Sendable {
        case extraHigh, high, medium, low, extraLow

        var id: Int32 { rawValue }

        var title: String {
            switch self {
            case .extraHigh: String(localized: "Extra high")
            case .high: String(localized: "High")
            case .medium: String(localized: "Medium")
            case .low: String(localized: "Low")
            case .extraLow: String(localized: "Extra low")
            }
        }
    }

    enum MeshEdit: Sendable {
        case arrange(spacing: Float, allowRotation: Bool, alignToY: Bool)
        case repair
        case duplicate(Int?)
        case clone(object: Int, instance: Int, copies: Int, autoArrange: Bool, fill: Bool,
                   spacing: Float, allowRotation: Bool, alignToY: Bool)
        case delete(Int)
        case clearPlate
        case split(toObjects: Bool, part: Int, dropToBed: Bool)
        case layOnFace(copy: Int32, normal: SIMD3<Float>)
        case layerHeights(object: Int, action: LayerHeightEdit)
        case overrideValue(object: Int, target: OverrideTarget, key: String, value: String?)
        case heightRange(object: Int, index: Int, bounds: HeightRange?)
        case copies(Int)
        case simplify(Int)
        case simplifyDetail(object: Int, part: Int, level: SimplifyDetail)
        case textureDisplacement(part: Int, png: Data, depth: Float, tileSize: Float, refinement: Float, projection: TextureProjection, invert: Bool)
        case cut(object: Int, point: SIMD3<Float>, normal: SIMD3<Float>, upper: Bool, lower: Bool)
        case boolean(other: Int, operation: Int, removeOther: Bool)

        var undoLabel: String {
            switch self {
            case .arrange: return String(localized: "Arrange")
            case .repair: return String(localized: "Repair mesh")
            case .duplicate: return String(localized: "Duplicate objects")
            case .clone(_, _, _, _, let fill, _, _, _):
                return fill ? String(localized: "Fill bed with instances") : String(localized: "Clone selection")
            case .delete: return String(localized: "Delete object")
            case .clearPlate: return String(localized: "Clear plate")
            case .split(let objects, _, _): return objects ? String(localized: "Split to objects") : String(localized: "Split to parts")
            case .layOnFace: return String(localized: "Lay on face")
            case .layerHeights: return String(localized: "Variable layer height")
            case .overrideValue: return String(localized: "Change print settings")
            case .heightRange: return String(localized: "Edit height range")
            case .copies: return String(localized: "Set number of copies")
            case .simplify, .simplifyDetail: return String(localized: "Simplify mesh")
            case .textureDisplacement: return String(localized: "Bake texture displacement")
            case .cut: return String(localized: "Cut model")
            case .boolean: return String(localized: "Boolean operation")
            }
        }

        var preservesModelOnFailure: Bool {
            switch self {
            case .simplify, .simplifyDetail: return true
            case .arrange, .split, .layOnFace, .layerHeights, .copies, .overrideValue, .heightRange, .textureDisplacement, .cut, .clone: return true
            default: return false
            }
        }
    }

    func cutBounds(object: Int) -> (min: SIMD3<Float>, max: SIMD3<Float>)? {
        #if ORCA_LINKED
        guard let session, !sessionBusy, !sliceRunning, !presetsLoading, objectNames.indices.contains(object) else { return nil }
        var low = [Float](repeating: 0, count: 3), high = low
        guard orca_session_object_instance_bounds(session, Int32(object), 0, &low, &high) == 0 else { return nil }
        return (SIMD3(low[0], low[1], low[2]), SIMD3(high[0], high[1], high[2]))
        #else
        guard objectMeshes.indices.contains(object) else { return nil }
        return (objectMeshes[object].min, objectMeshes[object].max)
        #endif
    }

    @MainActor
    func layFacePreview(object: Int, triangle: Int) async -> LayFacePreview? {
        #if ORCA_LINKED
        guard requireIdleSession(), let session, objectMeshes.indices.contains(object),
              let face = Int32(exactly: triangle), face >= 0 else { return nil }
        let bits = UInt(bitPattern: session), revision = meshRevision
        sessionBusy = true
        sessionBusyMessage = String(localized: "Finding stable faces…")
        defer { sessionBusy = false }
        return await Task.detached(priority: .userInitiated) {
            var result = LayFacePreview(object: object, revision: revision)
            let copy = withUnsafeMutablePointer(to: &result) { output in
                orca_session_visit_lay_faces(OpaquePointer(bitPattern: bits), Int32(object), face, { ctx, normal, xyz, count in
                    guard let ctx, let normal, let xyz else { return }
                    ctx.assumingMemoryBound(to: LayFacePreview.self).pointee.append(
                        normal: SIMD3(normal[0], normal[1], normal[2]), xyz: xyz, count: count)
                }, output)
            }
            guard copy >= 0, !result.indices.isEmpty else { return nil as LayFacePreview? }
            result.copy = copy
            return result
        }.value
        #else
        return nil
        #endif
    }

    /// The same session gate used by imports excludes slicing, preset imports
    /// and memory-pressure mutation while a native mesh algorithm is running.
    @MainActor
    @discardableResult
    func editMesh(_ edit: MeshEdit) async -> Bool {
        guard !sessionBusy, !sliceRunning, !presetsLoading, hasModel else { return false }
        #if ORCA_LINKED
        guard let session else { return false }
        let index: Int
        let wholePlate: Bool
        switch edit {
        case .clone(let target, _, _, _, _, _, _, _):
            index = target; wholePlate = target == -1 && allObjectsSelected
        case .simplifyDetail(let target, _, _): index = target; wholePlate = false
        case .duplicate(let target): index = target ?? -1; wholePlate = target == nil
        case .delete(let target): index = target; wholePlate = false
        case .arrange, .clearPlate: index = -1; wholePlate = true
        case .repair: index = selectedObjectIndex; wholePlate = allObjectsSelected
        case .layerHeights(let target, _), .overrideValue(let target, _, _, _), .heightRange(let target, _, _), .cut(let target, _, _, _, _):
            index = target; wholePlate = false
        default: index = selectedObjectIndex; wholePlate = false
        }
        if !wholePlate && !objectNames.indices.contains(index) {
            lastMessage = "Select one object first"; return false
        }
        switch edit {
        case .arrange(let spacing, _, _):
            guard (0...100).contains(spacing) else {
                lastMessage = String(localized: "Choose spacing between 0 and 100 mm")
                return false
            }
        case .copies(let count):
            guard (0...1000).contains(count) else { lastMessage = String(localized: "Choose a copy count between 0 and 1000"); return false }
            if objectInstanceCounts.indices.contains(index), objectInstanceCounts[index] == count { return true }
        case .simplify(let target):
            guard target >= 0 && target <= Int(Int32.max) else { lastMessage = "Invalid triangle count"; return false }
        case .simplifyDetail(_, let part, _):
            guard part >= 0, Int32(exactly: part) != nil else {
                lastMessage = String(localized: "Select a model part to simplify")
                return false
            }
        case .textureDisplacement(let part, let png, let depth, let tileSize, let refinement, _, _):
            guard part >= 0, part <= Int(Int32.max), !png.isEmpty,
                  (0.01...10).contains(depth), (0.2...200).contains(tileSize),
                  refinement == 0 || (0.02...2).contains(refinement) else {
                lastMessage = String(localized: "Choose a PNG, depth from 0.01 to 10 mm, tile size from 0.2 to 200 mm, and refinement from 0.02 to 2 mm or 0 for automatic")
                return false
            }
        case .cut(_, _, _, let upper, let lower):
            guard upper || lower else { lastMessage = String(localized: "Keep at least one half"); return false }
        case .boolean(let other, let operation, _):
            guard objectNames.indices.contains(other), other != index, (0...2).contains(operation) else {
                lastMessage = "Choose two different objects and a valid operation"; return false
            }
        case .layerHeights(_, let action):
            if case .adaptive(let quality) = action, !quality.isFinite || !(0...1).contains(quality) {
                lastMessage = String(localized: "Choose adaptive quality between 0 and 1"); return false
            }
            if case .smooth(let radius, _) = action, !(1...10).contains(radius) {
                lastMessage = String(localized: "Choose a smoothing radius between 1 and 10"); return false
            }
        case .overrideValue(_, let target, let key, let value):
            if getObjectOption(index: index, key: key, target: target) == value { return true }
        case .heightRange(_, let range, let bounds):
            let current = heightRanges(object: index)
            guard (range == -1 && bounds != nil) || current.indices.contains(range) else {
                lastMessage = String(localized: "Choose a height range"); return false
            }
            if current.indices.contains(range), current[range] == bounds { return true }
        case .repair, .duplicate, .delete, .clearPlate: break
        case .clone(_, let instance, let count, _, let fill, let spacing, _, _):
            guard (fill ? count == 0 : (1...1000).contains(count)), (0...100).contains(spacing),
                  Int32(exactly: instance) != nil, instance >= -1 else {
                lastMessage = String(localized: "Choose a clone count between 1 and 1000."); return false
            }
        case .split(_, let part, _):
            guard part >= 0 && part <= Int(Int32.max) else { lastMessage = "Choose a valid part"; return false }
        case .layOnFace(let copy, let normal):
            guard copy >= 0, normal.x.isFinite, normal.y.isFinite, normal.z.isFinite else { lastMessage = "Choose a valid face"; return false }
        }
        switch edit {
        case .arrange: sessionBusyMessage = String(localized: "Arranging objects…")
        case .clone(_, _, _, _, let fill, _, _, _):
            sessionBusyMessage = fill ? String(localized: "Filling bed with instances…") : String(localized: "Cloning selection…")
        case .simplify, .simplifyDetail: sessionBusyMessage = String(localized: "Simplifying mesh…")
        case .textureDisplacement: sessionBusyMessage = String(localized: "Baking texture displacement…")
        default: sessionBusyMessage = "Updating model…"
        }
        sessionBusy = true
        defer { sessionBusy = false }
        let snapshot = undoDir().appendingPathComponent("mesh_\(UUID().uuidString).3mf")
        let bits = UInt(bitPattern: session)
        let result = await Task.detached(priority: .userInitiated) {
            let s = OpaquePointer(bitPattern: bits)!
            let saved = snapshot.path.withCString { orca_session_snapshot(s, $0) }
            let bytes = (try? snapshot.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard saved == 0 && bytes > 64 else {
                return (Int32(-1), "Could not prepare an undo snapshot; the model was not changed.", false, false)
            }
            let code: Int32
            switch edit {
            case .arrange(let spacing, let rotation, let align):
                code = orca_session_arrange_plate(s, spacing, rotation ? 1 : 0, align ? 1 : 0)
            case .clone(_, let instance, let count, let arrange, let fill, let spacing, let rotate, let align):
                code = orca_session_clone_selection(s, Int32(index), Int32(instance), Int32(count),
                    arrange ? 1 : 0, fill ? 1 : 0, spacing, rotate ? 1 : 0, align ? 1 : 0)
            case .duplicate(let target):
                let targets = target.map { [$0] } ?? Array(0..<Int(orca_session_object_count(s)))
                var last: Int32 = -1
                for object in targets {
                    last = orca_session_duplicate_object(s, Int32(object))
                    if last < 0 { break }
                }
                code = last
            case .delete: code = orca_session_delete_object(s, Int32(index))
            case .clearPlate: code = orca_session_clear_model(s)
            case .copies(let count): code = orca_session_set_object_instances(s, Int32(index), Int32(count))
            case .repair: code = orca_session_repair_mesh(s, Int32(index))
            case .split(let objects, let part, let drop):
                code = orca_session_split_model(s, Int32(index), Int32(part), objects ? 1 : 0, drop ? 1 : 0)
            case .layOnFace(let copy, let normal):
                code = orca_session_lay_on_copy_face(s, Int32(index), copy, normal.x, normal.y, normal.z)
            case .overrideValue(_, let target, let key, let value):
                code = key.withCString { k in
                    if let value {
                        return value.withCString {
                            orca_session_set_override(s, Int32(index), target.scope, target.child, k, $0)
                        }
                    }
                    return orca_session_set_override(s, Int32(index), target.scope, target.child, k, nil)
                }
            case .heightRange(_, let range, let bounds):
                if let bounds {
                    code = orca_session_put_range(s, Int32(index), Int32(range), bounds.low, bounds.high)
                } else {
                    code = orca_session_remove_range(s, Int32(index), Int32(range))
                }
            case .layerHeights(_, let action):
                switch action {
                case .adaptive(let quality): code = orca_session_edit_layer_profile(s, Int32(index), 0, quality, 0, 0)
                case .smooth(let radius, let keep): code = orca_session_edit_layer_profile(s, Int32(index), 1, 0, Int32(radius), keep ? 1 : 0)
                case .reset: code = orca_session_edit_layer_profile(s, Int32(index), 2, 0, 0, 0)
                case .brush(let brush, let width, let positions):
                    code = positions.withUnsafeBufferPointer { samples in
                        orca_session_brush_layer_profile(s, Int32(index), brush.nativeValue, width, samples.baseAddress, samples.count)
                    }
                }
            case .simplify(let target): code = orca_session_simplify_mesh(s, Int32(index), Int32(target))
            case .simplifyDetail(_, let part, let level):
                code = orca_session_simplify_part_detail(s, Int32(index), Int32(part), level.rawValue)
            case .textureDisplacement(let part, let png, let depth, let tileSize, let refinement, let projection, let invert):
                code = png.withUnsafeBytes { bytes in
                    orca_session_bake_texture_displacement(s, Int32(index), Int32(part),
                        bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, depth, tileSize,
                        refinement, projection.rawValue, invert ? 1 : 0)
                }
            case .cut(_, let point, let normal, let upper, let lower):
                code = orca_session_cut_object_plane(s, Int32(index), point.x, point.y, point.z,
                    normal.x, normal.y, normal.z, upper ? 1 : 0, lower ? 1 : 0)
            case .boolean(let other, let operation, let removeOther):
                code = orca_session_mesh_boolean(s, Int32(index), Int32(other), Int32(operation), removeOther ? 1 : 0)
            }
            let error = orca_session_last_error(s).map { String(cString: $0) } ?? ""
            var restoreFailed = false
            // Staged operations leave the original and its preview untouched.
            if code < 0 && !edit.preservesModelOnFailure {
                restoreFailed = snapshot.path.withCString { orca_session_restore_snapshot(s, $0) } != 0
            }
            return (code, error.isEmpty ? "Mesh operation failed" : error, restoreFailed, true)
        }.value
        if result.0 == 0, case .simplifyDetail = edit {
            try? FileManager.default.removeItem(at: snapshot)
            lastMessage = String(localized: "No triangles changed at this detail level")
            return true
        }
        if result.0 == 0, case .layerHeights(_, .brush) = edit {
            try? FileManager.default.removeItem(at: snapshot)
            lastMessage = String(localized: "No layer heights changed in this band")
            return true
        }
        if result.0 == 0, case .clone = edit {
            try? FileManager.default.removeItem(at: snapshot)
            lastMessage = String(localized: "No additional instances fit on this plate.")
            return true
        }
        if result.0 >= 0 || result.2 { recordUndoSnapshot(snapshot, label: edit.undoLabel) }
        else { try? FileManager.default.removeItem(at: snapshot) }
        if result.0 < 0 && (!result.3 || edit.preservesModelOnFailure) { lastMessage = result.1; return false }
        if result.0 >= 0, case .overrideValue(_, _, let key, _) = edit {
            invalidateSlice()
            if key == "extruder" { refreshObjectFilamentColors() }
            lastMessage = String(localized: "Updated print settings")
            return true
        }
        if result.0 >= 0, case .heightRange = edit {
            invalidateSlice()
            lastMessage = String(localized: "Updated height ranges")
            return true
        }
        if result.0 >= 0, case .layerHeights = edit {
            invalidateSlice()
            lastMessage = String(localized: "Updated variable layer heights")
            return true
        }
        if result.0 >= 0, case .boolean(let other, _, let removeOther) = edit {
            selectedObjectIndex = index - (removeOther && other < index ? 1 : 0)
        } else if result.0 >= 0, case .duplicate(let target) = edit {
            selectedObjectIndex = target == nil ? -1 : Int(result.0)
        } else if result.0 >= 0, case .delete = edit {
            selectedObjectIndex = index
        } else if result.0 >= 0, case .cut = edit { selectedObjectIndex = -1 }
        else if result.0 >= 0, case .split(let objects, _, _) = edit, objects { selectedObjectIndex = -1 }
        refreshObjectList()
        hasModel = objectCount > 0
        if !hasModel {
            modelName = nil; selectedObjectIndex = -1; clearPaintOverlay()
            restoreCalibration(nil, in: session)
        }
        refreshMesh(); refreshBounds(); refreshModelInfo()
        if result.0 < 0 {
            lastMessage = result.1 + (result.2 ? " The previous model could not be restored; its snapshot is available in Undo." : "")
            return false
        }
        _ = readMeshHealth()
        lastMessage = "Updated model · \(objectCount) objects"
        if case .split(let objects, _, _) = edit {
            explodeFactor = 0
            lastMessage = "Split into \(result.0) \(objects ? "objects" : "parts")"
        }
        if case .layOnFace = edit { explodeFactor = 0; lastMessage = "Placed selected face on the bed" }
        if case .arrange = edit {
            explodeFactor = 0
            lastMessage = String(localized: "Arranged objects on plate")
        }
        if case .copies = edit { lastMessage = String(localized: "Updated object copies") }
        if case .clone(_, _, _, _, let fill, _, _, _) = edit {
            explodeFactor = 0
            clearPaintOverlay()
            lastMessage = fill ? String(localized: "Added \(result.0) linked instances") : String(localized: "Cloned \(result.0) objects")
        }
        if case .textureDisplacement = edit {
            clearPaintOverlay()
            lastMessage = String(localized: "Baked texture displacement")
        }
        switch edit {
        case .simplify: explodeFactor = 0
        case .simplifyDetail:
            explodeFactor = 0
            lastMessage = String(localized: "Simplified part to \(result.0) triangles")
        default: break
        }
        return true
        #else
        lastMessage = "Engine not linked"; return false
        #endif
    }

    struct SelectionMeasurements: Sendable {
        let size: SIMD3<Double>
        let volume: Double
        let triangles: UInt64
        let openEdges: UInt64
    }

    @MainActor
    func selectionMeasurements(object: Int, instance: Int, part: Int) async -> SelectionMeasurements? {
        #if ORCA_LINKED
        guard let session, !sessionBusy, !sliceRunning, !presetsLoading, objectNames.indices.contains(object),
              let obj = Int32(exactly: object), let copy = Int32(exactly: instance), let solid = Int32(exactly: part)
        else { return nil }
        sessionBusy = true
        sessionBusyMessage = "Measuring selection…"
        defer { sessionBusy = false }
        let bits = UInt(bitPattern: session)
        return await Task.detached(priority: .userInitiated) { () -> SelectionMeasurements? in
            var info = orca_selection_info()
            guard let session = OpaquePointer(bitPattern: bits),
                  orca_session_selection_info(session, obj, copy, solid, &info) == 0 else { return nil }
            return SelectionMeasurements(size: .init(info.width_mm, info.depth_mm, info.height_mm),
                                         volume: info.volume_mm3, triangles: info.triangles, openEdges: info.open_edges)
        }.value
        #else
        return nil
        #endif
    }

    #if ORCA_BUNDLED_PLUGINS && ORCA_LINKED
    // Take the snapshot on the UI thread. Neither Python nor the web page receives the engine handle.
    @MainActor func pluginPlate() -> [DockPlateObject]? {
        guard let session, !sessionBusy, !sliceRunning, !presetsLoading else { return nil }
        var result = [DockPlateObject]()
        for (i, name) in objectNames.enumerated() {
            let volumes = Int(orca_session_object_volume_count(session, Int32(i)))
            let instances = Int(orca_session_object_instance_count(session, Int32(i)))
            guard volumes >= 0, instances >= 0 else { return nil }
            result.append(DockPlateObject(name: name, volumes: volumes, instances: instances))
        }
        return result
    }
    #endif

    func modelPartNames(object index: Int) -> [String] {
        #if ORCA_LINKED
        guard let session, !sessionBusy, !sliceRunning, !presetsLoading else { return [] }
        let count = Int(orca_session_model_part_count(session, Int32(index)))
        return (0..<count).map { part in
            let name = orca_session_model_part_name(session, Int32(index), Int32(part)).map { String(cString: $0) } ?? ""
            return name.isEmpty ? "Part \(part + 1)" : name
        }
        #else
        return []
        #endif
    }

    /// Own a read-only snapshot independently of the mutable plate. Moving the
    /// slider must never export another mesh, mutate print placement or invalidate a slice.
    func assemblySnapshot() -> AssemblySnapshot? {
        #if ORCA_LINKED
        guard let session, hasModel, !sessionBusy, !sliceRunning, !presetsLoading else { return nil }
        let count = orca_session_assembly_count(session)
        guard count > 0 else { return nil }
        var parts: [AssemblySnapshot.Part] = []
        for index in 0..<count {
            var positions: UnsafeMutablePointer<Float>?
            var indices: UnsafeMutablePointer<UInt32>?
            var vertices = 0, elements = 0
            var offset = [Float](repeating: 0, count: 3)
            var object: Int32 = 0, volume: Int32 = 0, instance: Int32 = 0
            let result = orca_session_export_assembly_part(session, index, &positions, &vertices, &indices, &elements,
                                                          &offset, &object, &volume, &instance)
            defer {
                if let positions { orca_free(positions) }
                if let indices { orca_free(indices) }
            }
            guard result == 0, let positions, let indices, vertices > 0, elements > 0 else { return nil }
            var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var high = -low
            for i in 0..<vertices {
                let point = SIMD3(positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2])
                low = min(low, point)
                high = max(high, point)
            }
            let mesh = MeshGeometry(positions: Array(UnsafeBufferPointer(start: positions, count: vertices * 3)),
                                   indices: Array(UnsafeBufferPointer(start: indices, count: elements)), min: low, max: high)
            let slot = (Int(getObjectOption(index: Int(object), key: "extruder", target: .part(Int(volume))) ?? "") ?? 0) - 1
            let base = objectFilamentColors.indices.contains(Int(object)) ? objectFilamentColors[Int(object)] : UIColor.systemTeal
            let color = projectDisplayColors.indices.contains(slot) ? projectDisplayColors[slot] : base
            let name = orca_session_model_part_name(session, object, volume).map { String(cString: $0) } ?? ""
            let label = name.isEmpty ? "Part \(volume + 1)" : name
            parts.append(.init(mesh: mesh, offset: SIMD3(offset[0], offset[1], offset[2]), color: color,
                               title: "\(object + 1).\(instance + 1).\(volume + 1) · \(label)"))
        }
        return AssemblySnapshot(parts: parts)
        #else
        return nil
        #endif
    }

    // MARK: - Assembly explode and 3D text

    /// Explode objects radially from bed center. factor 0 = collapse to saved layout.
    @discardableResult
    func explodeObjects(factor: Float, spacingMm: Float = 20) -> Bool {
        guard requireIdleSession() else { return false }
        #if ORCA_LINKED
        guard let s = session, hasModel, objectCount >= 1 else {
            lastMessage = "Explode needs objects on plate"
            return false
        }
        pushUndoSnapshot(label: factor <= 0.001 ? "collapse" : "explode")
        let rc = orca_session_explode_objects(s, factor, spacingMm)
        if rc != 0 {
            lastMessage = orca_session_last_error(s).map { String(cString: $0) } ?? "explode failed"
            return false
        }
        explodeFactor = max(0, factor)
        refreshMesh()
        refreshBounds()
        refreshModelInfo()
        if factor <= 0.001 {
            lastMessage = "Collapsed assembly"
        } else {
            lastMessage = String(format: "Explode ×%.1f (spacing %.0f mm)", factor, spacingMm)
        }
        return true
        #else
        return false
        #endif
    }

    @MainActor
    @discardableResult
    func addText(_ text: String, fontHeight: Float, thickness: Float) async -> Bool {
        guard requireIdleSession() else { return false }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !text.utf8.contains(0) else {
            lastMessage = String(localized: "Enter text to add to the plate")
            return false
        }
        guard fontHeight.isFinite, fontHeight > 0, thickness.isFinite, thickness > 0 else {
            lastMessage = String(localized: "Enter a positive font height and thickness")
            return false
        }
        #if ORCA_LINKED
        guard let session else { return false }
        guard let snapshot = writeSnapshotFile(session: session, prefix: "text") else {
            lastMessage = String(localized: "Could not save the plate for Undo")
            return false
        }
        sessionBusyMessage = String(localized: "Creating 3D text…")
        sessionBusy = true
        let bits = UInt(bitPattern: session)
        let (index, error) = await Task.detached(priority: .userInitiated) {
            let s = OpaquePointer(bitPattern: bits)!
            let index = text.withCString { orca_session_add_text(s, $0, fontHeight, thickness) }
            let error = index < 0 ? orca_session_last_error(s).map { String(cString: $0) } : nil
            return (index, error)
        }.value
        sessionBusy = false
        guard index >= 0 else {
            try? FileManager.default.removeItem(at: snapshot)
            lastMessage = error ?? String(localized: "Could not add the text")
            return false
        }
        recordUndoSnapshot(snapshot, label: String(localized: "Add text"))
        invalidateSlice()
        hasModel = true
        selectedObjectIndex = Int(index)
        explodeFactor = 0
        refreshObjectList()
        refreshMesh()
        refreshBounds()
        refreshModelInfo()
        lastMessage = String(localized: "Added 3D text")
        return true
        #else
        lastMessage = String(localized: "Engine not linked")
        return false
        #endif
    }

    // MARK: - W3: preset bundle zip + job history

    /// Documents/OrcaSlicer root
    var dataDirectoryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("OrcaSlicer", isDirectory: true)
    }

    struct FilamentMigrationReport: Decodable {
        struct Preset: Decodable, Identifiable {
            let name: String
            let parent: String
            let printers: [String]

            var id: String { name }
        }

        enum Outcome: String, Decodable {
            case review, stale, busy, backupFailed, finished
        }

        let state: Outcome
        let presets: [Preset]?
        let backup: String?
        let failed: [String]?
    }

    @MainActor
    func migrateLegacyFilamentPresets(apply: Bool) async -> FilamentMigrationReport? {
        guard requireIdleSession() else { return nil }
        #if ORCA_LINKED
        guard let session, presetsLoaded else {
            lastMessage = String(localized: "Load the preset catalog before migrating filaments.")
            return nil
        }
        sessionBusy = true
        sessionBusyMessage = apply ? String(localized: "Migrating filament presets…") : String(localized: "Checking filament presets…")
        defer { sessionBusy = false }
        let bits = UInt(bitPattern: session)
        let result = await Task.detached(priority: .userInitiated) {
            let session = OpaquePointer(bitPattern: bits)!
            return orca_session_filament_preset_migration(session, apply ? 1 : 0).map { String(cString: $0) }
        }.value
        guard let result, let report = try? JSONDecoder().decode(FilamentMigrationReport.self, from: Data(result.utf8)) else {
            lastMessage = orca_session_last_error(session).map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 }
                ?? String(localized: "Could not read the filament migration result.")
            return nil
        }
        if report.state == .finished {
            optionReadCache.removeAll()
            refreshPresetLists()
        }
        return report
        #else
        lastMessage = String(localized: "The preset engine is unavailable in this build.")
        return nil
        #endif
    }

    /// Export the user catalog as a portable preset ZIP.
    func exportPresetBundleZip() -> URL? {
        guard requireIdleSession() else { return nil }
        #if ORCA_LINKED
        guard let session, presetsLoaded else {
            lastMessage = String(localized: "Load the preset catalog before exporting.")
            return nil
        }
        let name = "OrcaSlicer_user_presets_" + UUID().uuidString + ".zip"
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let count = out.path.withCString { orca_session_export_preset_bundle(session, $0) }
        guard count > 0 else {
            if count == 0 {
                lastMessage = String(localized: "There are no user presets to export.")
            } else {
                lastMessage = orca_session_last_error(session).map { String(cString: $0) }
                    ?? String(localized: "Could not export user presets.")
            }
            return nil
        }
        lastMessage = String(localized: "Exported \(count) user presets.")
        return out
        #else
        return nil
        #endif
    }

    static func loadJobHistory() -> [JobHistoryEntry] {
        guard let data = UserDefaults.standard.data(forKey: prefsJobHistoryKey),
              let list = try? JSONDecoder().decode([JobHistoryEntry].self, from: data) else {
            return []
        }
        return list
    }

    func appendJobHistory(host: String, filename: String, hostType: String) {
        let df = ISO8601DateFormatter()
        let entry = JobHistoryEntry(
            host: host,
            filename: filename,
            date: df.string(from: Date()),
            hostType: hostType
        )
        var list = jobHistory
        list.insert(entry, at: 0)
        if list.count > 50 { list = Array(list.prefix(50)) }
        jobHistory = list
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: Self.prefsJobHistoryKey)
        }
    }

    func clearJobHistory() {
        jobHistory = []
        UserDefaults.standard.removeObject(forKey: Self.prefsJobHistoryKey)
    }
}
