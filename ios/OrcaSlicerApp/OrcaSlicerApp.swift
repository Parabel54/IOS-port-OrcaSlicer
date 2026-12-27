// OrcaSlicer iOS shell — prepare + preview with SceneKit orbit and real mesh.
// Engine: official libslic3r via orca_ios_api (AGPL-3.0).

import SwiftUI
import UniformTypeIdentifiers
import SceneKit
import simd
import Network
#if canImport(UIKit)
import UIKit
#endif

@main
struct OrcaSlicerApp: App {
    init() {
        #if targetEnvironment(simulator) && !ORCA_LINKED && ORCA_LAYOUT_SMOKE
        if WorkspaceLayoutSmoke.requested { OrcaEngine.wizardCompleted = true }
        #endif
        if ProcessInfo.processInfo.arguments.contains("--test-document-import") {
            OrcaEngine.wizardCompleted = true
        }
        if ProcessInfo.processInfo.arguments.contains("--test-view-metadata") {
            let completion = DispatchSemaphore(value: 0)
            let result = FileManager.default.temporaryDirectory.appendingPathComponent("orca-view-metadata-smoke.txt")
            try? FileManager.default.removeItem(at: result)
            let worker = Thread {
                _ = String(reflecting: OrcaRootView.Body.self)
                do { try "PASS: root view metadata resolves on a 1 MB stack".write(to: result, atomically: true, encoding: .utf8) }
                catch { NSLog("Could not write view metadata test result: %@", error.localizedDescription) }
                completion.signal()
            }
            worker.name = "OrcaViewMetadataSmoke"
            worker.stackSize = 1_048_576
            worker.start()
            precondition(completion.wait(timeout: .now() + 15) == .success && FileManager.default.fileExists(atPath: result.path),
                         "Root view metadata test failed")
        }
    }

    var body: some Scene {
        WindowGroup {
            StartupRecoveryView()
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - Theme from StateColor.cpp dark map

private enum OrcaTheme {
    static let bg = Color(red: 0x2D / 255.0, green: 0x2D / 255.0, blue: 0x31 / 255.0)
    static let panel = Color(red: 0x36 / 255.0, green: 0x36 / 255.0, blue: 0x3C / 255.0)
    static let elevated = Color(red: 0x3E / 255.0, green: 0x3E / 255.0, blue: 0x45 / 255.0)
    static let field = Color(red: 0x2D / 255.0, green: 0x2D / 255.0, blue: 0x31 / 255.0)
    static let accent = Color(red: 0x00 / 255.0, green: 0x96 / 255.0, blue: 0x88 / 255.0)
    static let accentHover = Color(red: 0x26 / 255.0, green: 0xA6 / 255.0, blue: 0x9A / 255.0)
    static let accentDim = Color(red: 0x00 / 255.0, green: 0x67 / 255.0, blue: 0x5B / 255.0)
    static let muted = Color(red: 0xB3 / 255.0, green: 0xB3 / 255.0, blue: 0xB5 / 255.0)
    static let border = Color(red: 0x4A / 255.0, green: 0x4A / 255.0, blue: 0x51 / 255.0)
    static let success = Color(red: 0x00 / 255.0, green: 0x96 / 255.0, blue: 0x88 / 255.0)
    static let danger = Color(red: 0xBB / 255.0, green: 0x2A / 255.0, blue: 0x3A / 255.0)
    static let text = Color(red: 0xEF / 255.0, green: 0xEF / 255.0, blue: 0xF0 / 255.0)
}

// MARK: - Root

struct OrcaRootView: View {
    @StateObject private var engine: OrcaEngine
    @Environment(\.scenePhase) private var scenePhase

    @ObservedObject private var documents: DocumentInbox

    init(loadSystemProfiles: Bool = true, documents: DocumentInbox? = nil, cloudAccount: OrcaCloudAccount) {
        _documents = ObservedObject(wrappedValue: documents ?? DocumentInbox())
        _cloudAccount = ObservedObject(wrappedValue: cloudAccount)
        _engine = StateObject(wrappedValue: OrcaEngine(loadSystemProfiles: loadSystemProfiles,
                                                       catalogOwner: cloudAccount.ownerID ?? ""))
    }
    @StateObject private var connections = PrinterConnections()
    @ObservedObject private var cloudAccount: OrcaCloudAccount
    @State private var documentPicker: DocumentImportRequest?
    @State private var modelZIPArchive: ModelZIPArchive?
    @State private var pendingDocumentPicker: DocumentImportRequest?
    @State private var didTestImport = false
    @State private var processingDocument = false
    @State private var replacementDocument: ImportedDocument?
    @State private var reviewingReplacement = false
    @State private var replacementDecision: ReplacementDecision = .cancel
    @State private var cloudPresetRevision: UUID?
    @State private var settingsDetent: PresentationDetent = .large
    @State private var operationError: String?
    @State private var showProcess = false
    @State private var showPlateInspector = false
    @State private var assembly: AssemblySnapshot?
    @State private var showArrangeOptions = false
    @State private var cloneSelection: CloneSelectionTarget?
    @State private var showDialArrange = false
    @State private var showSpeedDial = false
    @State private var pendingAction: String?
    @State private var confirmPlateDeletion = false
    @State private var showMeasurements = false
    @State private var showMeshTools = false
    @State private var showPlugins = false
    @State private var showDockPanel = false
    @State private var showModelLibrary = false
    @State private var primitiveKind = 0
    @State private var primitiveX = "20"
    @State private var primitiveY = "20"
    @State private var primitiveZ = "20"
    @State private var scaleX = "100"
    @State private var scaleY = "100"
    @State private var scaleZ = "100"
    @State private var uniformScale = true
    @State private var transformTarget = OrcaEngine.TransformTarget.object
    @State private var moveX = "0"
    @State private var moveY = "0"
    @State private var moveZ = "0"
    @State private var rotateAmount = "45"
    @State private var showPreviewControls = false
    @AppStorage("orca.preview.gcode-window") private var showGCodeWindow = false
    @State private var slicedPlateUploadReview: SlicedPlateUploadReview?
    @State private var exportingPreviewToolpaths = false
    @State private var sidebarVisible = true
    @State private var showCalibration = false
    @State private var exportShareURL: URL?
    @State private var modelExportWarning: String?
    @State private var projectFiles: [URL] = []
    @State private var confirmNewProject = false
    @State private var showRecent = false
    @State private var recentUnavailable = false
    @State private var showProjectName = false
    @State private var chooseSaveLocation = false
    @State private var savingProjectToFiles = false
    @State private var projectExport: ProjectExport?

    private struct ProjectExport: Identifiable {
        let id = UUID()
        let files: [URL]
    }
    @State private var showPublish3MF = false
    @State private var projectName = ""
    @State private var layerHeight = "0.20"
    @State private var infill = "15"
    @State private var walls = "2"
    @State private var status = ""
    @State private var isSlicing = false
    @State private var mainTab: MainTab = .prepare
    #if targetEnvironment(simulator) && !ORCA_LINKED && ORCA_LAYOUT_SMOKE
    @State private var layoutSmokeSize: CGSize = .zero
    @State private var layoutSmokeDeviceSize: CGSize = .zero
    #endif
    /// Prepare: pan on plate moves selection (disables camera orbit while on)
    @State private var moveMode = false

    enum MainTab: String, CaseIterable {
        case prepare = "Prepare"
        case preview = "Preview"
        case device = "Device"
    }

    /// Desktop-style gizmo / tool modes (wx GLGizmos subset)
    enum GizmoMode: String, CaseIterable {
        case select = "Select"
        case move = "Move"
        case rotate = "Rotate"
        case scale = "Scale"
        case layOnFace = "Lay on face"
        case cut = "Cut"
        case measure = "Measure"
        case paintSupport = "Support paint"
        case paintSeam = "Seam paint"
        case paintMMU = "MMU paint"
        case paintFuzzy = "Fuzzy paint"
        case paintBrimEars = "Brim ears"
    }

    @State private var rotationAxis = 2
    @State private var planeCut: PlaneCutSetup?
    @State private var layFaces: LayFacePreview?
    @State private var plateTouchMode: PlateTouchMode = .orbit
    @State private var fitCameraRequest = CameraFitRequest()
    @State private var cameraView: CameraPreset = .home
    @AppStorage("orca.usePerspectiveCamera") private var usePerspectiveCamera = true
    @AppStorage("orca.autoPerspective") private var autoPerspective = false
    @AppStorage("orca.show3DNavigator") private var show3DNavigator = true
    @AppStorage("orca.showPlateAxes") private var showPlateAxes = true
    @AppStorage("orca.showPlateGridlines") private var showPlateGridlines = true
    @AppStorage("orca.showZoomButton") private var showZoomButton = true
    @AppStorage("orca.showPrepareLabels") private var showPrepareLabels = false
    @AppStorage("orca.showPrepareOverhangs") private var showPrepareOverhangs = false
    @AppStorage("orca.showPrepareOutline") private var showPrepareOutline = false
    @AppStorage("orca.realisticView") private var realisticView = false
    @AppStorage("orca.realisticPreview") private var realisticPreview = false
    @AppStorage("orca.realisticGloss") private var realisticGloss = true
    @AppStorage("orca.previewTranslucentFilaments") private var previewTranslucentFilaments = true
    @AppStorage("orca.realisticShadowMode") private var realisticShadowMode: PlateShadowMode =
        UserDefaults.standard.bool(forKey: "orca.realisticShadows") ? .fixed : .off
    @AppStorage("orca.realisticOcclusion") private var realisticOcclusion = false
    @State private var showPrepareWireframe = false
    @State private var showPrepareXRay = false
    @AppStorage("orca.showIMEXToolheads") private var showIMEXToolheads = true
    @AppStorage("orca.showCollisionVolumes") private var showCollisionVolumes = false
    @AppStorage("orca.dracoExportBits") private var dracoExportBits = 0
    private let dracoQuantizationBits = 8...30
    @State private var cameraViewPolicy = CameraViewPolicy()
    @State private var gizmoMode: GizmoMode = .select
    @State private var showPreferences = false
    @State private var showAbout = false
    @State private var networkHelp: NetworkHelpMode?
    @State private var desktopHelp: DesktopHelpMode?
    @State private var showSceneBenchmark = false
    @State private var sceneBenchmarkSource = SceneBenchmarkSource()
    @State private var showShortcuts = false
    @State private var showLayerHeights = false
    @State private var showObjectSettings = false
    @State private var presetBundleShareURL: URL?
    @State private var embossText = ""
    @State private var embossFontHeight = "10"
    @State private var embossThickness = "2"
    @State private var embossError = ""
    @State private var explodeSpacing = "20"
    @State private var showWizard = !OrcaEngine.wizardCompleted
    @State private var wizardRequestedFromPreferences = false
    @State private var measurement = PlateMeasurement()
    @AppStorage("orca.inspectorInches") private var measurementInches = false
    /// Paint tool: 1 = enforcer / extruder / fuzzy, 2 = blocker (support/seam), 0 = erase
    @State private var paintToolState: Int = 1
    @State private var paintBrushRadius: Float = 2.0
    @State private var surfaceTool: OrcaEngine.SurfaceTool = .sphere
    @State private var surfaceAngle: Float = 30
    @State private var paintDirection = PaintDirection.free
    @State private var supportHighlight: Float = 0
    @State private var paintOnlyOverhangs = false
    @State private var supportUp = SIMD3<Float>(0, 0, 1)
    @State private var paintMMUExtruder: Int = 1
    @State private var showMMUPalette = false
    @State private var paintStrokeNeedsUndo = true
    /// Brim ear radius (mm); 0 = engine auto default
    @State private var brimEarRadius: Float = 5.0
    /// Brim ear tool: add vs remove nearest
    @State private var brimEarErase = false

    private var isPaintGizmo: Bool {
        switch gizmoMode {
        case .paintSupport, .paintSeam, .paintMMU, .paintFuzzy, .paintBrimEars: return true
        default: return false
        }
    }

    private var isFacetPaintGizmo: Bool {
        switch gizmoMode {
        case .paintSupport, .paintSeam, .paintMMU, .paintFuzzy: return true
        default: return false
        }
    }

    private var activePaintKind: OrcaEngine.PaintKind? {
        switch gizmoMode {
        case .paintSupport: return .support
        case .paintSeam: return .seam
        case .paintMMU: return .mmu
        case .paintFuzzy: return .fuzzy
        default: return nil
        }
    }

    private var paintOverlaySelection: Int? {
        engine.hasObjectSelection ? engine.selectedObjectIndex : nil
    }

    private var paintOverlayUIColor: UIColor {
        switch gizmoMode {
        case .paintSupport: return UIColor(red: 0.15, green: 0.85, blue: 0.35, alpha: 0.88)
        case .paintSeam: return UIColor(red: 0.95, green: 0.55, blue: 0.15, alpha: 0.88)
        case .paintMMU: return UIColor(red: 0.45, green: 0.45, blue: 1.0, alpha: 0.88)
        case .paintFuzzy: return UIColor(red: 0.85, green: 0.35, blue: 0.85, alpha: 0.88)
        case .paintBrimEars: return UIColor(red: 1.0, green: 0.75, blue: 0.15, alpha: 0.92)
        default: return UIColor(red: 0.2, green: 0.85, blue: 0.35, alpha: 0.85)
        }
    }

    private var selectedMMUFilament: Int {
        min(max(1, paintMMUExtruder), max(1, min(engine.maximumPaintFilaments, engine.projectFilamentColors.count)))
    }

    private var currentPaintState: Int {
        switch gizmoMode {
        case .paintMMU:
            return paintToolState == 0 ? 0 : selectedMMUFilament
        case .paintFuzzy:
            return paintToolState == 0 ? 0 : 1
        case .paintSupport, .paintSeam:
            return paintToolState // 0 erase, 1 enforcer, 2 blocker
        default:
            return paintToolState
        }
    }

    // The root previously resolved a single enormous opaque view type and could
    // overflow the main-thread stack while SwiftUI instantiated its metadata.
    // Erase at screen and presentation boundaries, preserving the existing state.
    private var rootLayout: AnyView {
        AnyView(GeometryReader { geo in
            ZStack {
                OrcaTheme.bg.ignoresSafeArea()
                VStack(spacing: 0) {
                    headerBar(inlineInspector: geo.size.width >= 860 && geo.size.height >= 500)
                        .fixedSize(horizontal: false, vertical: true).layoutPriority(2)
                    if !engine.automaticProfileLoading {
                        Text("Recovery mode: system profiles are not loaded. Reopen the app to retry startup.")
                            .font(.caption)
                            .padding(8)
                    }
                    tabBar.fixedSize(horizontal: false, vertical: true).layoutPriority(2)
                    if mainTab == .device {
                        NavigationStack { devicePlaceholder }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        #if targetEnvironment(simulator) && !ORCA_LINKED && ORCA_LAYOUT_SMOKE
                            .background {
                                GeometryReader { deviceSpace in
                                    Color.clear
                                        .onAppear { layoutSmokeDeviceSize = deviceSpace.size }
                                        .onChange(of: deviceSpace.size) { layoutSmokeDeviceSize = $0 }
                                }
                            }
                        #endif
                    } else {
                        HStack(spacing: 0) {
                            // Available bounds also cover iPad split view and Stage Manager.
                            if geo.size.width >= 860 && geo.size.height >= 500 && sidebarVisible {
                                processSheet().frame(width: min(340, geo.size.width * 0.32))
                                Divider()
                            }
                            VStack(spacing: 0) {
                                // Bound the scene and inspector to the space left by the
                                // tabs and footer. Their content must not displace actions
                                // on short phones or in a compact landscape window.
                                GeometryReader { workspace in
                                    VStack(spacing: 0) {
                                        plateStage
                                            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity).clipped()
                                            .allowsHitTesting(!isSlicing && !engine.presetsLoading && !engine.sessionBusy)
                                        if mainTab == .preview && !engine.previewLayerHeights.isEmpty {
                                            previewLayerBar.padding(.horizontal, 12).padding(.vertical, 6)
                                                .background(OrcaTheme.panel)
                                        }
                                        if mainTab == .preview && showPreviewControls {
                                            previewControlsPanel.frame(height: min(320, workspace.size.height * 0.4))
                                        }
                                    }.frame(width: workspace.size.width, height: workspace.size.height).clipped()
                                }
                                // Clipping drawing alone does not bound SwiftUI hit testing.
                                .contentShape(Rectangle())
                                compactControls.padding(.vertical, 4).background(OrcaTheme.panel)
                                    .fixedSize(horizontal: false, vertical: true).layoutPriority(2).zIndex(1)
                            }
                        }
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height).clipped()
                .onAppear { recordWorkspaceLayout(geo.size) }
                .onChange(of: geo.size) { recordWorkspaceLayout($0) }
            }
        }
        // The C session belongs to the background slice until it finishes.
        .disabled(isSlicing || engine.presetsLoading || engine.sessionBusy)
        .overlay {
            if isSlicing {
                VStack(spacing: 14) {
                    if let plate = engine.slicingPlate {
                        Text("Slicing plate \(plate + 1)").font(.headline)
                    }
                    ProgressView(value: Double(min(100, max(0, engine.slicePercent))), total: 100)
                        .tint(OrcaTheme.accent).frame(maxWidth: 220)
                    Text(engine.slicePhase.isEmpty ? "Starting…" : engine.slicePhase)
                        .foregroundStyle(OrcaTheme.text)
                    Button("Cancel slicing") { engine.cancelSlice() }
                        .foregroundStyle(OrcaTheme.accent)
                        .disabled(!engine.sliceRunning || engine.slicePhase == "Cancelling…")
                }
                .padding(24)
                .background(OrcaTheme.panel)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            } else if engine.sessionBusy {
                ProgressView(engine.sessionBusyMessage)
                    .padding(24)
                    .background(OrcaTheme.panel)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            } else if documents.receiving > 0 {
                ProgressView("Preparing file…")
                    .padding(20)
                    .background(OrcaTheme.panel)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
        })
    }

    private func recordWorkspaceLayout(_ size: CGSize) {
        #if targetEnvironment(simulator) && !ORCA_LINKED && ORCA_LAYOUT_SMOKE
        if WorkspaceLayoutSmoke.requested { layoutSmokeSize = size }
        #endif
        guard ProcessInfo.processInfo.arguments.contains("--test-view-metadata") else { return }
        let data: [String: Any] = ["width": size.width, "height": size.height,
                                  "sidebar": size.width >= 860 && size.height >= 500 && sidebarVisible]
        if let json = try? JSONSerialization.data(withJSONObject: data) {
            try? json.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("orca-workspace-layout.json"))
            if size.width > size.height {
                try? json.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("orca-workspace-landscape.json"))
            }
        }
    }

    private var primaryPresentations: AnyView {
        AnyView(rootLayout
        .sheet(isPresented: $showProcess, onDismiss: presentPendingDocumentPicker) {
            processSheet(onClose: { showProcess = false })
                .presentationDetents([.medium, .large], selection: $settingsDetent)
                .presentationDragIndicator(.visible)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showPlateInspector, onDismiss: { importPendingDocuments(); importCloudPresetsIfReady() }) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        plateTabsRow
                        objectPickerRow
                        NavigationLink("Mesh tools") {
                            MeshToolsPanel(engine: engine, openCut: { chooseGizmo(.cut) }) {
                                status = engine.lastMessage
                                showPlateInspector = false
                            }
                        }.buttonStyle(.bordered).disabled(!engine.hasModel).accessibilityIdentifier("mesh-tools")
                        transformEditor
                        plateToolsRow
                    }.padding()
                }
                .navigationTitle("Objects and tools")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showPlateInspector = false }.disabled(engine.sessionBusy) } }
            }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
                .interactiveDismissDisabled(engine.sessionBusy)
        }
        .fullScreenCover(item: $assembly, onDismiss: { importPendingDocuments(); importCloudPresetsIfReady() }) {
            AssemblyWorkspace(snapshot: $0)
        }
        .sheet(isPresented: $showMeasurements) {
            SelectionMeasurementsPanel(engine: engine)
        }
        .sheet(item: $slicedPlateUploadReview) { review in
            SlicedPlateUploadSheet(review: review,
                isCurrent: { isSlicedPlateUploadCurrent(review) },
                upload: { item, validate in try await uploadSlicedPlate(item, to: review.route, validate: validate) },
                setBusy: { isJobBusy = $0 })
        }
        .sheet(item: $obicoLogin) { login in
            ObicoLoginSheet(login: login) { result in
                Task { await completeObicoLogin(login, result: result) }
            }
        }
        .sheet(item: $printerOSLogin) { login in
            NavigationStack {
                Form {
                    ProgressView("Waiting for you to approve sign-in in the browser.")
                    Button("Open approval page") { UIApplication.shared.open(login.browserURL) }
                }
                .navigationTitle("3DPrinterOS sign-in")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { printerOSLogin = nil }
                    }
                }
            }
            .task { await finishPrinterOSLogin(login) }
        }
        #if ORCA_BUNDLED_PLUGINS && ORCA_LINKED
        .sheet(isPresented: $showPlugins) {
            PluginManagerView(engine: engine, account: cloudAccount)
        }
        .sheet(isPresented: $showDockPanel) {
            BundledDockPanel(plate: { engine.pluginPlate() }, dismiss: { showDockPanel = false })
                .presentationDetents([.medium, .large])
        }
        #endif
        .sheet(isPresented: $showSpeedDial, onDismiss: runSpeedDialAction) {
            WorkspaceSpeedDial(actions: workspaceActions) { pendingAction = $0 }
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $cloneSelection) { target in
            CloneSelectionPanel(engine: engine, target: target) {
                status = engine.lastMessage
                cloneSelection = nil
            }
        }
        .sheet(isPresented: $showDialArrange) { arrangeControls }
        .sheet(isPresented: $showModelLibrary) { modelLibrary }
        .sheet(isPresented: $showMeshTools, onDismiss: {
            presentPendingDocumentPicker(); importPendingDocuments(); importCloudPresetsIfReady()
        }) {
            NavigationStack {
                MeshToolsPanel(engine: engine, openCut: { chooseGizmo(.cut) }) {
                    status = engine.lastMessage; showMeshTools = false
                }
                    .toolbar { ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showMeshTools = false }.disabled(engine.sessionBusy)
                    } }
            }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
                .interactiveDismissDisabled(engine.sessionBusy)
        }
        .sheet(isPresented: $showCalibration) {
            calibrationSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showMMUPalette) { mmuPalette }
        .sheet(isPresented: $showWizard) {
            PrinterSetupWizard(engine: engine, finish: {
                showWizard = false
                status = String(localized: "Setup saved")
            }, cancel: { showWizard = false })
                .presentationDetents([.large])
                .interactiveDismissDisabled(!OrcaEngine.wizardCompleted)
                .preferredColorScheme(.dark)
        }
        )
    }

    private var auxiliaryPresentations: AnyView {
        AnyView(primaryPresentations
        .sheet(isPresented: $showPreferences, onDismiss: {
            if wizardRequestedFromPreferences {
                showWizard = true
                wizardRequestedFromPreferences = false
            }
        }) {
            preferencesSheet
                .presentationDetents([.medium, .large])
                .preferredColorScheme(.dark)
        }
        .sheet(item: $networkHelp) { mode in
            NetworkHelpPanel(mode: mode, printers: connections.printers)
                .preferredColorScheme(.dark)
        }
        .sheet(item: $desktopHelp) { mode in
            DesktopHelpPanel(mode: mode, engine: engine)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSceneBenchmark) {
            SceneBenchmarkPanel(source: sceneBenchmarkSource)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showPublish3MF) {
            Publish3MFPanel(engine: engine).preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showAbout) {
            aboutSheet
                .presentationDetents([.medium])
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showShortcuts) {
            NavigationStack {
                List {
                    ForEach(WorkspaceShortcut.Scope.allCases, id: \.self) { scope in
                        Section {
                            ForEach(WorkspaceShortcut.defaults.filter { $0.scope == scope }, id: \.chord) { shortcut in
                                if let action = workspaceActions.first(where: { $0.id == shortcut.actionID }) {
                                    labeled(action.title, shortcut.chord.label)
                                }
                            }
                        } header: {
                            Text(shortcutSectionTitle(scope))
                        }
                    }
                    Section {
                        Text("Connect a hardware keyboard to use these shortcuts. Text editing, sheets, and system navigation keep their own keys.")
                            .foregroundStyle(OrcaTheme.muted)
                    }
                    Section("Prepare") {
                        labeled("Speed Dial", "Tap the search icon")
                        labeled("Open", "Folder → Open model")
                        labeled("Slice", "Slice plate button")
                        labeled("Undo / Redo", "Header ↩ / ↪")
                        labeled("Gizmos", "Select · Move · Rotate · Scale · Measure")
                        labeled("Explode", "Tool chip Explode / Collapse")
                    }
                    Section("Process") {
                        labeled("Settings", "Slider icon · Process sheet")
                        labeled("All settings", "Search browser in Process")
                    }
                    Section("Device") {
                        labeled("Discover", "mDNS list after Connect")
                        labeled("Upload / Start", "Device tab actions")
                    }
                    Section("Auxiliary") {
                        labeled("User presets", "Files app → On My iPhone → OrcaSlicer")
                        labeled("Export bundle", "Preferences → Export user presets")
                    }
                }
                .scrollContentBackground(.hidden)
                .background(OrcaTheme.bg)
                .navigationTitle("Shortcuts")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Done") { showShortcuts = false }
                            .foregroundStyle(OrcaTheme.accent)
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showLayerHeights, onDismiss: {
            presentPendingDocumentPicker(); importPendingDocuments(); importCloudPresetsIfReady()
        }) {
            NavigationStack {
                LayerHeightPanel(engine: engine, objectIndex: engine.selectedObjectIndex) { status = engine.lastMessage }
                    .toolbar { ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showLayerHeights = false }.disabled(engine.sessionBusy)
                    } }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .interactiveDismissDisabled(engine.sessionBusy)
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showObjectSettings) {
            objectSettingsSheet
                .presentationDetents([.medium, .large])
                .preferredColorScheme(.dark)
        }
        )
    }

    var body: some View {
        auxiliaryPresentations
        .background {
            WorkspaceShortcutRegistration(registration: shortcutRegistration)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
        .onAppear {
            if !OrcaEngine.wizardCompleted {
                showWizard = true
            }
        }
        .sheet(item: $documentPicker) { request in
            NativeDocumentPicker(multipleModels: request.multipleModels, onPick: { urls in
                documents.receiveSelection(urls, kind: request.kind)
            }, onDismiss: {
                if ProcessInfo.processInfo.arguments.contains("--test-native-picker"), documents.receiving == 0, documents.pending.isEmpty {
                    // UI automation cancels through the system button, then
                    // exercises the document inbox with its local fixture.
                    documents.receive(testDocumentFixture, kind: request.kind)
                }
                documentPicker = nil
            })
        }
        .sheet(item: $projectExport, onDismiss: {
            importPendingDocuments()
            importCloudPresetsIfReady()
        }) { export in
            NativeDocumentPicker(multipleModels: false, onPick: { urls in
                if urls.count == export.files.count {
                    status = String(localized: "Project saved in Files. A copy is in Recent files.")
                } else {
                    operationError = String(localized: "Files returned fewer items than expected. All plates are available in Recent files.")
                }
            }, onDismiss: { projectExport = nil }, exportingFiles: export.files)
        }
        .sheet(isPresented: $reviewingReplacement, onDismiss: finishReplacementReview) {
            if let document = replacementDocument {
                replacementPanel(document).presentationDetents([.medium, .large])
            }
        }
        .sheet(item: $modelZIPArchive) { archive in
            ModelZIPPicker(archive: archive, onImport: { selected in
                await importZIPModels(archive, selected: selected)
            })
        }
        .onAppear {
            engine.setPreviewAppearance(previewAppearance)
            engine.setCollisionVolumesRequested(showCollisionVolumes && mainTab == .prepare)
            importPendingDocuments()
            testDocumentPickerWhenReady()
            if ProcessInfo.processInfo.arguments.contains("--test-view-metadata") {
                let result = PlateSceneView.cameraSmokeTest() ? "PASS: one-finger pan/orbit and two-finger zoom camera math" : "FAIL: camera gesture smoke test"
                try? result.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("orca-camera-smoke.txt"), atomically: true, encoding: .utf8)
            }
        }
        .onChange(of: previewAppearance) { engine.setPreviewAppearance($0) }
        .onChange(of: mainTab) { tab in
            if tab != .preview { engine.pauseToolheadPlayback() }
            if tab != .prepare { closePlaneCut() }
            else { refreshCurrentPaintOverlay() }
            engine.setCollisionVolumesRequested(showCollisionVolumes && tab == .prepare)
        }
        .onChange(of: showCollisionVolumes) { enabled in
            engine.setCollisionVolumesRequested(enabled && mainTab == .prepare)
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { engine.pauseToolheadPlayback() }
        }
        .onDisappear { engine.pauseToolheadPlayback() }
        #if targetEnvironment(simulator) && !ORCA_LINKED && ORCA_LAYOUT_SMOKE
        .task { await runWorkspaceLayoutSmoke() }
        #endif
        .task(id: cloudAccount.signedIn) { await cloudAccount.syncWhileSignedIn() }
        .onChange(of: cloudAccount.busy) { busy in if !busy { importCloudPresetsIfReady() } }
        .onChange(of: cloudAccount.profileRevision) { _ in importCloudPresetsIfReady() }
        .onChange(of: processingDocument) { processing in if !processing { importCloudPresetsIfReady() } }
        .onChange(of: cloudAccount.ownerID) { _ in importCloudPresetsIfReady() }
        .onChange(of: engine.sessionBusy) { importing in
            if !importing {
                if showCollisionVolumes && mainTab == .prepare && engine.collisionVolumePreview == nil {
                    engine.setCollisionVolumesRequested(true)
                }
                importPendingDocuments()
                importCloudPresetsIfReady()
            }
        }
        .onChange(of: engine.gcodeURL) { source in
            if let request = prusaConnectPrintRequest, request.source != source {
                prusaConnectPrintRequest = nil
                confirmHostStart = false
            }
            if let job = serialHostUploadedJob, job.source != source { invalidateSerialHostUpload() }
            if let request = obicoPrintRequest, request.source != source {
                obicoPrintRequest = nil
                confirmHostStart = false
            }
            if let job = crealityPrintUploadedJob, job.source != source { invalidateCrealityPrintUpload() }
            if let job = elegooUploadedJob, job.source != source { invalidateElegooUpload() }
            if let job = printerOSUploadedJob, job.source != source { invalidatePrinterOSUpload() }
            if let job = simplyPrintUploadedJob, job.source != source { invalidateSimplyPrintUpload() }
        }
        .onChange(of: documents.pending.count) { _ in importPendingDocuments() }
        .onChange(of: documents.errorMessage.isEmpty && operationError == nil) { ready in
            if ready { importPendingDocuments() }
        }
        .onChange(of: engine.sessionBusy || engine.sliceRunning) { busy in
            if !busy { importPendingDocuments(); importCloudPresetsIfReady() }
        }
        .onChange(of: engine.presetsLoading) { loading in
            if !loading { importPendingDocuments(); importCloudPresetsIfReady() }
        }
        .onChange(of: engine.startupFinished) { _ in
            importPendingDocuments()
            testDocumentPickerWhenReady()
            importCloudPresetsIfReady()
        }
        .onChange(of: isSlicing) { _ in importPendingDocuments(); importCloudPresetsIfReady() }
        .onChange(of: editingModalPresented) { _ in importPendingDocuments(); importCloudPresetsIfReady() }
        .alert(operationError == nil ? "Import failed" : "Operation failed", isPresented: Binding(
            get: { operationError != nil || !documents.errorMessage.isEmpty },
            set: { if !$0 { operationError = nil; documents.errorMessage = "" } }
        )) {
            Button("OK", role: .cancel) { operationError = nil; documents.errorMessage = "" }
        } message: { Text(operationError ?? documents.errorMessage) }
    }

    #if targetEnvironment(simulator) && !ORCA_LINKED && ORCA_LAYOUT_SMOKE
    @MainActor
    private func runWorkspaceLayoutSmoke() async {
        guard WorkspaceLayoutSmoke.requested else { return }
        do {
            engine.installLayoutSmokeModel(WorkspaceLayoutSmoke.mesh())
            fitCameraRequest = .init(.content)
            try await WorkspaceLayoutSmoke.wait(for: "the Prepare viewport") {
                layoutSmokeSize.width > 0 && layoutSmokeSize.height > 0 &&
                    sceneBenchmarkSource.layoutSmokeContentSize(named: "model") != nil
            }
            try await WorkspaceLayoutSmoke.ready(screen: mainTab.rawValue, size: layoutSmokeSize,
                content: sceneBenchmarkSource.layoutSmokeContentSize(named: "model") ?? .zero, engine: engine)

            let paths = WorkspaceLayoutSmoke.toolpaths()
            engine.gcodeURL = try WorkspaceLayoutSmoke.writeSource(for: paths)
            engine.gcodeGeometry = paths
            engine.gcodeZMin = paths.zMin
            engine.gcodeZMax = paths.zMax
            engine.previewMinZ = paths.zMin
            engine.previewMaxZ = paths.zMax
            engine.previewLayerHeights = (1...40).map { Float($0) * 0.4 }
            engine.applyPreviewLayer()
            selectWorkspace(.preview)
            showPreviewControls = true
            fitCameraRequest = .init(.content)
            try await WorkspaceLayoutSmoke.wait(for: "the Preview toolpaths") {
                !engine.previewBuilding && sceneBenchmarkSource.layoutSmokeContentSize(named: "gcode") != nil
            }
            try await WorkspaceLayoutSmoke.ready(screen: mainTab.rawValue, size: layoutSmokeSize,
                content: sceneBenchmarkSource.layoutSmokeContentSize(named: "gcode") ?? .zero, engine: engine)

            selectWorkspace(.device)
            try await WorkspaceLayoutSmoke.wait(for: "the Device workspace") {
                layoutSmokeDeviceSize.width >= 100 && layoutSmokeDeviceSize.height >= 100
            }
            try await WorkspaceLayoutSmoke.ready(screen: mainTab.rawValue, size: layoutSmokeSize,
                content: layoutSmokeDeviceSize, engine: engine)
            WorkspaceLayoutSmoke.finish()
        } catch {
            WorkspaceLayoutSmoke.finish(error: error)
        }
    }
    #endif

    private func selectWorkspace(_ tab: MainTab) {
        mainTab = tab
        if engine.previewFromFile { fitCameraRequest = .init() }
        if tab != .preview { showPreviewControls = false }
        moveMode = tab == .prepare && plateTouchMode == .move
        if tab == .preview && engine.gcodeURL == nil {
            status = "Slice to preview toolpaths."
        }
    }

    private func chooseGizmo(_ mode: GizmoMode) {
        if mode == .cut {
            let object = engine.selectedObjectIndex
            guard let bounds = engine.cutBounds(object: object) else {
                status = String(localized: "Select an object to cut")
                return
            }
            selectWorkspace(.prepare)
            planeCut = PlaneCutSetup(object: object, revision: engine.meshRevision, min: bounds.min, max: bounds.max)
            plateTouchMode = .orbit
            showMeshTools = false
        } else {
            planeCut = nil
        }
        if mode == .paintSupport, gizmoMode != .paintSupport {
            func supportOption(_ key: String) -> String? {
                if engine.objectNames.indices.contains(engine.selectedObjectIndex),
                   let value = engine.getObjectOption(index: engine.selectedObjectIndex, key: key) { return value }
                return engine.getOption(key)
            }
            let automatic = supportOption("enable_support") == "1" &&
                !(supportOption("support_type") ?? "").lowercased().contains("manual")
            supportHighlight = automatic ? min(90, max(0, Float(supportOption("support_threshold_angle") ?? "") ?? 0)) : 0
            supportUp = PrepareOverhangSettings(option: engine.getOption).up
            paintOnlyOverhangs = false
        }
        gizmoMode = mode
        showPlateInspector = false
        moveMode = (mode == .move)
        if mode == .move { plateTouchMode = .move }
        else if mode == .rotate { plateTouchMode = .rotate }
        else if mode == .scale { plateTouchMode = .scale }
        else if mode == .layOnFace { plateTouchMode = .layOnFace }
        else if mode == .select { plateTouchMode = .select }
        if mode == .measure { plateTouchMode = .orbit }
        else {
            if mode == .paintBrimEars || paintKind(for: mode) != nil { plateTouchMode = .orbit }
            measurement.clear()
        }
        if mode == .paintBrimEars {
            brimEarErase = false
            refreshCurrentPaintOverlay()
            status = "Brim ears: tap plate to place · r=\(String(format: "%.1f", brimEarRadius)) mm"
        } else if isFacetPaintGizmo {
            paintStrokeNeedsUndo = true
            refreshCurrentPaintOverlay()
            status = "\(mode.rawValue) · \(surfaceTool.label)"
        } else {
            engine.clearPaintOverlay()
            status = "Gizmo: \(mode.rawValue)"
        }
    }

    private func refreshCurrentPaintOverlay() {
        guard mainTab == .prepare, isPaintGizmo, !workspaceActionBusy else { return }
        guard paintOverlaySelection != nil else {
            engine.clearPaintOverlay()
            return
        }
        if gizmoMode == .paintBrimEars {
            engine.refreshBrimEarOverlay()
        } else if let kind = activePaintKind {
            // Persistent MMU colors are refreshed by the mesh and paint paths.
            if kind == .mmu { engine.clearPaintOverlay() }
            else { engine.refreshPaintOverlay(kind: kind) }
            engine.refreshPaintStats(kind: kind)
        }
    }

    private func closePlaneCut() {
        planeCut = nil
        if gizmoMode == .cut { gizmoMode = .select; plateTouchMode = .select }
    }

    private func requestLayFaces(object: Int, triangle: Int) {
        guard activePlateTouchMode == .layOnFace, !workspaceActionBusy else { return }
        engine.selectedObjectIndex = object
        layFaces = nil
        let revision = engine.meshRevision
        Task { @MainActor in
            guard activePlateTouchMode == .layOnFace, engine.selectedObjectIndex == object,
                  revision == engine.meshRevision, !workspaceActionBusy else { return }
            let faces = await engine.layFacePreview(object: object, triangle: triangle)
            guard activePlateTouchMode == .layOnFace, engine.selectedObjectIndex == object,
                  revision == engine.meshRevision else { return }
            layFaces = faces
            if faces == nil { status = String(localized: "No stable faces found on this copy.") }
        }
    }

    private func applyPlaneCut() {
        guard let setup = planeCut, let plane = setup.preview else { return }
        Task { @MainActor in
            guard gizmoMode == .cut, engine.selectedObjectIndex == setup.object,
                  engine.meshRevision == setup.revision else { return }
            if await engine.editMesh(.cut(object: setup.object, point: plane.point, normal: plane.normal,
                                          upper: setup.keepUpper, lower: setup.keepLower)) {
                closePlaneCut()
                status = engine.lastMessage
            } else {
                operationError = engine.lastMessage
            }
        }
    }

    private func promptProjectName(chooseLocation: Bool = false) {
        chooseSaveLocation = chooseLocation
        let title = engine.modelName.map { ($0 as NSString).deletingPathExtension } ?? ""
        projectName = title.isEmpty || title.contains("/") || title.contains(":") ? "OrcaSlicer" : title
        showProjectName = true
    }

    @MainActor
    private func saveNamedProject() async {
        let export = chooseSaveLocation
        savingProjectToFiles = export
        defer { savingProjectToFiles = false }
        // Write a fresh, recoverable snapshot before UIKit presents Files.
        // Keep every plate together through the fallback to separate 3MFs.
        guard let files = await engine.saveProject3MF(allPlates: true, title: projectName), !files.isEmpty else {
            operationError = engine.lastMessage
            return
        }
        projectFiles = files
        status = engine.lastMessage
        if export { projectExport = ProjectExport(files: files) }
    }

    private var arrangeControls: some View {
        ArrangeOptionsPanel(engine: engine) { spacing, rotate, align in
            let arranged = await engine.arrange(spacing: spacing, allowRotation: rotate, alignToY: align)
            status = engine.lastMessage
            if arranged { refreshCurrentPaintOverlay() }
            return arranged
        }
    }

    private func resetWorkspaceLayout() {
        sidebarVisible = true
        settingsDetent = .large
        showPreviewControls = false
        showGCodeWindow = false
        show3DNavigator = true
        showZoomButton = true
        selectCameraView(.home)
    }

    private var workspaceActionBusy: Bool {
        engine.sessionBusy || engine.presetsLoading || engine.sliceRunning || isSlicing
    }

    @MainActor
    private func runWorkspaceAction(_ id: String) -> Bool {
        guard !workspaceActionBusy,
              let action = workspaceActions.first(where: { $0.id == id && $0.enabled }) else { return false }
        action.run()
        return true
    }

    @MainActor
    private func runSpeedDialAction() {
        guard let id = pendingAction else { return }
        pendingAction = nil
        if !runWorkspaceAction(id) {
            operationError = String(localized: "This action is no longer available.")
        }
    }

    private var shortcutModalPresented: Bool {
        editingModalPresented || showSceneBenchmark || showPublish3MF || showLayerJump ||
            confirmPlateDeletion || confirmHostStart || obicoLogin != nil || printerOSLogin != nil ||
            crealityPrintStartPlan != nil || recentUnavailable || operationError != nil ||
            modelExportWarning != nil || !documents.errorMessage.isEmpty
    }

    private func shortcutSectionTitle(_ scope: WorkspaceShortcut.Scope) -> String {
        switch scope {
        case .workspace: String(localized: "Hardware keyboard")
        case .canvas: String(localized: "Prepare and Preview")
        case .prepare: String(localized: "Prepare keyboard shortcuts")
        case .preview: String(localized: "Preview keyboard shortcuts")
        }
    }

    private var shortcutRegistration: WorkspaceShortcutRegistrationData {
        let stage: WorkspaceShortcutStage
        switch mainTab {
        case .prepare: stage = .prepare
        case .preview: stage = .preview
        case .device: stage = .device
        }
        let canCopy = engine.hasObjectSelection
        let available = workspaceActions.filter { $0.enabled && ($0.id != "copy" || canCopy) }.map { ($0.id, $0.title) }
        return WorkspaceShortcutRegistrationData(stage: stage,
            active: scenePhase == .active && engine.startupFinished, modal: shortcutModalPresented,
            busy: workspaceActionBusy || isJobBusy || processingDocument || documents.receiving > 0,
            allowsPlainKeys: !isPaintGizmo && gizmoMode != .measure,
            actions: Dictionary(uniqueKeysWithValues: available)) { id in
                guard scenePhase == .active, engine.startupFinished, !shortcutModalPresented,
                      !isJobBusy, !processingDocument, documents.receiving == 0 else { return }
                _ = runWorkspaceAction(id)
            }
    }

    private var workspaceActions: [WorkspaceAction] {
        var actions = [WorkspaceAction]()
        func add(_ id: String, _ title: String, _ section: String, _ keywords: String = "",
                 enabled: Bool = true, run: @escaping @MainActor () -> Void) {
            actions.append(.init(id: id, title: title, section: section, keywords: keywords, enabled: enabled, run: run))
        }
        let model = engine.hasModel
        let selected = model && engine.objectNames.indices.contains(engine.selectedObjectIndex)
        let file = String(localized: "File")
        let edit = String(localized: "Edit")
        let view = String(localized: "View")
        let prepare = String(localized: "Prepare")
        let settings = String(localized: "Settings")
        for tab in MainTab.allCases {
            add("tab." + tab.rawValue, tab.rawValue, String(localized: "Workspace")) { selectWorkspace(tab) }
        }
        add("new", String(localized: "New project"), file, "clear workspace") { confirmNewProject = true }
        add("open", String(localized: "Open model"), file, "import project stl 3mf gcode") { requestDocumentPicker(.model(append: false)) }
        add("recent", String(localized: "Recent files"), file, enabled: !engine.recentModelPaths.isEmpty) { showRecent = true }
        add("append", String(localized: "Add model"), file, "import stl 3mf") { requestDocumentPicker(.model(append: true)) }
        add("zip", String(localized: "Import ZIP Archive"), file, "model") { requestDocumentPicker(.modelArchive) }
        add("library", String(localized: "Model library"), file, "add primitive handy cube cylinder") { showModelLibrary = true }
        add("save", String(localized: "Save project"), file, "3mf", enabled: engine.hasModelsToExport) { promptProjectName() }
        add("save-as", String(localized: "Save project as…"), file, "3mf Files", enabled: engine.hasModelsToExport) {
            promptProjectName(chooseLocation: true)
        }
        add("publish-3mf", String(localized: "Publish 3MF"), file, "publish embedded settings material export Files",
            enabled: engine.canPublish3MF) { showPublish3MF = true }
        add("config", String(localized: "Import configuration"), file, "settings preset") { requestDocumentPicker(.settings(preset: nil)) }
        add("export-sliced", String(localized: "Export sliced file"), file,
            enabled: engine.gcodeURL != nil && !engine.previewFromFile) { exportSlicedProject() }
        add("undo", String(localized: "Undo"), edit, enabled: engine.canUndo) { engine.undo(); status = engine.lastMessage }
        add("redo", String(localized: "Redo"), edit, enabled: engine.canRedo) { engine.redo(); status = engine.lastMessage }
        add("selectAll", String(localized: "Select all objects"), edit, enabled: model) {
            selectWorkspace(.prepare); engine.selectAllObjects(); status = engine.lastMessage
        }
        add("deselect", String(localized: "Deselect all"), edit, enabled: engine.hasObjectSelection) {
            engine.clearSelection(); status = engine.lastMessage
        }
        add("cut", String(localized: "Cut"), edit, "clipboard", enabled: engine.hasObjectSelection) { selectWorkspace(.prepare); editModelClipboard(.cut, target: transformTarget) }
        add("copy", String(localized: "Copy"), edit, "clipboard", enabled: engine.hasObjectSelection) { editModelClipboard(.copy, target: transformTarget) }
        add("paste", String(localized: "Paste"), edit, "clipboard", enabled: engine.canPasteModel) { selectWorkspace(.prepare); editModelClipboard(.paste, target: transformTarget) }
        add("clone", String(localized: "Clone Selected"), edit, "copies fill bed arrange", enabled: engine.hasObjectSelection) {
            openCloneSelection()
        }
        for mode in GizmoMode.allCases {
            add("tool." + mode.rawValue, mode.rawValue, prepare, mode == .paintMMU ? "color filament material" : "model", enabled: model) {
                selectWorkspace(.prepare)
                chooseGizmo(mode)
            }
        }
        add("assembly", String(localized: "Assembly View"), prepare, "explode inspect parts", enabled: model) { openAssembly() }
        add("objects", String(localized: "Objects and tools"), prepare, "plate inspector") { selectWorkspace(.prepare); showPlateInspector = true }
        add("arrange", String(localized: "Arrange options"), prepare, "spacing", enabled: model) { selectWorkspace(.prepare); showDialArrange = true }
        add("mesh", String(localized: "Mesh tools"), prepare, "split cut repair", enabled: model) { showMeshTools = true }
        add("plate", String(localized: "Add plate"), prepare) { selectWorkspace(.prepare); performPlateChange { await engine.addPlate() } }
        add("duplicatePlate", String(localized: "Duplicate plate"), prepare) { selectWorkspace(.prepare); performPlateChange { await engine.duplicateCurrentPlate() } }
        add("slice", String(localized: "Slice plate"), prepare, "gcode", enabled: model) { sliceNow() }
        add("sliceAll", String(localized: "Slice all plates"), prepare, enabled: engine.hasModelsToExport) { sliceAll() }
        add("controls", String(localized: "Preview controls"), view, "filters layer toolhead", enabled: engine.gcodeURL != nil) {
            selectWorkspace(.preview)
            showPreviewControls = true
        }
        for angle in CameraPreset.allCases {
            add("camera." + angle.rawValue, String(localized: "\(angle.rawValue) view"), view, "camera") {
                if mainTab == .device { selectWorkspace(.prepare) }
                selectCameraView(angle)
            }
        }
        add("camera.fitPlate", String(localized: "Fit plate"), view) { selectCameraView(.plate, fitting: .plate) }
        add("view.labels", String(localized: "Object labels"), view) { showPrepareLabels.toggle() }
        add("view.collisionVolumes", String(localized: "Collision volumes"), view) { showCollisionVolumes.toggle() }
        add("view.wireframe", String(localized: "Wireframe"), view) { showPrepareWireframe.toggle() }
        add("preview.source", String(localized: "Show G-code Window"), view, "source current command",
            enabled: engine.previewSource != nil) {
            let visible = mainTab == .preview && showGCodeWindow
            selectWorkspace(.preview)
            showGCodeWindow = !visible
        }
        add("preview.singleLayer", String(localized: "Single layer"), view, enabled: !engine.previewLayerHeights.isEmpty) {
            selectWorkspace(.preview)
            engine.changePreviewLayers { $0.showOne(!$0.isolated) }
        }
        add("preview.beltRaw", String(localized: "Show raw G-code (belt only)"), view,
            enabled: engine.gcodeGeometry?.beltFrame != nil) {
            selectWorkspace(.preview)
            engine.previewShowsRawBelt.toggle()
        }
        add("preview.jumpToLayer", String(localized: "Jump to layer"), view, enabled: mainTab == .preview && !engine.previewLayerHeights.isEmpty) {
            presentLayerJump()
        }
        add("layout", String(localized: "Reset window layout"), view, "sidebar navigator home") { resetWorkspaceLayout() }
        add("settings", String(localized: "Print settings"), settings, "process printer filament global") { showProcess = true }
        add("object", String(localized: "Object settings"), settings, "overrides", enabled: selected) { showObjectSettings = true }
        add("layers", String(localized: "Variable layer height"), settings, "adaptive", enabled: selected) { showLayerHeights = true }
        add("calibration", String(localized: "Calibration"), settings, "temperature flow") { showCalibration = true }
        add("wizard", String(localized: "Setup wizard"), settings, "printers") { showWizard = true }
        add("preferences", String(localized: "Preferences"), settings) { showPreferences = true }
        add("speed-dial", String(localized: "Speed Dial"), String(localized: "Workspace")) { showSpeedDial = true }
        add("shortcuts", String(localized: "Keyboard shortcuts"), String(localized: "Help")) { showShortcuts = true }
        add("diagnostics", String(localized: "Open Network Test"), String(localized: "Help"), "printer VPN route") { networkHelp = .networkTest }
        add("troubleshoot", String(localized: "Troubleshoot Center"), String(localized: "Help"), "support report") { networkHelp = .troubleshoot }
        add("migrate-filaments", String(localized: "Migrate Filament Presets"), String(localized: "Help"), "compatibility backup") { desktopHelp = .migrateFilaments }
        add("benchmark", String(localized: "Benchmark 3D Scene"), String(localized: "Help"), "render fps",
            enabled: mainTab != .device) { showSceneBenchmark = true }
        add("tips", String(localized: "Show Tip of the Day"), String(localized: "Help")) { desktopHelp = .tips }
        add("updates", String(localized: "Check for Updates"), String(localized: "Help"), "build version") { desktopHelp = .updates }
        add("configuration", String(localized: "Show Configuration Folder"), String(localized: "Help"), "Files paths data") { desktopHelp = .configuration }
        add("about", String(localized: "About OrcaSlicer"), String(localized: "Help")) { showAbout = true }
        #if ORCA_BUNDLED_PLUGINS && ORCA_LINKED
        add("plugins", String(localized: "Plugins"), String(localized: "Files"), "manage configure cloud") { showPlugins = true }
        add("plugin.dock", String(localized: "Dock Panel Demo"), String(localized: "Plugins")) { showDockPanel = true }
        #endif
        return actions
    }

    private func headerBar(inlineInspector: Bool) -> AnyView {
        AnyView(HStack(spacing: 8) {
            fileProjectMenu
            Button { showSpeedDial = true } label: {
                ViewThatFits(in: .horizontal) {
                    Label("OrcaSlicer", systemImage: "magnifyingglass").font(.headline).fixedSize()
                    Image(systemName: "magnifyingglass")
                }
                .foregroundStyle(OrcaTheme.text)
                .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open Speed Dial")
            .accessibilityIdentifier("speed-dial")
            Spacer(minLength: 8)
            Button {
                engine.undo()
                status = engine.lastMessage
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 15, weight: .semibold))
                    if engine.undoDepth > 0 {
                        Text("\(engine.undoDepth)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                }
                .foregroundStyle(engine.canUndo ? OrcaTheme.text : OrcaTheme.muted)
                .frame(minWidth: 40, minHeight: 44)
            }
            .disabled(!engine.canUndo)
            Button {
                engine.redo()
                status = engine.lastMessage
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 15, weight: .semibold))
                    if engine.redoDepth > 0 {
                        Text("\(engine.redoDepth)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                }
                .foregroundStyle(engine.canRedo ? OrcaTheme.text : OrcaTheme.muted)
                .frame(minWidth: 40, minHeight: 44)
            }
            .disabled(!engine.canRedo)
            Menu {
                if mainTab == .prepare {
                    Menu("Edit") {
                        modelClipboardMenuItems()
                        Button(action: openCloneSelection) { Label("Clone Selected…", systemImage: "square.on.square") }
                            .disabled(!engine.hasObjectSelection || isSlicing || engine.sessionBusy || engine.sliceRunning || engine.presetsLoading)
                            .accessibilityIdentifier("clone-model-selection")
                    }
                }
                cameraViewMenu
                Button("Open Speed Dial…") { showSpeedDial = true }
                Button("Object settings…") {
                    showObjectSettings = true
                }
                .disabled(!engine.hasModel || engine.selectedObjectIndex < 0)
                Button("Variable layer height…") { showLayerHeights = true }
                    .disabled(!engine.hasModel || engine.selectedObjectIndex < 0)
                Button("Setup wizard…") { showWizard = true }
                Button("Preferences…") { showPreferences = true }
                Button("Keyboard shortcuts…") { showShortcuts = true }
                Menu("Help") {
                    Button("Troubleshoot Center…") { networkHelp = .troubleshoot }
                    Button("Open Network Test…") { networkHelp = .networkTest }
                    Button("Benchmark 3D Scene…") { showSceneBenchmark = true }
                        .disabled(mainTab == .device)
                    Button("Show Configuration Folder…") { desktopHelp = .configuration }
                    Button("Migrate Filament Presets…") { desktopHelp = .migrateFilaments }
                    Button("Show Tip of the Day…") { desktopHelp = .tips }
                    Button("Check for Updates…") { desktopHelp = .updates }
                    Button("About OrcaSlicer…") { showAbout = true }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(OrcaTheme.text)
                    .frame(width: 44, height: 44)
                    .background(OrcaTheme.elevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            Button {
                if inlineInspector { sidebarVisible.toggle() } else { showProcess = true }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(OrcaTheme.text)
                    .frame(width: 44, height: 44)
                    .background(OrcaTheme.elevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }.accessibilityLabel("Print settings")
            .accessibilityIdentifier("print-settings")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(OrcaTheme.panel)
        .overlay(alignment: .bottom) {
            Rectangle().fill(OrcaTheme.border).frame(height: 1)
        })
    }

    private var tabBar: AnyView {
        AnyView(HStack(spacing: 0) {
            ForEach(MainTab.allCases, id: \.self) { tab in
                Button {
                    selectWorkspace(tab)
                } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(mainTab == tab ? OrcaTheme.accent : OrcaTheme.muted)
                        .background(mainTab == tab ? OrcaTheme.accent.opacity(0.12) : Color.clear)
                }
                .buttonStyle(.plain)
            }
        }
        .background(OrcaTheme.panel))
    }

    enum PrinterHostType: String, CaseIterable, Identifiable {
        case moonraker = "Moonraker"
        case octoprint = "OctoPrint"
        case prusalink = "PrusaLink"
        case prusaConnect = "Prusa Connect"
        case duet = "Duet"
        case repetier = "Repetier Server"
        case obico = "Obico"
        case printerOS = "3DPrinterOS"
        case simplyPrint = "SimplyPrint"
        case astrobox = "AstroBox"
        case flashair = "FlashAir"
        case crealityPrint = "Creality Print"
        case ultimaker = "UltiMaker"
        case elegooLink = "ElegooLink"
        case elegooLinkCC2 = "ElegooLink (CC2)"
        case mks = "MKS"
        case esp3d = "ESP3D"
        case flashforge = "Flashforge"
        case flashforgeTCP = "Flashforge TCP"
        var id: String { rawValue }

        var addressLabel: LocalizedStringKey {
            switch self {
            case .moonraker: return "Moonraker / Klipper host"
            case .octoprint: return "OctoPrint host"
            case .prusalink: return "PrusaLink host"
            case .prusaConnect: return "Prusa Connect server"
            case .duet: return "Duet / RepRapFirmware host"
            case .repetier: return "Repetier Server host"
            case .obico: return "Obico server"
            case .printerOS: return "3DPrinterOS server"
            case .simplyPrint: return "SimplyPrint server"
            case .astrobox: return "AstroBox host"
            case .flashair: return "FlashAir card address"
            case .crealityPrint: return "Creality Print host"
            case .ultimaker: return "UltiMaker printer address"
            case .elegooLink: return "Elegoo SDCP printer host"
            case .elegooLinkCC2: return "Elegoo Centauri Carbon 2 host"
            case .mks: return "MKS host"
            case .esp3d: return "ESP3D host"
            case .flashforge: return "Flashforge AD5X / Adventurer 5M host (port 8898)"
            case .flashforgeTCP: return "Flashforge legacy TCP host (port 8899)"
            }
        }

        var addressPlaceholder: String {
            switch self {
            case .moonraker: return "http://printer.local"
            case .octoprint: return "http://octopi.local"
            case .prusalink: return "http://prusa.local"
            case .prusaConnect: return PrusaConnectClient.defaultAddress
            case .duet: return "duet.local"
            case .repetier: return "http://repetier.local:3344"
            case .obico: return ObicoClient.defaultAddress
            case .printerOS: return PrinterOSClient.defaultAddress
            case .simplyPrint: return SimplyPrintClient.serviceAddress
            case .astrobox: return "astrobox.local"
            case .flashair: return "flashair.local"
            case .crealityPrint: return "creality.local"
            case .ultimaker: return "ultimaker.local"
            case .elegooLink, .elegooLinkCC2: return "elegoo.local"
            case .mks: return "mks.local"
            case .esp3d: return "esp3d.local"
            case .flashforge: return "http://192.168.1.100:8898"
            case .flashforgeTCP: return "tcp://printer.local:8899"
            }
        }

        var credentialLabel: LocalizedStringKey {
            switch self {
            case .duet: return "Duet password (optional)"
            case .prusaConnect: return "Prusa Connect printer API key"
            case .repetier: return "Repetier Server API key"
            case .obico: return "Obico access token"
            case .astrobox: return "AstroBox API key (optional)"
            case .crealityPrint: return "Creality Print API key (optional)"
            case .elegooLinkCC2: return "Centauri Carbon 2 access code"
            case .flashforge: return "Flashforge LAN access code"
            default: return "API key (optional)"
            }
        }

        var hasCredential: Bool { PrinterConnection.hasCredential(kind: rawValue) }
        var serialKind: SerialPrintHostKind? { SerialPrintHostKind(rawValue: rawValue) }
        var elegooMode: ElegooLinkMode? { ElegooLinkMode(rawValue: rawValue) }
    }

    @State private var hostType: PrinterHostType = .moonraker
    @State private var printerHost = "http://192.168.1.100"
    @State private var octoApiKey = ""
    @State private var prusaLinkAuthMode: PrusaLinkAuthMode = .apiKey
    @State private var prusaLinkUsername = ""
    @State private var prusaLinkStorage: String?
    @State private var prusaLinkStorageChoices: [PrusaLinkStorage] = []
    @State private var prusaConnectPrintRequest: PrusaConnectPrintRequest?
    @State private var flashforgeSerial = ""
    @State private var flashforgeStatus: FlashforgeStatus?
    @State private var flashforgeUploadedJob: FlashforgeUploadedJob?
    @State private var flashforgeTCPUploadedJob: FlashforgeTCPUploadedJob?
    @State private var duetUploadedJob: DuetUploadedJob?
    @State private var serialHostUploadedJob: SerialPrintHostUploadedJob?
    @State private var serialHostConfirmedJobID: UUID?
    @State private var crealityPrintUploadedJob: CrealityPrintUploadedJob?
    @State private var ultimakerCredentials: PrusaLinkDigestCredentials?
    @State private var ultimakerApproved = false
    @State private var ultimakerIdle = false
    @State private var ultimakerPrintPlan: UltiMakerPrintPlan?
    @State private var elegooUploadedJob: ElegooLinkUploadedJob?
    @State private var elegooOptions = ElegooLinkStartOptions()
    @State private var elegooConfirmation: (jobID: UUID, options: ElegooLinkStartOptions)?
    @State private var crealityPrintStartPlan: CrealityPrintStartPlan?
    @State private var repetierQueues: [RepetierQueue] = []
    @State private var repetierQueueSlug = ""
    @State private var repetierPrintRequest: RepetierPrintRequest?
    @State private var obicoPrinters: [ObicoPrinter] = []
    @State private var obicoPrinterID = ""
    @State private var obicoLogin: ObicoLogin?
    @State private var obicoPrintRequest: ObicoPrintRequest?
    @State private var printerOSAccount: String?
    @State private var printerOSLogin: PrinterOSLogin?
    @State private var printerOSCatalog: PrinterOSCatalog?
    @State private var printerOSCatalogModel: String?
    @State private var printerOSTypeID: String?
    @State private var printerOSDestinationChoice: PrinterOSDestination = .singleFile
    @State private var printerOSProjectName = ""
    @State private var printerOSUploadedJob: PrinterOSUploadedJob?
    @State private var printerOSConfirmedJobID: UUID?
    @State private var simplyPrintConnectionID: UUID?
    @State private var simplyPrintAuthorization: NativeCloudSignIn?
    @State private var simplyPrintUploadedJob: SimplyPrintUpload?
    @State private var simplyPrintConfirmedJobID: UUID?
    @State private var uploadFolder = ""
    @State private var astroBoxPrintRequest: AstroBoxPrintRequest?
    @State private var confirmHostStart = false
    @State private var flashforgeUseStation = false
    @State private var flashforgeLeveling = true
    @State private var flashforgeToolSlots = [1, 2, 3, 4]
    @State private var printerStatus = "Not connected"
    @State private var isConnecting = false
    @State private var isJobBusy = false
    @State private var lastUploadedFilename: String?
    @State private var jobState = ""
    @State private var jobProgress: Double = 0
    @State private var jobMessage = ""
    @State private var statusPollTask: Task<Void, Never>?
    @State private var nozzleTemp = "210"
    @State private var bedTemp = "60"
    /// Live temps from printer host (when connected)
    @State private var liveNozzleActual: Double?
    @State private var liveNozzleTarget: Double?
    @State private var liveBedActual: Double?
    @State private var liveBedTarget: Double?
    @State private var liveTempText = ""
    /// Bonjour / mDNS discovery
    @State private var discoveredPrinters: [DiscoveredPrinter] = []
    @State private var isDiscovering = false
    @State private var discoveryBrowsers: [NWBrowser] = []
    @State private var discoveryStatus = ""

    private struct PrusaConnectPrintRequest {
        let source: URL
        let endpoint: URL
        let folder: String
        let fileVersion: PrinterHostHTTP.FileVersion

        var destination: String {
            folder.isEmpty ? source.lastPathComponent : "\(folder)/\(source.lastPathComponent)"
        }
    }

    private struct RepetierPrintRequest {
        let source: URL
        let endpoint: URL
        let queue: RepetierQueue
    }

    private struct ObicoPrintRequest {
        let source: URL
        let endpoint: URL
        let printer: ObicoPrinter
        let folder: String

        var destination: String {
            folder.isEmpty ? source.lastPathComponent : "\(folder)/\(source.lastPathComponent)"
        }
    }

    private struct AstroBoxPrintRequest {
        let source: URL
        let endpoint: URL
        let folder: String

        var destination: String {
            folder.isEmpty ? source.lastPathComponent : "\(folder)/\(source.lastPathComponent)"
        }
    }

    struct DiscoveredPrinter: Identifiable, Hashable {
        let id: String
        let name: String
        let host: String
        let port: Int
        let serviceType: String
        var urlString: String {
            let h = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            return "http://\(h):\(port)"
        }
    }

    private var devicePlaceholder: AnyView {
        AnyView(ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: "printer.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(OrcaTheme.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Device")
                            .font(.headline)
                            .foregroundStyle(OrcaTheme.text)
                        Text(printerStatus)
                            .font(.subheadline)
                            .foregroundStyle(OrcaTheme.muted)
                    }
                    Spacer()
                    Button {
                        showCalibration = true
                    } label: {
                        Image(systemName: "ruler")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(OrcaTheme.accent)
                            .frame(width: 40, height: 40)
                            .background(OrcaTheme.elevated)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                PrinterConnectionsPanel(account: cloudAccount, engine: engine, connections: connections, address: printerHost,
                                        kind: hostType.rawValue, apiKey: savedPrinterCredential,
                                        serialNumber: hostType == .flashforge ? flashforgeSerial : nil,
                                        queueSlug: hostType == .repetier ? repetierQueueSlug : nil,
                                        obicoPrinterID: hostType == .obico ? obicoPrinterID : nil,
                                        printerOSAccount: hostType == .printerOS ? printerOSAccount : nil,
                                        simplyPrintConnectionID: hostType == .simplyPrint ? simplyPrintConnectionID : nil,
                                        prusaLink: hostType == .prusalink ? PrusaLinkConnectionOptions(authentication: prusaLinkAuthentication, storage: prusaLinkStorage) : nil,
                                        onOpenPresets: { showProcess = true }) { printer in
                    selectPrinterConnection(printer)
                }
                .disabled(isConnecting || isJobBusy)

                // Live temps from host
                if !liveTempText.isEmpty || liveNozzleActual != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Live temps")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(OrcaTheme.muted)
                        HStack(spacing: 16) {
                            liveTempBadge(
                                title: "Nozzle",
                                actual: liveNozzleActual,
                                target: liveNozzleTarget
                            )
                            liveTempBadge(
                                title: "Bed",
                                actual: liveBedActual,
                                target: liveBedTarget
                            )
                        }
                        if !liveTempText.isEmpty {
                            Text(liveTempText)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(OrcaTheme.muted)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(OrcaTheme.panel.opacity(0.9))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                // Bonjour discovery
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Discover printers (mDNS)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(OrcaTheme.muted)
                        Spacer()
                        Button {
                            if isDiscovering { stopPrinterDiscovery() }
                            else { startPrinterDiscovery() }
                        } label: {
                            Text(isDiscovering ? "Stop" : "Scan")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(OrcaTheme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                    if !discoveryStatus.isEmpty {
                        Text(discoveryStatus)
                            .font(.system(size: 11))
                            .foregroundStyle(OrcaTheme.muted)
                    }
                    if discoveredPrinters.isEmpty && isDiscovering {
                        HStack(spacing: 8) {
                            ProgressView().scaleEffect(0.8)
                            Text("Browsing LAN…")
                                .font(.system(size: 12))
                                .foregroundStyle(OrcaTheme.muted)
                        }
                    }
                    ForEach(discoveredPrinters) { p in
                        Button {
                            guard !isConnecting, !isJobBusy else { return }
                            resetPrinterConnection()
                            octoApiKey = ""
                            prusaLinkUsername = ""
                            printerHost = p.urlString
                            if p.name.lowercased().hasPrefix("astrobox") {
                                hostType = .astrobox
                            } else if p.serviceType.contains("octoprint") {
                                hostType = .octoprint
                            } else if p.serviceType.contains("moonraker") || p.name.lowercased().contains("klipper") {
                                hostType = .moonraker
                            }
                            printerStatus = "Selected \(p.name)"
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(p.name)
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundStyle(OrcaTheme.text)
                                        .lineLimit(1)
                                    Text("\(p.serviceType) · \(p.urlString)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(OrcaTheme.muted)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(OrcaTheme.muted)
                            }
                            .padding(10)
                            .background(OrcaTheme.elevated)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                Picker("Host type", selection: Binding(get: { hostType }, set: { type in
                    guard type != hostType else { return }
                    resetPrinterConnection()
                    octoApiKey = ""
                    prusaLinkAuthMode = .apiKey
                    prusaLinkUsername = ""
                    flashforgeSerial = ""
                    if type == .obico { printerHost = ObicoClient.defaultAddress }
                    else if type == .prusaConnect { printerHost = PrusaConnectClient.defaultAddress }
                    else if hostType == .obico || hostType == .prusaConnect { printerHost = "" }
                    hostType = type
                    if type == .printerOS { printerHost = PrinterOSClient.defaultAddress }
                    if type == .simplyPrint { printerHost = SimplyPrintClient.serviceAddress }
                })) {
                    ForEach(PrinterHostType.allCases) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.menu)
                .disabled(isConnecting || isJobBusy)

                VStack(alignment: .leading, spacing: 8) {
                    Text(hostType.addressLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(OrcaTheme.muted)
                    TextField(
                        hostType.addressPlaceholder,
                        text: Binding(get: { printerHost }, set: { value in
                            resetPrinterConnection()
                            octoApiKey = ""
                            prusaLinkUsername = ""
                            printerHost = value
                        })
                    )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .disabled(isConnecting || isJobBusy)
                        .font(.system(size: 15, design: .monospaced))
                        .foregroundStyle(OrcaTheme.text)
                        .padding(12)
                        .background(OrcaTheme.elevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    if hostType == .prusalink { prusaLinkAuthFields }
                    if hostType.hasCredential, hostType != .printerOS, hostType != .simplyPrint, hostType != .ultimaker,
                       PrinterConnection.validatedAddress(printerHost, kind: hostType.rawValue) != nil {
                        SecureField(
                            hostType == .prusalink && prusaLinkAuthMode == .digest ? "PrusaLink password" : hostType.credentialLabel,
                            text: Binding(get: { octoApiKey }, set: { resetPrinterConnection(); octoApiKey = $0 })
                        )
                            .disabled(isConnecting || isJobBusy)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundStyle(OrcaTheme.text)
                            .padding(12)
                            .background(OrcaTheme.elevated)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }

                if hostType == .ultimaker { ultimakerPairingControls }
                if hostType == .flashforge { flashforgeConnectionOptions }
                if hostType == .elegooLink { elegooStartOptions }
                if hostType == .elegooLinkCC2 {
                    Text("Upload G-code to Centauri Carbon 2, then start it from the printer.")
                        .font(.caption).foregroundStyle(OrcaTheme.muted)
                }
                if hostType == .repetier { repetierQueueOptions }
                if hostType == .obico { obicoConnectionOptions }
                if hostType == .printerOS { printerOSOptions }
                if hostType == .simplyPrint { simplyPrintOptions }
                if hostType == .prusalink { prusaLinkStoragePicker }
                if hostType == .prusaConnect {
                    Text("Use this printer’s API key from Prusa Connect. Open the printer web interface to see its queue, live status and cancellation controls.")
                        .font(.caption).foregroundStyle(OrcaTheme.muted)
                }
                if [.astrobox, .flashair, .obico, .crealityPrint, .prusaConnect].contains(hostType) { storageHostOptions }
                if hostType == .mks {
                    Text("MKS uploads over HTTP and uses TCP port 8080 to connect and start prints.")
                        .font(.caption).foregroundStyle(OrcaTheme.muted)
                }
                if hostType == .flashforgeTCP {
                    Text("Use this for Flashforge firmware with the desktop TCP protocol enabled. Upload and Start print are separate actions. For AD5X material mapping, live temperatures and Cancel, use Flashforge with its LAN access code. TCP can also use your saved Tailscale or WireGuard route.")
                        .font(.caption).foregroundStyle(OrcaTheme.muted)
                }

                HStack(spacing: 10) {
                    Button {
                        Task { await connectPrinterHost() }
                    } label: {
                        HStack {
                            if isConnecting { ProgressView().tint(.white) }
                            Text(isConnecting ? "Connecting…" : "Connect")
                                .fontWeight(.bold)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(OrcaTheme.accent)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .disabled(isConnecting || isJobBusy)
                    .buttonStyle(.plain)

                    Button {
                        Task { await uploadGCodeToHost() }
                    } label: {
                        Text("Upload G-code")
                            .fontWeight(.bold)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(canUploadGCode ? OrcaTheme.elevated : OrcaTheme.elevated.opacity(0.5))
                            .foregroundStyle(canUploadGCode ? OrcaTheme.accent : OrcaTheme.muted)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .disabled(!canUploadGCode || isConnecting || isJobBusy)
                    .buttonStyle(.plain)
                }

                if supportsSlicedPlateUpload && !engine.slicedPlates.isEmpty {
                    slicedPlateUploadButton
                }

                // Start / status / cancel
                VStack(alignment: .leading, spacing: 10) {
                    Text("Job")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(OrcaTheme.muted)
                    if !jobState.isEmpty {
                        HStack {
                            Text(jobState)
                                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                                .foregroundStyle(OrcaTheme.text)
                            Spacer()
                            Text(String(format: "%.0f%%", jobProgress * 100))
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(OrcaTheme.accent)
                        }
                        ProgressView(value: min(max(jobProgress, 0), 1))
                            .tint(OrcaTheme.accent)
                        if !jobMessage.isEmpty {
                            Text(jobMessage)
                                .font(.system(size: 11))
                                .foregroundStyle(OrcaTheme.muted)
                        }
                    } else if let name = lastUploadedFilename {
                        Text("Ready: \(name)")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(OrcaTheme.muted)
                    }
                    HStack(spacing: 10) {
                        Button {
                            Task { await startHostPrint() }
                        } label: {
                            HStack {
                                if isJobBusy { ProgressView().tint(.white) }
                                Text(hostStartLabel)
                                    .fontWeight(.bold)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(canStartPrint ? OrcaTheme.accent : OrcaTheme.elevated.opacity(0.5))
                            .foregroundStyle(canStartPrint ? .white : OrcaTheme.muted)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .disabled(!canStartPrint || isJobBusy || isConnecting)
                        .buttonStyle(.plain)
                        .confirmationDialog(hostStartConfirmationTitle, isPresented: $confirmHostStart, titleVisibility: .visible) {
                            Button(hostStartLabel) {
                                Task { await startConfirmedHostPrint() }
                            }
                        } message: {
                            if let plan = ultimakerPrintPlan {
                                Text("Send and print \(plan.source.lastPathComponent) on \(plan.endpoint.absoluteString)? The UltiMaker can start printing as soon as it receives the file.")
                            } else if let request = prusaConnectPrintRequest {
                                Text("Upload and print \(request.destination) on Prusa Connect? Confirm that the printer is ready and its print sheet is in place, empty and clean.")
                            } else if let request = repetierPrintRequest {
                                Text("Send \(request.source.lastPathComponent) to \(request.queue.displayLabel) on \(request.endpoint.absoluteString)?")
                            } else if let request = obicoPrintRequest {
                                Text("Send and print \(request.destination) on \(request.printer.displayLabel) at \(request.endpoint.absoluteString)?")
                            } else if let request = astroBoxPrintRequest {
                                Text("Send and print \(request.destination) on \(request.endpoint.absoluteString)?")
                            } else if let job = duetUploadedJob {
                                Text("Print \(job.filename) on \(job.endpoint.absoluteString)?")
                            } else if let job = serialHostUploadedJob {
                                Text("Print \(job.filename) on \(job.endpoint.absoluteString)?")
                            } else if let job = elegooUploadedJob {
                                Text("Print \(job.filename) on \(job.endpoint.absoluteString)?")
                            } else if let job = printerOSUploadedJob {
                                Text("Open \(job.filename) in 3DPrinterOS to choose a printer and start in the browser?")
                            } else if let job = simplyPrintUploadedJob {
                                Text("Import \(job.filename) into SimplyPrint to choose a printer or queue in the browser?")
                            }
                        }
                        .sheet(item: $crealityPrintStartPlan) { plan in
                            CrealityPrintStartSheet(plan: plan) { selection, calibrate in
                                Task { await startCrealityPrint(plan, selection: selection, calibrate: calibrate) }
                            }
                        }

                        if hostType == .prusaConnect {
                            Button("Upload and queue") { Task { await sendPrusaConnectGCode(.queue) } }
                                .buttonStyle(.bordered)
                                .disabled(!canUploadGCode || isJobBusy || isConnecting)
                        } else {
                            Button {
                                Task { await cancelHostPrint() }
                            } label: {
                                Text("Cancel")
                                    .fontWeight(.bold)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(OrcaTheme.danger.opacity(0.2))
                                    .foregroundStyle(OrcaTheme.danger)
                                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .disabled(isJobBusy || isConnecting || !canCancelHostPrint)
                            .buttonStyle(.plain)
                        }

                        Button {
                            Task { await refreshHostJobStatus() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 16, weight: .semibold))
                                .frame(width: 44, height: 44)
                                .background(OrcaTheme.elevated)
                                .foregroundStyle(OrcaTheme.accent)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .disabled(isConnecting || isJobBusy)
                        .buttonStyle(.plain)
                        .accessibilityLabel(hostType == .prusaConnect ? Text("Check connection") : Text("Refresh job status"))
                    }
                    if hostType == .duet {
                        Button("Start simulation") { Task { await startDuetJob(.simulate) } }
                            .disabled(!canStartPrint || isJobBusy || isConnecting)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Print host job history")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(OrcaTheme.muted)
                        Spacer()
                        if !engine.hostJobHistory.isEmpty {
                            Button("Clear") {
                                engine.clearHostJobHistory()
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(OrcaTheme.danger)
                            .buttonStyle(.plain)
                        }
                    }
                    if engine.hostJobHistory.isEmpty {
                        Text("Uploads and sends appear here (host · file · date).")
                            .font(.system(size: 11))
                            .foregroundStyle(OrcaTheme.muted)
                    } else {
                        ForEach(engine.hostJobHistory.prefix(12), id: \.self) { line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(OrcaTheme.muted)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(OrcaTheme.elevated)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(OrcaTheme.panel.opacity(0.9))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 8) {
                    Text("Print temps")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(OrcaTheme.muted)
                    HStack(spacing: 10) {
                        tempField("Nozzle °C", text: $nozzleTemp) {
                            engine.setOption("nozzle_temperature", value: nozzleTemp)
                            engine.setOption("nozzle_temperature_initial_layer", value: nozzleTemp)
                            status = engine.lastMessage
                        }
                        tempField("Bed °C", text: $bedTemp) {
                            engine.setOption("bed_temperature", value: bedTemp)
                            engine.setOption("bed_temperature_initial_layer", value: bedTemp)
                            status = engine.lastMessage
                        }
                    }
                }


            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(OrcaTheme.bg.opacity(0.96)))
    }

    private var canStartPrint: Bool {
        if hostType == .ultimaker {
            return ultimakerApproved && ultimakerIdle && engine.gcodeURL != nil
        }
        if hostType == .flashair || hostType == .elegooLinkCC2 { return false }
        if hostType == .simplyPrint {
            guard let job = simplyPrintUploadedJob else { return false }
            return SimplyPrintClient.validatedEndpoint(printerHost) != nil && !octoApiKey.isEmpty
                && job.source == engine.gcodeURL && job.connectionID == simplyPrintConnectionID
        }
        if hostType == .printerOS {
            let endpoint = PrinterOSClient.validatedEndpoint(printerHost)
            return !octoApiKey.isEmpty && printerOSUploadedJob?.canOpenQuickPrint == true
                && printerOSUploadedJob?.matches(endpoint: endpoint, source: engine.gcodeURL) == true
        }
        if hostType == .elegooLink {
            let endpoint = PrinterConnection.validatedAddress(printerHost, kind: hostType.rawValue)
            return ElegooLinkClient.webSocketURL(for: endpoint) != nil
                && elegooUploadedJob?.matches(endpoint: endpoint, source: engine.gcodeURL, mode: .sdcp) == true
        }
        if hostType == .crealityPrint {
            let endpoint = PrinterConnection.validatedAddress(printerHost, kind: CrealityPrintClient.kind)
            return CrealityPrintClient.webSocketURL(for: endpoint) != nil
                && crealityPrintUploadedJob?.matches(endpoint: endpoint, source: engine.gcodeURL) == true
        }
        if let kind = hostType.serialKind {
            let endpoint = PrinterConnection.validatedAddress(printerHost, kind: kind.rawValue)
            return serialHostUploadedJob?.matches(kind: kind, endpoint: endpoint, source: engine.gcodeURL) == true
        }
        if [.repetier, .astrobox, .obico, .prusaConnect].contains(hostType) { return canUploadGCode }
        if hostType == .duet {
            return duetUploadedJob != nil && engine.gcodeURL == duetUploadedJob?.source
                && PrinterConnection.validatedAddress(printerHost, kind: DuetClient.kind) == duetUploadedJob?.endpoint
        }
        if hostType == .flashforgeTCP {
            return flashforgeTCPUploadedJob != nil && engine.gcodeURL == flashforgeTCPUploadedJob?.source
                && PrinterConnection.validatedTCPURL(printerHost) == flashforgeTCPUploadedJob?.endpoint
        }
        if hostType == .flashforge {
            return flashforgeUploadedJob != nil && engine.gcodeURL == flashforgeUploadedJob?.source
        }
        return engine.gcodeURL != nil
    }

    private var canUploadGCode: Bool {
        guard engine.gcodeURL != nil, hostType != .ultimaker else { return false }
        if hostType == .repetier { return selectedRepetierQueue != nil }
        if hostType == .prusaConnect {
            return PrusaConnectClient.validatedEndpoint(printerHost) != nil &&
                (try? PrusaConnectClient.validatedAPIKey(octoApiKey)) != nil &&
                (try? PrinterHostHTTP.uploadFolder(uploadFolder)) != nil
        }
        if hostType == .obico { return selectedObicoPrinter != nil }
        if hostType == .simplyPrint {
            return simplyPrintConnectionID != nil && !octoApiKey.isEmpty
                && SimplyPrintClient.validatedEndpoint(printerHost) != nil
        }
        if hostType == .printerOS {
            guard !octoApiKey.isEmpty, printerOSCatalogModel == printerOSModel,
                  let catalog = printerOSCatalog,
                  catalog.printerTypes.contains(where: { $0.id == printerOSTypeID }) else { return false }
            if case .project(let id) = printerOSDestination {
                return catalog.projects.contains(where: { $0.id == id })
            }
            if case .newProject(let name) = printerOSDestination {
                return PrinterOSDestination.validProjectName(name) != nil
            }
            return true
        }
        if [.astrobox, .flashair, .crealityPrint, .elegooLink, .elegooLinkCC2].contains(hostType) || hostType.serialKind != nil {
            return PrinterConnection.validatedAddress(printerHost, kind: hostType.rawValue) != nil
        }
        return true
    }

    private var canCancelHostPrint: Bool {
        [PrinterHostType.moonraker, .octoprint, .prusalink, .flashforge].contains(hostType)
    }

    private func tempField(_ title: String, text: Binding<String>, apply: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(OrcaTheme.muted)
            HStack {
                TextField(title, text: text)
                    .keyboardType(.numberPad)
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .foregroundStyle(OrcaTheme.text)
                Button("Set", action: apply)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(OrcaTheme.accent)
            }
            .padding(10)
            .background(OrcaTheme.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .frame(maxWidth: .infinity)
    }

    private func resetPrinterConnection() {
        statusPollTask?.cancel()
        statusPollTask = nil
        printerStatus = "Not connected"
        prusaLinkStorage = nil
        prusaLinkStorageChoices = []
        prusaConnectPrintRequest = nil
        lastUploadedFilename = nil
        flashforgeUploadedJob = nil
        flashforgeTCPUploadedJob = nil
        duetUploadedJob = nil
        serialHostUploadedJob = nil
        serialHostConfirmedJobID = nil
        crealityPrintUploadedJob = nil
        crealityPrintStartPlan = nil
        ultimakerCredentials = nil
        ultimakerApproved = false
        ultimakerIdle = false
        ultimakerPrintPlan = nil
        elegooUploadedJob = nil
        elegooConfirmation = nil
        elegooOptions = ElegooLinkStartOptions()
        repetierQueues = []
        repetierQueueSlug = ""
        repetierPrintRequest = nil
        obicoPrinters = []
        obicoPrinterID = ""
        obicoLogin = nil
        obicoPrintRequest = nil
        printerOSAccount = nil
        printerOSLogin = nil
        printerOSCatalog = nil
        printerOSCatalogModel = nil
        printerOSTypeID = nil
        printerOSDestinationChoice = .singleFile
        printerOSProjectName = ""
        printerOSUploadedJob = nil
        printerOSConfirmedJobID = nil
        simplyPrintConnectionID = nil
        simplyPrintAuthorization?.cancel()
        simplyPrintAuthorization = nil
        simplyPrintUploadedJob = nil
        simplyPrintConfirmedJobID = nil
        uploadFolder = ""
        astroBoxPrintRequest = nil
        confirmHostStart = false
        flashforgeStatus = nil
        jobState = ""
        jobMessage = ""
        jobProgress = 0
        liveNozzleActual = nil
        liveNozzleTarget = nil
        liveBedActual = nil
        liveBedTarget = nil
        liveTempText = ""
    }

    private func selectPrinterConnection(_ printer: PrinterConnection) {
        guard !isConnecting, !isJobBusy,
              let type = PrinterHostType(rawValue: printer.kind) else { return }
        do {
            let options = type == .prusalink ? try connections.prusaLinkOptions(for: printer) : nil
            let authentication = try options?.authentication ?? .apiKey(connections.apiKey(for: printer))
            let ultimaker = type == .ultimaker ? try UltiMakerClient.decodeCredentials(connections.apiKey(for: printer)) : nil
            resetPrinterConnection()
            hostType = type
            printerHost = printer.connectionAddress
            prusaLinkAuthMode = options?.authentication.mode ?? .apiKey
            prusaLinkUsername = ""
            prusaLinkStorage = options?.storage
            switch authentication {
            case .apiKey(let key):
                if let ultimaker {
                    ultimakerCredentials = ultimaker
                    octoApiKey = ""
                } else {
                    octoApiKey = key
                }
            case .digest(let credentials):
                prusaLinkUsername = credentials.username
                octoApiKey = credentials.password
            }
            flashforgeSerial = printer.serialNumber ?? ""
            repetierQueueSlug = printer.queueSlug ?? ""
            obicoPrinterID = printer.obicoPrinterID ?? ""
            printerOSAccount = printer.printerOSAccount
            simplyPrintConnectionID = printer.simplyPrintConnectionID
            printerStatus = "Selected \(printer.name)"
        } catch { connections.message = error.localizedDescription }
    }

    private func printerBaseURL() -> URL? {
        PrinterConnection.validatedURL(printerHost)
    }

    private func moonrakerBaseURL() -> URL? { printerBaseURL() }

    private func connectPrinterHost() async {
        guard !isConnecting, !isJobBusy else { return }
        switch hostType {
        case .moonraker: await connectMoonraker()
        case .duet: await refreshDuetStatus()
        case .repetier: await refreshRepetierQueues()
        case .obico: await refreshObicoPrinters()
        case .printerOS: await refreshPrinterOSCatalog()
        case .simplyPrint: await connectSimplyPrint()
        case .astrobox, .flashair: await connectStorageHost()
        case .crealityPrint: await connectCrealityPrint()
        case .ultimaker: await verifyUltiMaker()
        case .elegooLink, .elegooLinkCC2: await connectElegooLink()
        case .mks, .esp3d: await connectSerialHost()
        case .flashforge: await connectFlashforge()
        case .flashforgeTCP: await connectFlashforgeTCP()
        case .octoprint: await connectOctoPrint()
        case .prusalink: await connectPrusaLink()
        case .prusaConnect: await connectPrusaConnect()
        }
    }

    private var supportsSlicedPlateUpload: Bool {
        [.moonraker, .octoprint, .flashforge, .flashforgeTCP, .prusalink, .prusaConnect,
         .duet, .repetier, .obico, .astrobox].contains(hostType)
    }

    private var slicedPlateUploadRoute: SlicedPlateUploadRoute? {
        switch hostType {
        case .moonraker, .octoprint:
            guard let endpoint = printerBaseURL() else { return nil }
            return .http(hostType, endpoint, octoApiKey.trimmingCharacters(in: .whitespacesAndNewlines))
        case .flashforge:
            guard let client = try? flashforgeClient() else { return nil }
            return .flashforge(client.baseURL, client.serial, client.code,
                               leveling: flashforgeLeveling, useStation: flashforgeUseStation, toolSlots: flashforgeToolSlots)
        case .flashforgeTCP:
            guard let endpoint = PrinterConnection.validatedTCPURL(printerHost) else { return nil }
            return .flashforgeTCP(endpoint)
        case .prusalink:
            let authentication = prusaLinkAuthentication
            guard let endpoint = printerBaseURL(), let storage = prusaLinkStorage,
                  PrusaLinkClient.storagePath(storage) == storage,
                  prusaLinkStorageChoices.isEmpty || prusaLinkStorageChoices.contains(where: { $0.path == storage }),
                  (try? authentication.keychainValue()) != nil else { return nil }
            if case .apiKey(let key) = authentication,
               !key.trimmingCharacters(in: .whitespacesAndNewlines).utf8.allSatisfy({ (33...126).contains($0) }) {
                return nil
            }
            return .storage(.init(endpoint: endpoint, target: .prusaLink(authentication, storage: storage)))
        case .prusaConnect:
            guard let endpoint = PrusaConnectClient.validatedEndpoint(printerHost),
                  let key = try? PrusaConnectClient.validatedAPIKey(octoApiKey),
                  let folder = try? PrinterHostHTTP.uploadFolder(uploadFolder) else { return nil }
            return .storage(.init(endpoint: endpoint, target: .prusaConnect(key: key, folder: folder,
                                                                            language: OrcaEngine.appLanguage)))
        case .duet:
            guard let endpoint = PrinterConnection.validatedAddress(printerHost, kind: DuetClient.kind) else { return nil }
            return .storage(.init(endpoint: endpoint, target: .duet(password: octoApiKey)))
        case .repetier:
            guard let queue = selectedRepetierQueue,
                  let client = try? RepetierClient(address: printerHost, apiKey: octoApiKey) else { return nil }
            return .storage(.init(endpoint: client.endpoint,
                                  target: .repetier(key: octoApiKey, queue: queue.slug, name: queue.displayLabel)))
        case .obico:
            guard let printer = selectedObicoPrinter, let endpoint = ObicoClient.validatedEndpoint(printerHost),
                  let token = try? ObicoClient.validatedToken(octoApiKey),
                  let folder = try? PrinterHostHTTP.uploadFolder(uploadFolder) else { return nil }
            return .storage(.init(endpoint: endpoint, target: .obico(token: token, printerID: printer.id,
                                                                      name: printer.name, folder: folder)))
        case .astrobox:
            guard let client = try? AstroBoxClient(address: printerHost, apiKey: octoApiKey),
                  let folder = try? PrinterHostHTTP.uploadFolder(uploadFolder) else { return nil }
            return .storage(.init(endpoint: client.endpoint, target: .astrobox(key: octoApiKey, folder: folder)))
        default:
            return nil
        }
    }

    @ViewBuilder
    private var slicedPlateUploadButton: some View {
        Button {
            guard let route = slicedPlateUploadRoute, !engine.slicedPlates.isEmpty else { return }
            do {
                let items = try engine.slicedPlates.map { plate in
                    try SlicedPlateUploadBatch.Item(id: plate.id, source: plate.url,
                                                    printerModel: plate.printerModel, gcodeFlavor: plate.gcodeFlavor)
                }
                slicedPlateUploadReview = SlicedPlateUploadReview(route: route, items: items)
            } catch {
                operationError = String(localized: "A sliced plate file is unavailable. Slice all plates again before sending.")
            }
        } label: {
            Label("Send sliced plates…", systemImage: "paperplane")
        }
        .disabled(slicedPlateUploadRoute == nil || isConnecting || isJobBusy || isSlicing)
        .accessibilityIdentifier("send-sliced-plates")
        if hostType == .prusalink && prusaLinkStorage == nil {
            Text("Connect and choose PrusaLink storage in Device to send sliced plates.")
                .font(.footnote)
        }
    }

    private func isSlicedPlateUploadCurrent(_ review: SlicedPlateUploadReview) -> Bool {
        !isConnecting && !isSlicing && slicedPlateUploadRoute == review.route &&
            engine.slicedPlates.map(\.url) == review.items.map(\.source)
    }

    private func uploadSlicedPlate(_ item: SlicedPlateUploadBatch.Item, to route: SlicedPlateUploadRoute,
                                  validate: SlicedPlateUploadBatch.Validation) async throws -> SlicedPlateUploadBatch.Receipt {
        let receipt: SlicedPlateUploadBatch.Receipt
        switch route {
        case let .http(host, endpoint, key):
            let api: PrinterFileTransfer.API = host == .moonraker ? .moonraker : .octoPrint
            receipt = try await PrinterFileTransfer(api: api, endpoint: endpoint, apiKey: key)
                .uploadOnly(source: item.source, beforeUpload: validate)
        case let .flashforge(endpoint, serial, code, leveling, useStation, toolSlots):
            guard FlashforgeClient.profileMatches(printerModel: item.printerModel) else {
                throw SlicedPlateUploadError.flashforgeProfile
            }
            let client = try FlashforgeClient(address: endpoint.absoluteString, serial: serial, code: code)
            let current = try await client.detail()
            guard FlashforgeClient.profileMatches(printerModel: item.printerModel, modelID: current.modelID) else {
                throw SlicedPlateUploadError.flashforgeProfile
            }
            if useStation && !current.hasMaterialStation { throw FlashforgeError.materialMapping }
            let upload = try await Task.detached(priority: .userInitiated) {
                try client.prepareUpload(source: item.source, leveling: leveling, useStation: useStation,
                                         slots: current.slots, toolSlots: toolSlots)
            }.value
            defer { try? FileManager.default.removeItem(at: upload.body) }
            try validate()
            invalidateFlashforgeUpload()
            receipt = .init(filename: try await client.upload(upload).filename)
        case .flashforgeTCP(let endpoint):
            guard FlashforgeClient.profileMatches(printerModel: item.printerModel) else {
                throw SlicedPlateUploadError.flashforgeProfile
            }
            let client = try FlashforgeTCPClient(address: endpoint.absoluteString)
            let klipper = item.gcodeFlavor.lowercased() == "klipper"
            invalidateFlashforgeUpload()
            let job = try await client.upload(source: item.source, klipper: klipper, beforeUpload: validate)
            receipt = .init(filename: job.filename)
        case .storage(let storage):
            if case .duet = storage.target {
                duetUploadedJob = nil
                lastUploadedFilename = nil
            }
            receipt = try await storage.upload(source: item.source, beforeUpload: validate)
        }
        engine.recordHostJob(host: route.endpoint.absoluteString, file: receipt.filename, hostType: route.kind)
        return receipt
    }

    private func uploadGCodeToHost() async {
        guard !isConnecting, !isJobBusy else { return }
        switch hostType {
        case .moonraker, .octoprint: await transferFileHostGCode(start: false)
        case .prusalink: await transferPrusaLinkGCode(start: false)
        case .prusaConnect: await sendPrusaConnectGCode(.store)
        case .duet: await uploadGCodeToDuet()
        case .repetier: await sendRepetierGCode(.store)
        case .obico: await sendObicoGCode()
        case .printerOS: await uploadGCodeToPrinterOS()
        case .simplyPrint: await uploadGCodeToSimplyPrint()
        case .astrobox, .flashair: await transferStorageHostGCode()
        case .crealityPrint: await uploadGCodeToCrealityPrint()
        case .ultimaker: return
        case .elegooLink, .elegooLinkCC2: await uploadGCodeToElegoo()
        case .mks, .esp3d: await uploadGCodeToSerialHost()
        case .flashforge: await uploadGCodeToFlashforge()
        case .flashforgeTCP: await uploadGCodeToFlashforgeTCP()
        }
    }

    private func startHostPrint() async {
        guard !isConnecting, !isJobBusy else { return }
        switch hostType {
        case .moonraker, .octoprint: await transferFileHostGCode(start: true)
        case .prusalink: await transferPrusaLinkGCode(start: true)
        case .prusaConnect:
            guard canUploadGCode, let source = engine.gcodeURL,
                  let endpoint = PrusaConnectClient.validatedEndpoint(printerHost) else { return }
            do {
                prusaConnectPrintRequest = PrusaConnectPrintRequest(source: source, endpoint: endpoint,
                    folder: try PrinterHostHTTP.uploadFolder(uploadFolder), fileVersion: try PrinterHostHTTP.FileVersion(source))
                confirmHostStart = true
            } catch { printerStatus = error.localizedDescription }
        case .duet: confirmHostStart = canStartPrint
        case .repetier:
            guard let source = engine.gcodeURL, let queue = selectedRepetierQueue,
                  let endpoint = PrinterConnection.validatedAddress(printerHost, kind: RepetierClient.kind) else { return }
            repetierPrintRequest = RepetierPrintRequest(source: source, endpoint: endpoint, queue: queue)
            confirmHostStart = true
        case .obico:
            guard let source = engine.gcodeURL, let printer = selectedObicoPrinter,
                  let endpoint = ObicoClient.validatedEndpoint(printerHost) else { return }
            do {
                let folder = try PrinterHostHTTP.uploadFolder(uploadFolder)
                obicoPrintRequest = ObicoPrintRequest(source: source, endpoint: endpoint, printer: printer, folder: folder)
                confirmHostStart = true
            } catch { printerStatus = error.localizedDescription }
        case .astrobox:
            guard let source = engine.gcodeURL,
                  let endpoint = PrinterConnection.validatedAddress(printerHost, kind: AstroBoxClient.kind) else { return }
            do {
                let folder = try PrinterHostHTTP.uploadFolder(uploadFolder)
                astroBoxPrintRequest = AstroBoxPrintRequest(source: source, endpoint: endpoint, folder: folder)
                confirmHostStart = true
            } catch { printerStatus = error.localizedDescription }
        case .flashair: return
        case .crealityPrint: await prepareCrealityPrintStart()
        case .ultimaker: prepareUltiMakerStart()
        case .simplyPrint:
            guard canStartPrint, let job = simplyPrintUploadedJob else { return }
            simplyPrintConfirmedJobID = job.id
            confirmHostStart = true
        case .printerOS:
            guard canStartPrint, let job = printerOSUploadedJob else { return }
            printerOSConfirmedJobID = job.id
            confirmHostStart = true
        case .elegooLinkCC2: return
        case .elegooLink:
            guard canStartPrint, let job = elegooUploadedJob else { return }
            elegooConfirmation = (job.id, elegooOptions)
            confirmHostStart = true
        case .mks, .esp3d:
            guard canStartPrint, let job = serialHostUploadedJob else { return }
            serialHostConfirmedJobID = job.id
            confirmHostStart = true
        case .flashforge: await startFlashforgePrint()
        case .flashforgeTCP: await startFlashforgeTCPPrint()
        }
    }

    private func cancelHostPrint() async {
        guard !isConnecting, !isJobBusy else { return }
        switch hostType {
        case .moonraker: await cancelMoonrakerPrint()
        case .flashforge: await cancelFlashforgePrint()
        case .flashforgeTCP, .duet, .repetier, .obico, .prusaConnect, .astrobox, .flashair, .mks, .esp3d, .crealityPrint, .ultimaker, .elegooLink, .elegooLinkCC2, .printerOS, .simplyPrint: return
        case .octoprint: await cancelOctoPrint()
        case .prusalink: await cancelPrusaLinkPrint()
        }
    }

    private func refreshHostJobStatus() async {
        guard !isConnecting, !isJobBusy else { return }
        switch hostType {
        case .moonraker: await refreshMoonrakerJobStatus()
        case .duet: await refreshDuetStatus()
        case .repetier: await refreshRepetierQueues()
        case .obico: await refreshObicoPrinters()
        case .printerOS: await refreshPrinterOSCatalog()
        case .simplyPrint: await connectSimplyPrint()
        case .astrobox, .flashair: await connectStorageHost()
        case .crealityPrint: await connectCrealityPrint()
        case .ultimaker: await verifyUltiMaker()
        case .elegooLink, .elegooLinkCC2: await connectElegooLink()
        case .mks, .esp3d: await connectSerialHost()
        case .flashforge: await refreshFlashforgeStatus()
        case .flashforgeTCP: await connectFlashforgeTCP()
        case .octoprint: await refreshOctoPrintJobStatus()
        case .prusalink: await refreshPrusaLinkStatus()
        case .prusaConnect: await connectPrusaConnect()
        }
    }

    private var flashforgeConnectionOptions: AnyView {
        AnyView(VStack(alignment: .leading, spacing: 10) {
            TextField("Flashforge serial number", text: Binding(get: { flashforgeSerial }, set: {
                resetPrinterConnection()
                flashforgeSerial = $0
            }))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
            Text("Use the printer’s local IP, serial number, and LAN access code from its network settings. Connect first to read status and AD5X material slots.")
                .font(.caption).foregroundStyle(OrcaTheme.muted)
            Text("Slicing profile: \(engine.selectedPrinter.isEmpty ? "Choose a Flashforge profile in Process" : engine.selectedPrinter)")
                .font(.caption)
            Toggle("Level before printing", isOn: $flashforgeLeveling)
            if let current = flashforgeStatus, current.hasMaterialStation {
                Toggle("Use AD5X material station (IFS)", isOn: $flashforgeUseStation)
                if flashforgeUseStation {
                    ForEach(0..<4, id: \.self) { tool in
                        Picker("Tool \(tool + 1)", selection: $flashforgeToolSlots[tool]) {
                            ForEach(current.slots) { slot in
                                Text("Slot \(slot.id): \(slot.material)\(slot.hasFilament ? "" : " (empty)")").tag(slot.id)
                            }
                        }
                    }
                    Text("Mappings apply to tools present in the generated G-code. Upload does not start a print; Start print is a separate action.")
                        .font(.caption).foregroundStyle(OrcaTheme.muted)
                }
            }
        }
        .disabled(isConnecting || isJobBusy)
        .onChange(of: flashforgeUseStation) { _ in invalidateFlashforgeUpload() }
        .onChange(of: flashforgeLeveling) { _ in invalidateFlashforgeUpload() }
        .onChange(of: flashforgeToolSlots) { _ in invalidateFlashforgeUpload() })
    }

    private func invalidateFlashforgeUpload() {
        flashforgeUploadedJob = nil
        flashforgeTCPUploadedJob = nil
        lastUploadedFilename = nil
    }

    private func flashforgeClient() throws -> FlashforgeClient {
        try FlashforgeClient(address: printerHost, serial: flashforgeSerial, code: octoApiKey)
    }

    private func applyFlashforgeStatus(_ current: FlashforgeStatus) {
        flashforgeStatus = current
        jobState = current.state
        jobProgress = current.progress
        jobMessage = current.filename
        liveNozzleActual = current.nozzle
        liveNozzleTarget = current.nozzleTarget
        liveBedActual = current.bed
        liveBedTarget = current.bedTarget
        updateLiveTempText()
        printerStatus = "\(current.name) · \(current.state)"
    }

    private func connectFlashforge() async {
        isConnecting = true
        defer { isConnecting = false }
        do {
            let current = try await flashforgeClient().detail()
            guard !Task.isCancelled else { return }
            applyFlashforgeStatus(current)
            flashforgeUseStation = current.hasMaterialStation
            startLiveTempPolling()
        } catch { printerStatus = error.localizedDescription }
    }

    private func refreshFlashforgeStatus() async {
        do {
            let current = try await flashforgeClient().detail()
            guard !Task.isCancelled else { return }
            applyFlashforgeStatus(current)
        } catch {
            guard !Task.isCancelled else { return }
            jobMessage = error.localizedDescription
        }
    }

    private func uploadGCodeToFlashforge() async {
        guard let source = engine.gcodeURL else { printerStatus = "Slice first to produce G-code"; return }
        let printerModel = engine.getOption("printer_model") ?? ""
        guard FlashforgeClient.profileMatches(printerModel: printerModel) else {
            printerStatus = String(localized: "Select the matching Flashforge printer preset before uploading")
            return
        }
        isConnecting = true
        invalidateFlashforgeUpload()
        defer { isConnecting = false }
        do {
            let client = try flashforgeClient()
            let current = try await client.detail()
            guard !Task.isCancelled else { return }
            applyFlashforgeStatus(current)
            if !FlashforgeClient.profileMatches(printerModel: printerModel, modelID: current.modelID) {
                printerStatus = "The connected printer does not match the selected Flashforge slicing profile"
                return
            }
            let useStation = flashforgeUseStation
            if useStation && !current.hasMaterialStation { throw FlashforgeError.materialMapping }
            let leveling = flashforgeLeveling
            let mapping = flashforgeToolSlots
            let upload = try await Task.detached(priority: .userInitiated) {
                try client.prepareUpload(source: source, leveling: leveling, useStation: useStation,
                                         slots: current.slots, toolSlots: mapping)
            }.value
            let job = try await client.upload(upload)
            flashforgeUploadedJob = job
            lastUploadedFilename = job.filename
            printerStatus = "Uploaded \(job.filename) · ready to start"
            engine.recordHostJob(host: printerHost, file: job.filename, hostType: "Flashforge")
        } catch { printerStatus = error.localizedDescription }
    }

    private func startFlashforgePrint() async {
        guard let job = flashforgeUploadedJob, engine.gcodeURL == job.source else {
            printerStatus = "Upload the current G-code before starting"
            return
        }
        isJobBusy = true
        defer { isJobBusy = false }
        do {
            try await flashforgeClient().start(job)
            printerStatus = "Print start requested"
            startLiveTempPolling()
        } catch { printerStatus = error.localizedDescription }
    }

    private func cancelFlashforgePrint() async {
        isJobBusy = true
        defer { isJobBusy = false }
        do {
            try await flashforgeClient().cancel()
            printerStatus = "Print cancel requested"
        } catch { printerStatus = error.localizedDescription }
    }

    private func connectFlashforgeTCP() async {
        guard !isConnecting, !isJobBusy else { return }
        isConnecting = true
        defer { isConnecting = false }
        do {
            let client = try FlashforgeTCPClient(address: printerHost)
            let klipper = (engine.getOption("gcode_flavor") ?? "").lowercased() == "klipper"
            let lines = try await client.connect(klipper: klipper)
            try Task.checkCancellation()
            printerStatus = String(localized: "Connected to Flashforge TCP")
            jobMessage = lines.joined(separator: "\n")
        } catch { printerStatus = error.localizedDescription }
    }

    private func uploadGCodeToFlashforgeTCP() async {
        guard let source = engine.gcodeURL else { printerStatus = String(localized: "Slice first to produce G-code"); return }
        guard FlashforgeClient.profileMatches(printerModel: engine.getOption("printer_model") ?? "") else {
            printerStatus = String(localized: "Select the matching Flashforge printer preset before uploading")
            return
        }
        isConnecting = true
        invalidateFlashforgeUpload()
        defer { isConnecting = false }
        do {
            let client = try FlashforgeTCPClient(address: printerHost)
            let klipper = (engine.getOption("gcode_flavor") ?? "").lowercased() == "klipper"
            let job = try await client.upload(source: source, klipper: klipper)
            try Task.checkCancellation()
            guard engine.gcodeURL == source, PrinterConnection.validatedTCPURL(printerHost) == job.endpoint else {
                throw FlashforgeTCPError.wrongPrinter
            }
            flashforgeTCPUploadedJob = job
            lastUploadedFilename = job.filename
            printerStatus = String(localized: "Uploaded \(job.filename) · ready to start")
            jobMessage = ""
            engine.recordHostJob(host: printerHost, file: job.filename, hostType: PrinterHostType.flashforgeTCP.rawValue)
        } catch { printerStatus = error.localizedDescription }
    }

    private func startFlashforgeTCPPrint() async {
        guard let job = flashforgeTCPUploadedJob, engine.gcodeURL == job.source else {
            printerStatus = FlashforgeTCPError.wrongPrinter.localizedDescription
            return
        }
        isJobBusy = true
        defer { isJobBusy = false }
        do {
            try await FlashforgeTCPClient(address: printerHost).start(job)
            try Task.checkCancellation()
            invalidateFlashforgeUpload()
            printerStatus = String(localized: "Print start requested")
        } catch { printerStatus = error.localizedDescription }
    }

    private func refreshDuetStatus() async {
        isConnecting = true
        defer { isConnecting = false }
        do {
            let client = try DuetClient(address: printerHost, password: octoApiKey)
            let current = try await client.status()
            try Task.checkCancellation()
            printerStatus = String(localized: "Connected to Duet")
            jobState = current.state
            jobProgress = current.progress
            jobMessage = current.filename ?? ""
        } catch { printerStatus = error.localizedDescription }
    }

    private func uploadGCodeToDuet() async {
        guard let source = engine.gcodeURL else { return }
        isJobBusy = true
        duetUploadedJob = nil
        lastUploadedFilename = nil
        defer { isJobBusy = false }
        do {
            let client = try DuetClient(address: printerHost, password: octoApiKey)
            let job = try await client.upload(source: source)
            try Task.checkCancellation()
            guard engine.gcodeURL == source else { throw DuetError.wrongJob }
            duetUploadedJob = job
            lastUploadedFilename = job.filename
            printerStatus = String(localized: "Uploaded \(job.filename) to Duet")
            engine.recordHostJob(host: job.endpoint.absoluteString, file: job.filename, hostType: DuetClient.kind)
        } catch { printerStatus = error.localizedDescription }
    }

    private func startDuetJob(_ action: DuetClient.Launch) async {
        guard hostType == .duet, !isConnecting, !isJobBusy, canStartPrint, let job = duetUploadedJob else { return }
        isJobBusy = true
        defer { isJobBusy = false }
        if action == .print {
            duetUploadedJob = nil
            lastUploadedFilename = nil
        }
        do {
            let client = try DuetClient(address: printerHost, password: octoApiKey)
            try await client.start(job, action: action)
            try Task.checkCancellation()
            printerStatus = action == .print ? String(localized: "Print start requested") : String(localized: "Simulation requested")
        } catch { printerStatus = error.localizedDescription }
    }

    private var selectedRepetierQueue: RepetierQueue? {
        repetierQueues.first { $0.slug == repetierQueueSlug }
    }

    private var repetierQueueOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            if repetierQueues.isEmpty {
                Text("Connect to list Repetier Server printer queues.").font(.caption)
            } else {
                Picker("Printer queue", selection: Binding(get: { repetierQueueSlug }, set: { slug in
                    repetierQueueSlug = slug
                    lastUploadedFilename = nil
                    repetierPrintRequest = nil
                    confirmHostStart = false
                })) {
                    Text("Choose a printer queue").tag("")
                    ForEach(repetierQueues) { queue in Text(queue.displayLabel).tag(queue.slug) }
                }
                .pickerStyle(.menu)
                .disabled(isConnecting || isJobBusy)
                if let queue = selectedRepetierQueue {
                    if queue.active == false { Text("Queue inactive").font(.caption) }
                    else if let online = queue.online { Text(online ? "Printer online" : "Printer offline").font(.caption) }
                    if let job = queue.job, !job.isEmpty, job.lowercased() != "none" {
                        Text("Current job: \(job)").font(.caption)
                    }
                }
            }
        }
    }

    private func refreshRepetierQueues() async {
        isConnecting = true
        defer { isConnecting = false }
        do {
            let client = try RepetierClient(address: printerHost, apiKey: octoApiKey)
            let queues = try await client.queues()
            try Task.checkCancellation()
            repetierQueues = queues
            if !repetierQueueSlug.isEmpty && selectedRepetierQueue == nil {
                repetierQueueSlug = ""
                lastUploadedFilename = nil
                printerStatus = String(localized: "The saved Repetier Server printer queue is unavailable.")
            } else if queues.isEmpty {
                printerStatus = String(localized: "Repetier Server has no printer queues.")
            } else {
                if repetierQueueSlug.isEmpty && queues.count == 1 { repetierQueueSlug = queues[0].slug }
                printerStatus = String(localized: "Connected to Repetier Server")
            }
        } catch {
            repetierQueues = []
            printerStatus = error.localizedDescription
        }
    }

    private func startConfirmedHostPrint() async {
        if hostType == .ultimaker {
            await sendConfirmedUltiMakerPrint()
        } else if hostType == .duet {
            await startDuetJob(.print)
        } else if hostType == .prusaConnect, let request = prusaConnectPrintRequest {
            prusaConnectPrintRequest = nil
            await sendPrusaConnectGCode(.print, confirmed: request)
        } else if hostType == .repetier, let request = repetierPrintRequest {
            repetierPrintRequest = nil
            await sendRepetierGCode(.print, confirmed: request)
        } else if hostType == .obico, let request = obicoPrintRequest {
            obicoPrintRequest = nil
            await sendObicoGCode(confirmed: request)
        } else if hostType == .astrobox, let request = astroBoxPrintRequest {
            astroBoxPrintRequest = nil
            await transferStorageHostGCode(confirmed: request)
        } else if hostType == .simplyPrint {
            openSimplyPrintImport()
        } else if hostType == .printerOS {
            openPrinterOSQuickPrint()
        } else if hostType == .elegooLink {
            await startElegooPrint()
        } else if hostType.serialKind != nil {
            await startSerialHostPrint()
        }
    }

    private func sendRepetierGCode(_ action: RepetierClient.UploadAction, confirmed: RepetierPrintRequest? = nil) async {
        guard hostType == .repetier, !isConnecting, !isJobBusy,
              let source = engine.gcodeURL, let queue = selectedRepetierQueue else { return }
        isJobBusy = true
        defer { isJobBusy = false }
        do {
            let client = try RepetierClient(address: printerHost, apiKey: octoApiKey)
            if action == .print {
                guard confirmed?.source == source, confirmed?.queue.slug == queue.slug, confirmed?.endpoint == client.endpoint else { return }
            }
            let filename = try await client.upload(source: source, queue: queue.slug, action: action)
            try Task.checkCancellation()
            if action == .store {
                lastUploadedFilename = filename
                printerStatus = String(localized: "Uploaded \(filename) to \(queue.displayName)")
            } else {
                lastUploadedFilename = nil
                printerStatus = String(localized: "Print start requested on \(queue.displayName)")
            }
            engine.recordHostJob(host: client.endpoint.absoluteString, file: filename, hostType: RepetierClient.kind)
        } catch { printerStatus = error.localizedDescription }
    }

    private var selectedObicoPrinter: ObicoPrinter? {
        obicoPrinters.first { $0.id == obicoPrinterID }
    }

    private var hostStartLabel: LocalizedStringKey {
        if hostType == .ultimaker { return "Send and print" }
        switch hostType {
        case .printerOS: return "Open Quick Print"
        case .simplyPrint: return "Import in SimplyPrint"
        case .prusaConnect: return "Upload and print"
        default: return "Start print"
        }
    }

    private var hostStartConfirmationTitle: LocalizedStringKey {
        if hostType == .ultimaker { return "Send and print on UltiMaker?" }
        switch hostType {
        case .printerOS: return "Open Quick Print?"
        case .simplyPrint: return "Import in SimplyPrint?"
        case .prusaConnect: return "Is the printer ready?"
        default: return "Start this print?"
        }
    }

    private var simplyPrintOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if octoApiKey.isEmpty {
                Button("Link SimplyPrint account") { Task { await beginSimplyPrintSignIn() } }
                    .disabled(isConnecting || isJobBusy)
            } else {
                Button("Sign out of SimplyPrint") {
                    guard let id = simplyPrintConnectionID else { return }
                    do {
                        try connections.updateSimplyPrintCredential(connectionID: id, credential: nil)
                        resetPrinterConnection()
                        octoApiKey = ""
                    } catch { printerStatus = error.localizedDescription }
                }
                .disabled(isConnecting || isJobBusy)
            }
            if let authorization = simplyPrintAuthorization {
                Button("Cancel sign-in") { authorization.cancel() }
            }
        }
        .buttonStyle(.bordered)
    }

    private func beginSimplyPrintSignIn() async {
        guard hostType == .simplyPrint, !isConnecting, !isJobBusy,
              SimplyPrintClient.validatedEndpoint(printerHost) != nil else { return }
        let authorization = NativeCloudSignIn()
        simplyPrintAuthorization = authorization
        isConnecting = true
        defer {
            simplyPrintAuthorization = nil
            isConnecting = false
        }
        do {
            let grant = try await authorization.signInSimplyPrint()
            let credential = try await SimplyPrintClient.exchange(code: grant.code, verifier: grant.verifier)
            guard simplyPrintAuthorization === authorization, hostType == .simplyPrint,
                  !Task.isCancelled else { return }
            octoApiKey = try credential.keychainValue()
            simplyPrintConnectionID = UUID()
            printerStatus = String(localized: "Linked to SimplyPrint")
        } catch { printerStatus = error.localizedDescription }
    }

    private func simplyPrintClient(accountID: UUID) throws -> SimplyPrintClient {
        let credential = try SimplyPrintCredential.decode(octoApiKey)
        return SimplyPrintClient(credential: credential) { refreshed in
            guard hostType == .simplyPrint, simplyPrintConnectionID == accountID else {
                throw SimplyPrintError.credentials
            }
            try connections.updateSimplyPrintCredential(connectionID: accountID, credential: refreshed)
            octoApiKey = try refreshed.keychainValue()
        }
    }

    private func connectSimplyPrint() async {
        guard hostType == .simplyPrint, !isConnecting, !isJobBusy,
              SimplyPrintClient.validatedEndpoint(printerHost) != nil else { return }
        guard let id = simplyPrintConnectionID, !octoApiKey.isEmpty else { return await beginSimplyPrintSignIn() }
        isConnecting = true
        defer { isConnecting = false }
        do {
            try await simplyPrintClient(accountID: id).verify()
            printerStatus = String(localized: "Connected to SimplyPrint")
        } catch { printerStatus = error.localizedDescription }
    }

    private func invalidateSimplyPrintUpload() {
        simplyPrintUploadedJob = nil
        simplyPrintConfirmedJobID = nil
        confirmHostStart = false
        lastUploadedFilename = nil
    }

    private func uploadGCodeToSimplyPrint() async {
        guard canUploadGCode, let source = engine.gcodeURL, let id = simplyPrintConnectionID else { return }
        isJobBusy = true
        invalidateSimplyPrintUpload()
        defer { isJobBusy = false }
        do {
            let job = try await simplyPrintClient(accountID: id).upload(source: source, connectionID: id)
            guard hostType == .simplyPrint, simplyPrintConnectionID == id, engine.gcodeURL == source else {
                throw SimplyPrintError.staleFile
            }
            simplyPrintUploadedJob = job
            lastUploadedFilename = job.filename
            printerStatus = String(localized: "Uploaded \(job.filename) to SimplyPrint.")
            engine.recordHostJob(host: SimplyPrintClient.serviceAddress, file: job.filename, hostType: SimplyPrintClient.kind)
        } catch { printerStatus = error.localizedDescription }
    }

    private func openSimplyPrintImport() {
        guard !isConnecting, !isJobBusy, canStartPrint, let job = simplyPrintUploadedJob,
              simplyPrintConfirmedJobID == job.id, let source = engine.gcodeURL, let id = simplyPrintConnectionID else { return }
        simplyPrintConfirmedJobID = nil
        do { UIApplication.shared.open(try job.importURL(source: source, connectionID: id)) }
        catch { printerStatus = error.localizedDescription }
    }



    private var printerOSModel: String { engine.getOption("printer_model") ?? "" }

    private var printerOSDestination: PrinterOSDestination {
        if case .newProject = printerOSDestinationChoice { return .newProject(printerOSProjectName) }
        return printerOSDestinationChoice
    }

    private var printerOSOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if octoApiKey.isEmpty {
                Button("Sign in to 3DPrinterOS") { Task { await beginPrinterOSLogin() } }
                    .disabled(PrinterOSClient.validatedEndpoint(printerHost) == nil || printerOSLogin != nil)
            } else {
                if let printerOSAccount { Text(printerOSAccount).font(.caption) }
                Button("Sign out of 3DPrinterOS") { signOutPrinterOS() }
                if let catalog = printerOSCatalog, printerOSCatalogModel == printerOSModel {
                    Picker("Printer type", selection: $printerOSTypeID) {
                        Text("Select printer type").tag(nil as String?)
                        ForEach(catalog.printerTypes) { type in Text(type.name).tag(Optional(type.id)) }
                    }
                    Picker("Destination", selection: $printerOSDestinationChoice) {
                        Text("Single file").tag(PrinterOSDestination.singleFile)
                        ForEach(catalog.projects) { project in
                            Text(project.name).tag(PrinterOSDestination.project(project.id))
                        }
                        Text("New project").tag(PrinterOSDestination.newProject(""))
                    }
                    if case .newProject = printerOSDestinationChoice {
                        TextField("Project name", text: $printerOSProjectName).textFieldStyle(.roundedBorder)
                    }
                } else {
                    Text("Connect to load projects and printer types for this preset.").font(.caption)
                }
            }
        }
        .buttonStyle(.bordered)
        .disabled(isConnecting || isJobBusy)
    }

    private func beginPrinterOSLogin() async {
        guard hostType == .printerOS, !isConnecting, !isJobBusy, printerOSLogin == nil else { return }
        isConnecting = true
        defer { isConnecting = false }
        do {
            let client = try PrinterOSClient(address: printerHost)
            let login = try await client.beginLogin()
            guard hostType == .printerOS, PrinterOSClient.validatedEndpoint(printerHost) == login.endpoint else { return }
            printerOSLogin = login
            if !(await UIApplication.shared.open(login.browserURL)) {
                printerStatus = String(localized: "Could not open the approval page. Open it from the connection sheet to finish signing in.")
            }
        } catch { printerStatus = error.localizedDescription }
    }

    private func finishPrinterOSLogin(_ login: PrinterOSLogin) async {
        do {
            let client = try PrinterOSClient(address: login.endpoint.absoluteString)
            let account = try await client.completeLogin(login)
            guard !Task.isCancelled, printerOSLogin?.id == login.id, hostType == .printerOS,
                  PrinterOSClient.validatedEndpoint(printerHost) == login.endpoint else { return }
            printerOSAccount = account.email
            octoApiKey = account.token
            printerOSLogin = nil
            // Dismissing the approval sheet cancels its task, so refresh from a separate task.
            Task { await refreshPrinterOSCatalog() }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, printerOSLogin?.id == login.id else { return }
            printerOSLogin = nil
            printerStatus = error.localizedDescription
        }
    }

    private func signOutPrinterOS() {
        do {
            try connections.clearPrinterOSSession(address: printerHost, account: printerOSAccount, token: octoApiKey)
            resetPrinterConnection()
            octoApiKey = ""
        } catch { printerStatus = error.localizedDescription }
    }

    private func refreshPrinterOSCatalog() async {
        guard !isConnecting, !isJobBusy else { return }
        guard !octoApiKey.isEmpty else { return await beginPrinterOSLogin() }
        isConnecting = true
        defer { isConnecting = false }
        let model = printerOSModel
        do {
            let client = try PrinterOSClient(address: printerHost, sessionToken: octoApiKey)
            let catalog = try await client.catalog(printerModel: model)
            guard hostType == .printerOS, PrinterOSClient.validatedEndpoint(printerHost) == client.endpoint,
                  printerOSModel == model else { return }
            printerOSCatalog = catalog
            printerOSCatalogModel = model
            if !catalog.printerTypes.contains(where: { $0.id == printerOSTypeID }) {
                printerOSTypeID = catalog.printerTypes.count == 1 ? catalog.printerTypes.first?.id : nil
            }
            if case .project(let id) = printerOSDestinationChoice,
               !catalog.projects.contains(where: { $0.id == id }) {
                printerOSDestinationChoice = .singleFile
            }
            printerStatus = catalog.printerTypes.isEmpty
                ? String(localized: "3DPrinterOS did not list any printer types.")
                : String(localized: "Connected to 3DPrinterOS")
        } catch {
            printerOSCatalog = nil
            printerStatus = error.localizedDescription
        }
    }

    private func invalidatePrinterOSUpload() {
        printerOSUploadedJob = nil
        printerOSConfirmedJobID = nil
        confirmHostStart = false
        lastUploadedFilename = nil
    }

    private func uploadGCodeToPrinterOS() async {
        guard canUploadGCode, let source = engine.gcodeURL, let type = printerOSTypeID else { return }
        isJobBusy = true
        invalidatePrinterOSUpload()
        defer { isJobBusy = false }
        do {
            let client = try PrinterOSClient(address: printerHost, sessionToken: octoApiKey)
            let job = try await client.upload(source: source, to: printerOSDestination,
                                              printerType: type, printerModel: printerOSModel)
            guard hostType == .printerOS,
                  job.matches(endpoint: PrinterOSClient.validatedEndpoint(printerHost), source: engine.gcodeURL) else {
                throw PrinterOSError.staleJob
            }
            printerOSUploadedJob = job
            lastUploadedFilename = job.filename
            if job.printerTypeAssigned {
                printerStatus = String(localized: "Uploaded \(job.filename) to 3DPrinterOS.")
            } else {
                printerStatus = String(localized: "The upload is in 3DPrinterOS. Set its printer type on the website before printing.")
            }
            engine.recordHostJob(host: job.endpoint.absoluteString, file: job.filename, hostType: PrinterOSClient.kind)
        } catch { printerStatus = error.localizedDescription }
    }

    private func openPrinterOSQuickPrint() {
        guard !isConnecting, !isJobBusy, canStartPrint, let job = printerOSUploadedJob,
              printerOSConfirmedJobID == job.id, let source = engine.gcodeURL else { return }
        printerOSConfirmedJobID = nil
        do {
            let client = try PrinterOSClient(address: printerHost, sessionToken: octoApiKey)
            UIApplication.shared.open(try client.quickPrintURL(for: job, source: source))
        } catch { printerStatus = error.localizedDescription }
    }

    private var obicoConnectionOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let endpoint = ObicoClient.validatedEndpoint(printerHost), endpoint.scheme == "https" {
                Button("Sign in to Obico") {
                    do { obicoLogin = try ObicoLogin(endpoint: endpoint) }
                    catch { printerStatus = error.localizedDescription }
                }
            }
            if obicoPrinters.isEmpty {
                Text("Connect to list your Obico printers.").font(.caption)
            } else {
                Picker("Obico printer", selection: Binding(get: { obicoPrinterID }, set: { id in
                    obicoPrinterID = id
                    obicoPrintRequest = nil
                    confirmHostStart = false
                    lastUploadedFilename = nil
                })) {
                    Text("Choose a printer").tag("")
                    ForEach(obicoPrinters) { printer in Text(printer.displayLabel).tag(printer.id) }
                }
            }
        }
        .disabled(isConnecting || isJobBusy)
    }

    private func completeObicoLogin(_ login: ObicoLogin, result: Result<String, ObicoError>) async {
        guard obicoLogin?.id == login.id, hostType == .obico,
              ObicoClient.validatedEndpoint(printerHost) == login.endpoint else { return }
        obicoLogin = nil
        switch result {
        case .success(let token):
            resetPrinterConnection()
            octoApiKey = token
            await refreshObicoPrinters()
        case .failure(let error):
            printerStatus = error.localizedDescription
        }
    }

    private func refreshObicoPrinters() async {
        isConnecting = true
        defer { isConnecting = false }
        do {
            let client = try ObicoClient(address: printerHost, token: octoApiKey)
            let printers = try await client.printers()
            obicoPrinters = printers
            if !obicoPrinterID.isEmpty && selectedObicoPrinter == nil {
                obicoPrinterID = ""
                lastUploadedFilename = nil
                printerStatus = String(localized: "The saved Obico printer is unavailable.")
            } else if printers.isEmpty {
                printerStatus = String(localized: "This Obico account has no printers.")
            } else {
                if obicoPrinterID.isEmpty && printers.count == 1 { obicoPrinterID = printers[0].id }
                printerStatus = String(localized: "Connected to Obico")
            }
        } catch {
            obicoPrinters = []
            printerStatus = error.localizedDescription
        }
    }

    private func sendObicoGCode(confirmed: ObicoPrintRequest? = nil) async {
        guard hostType == .obico, !isConnecting, !isJobBusy, let source = engine.gcodeURL,
              let printer = selectedObicoPrinter else { return }
        isJobBusy = true
        lastUploadedFilename = nil
        defer { isJobBusy = false }
        do {
            let client = try ObicoClient(address: printerHost, token: octoApiKey)
            let folder = try PrinterHostHTTP.uploadFolder(uploadFolder)
            if let confirmed {
                guard confirmed.source == source, confirmed.endpoint == client.endpoint,
                      confirmed.printer.id == printer.id, confirmed.folder == folder else { return }
            }
            let filename = try await client.upload(source: source, printerID: printer.id, folder: folder, start: confirmed != nil)
            engine.recordHostJob(host: client.endpoint.absoluteString, file: filename, hostType: ObicoClient.kind)
            if confirmed != nil {
                printerStatus = String(localized: "Start requested on \(printer.name). Check Obico for print status.")
            } else {
                lastUploadedFilename = filename
                printerStatus = String(localized: "Uploaded \(filename) to Obico")
            }
        } catch { printerStatus = error.localizedDescription }
    }

    private var storageHostOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Upload folder (optional)", text: Binding(get: { uploadFolder }, set: { value in
                uploadFolder = value
                prusaConnectPrintRequest = nil
                astroBoxPrintRequest = nil
                obicoPrintRequest = nil
                if hostType == .crealityPrint { invalidateCrealityPrintUpload() }
                confirmHostStart = false
                lastUploadedFilename = nil
            }))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .disabled(isConnecting || isJobBusy)
            if hostType == .flashair {
                Text("Start the print from the printer after the G-code is uploaded to the FlashAir card.")
                    .font(.caption).foregroundStyle(OrcaTheme.muted)
            } else if hostType == .crealityPrint {
                Text("Creality Print starts on direct HTTP routes with port 9999 reachable. CFS-capable printers upload to the root G-code folder.")
                    .font(.caption).foregroundStyle(OrcaTheme.muted)
            }
        }
    }

    private func connectStorageHost() async {
        isConnecting = true
        defer { isConnecting = false }
        do {
            if hostType == .astrobox {
                try await AstroBoxClient(address: printerHost, apiKey: octoApiKey).connect()
                printerStatus = String(localized: "Connected to AstroBox")
            } else {
                try await FlashAirClient(address: printerHost).connect()
                printerStatus = String(localized: "Connected to FlashAir. Uploads are enabled.")
            }
        } catch { printerStatus = error.localizedDescription }
    }

    private func transferStorageHostGCode(confirmed: AstroBoxPrintRequest? = nil) async {
        guard !isConnecting, !isJobBusy, let source = engine.gcodeURL else { return }
        isJobBusy = true
        lastUploadedFilename = nil
        defer { isJobBusy = false }
        do {
            let endpoint: URL
            let filename: String
            let folder = try PrinterHostHTTP.uploadFolder(uploadFolder)
            if hostType == .astrobox {
                let client = try AstroBoxClient(address: printerHost, apiKey: octoApiKey)
                if let confirmed {
                    guard confirmed.source == source, confirmed.endpoint == client.endpoint, confirmed.folder == folder else { return }
                }
                endpoint = client.endpoint
                filename = try await client.upload(source: source, folder: folder, start: confirmed != nil)
            } else {
                guard hostType == .flashair, confirmed == nil else { return }
                let client = try FlashAirClient(address: printerHost)
                endpoint = client.endpoint
                filename = try await client.upload(source: source, folder: folder)
            }
            engine.recordHostJob(host: endpoint.absoluteString, file: filename, hostType: hostType.rawValue)
            if confirmed != nil {
                printerStatus = String(localized: "Print start requested for \(filename)")
            } else {
                lastUploadedFilename = filename
                printerStatus = String(localized: "Uploaded \(filename)")
            }
        } catch { printerStatus = error.localizedDescription }
    }

    private var elegooStartOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Heated bed leveling", isOn: $elegooOptions.calibrate)
            Toggle("Record timelapse", isOn: $elegooOptions.recordTimelapse)
            Picker("Build plate", selection: $elegooOptions.pcBuildPlate) {
                Text("Textured build plate (Side A)").tag(false)
                Text("Smooth build plate (Side B)").tag(true)
            }
            Text("Start requires a direct printer address with WebSocket port 3030 reachable.")
                .font(.caption).foregroundStyle(OrcaTheme.muted)
        }
        .disabled(isConnecting || isJobBusy)
    }

    private func invalidateElegooUpload() {
        elegooUploadedJob = nil
        elegooConfirmation = nil
        confirmHostStart = false
        lastUploadedFilename = nil
    }

    private func connectElegooLink() async {
        guard let mode = hostType.elegooMode else { return }
        isConnecting = true
        defer { isConnecting = false }
        do {
            try await ElegooLinkClient(address: printerHost, mode: mode, apiKey: octoApiKey).connect()
            printerStatus = String(localized: "Connected to ElegooLink")
        } catch { printerStatus = error.localizedDescription }
    }

    private func uploadGCodeToElegoo() async {
        guard let mode = hostType.elegooMode, let source = engine.gcodeURL else { return }
        isJobBusy = true
        invalidateElegooUpload()
        defer { isJobBusy = false }
        do {
            let client = try ElegooLinkClient(address: printerHost, mode: mode, apiKey: octoApiKey)
            let job = try await client.upload(source: source)
            let endpoint = PrinterConnection.validatedAddress(printerHost, kind: hostType.rawValue)
            guard job.matches(endpoint: endpoint, source: engine.gcodeURL, mode: hostType.elegooMode) else {
                throw ElegooLinkError.fileChanged
            }
            elegooUploadedJob = job
            lastUploadedFilename = job.filename
            printerStatus = String(localized: "Uploaded \(job.filename)")
            engine.recordHostJob(host: job.endpoint.absoluteString, file: job.filename, hostType: mode.rawValue)
        } catch { printerStatus = error.localizedDescription }
    }

    private func startElegooPrint() async {
        guard !isConnecting, !isJobBusy, canStartPrint, let job = elegooUploadedJob,
              let confirmation = elegooConfirmation, job.id == confirmation.jobID,
              let source = engine.gcodeURL else { return }
        isJobBusy = true
        invalidateElegooUpload()
        defer { isJobBusy = false }
        do {
            let client = try ElegooLinkClient(address: printerHost, mode: .sdcp, apiKey: octoApiKey)
            try await client.start(job, source: source, options: confirmation.options) {
                job.matches(endpoint: PrinterConnection.validatedAddress(printerHost, kind: hostType.rawValue),
                            source: engine.gcodeURL, mode: hostType.elegooMode)
            }
            printerStatus = String(localized: "The printer confirmed the start of \(job.filename).")
        } catch { printerStatus = error.localizedDescription }
    }

    private func invalidateCrealityPrintUpload() {
        crealityPrintUploadedJob = nil
        crealityPrintStartPlan = nil
        confirmHostStart = false
        lastUploadedFilename = nil
    }

    private func connectCrealityPrint() async {
        isConnecting = true
        defer { isConnecting = false }
        do {
            let client = try CrealityPrintClient(address: printerHost, apiKey: octoApiKey)
            let info = try await client.connect()
            printerStatus = String(localized: "Connected to Creality Print (\(info.model))")
        } catch { printerStatus = error.localizedDescription }
    }

    private func uploadGCodeToCrealityPrint() async {
        guard let source = engine.gcodeURL else { return }
        isJobBusy = true
        invalidateCrealityPrintUpload()
        defer { isJobBusy = false }
        do {
            let client = try CrealityPrintClient(address: printerHost, apiKey: octoApiKey)
            let job = try await client.upload(source: source, folder: uploadFolder)
            guard hostType == .crealityPrint,
                  job.matches(endpoint: PrinterConnection.validatedAddress(printerHost, kind: CrealityPrintClient.kind),
                              source: engine.gcodeURL) else {
                throw CrealityPrintError.wrongJob
            }
            crealityPrintUploadedJob = job
            lastUploadedFilename = job.filename
            printerStatus = String(localized: "Uploaded \(job.remotePath)")
            engine.recordHostJob(host: job.endpoint.absoluteString, file: job.remotePath, hostType: CrealityPrintClient.kind)
        } catch { printerStatus = error.localizedDescription }
    }

    private func prepareCrealityPrintStart() async {
        guard canStartPrint, let job = crealityPrintUploadedJob, let source = engine.gcodeURL else { return }
        isJobBusy = true
        defer { isJobBusy = false }
        let filaments = (engine.previewStatistics?.filaments ?? [])
            .filter { $0.total.meters > 0 || $0.total.grams > 0 }
            .sorted { $0.id < $1.id }
            .map { CrealityPrintFilament(id: $0.id, materialType: $0.materialType, color: $0.color) }
        do {
            let client = try CrealityPrintClient(address: printerHost, apiKey: octoApiKey)
            let plan = try await client.prepareStart(job, source: source, filaments: filaments)
            guard crealityPrintUploadedJob?.id == job.id && canStartPrint else { throw CrealityPrintError.wrongJob }
            crealityPrintStartPlan = plan
        } catch { printerStatus = error.localizedDescription }
    }

    private func startCrealityPrint(_ plan: CrealityPrintStartPlan, selection: CrealityPrintMaterialSelection,
                                    calibrate: Bool) async {
        let job = plan.job
        guard !isConnecting, !isJobBusy, canStartPrint, crealityPrintStartPlan?.id == plan.id,
              crealityPrintUploadedJob?.id == job.id, let source = engine.gcodeURL else { return }
        isJobBusy = true
        crealityPrintStartPlan = nil
        defer { isJobBusy = false }
        do {
            let client = try CrealityPrintClient(address: printerHost, apiKey: octoApiKey)
            try await client.start(plan, source: source, selection: selection, calibrate: calibrate) {
                hostType == .crealityPrint &&
                    job.matches(endpoint: PrinterConnection.validatedAddress(printerHost, kind: CrealityPrintClient.kind),
                                source: engine.gcodeURL)
            }
            invalidateCrealityPrintUpload()
            printerStatus = String(localized: "Print start requested for \(job.filename)")
        } catch CrealityPrintError.changedSlots {
            printerStatus = CrealityPrintError.changedSlots.localizedDescription
        } catch {
            invalidateCrealityPrintUpload()
            printerStatus = error.localizedDescription
        }
    }

    private func invalidateSerialHostUpload() {
        serialHostUploadedJob = nil
        serialHostConfirmedJobID = nil
        confirmHostStart = false
        lastUploadedFilename = nil
    }

    private func connectSerialHost() async {
        guard let kind = hostType.serialKind else { return }
        isConnecting = true
        defer { isConnecting = false }
        do {
            try await SerialPrintHostClient(kind: kind, address: printerHost).connect()
            printerStatus = String(localized: "Connected to \(kind.rawValue)")
        } catch { printerStatus = error.localizedDescription }
    }

    private func uploadGCodeToSerialHost() async {
        guard let kind = hostType.serialKind, let source = engine.gcodeURL else { return }
        isJobBusy = true
        invalidateSerialHostUpload()
        defer { isJobBusy = false }
        do {
            let client = try SerialPrintHostClient(kind: kind, address: printerHost)
            let job = try await client.upload(source: source)
            let endpoint = PrinterConnection.validatedAddress(printerHost, kind: hostType.rawValue)
            guard hostType.serialKind == kind, job.matches(kind: kind, endpoint: endpoint, source: engine.gcodeURL) else {
                throw SerialPrintHostError.wrongJob
            }
            serialHostUploadedJob = job
            lastUploadedFilename = job.filename
            printerStatus = String(localized: "Uploaded \(job.filename) · ready to start")
            engine.recordHostJob(host: job.endpoint.absoluteString, file: job.filename, hostType: kind.rawValue)
        } catch { printerStatus = error.localizedDescription }
    }

    private func startSerialHostPrint() async {
        guard let kind = hostType.serialKind, !isConnecting, !isJobBusy, canStartPrint,
              let job = serialHostUploadedJob, job.id == serialHostConfirmedJobID,
              let source = engine.gcodeURL else { return }
        isJobBusy = true
        invalidateSerialHostUpload()
        defer { isJobBusy = false }
        do {
            try await SerialPrintHostClient(kind: kind, address: printerHost).start(job, source: source)
            printerStatus = String(localized: "Print start requested for \(job.filename)")
        } catch { printerStatus = error.localizedDescription }
    }

    private func printerHeaders(for req: inout URLRequest) {
        let key = octoApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            req.setValue(key, forHTTPHeaderField: "X-Api-Key")
        }
    }

    private func transferFileHostGCode(start: Bool) async {
        guard let source = engine.gcodeURL else {
            printerStatus = String(localized: "Slice first to produce G-code")
            return
        }
        guard let endpoint = printerBaseURL() else {
            printerStatus = ConnectionError.invalidAddress.localizedDescription
            return
        }
        isJobBusy = true
        lastUploadedFilename = nil
        defer { isJobBusy = false }
        do {
            let api: PrinterFileTransfer.API = hostType == .moonraker ? .moonraker : .octoPrint
            let client = PrinterFileTransfer(api: api, endpoint: endpoint, apiKey: octoApiKey)
            let filename = try await client.send(source: source, start: start)
            try Task.checkCancellation()
            engine.recordHostJob(host: endpoint.absoluteString, file: filename, hostType: hostType.rawValue)
            if start {
                jobState = String(localized: "Print start requested")
                jobProgress = 0
                jobMessage = filename
                printerStatus = String(localized: "Print start requested for \(filename)")
                startJobStatusPolling()
            } else {
                lastUploadedFilename = filename
                printerStatus = String(localized: "Uploaded \(filename)")
            }
        } catch { printerStatus = error.localizedDescription }
    }

    private var savedPrinterCredential: String {
        if hostType == .ultimaker {
            guard ultimakerApproved, let credentials = ultimakerCredentials else { return "" }
            return (try? UltiMakerClient.encodeCredentials(credentials)) ?? ""
        }
        return hostType.hasCredential ? octoApiKey : ""
    }

    private var ultimakerPairingControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if ultimakerApproved {
                Text("UltiMaker authorization verified. Save the connection to keep it in Keychain.")
                    .font(.caption).foregroundStyle(OrcaTheme.muted)
            } else if ultimakerCredentials != nil {
                Text("Approve OrcaSlicer on the printer’s screen, then tap Check approval.")
                    .font(.caption).foregroundStyle(OrcaTheme.muted)
                Button("Check approval") { Task { await verifyUltiMaker() } }
                    .buttonStyle(.bordered)
            } else {
                Text("Pair with an UltiMaker 3, 3 Extended, or S5 on your network.")
                    .font(.caption).foregroundStyle(OrcaTheme.muted)
            }
            Button("Request pairing") { Task { await requestUltiMakerPairing() } }
                .buttonStyle(.bordered)
                .disabled(PrinterConnection.validatedAddress(printerHost, kind: UltiMakerClient.kind) == nil)
        }
        .disabled(isConnecting || isJobBusy)
    }

    private func requestUltiMakerPairing() async {
        guard hostType == .ultimaker, !isConnecting, !isJobBusy else { return }
        isConnecting = true
        defer { isConnecting = false }
        do {
            let client = try UltiMakerClient(address: printerHost)
            let credentials = try await client.requestPairing()
            ultimakerApproved = false
            ultimakerIdle = false
            ultimakerCredentials = credentials
            printerStatus = String(localized: "Waiting for approval on the printer.")
        } catch { printerStatus = error.localizedDescription }
    }

    private func verifyUltiMaker() async {
        guard hostType == .ultimaker, !isConnecting, !isJobBusy else { return }
        isConnecting = true
        defer { isConnecting = false }
        do {
            let client = try UltiMakerClient(address: printerHost, credentials: ultimakerCredentials)
            let variant = try await client.verify()
            let status = try await client.printerStatus()
            ultimakerApproved = true
            ultimakerIdle = status == "idle"
            // Status is constrained to the firmware states supported by the client.
            printerStatus = String(localized: "Connected to \(variant.rawValue)")
            jobState = status.capitalized
        } catch {
            ultimakerApproved = false
            ultimakerIdle = false
            printerStatus = error.localizedDescription
        }
    }

    private func prepareUltiMakerStart() {
        guard canStartPrint, let source = engine.gcodeURL,
              let endpoint = PrinterConnection.validatedAddress(printerHost, kind: UltiMakerClient.kind) else { return }
        do {
            let estimate = engine.lastSliceTimeSec
            let seconds = !engine.previewFromFile && estimate >= 1 && estimate <= 31_536_000
                ? Int(estimate.rounded()) : nil
            ultimakerPrintPlan = try UltiMakerPrintPlan(source: source, endpoint: endpoint, estimatedSeconds: seconds)
            confirmHostStart = true
        } catch { printerStatus = error.localizedDescription }
    }

    private func sendConfirmedUltiMakerPrint() async {
        guard !isConnecting, !isJobBusy, hostType == .ultimaker, ultimakerApproved, ultimakerIdle,
              let plan = ultimakerPrintPlan, plan.source == engine.gcodeURL,
              PrinterConnection.validatedAddress(printerHost, kind: UltiMakerClient.kind) == plan.endpoint,
              let credentials = ultimakerCredentials else {
            ultimakerPrintPlan = nil
            return
        }
        ultimakerPrintPlan = nil
        ultimakerIdle = false
        confirmHostStart = false
        isJobBusy = true
        defer { isJobBusy = false }
        do {
            let address = printerHost
            let filename = try await Task.detached(priority: .userInitiated) {
                let client = try UltiMakerClient(address: address, credentials: credentials)
                return try await client.sendAndPrint(plan)
            }.value
            engine.recordHostJob(host: plan.endpoint.absoluteString, file: filename, hostType: UltiMakerClient.kind)
            printerStatus = String(localized: "Print job sent to UltiMaker.")
            jobState = String(localized: "Print requested")
            jobProgress = 0
            jobMessage = filename
        } catch { printerStatus = error.localizedDescription }
    }

    private var prusaLinkAuthentication: PrusaLinkAuthentication {
        if prusaLinkAuthMode == .digest {
            return .digest(PrusaLinkDigestCredentials(username: prusaLinkUsername, password: octoApiKey))
        }
        return .apiKey(octoApiKey)
    }

    private var prusaLinkAuthFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("PrusaLink authentication", selection: Binding(get: { prusaLinkAuthMode }, set: { mode in
                guard mode != prusaLinkAuthMode else { return }
                resetPrinterConnection()
                prusaLinkAuthMode = mode
                prusaLinkUsername = ""
                octoApiKey = ""
            })) {
                Text("API key").tag(PrusaLinkAuthMode.apiKey)
                Text("Username and password").tag(PrusaLinkAuthMode.digest)
            }.pickerStyle(.menu)
            if prusaLinkAuthMode == .digest {
                TextField("PrusaLink username", text: Binding(get: { prusaLinkUsername }, set: { username in
                    resetPrinterConnection()
                    prusaLinkUsername = username
                }))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(OrcaTheme.elevated, in: RoundedRectangle(cornerRadius: 10))
            }
        }.disabled(isConnecting || isJobBusy)
    }

    @ViewBuilder
    private var prusaLinkStoragePicker: some View {
        if !prusaLinkStorageChoices.isEmpty {
            Picker("Printer storage", selection: Binding(get: { prusaLinkStorage }, set: { storage in
                prusaLinkStorage = storage
                lastUploadedFilename = nil
            })) {
                Text("Choose storage").tag(Optional<String>.none)
                if let selected = prusaLinkStorage, !prusaLinkStorageChoices.contains(where: { $0.path == selected }) {
                    Text("Unavailable: \(selected)").tag(Optional(selected))
                }
                ForEach(prusaLinkStorageChoices) { storage in Text(storage.name).tag(Optional(storage.path)) }
            }
            .pickerStyle(.menu)
            .disabled(isConnecting || isJobBusy)
        }
    }

    private func connectPrusaLink() async {
        isConnecting = true
        defer { isConnecting = false }
        do {
            let client = try PrusaLinkClient(address: printerHost, authentication: prusaLinkAuthentication)
            let connection = try await client.connect()
            try Task.checkCancellation()
            prusaLinkStorageChoices = connection.storage
            let preferred = PrusaLinkClient.preferredStorage(prusaLinkStorage, from: connection.storage)
            prusaLinkStorage = preferred?.path ?? prusaLinkStorage
            printerStatus = preferred == nil ? PrusaLinkError.storage.localizedDescription : connection.version
            if let current = try? await client.status(), !Task.isCancelled { applyPrusaLinkStatus(current) }
            startLiveTempPolling()
        } catch { printerStatus = error.localizedDescription }
    }

    private func transferPrusaLinkGCode(start: Bool) async {
        guard let source = engine.gcodeURL else { return }
        isJobBusy = true
        lastUploadedFilename = nil
        defer { isJobBusy = false }
        do {
            let client = try PrusaLinkClient(address: printerHost, authentication: prusaLinkAuthentication)
            let filename = try await client.upload(source: source, storage: prusaLinkStorage, start: start)
            try Task.checkCancellation()
            engine.recordHostJob(host: client.endpoint.absoluteString, file: filename, hostType: PrusaLinkClient.kind)
            if start {
                jobState = String(localized: "Print start requested")
                jobProgress = 0
                jobMessage = filename
                printerStatus = String(localized: "Print start requested for \(filename)")
                startJobStatusPolling()
            } else {
                lastUploadedFilename = filename
                printerStatus = String(localized: "Uploaded \(filename)")
            }
        } catch { printerStatus = error.localizedDescription }
    }

    private func applyPrusaLinkStatus(_ current: PrusaLinkStatus) {
        jobState = current.state
        jobProgress = current.progress
        jobMessage = current.filename ?? ""
        liveNozzleActual = current.nozzle
        liveNozzleTarget = current.nozzleTarget
        liveBedActual = current.bed
        liveBedTarget = current.bedTarget
    }

    private func refreshPrusaLinkStatus() async {
        let address = printerHost
        let authorization = prusaLinkAuthentication
        do {
            let current = try await PrusaLinkClient(address: address, authentication: authorization).status()
            guard !Task.isCancelled, hostType == .prusalink, printerHost == address, prusaLinkAuthentication == authorization else { return }
            applyPrusaLinkStatus(current)
        } catch {
            guard !Task.isCancelled, hostType == .prusalink, printerHost == address, prusaLinkAuthentication == authorization else { return }
            printerStatus = error.localizedDescription
        }
    }

    private func cancelPrusaLinkPrint() async {
        isJobBusy = true
        defer { isJobBusy = false }
        do {
            try await PrusaLinkClient(address: printerHost, authentication: prusaLinkAuthentication).cancel()
            printerStatus = String(localized: "Print cancel requested")
        } catch { printerStatus = error.localizedDescription }
    }

    private func connectPrusaConnect() async {
        isConnecting = true
        defer { isConnecting = false }
        do {
            let client = try PrusaConnectClient(address: printerHost, apiKey: octoApiKey, language: OrcaEngine.appLanguage)
            _ = try await client.connect()
            try Task.checkCancellation()
            printerStatus = String(localized: "Connected to Prusa Connect")
        } catch { printerStatus = error.localizedDescription }
    }

    private func sendPrusaConnectGCode(_ action: PrusaConnectClient.Action, confirmed: PrusaConnectPrintRequest? = nil) async {
        guard hostType == .prusaConnect, !isConnecting, !isJobBusy, let source = engine.gcodeURL else { return }
        isJobBusy = true
        defer { isJobBusy = false }
        do {
            let client = try PrusaConnectClient(address: printerHost, apiKey: octoApiKey, language: OrcaEngine.appLanguage)
            let folder = try PrinterHostHTTP.uploadFolder(uploadFolder)
            if action == .print {
                guard let confirmed, confirmed.source == source, confirmed.endpoint == client.endpoint,
                      confirmed.folder == folder, try PrinterHostHTTP.FileVersion(source) == confirmed.fileVersion else {
                    printerStatus = String(localized: "The file or Prusa Connect destination changed. Confirm the print again.")
                    return
                }
            }
            let upload = try await client.upload(source: source, folder: folder, action: action)
            try Task.checkCancellation()
            engine.recordHostJob(host: client.endpoint.absoluteString, file: upload.filename, hostType: PrusaConnectClient.kind)
            if upload.warning {
                jobState = String(localized: "Accepted with warning")
                printerStatus = String(localized: "Prusa Connect accepted the upload with a warning.")
            } else {
                switch action {
                case .store: jobState = String(localized: "Upload complete")
                case .queue: jobState = String(localized: "Queued in Prusa Connect")
                case .print: jobState = String(localized: "Prusa Connect print requested")
                }
                printerStatus = jobState
            }
            jobMessage = upload.message ?? upload.filename
            jobProgress = 0
            lastUploadedFilename = upload.filename
        } catch { printerStatus = error.localizedDescription }
    }

    private func connectMoonraker() async {
        isConnecting = true
        defer { isConnecting = false }
        guard let base = printerBaseURL() else {
            printerStatus = "Invalid URL"
            return
        }
        let info = base.appendingPathComponent("server/info")
        var req = URLRequest(url: info)
        printerHeaders(for: &req)
        req.timeoutInterval = 5
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 {
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let result = json["result"] as? [String: Any] {
                    let ver = result["klippy_state"] as? String
                        ?? result["moonraker_version"] as? String
                        ?? "ok"
                    printerStatus = "Moonraker · \(ver)"
                } else {
                    printerStatus = "Moonraker connected (HTTP \(code))"
                }
                await refreshLiveTemps()
                startLiveTempPolling()
            } else {
                printerStatus = "HTTP \(code) from server.info"
            }
        } catch {
            printerStatus = "Unreachable: \(error.localizedDescription)"
        }
    }

    /// GET /api/version — OctoPrint handshake
    private func connectOctoPrint() async {
        isConnecting = true
        defer { isConnecting = false }
        guard let base = printerBaseURL() else {
            printerStatus = "Invalid URL"
            return
        }
        var req = URLRequest(url: base.appendingPathComponent("api/version"))
        req.timeoutInterval = 5
        printerHeaders(for: &req)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 {
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let ver = (json["server"] as? String)
                        ?? (json["api"] as? String)
                        ?? "ok"
                    printerStatus = "OctoPrint · \(ver)"
                } else {
                    printerStatus = "OctoPrint connected"
                }
                await refreshLiveTemps()
                startLiveTempPolling()
            } else if code == 403 {
                printerStatus = "HTTP 403 — check API key"
            } else {
                printerStatus = "HTTP \(code)"
            }
        } catch {
            printerStatus = "Unreachable: \(error.localizedDescription)"
        }
    }

    /// Light-weight temp poll while Device tab is connected (independent of job).
    private func startLiveTempPolling() {
        // Reuse statusPollTask only if not already job-polling; spawn dedicated loop via job task
        // when idle so live temps keep updating after Connect.
        if statusPollTask != nil { return }
        statusPollTask = Task {
            for _ in 0..<360 { // ~30 min at 5s
                if Task.isCancelled { return }
                await refreshLiveTemps()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// POST /printer/print/cancel
    private func cancelMoonrakerPrint() async {
        guard let base = moonrakerBaseURL() else {
            printerStatus = "Invalid host URL"
            return
        }
        isJobBusy = true
        defer { isJobBusy = false }
        var req = URLRequest(url: base.appendingPathComponent("printer/print/cancel"))
        printerHeaders(for: &req)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) {
                jobState = "cancelled"
                jobMessage = "Print cancelled"
                printerStatus = "Print cancelled"
                statusPollTask?.cancel()
                statusPollTask = nil
            } else {
                printerStatus = "Cancel failed HTTP \(code)"
            }
        } catch {
            printerStatus = "Cancel error: \(error.localizedDescription)"
        }
    }

    /// GET /printer/objects/query?print_stats&display_status&extruder&heater_bed
    private func refreshMoonrakerJobStatus() async {
        guard let base = moonrakerBaseURL() else { return }
        var comps = URLComponents(
            url: base.appendingPathComponent("printer/objects/query"),
            resolvingAgainstBaseURL: false
        )
        // Moonraker accepts object names as query keys
        comps?.queryItems = [
            URLQueryItem(name: "print_stats", value: nil),
            URLQueryItem(name: "display_status", value: nil),
            URLQueryItem(name: "extruder", value: nil),
            URLQueryItem(name: "heater_bed", value: nil),
        ]
        guard let url = comps?.url else { return }
        var req = URLRequest(url: url)
        printerHeaders(for: &req)
        req.timeoutInterval = 8
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let result = json["result"] as? [String: Any],
                  let statusObj = result["status"] as? [String: Any]
            else {
                if code != 0 { jobMessage = "Status HTTP \(code)" }
                return
            }
            if let ps = statusObj["print_stats"] as? [String: Any] {
                let state = (ps["state"] as? String) ?? ""
                let fn = (ps["filename"] as? String) ?? ""
                if !state.isEmpty { jobState = state }
                if !fn.isEmpty { jobMessage = fn }
            }
            if let ds = statusObj["display_status"] as? [String: Any] {
                if let p = ds["progress"] as? Double {
                    jobProgress = p
                } else if let p = ds["progress"] as? Int {
                    jobProgress = Double(p)
                }
                if let msg = ds["message"] as? String, !msg.isEmpty {
                    jobMessage = msg
                }
            }
            applyMoonrakerTemps(statusObj)
            if !jobState.isEmpty {
                printerStatus = "Job · \(jobState) · \(String(format: "%.0f%%", jobProgress * 100))"
            }
        } catch {
            guard !Task.isCancelled else { return }
            jobMessage = error.localizedDescription
        }
    }

    private func applyMoonrakerTemps(_ statusObj: [String: Any]) {
        if let ex = statusObj["extruder"] as? [String: Any] {
            liveNozzleActual = Self.jsonDouble(ex["temperature"])
            liveNozzleTarget = Self.jsonDouble(ex["target"])
        }
        if let bed = statusObj["heater_bed"] as? [String: Any] {
            liveBedActual = Self.jsonDouble(bed["temperature"])
            liveBedTarget = Self.jsonDouble(bed["target"])
        }
        updateLiveTempText()
    }

    private static func jsonDouble(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue }
        return nil
    }

    private func updateLiveTempText() {
        let nA = liveNozzleActual.map { String(format: "%.0f", $0) } ?? "—"
        let nT = liveNozzleTarget.map { String(format: "%.0f", $0) } ?? "—"
        let bA = liveBedActual.map { String(format: "%.0f", $0) } ?? "—"
        let bT = liveBedTarget.map { String(format: "%.0f", $0) } ?? "—"
        liveTempText = "N \(nA)/\(nT) °C · B \(bA)/\(bT) °C"
    }

    private func liveTempBadge(title: String, actual: Double?, target: Double?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(OrcaTheme.muted)
            if let a = actual {
                Text(String(format: "%.0f°", a))
                    .font(.system(size: 22, weight: .bold, design: .monospaced))
                    .foregroundStyle(OrcaTheme.accent)
            } else {
                Text("—")
                    .font(.system(size: 22, weight: .bold, design: .monospaced))
                    .foregroundStyle(OrcaTheme.muted)
            }
            if let t = target {
                Text(String(format: "→ %.0f°", t))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(OrcaTheme.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func startJobStatusPolling() {
        statusPollTask?.cancel()
        statusPollTask = Task {
            for _ in 0..<120 { // ~10 min at 5s
                if Task.isCancelled { return }
                await refreshHostJobStatus()
                if hostType != .prusalink { await refreshLiveTemps() }
                let s = jobState.lowercased()
                let done = [
                    "complete", "completed", "cancelled", "canceled",
                    "error", "standby", "ready", "operational", "offline", "idle"
                ].contains(s)
                if done { return }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// Poll live nozzle/bed temps when host supports it.
    private func refreshLiveTemps() async {
        switch hostType {
        case .flashforgeTCP, .duet, .repetier, .obico, .prusaConnect, .astrobox, .flashair, .mks, .esp3d, .crealityPrint, .ultimaker, .elegooLink, .elegooLinkCC2, .printerOS, .simplyPrint: return
        case .flashforge: await refreshFlashforgeStatus()
        case .moonraker:
            // Temps already folded into refreshMoonrakerJobStatus; also allow standalone poll
            await refreshMoonrakerTempsOnly()
        case .octoprint:
            await refreshOctoPrintTemps()
        case .prusalink:
            await refreshPrusaLinkStatus()
        }
    }

    private func refreshMoonrakerTempsOnly() async {
        guard let base = moonrakerBaseURL() else { return }
        var comps = URLComponents(
            url: base.appendingPathComponent("printer/objects/query"),
            resolvingAgainstBaseURL: false
        )
        comps?.queryItems = [
            URLQueryItem(name: "extruder", value: nil),
            URLQueryItem(name: "heater_bed", value: nil),
        ]
        guard let url = comps?.url else { return }
        var req = URLRequest(url: url)
        printerHeaders(for: &req)
        req.timeoutInterval = 5
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let result = json["result"] as? [String: Any],
                  let statusObj = result["status"] as? [String: Any]
            else { return }
            applyMoonrakerTemps(statusObj)
        } catch {
            // Silent — offline printers are common during discovery
        }
    }

    private func refreshOctoPrintTemps() async {
        guard let base = printerBaseURL() else { return }
        var req = URLRequest(url: base.appendingPathComponent("api/printer"))
        req.timeoutInterval = 5
        printerHeaders(for: &req)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let temp = json["temperature"] as? [String: Any]
            else { return }
            if let tool = temp["tool0"] as? [String: Any] {
                liveNozzleActual = Self.jsonDouble(tool["actual"])
                liveNozzleTarget = Self.jsonDouble(tool["target"])
            }
            if let bed = temp["bed"] as? [String: Any] {
                liveBedActual = Self.jsonDouble(bed["actual"])
                liveBedTarget = Self.jsonDouble(bed["target"])
            }
            updateLiveTempText()
        } catch {
            // silent
        }
    }

    // MARK: Bonjour / mDNS discovery

    private func startPrinterDiscovery() {
        stopPrinterDiscovery()
        isDiscovering = true
        discoveredPrinters = []
        discoveryStatus = "Scanning local network…"
        // OctoPrint + common HTTP printers; Moonraker often on _http._tcp
        let types = ["_octoprint._tcp", "_moonraker._tcp", "_http._tcp"]
        var browsers: [NWBrowser] = []
        for type in types {
            let descriptor = NWBrowser.Descriptor.bonjour(type: type, domain: nil)
            let browser = NWBrowser(for: descriptor, using: .tcp)
            browser.stateUpdateHandler = { [type] new in
                if case .failed(let err) = new {
                    DispatchQueue.main.async {
                        self.discoveryStatus = "Browse \(type): \(err.localizedDescription)"
                    }
                }
            }
            browser.browseResultsChangedHandler = { results, _ in
                DispatchQueue.main.async {
                    self.mergeDiscoveryResults(results, serviceType: type)
                }
            }
            browser.start(queue: .main)
            browsers.append(browser)
        }
        discoveryBrowsers = browsers
        // Auto-stop after 30s
        Task {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            await MainActor.run {
                if isDiscovering {
                    stopPrinterDiscovery()
                    discoveryStatus = discoveredPrinters.isEmpty
                        ? "No printers found (try manual URL)"
                        : "Found \(discoveredPrinters.count) · scan stopped"
                }
            }
        }
    }

    private func stopPrinterDiscovery() {
        for b in discoveryBrowsers { b.cancel() }
        discoveryBrowsers = []
        isDiscovering = false
    }

    private func mergeDiscoveryResults(_ results: Set<NWBrowser.Result>, serviceType: String) {
        for result in results {
            guard case let .service(name: name, type: type, domain: _, interface: _) = result.endpoint
            else { continue }
            let id = "\(type)|\(name)"
            let fallbackPort = type.contains("octoprint") ? 5000
                : type.contains("moonraker") ? 7125
                : 80
            // Placeholder row immediately
            if !discoveredPrinters.contains(where: { $0.id == id }) {
                discoveredPrinters.append(
                    DiscoveredPrinter(id: id, name: name, host: name, port: fallbackPort, serviceType: type)
                )
                discoveredPrinters.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                discoveryStatus = "Found \(discoveredPrinters.count) service(s)"
            }
            resolveService(result: result, name: name, fallbackPort: fallbackPort) { host, port in
                DispatchQueue.main.async {
                    if let idx = self.discoveredPrinters.firstIndex(where: { $0.id == id }) {
                        self.discoveredPrinters[idx] = DiscoveredPrinter(
                            id: id, name: name, host: host, port: port, serviceType: type
                        )
                    } else {
                        self.discoveredPrinters.append(
                            DiscoveredPrinter(id: id, name: name, host: host, port: port, serviceType: type)
                        )
                    }
                    self.discoveredPrinters.sort {
                        $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                    }
                    self.discoveryStatus = "Found \(self.discoveredPrinters.count) service(s)"
                }
            }
        }
        _ = serviceType
    }

    private func resolveService(
        result: NWBrowser.Result,
        name: String,
        fallbackPort: Int,
        completion: @escaping (_ host: String, _ port: Int) -> Void
    ) {
        let connection = NWConnection(to: result.endpoint, using: .tcp)
        var finished = false
        let finish: (String, Int) -> Void = { host, port in
            guard !finished else { return }
            finished = true
            completion(host, port)
            connection.cancel()
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if let path = connection.currentPath,
                   let ep = path.remoteEndpoint,
                   case .hostPort(let h, let p) = ep {
                    let hostStr: String
                    switch h {
                    case .name(let n, _): hostStr = n
                    case .ipv4(let a): hostStr = "\(a)"
                    case .ipv6(let a): hostStr = "\(a)"
                    @unknown default: hostStr = name
                    }
                    finish(hostStr, Int(p.rawValue))
                } else {
                    finish(name, fallbackPort)
                }
            case .failed:
                finish(name, fallbackPort)
            default:
                break
            }
        }
        connection.start(queue: .global(qos: .utility))
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            finish(name, fallbackPort)
        }
    }

    // MARK: OctoPrint REST

    /// POST /api/job { "command": "cancel" }
    private func cancelOctoPrint() async {
        guard let base = printerBaseURL() else {
            printerStatus = "Invalid host URL"
            return
        }
        isJobBusy = true
        defer { isJobBusy = false }
        var req = URLRequest(url: base.appendingPathComponent("api/job"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        printerHeaders(for: &req)
        req.timeoutInterval = 10
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["command": "cancel"])
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) {
                jobState = "cancelled"
                jobMessage = "Print cancelled"
                printerStatus = "OctoPrint cancelled"
                statusPollTask?.cancel()
                statusPollTask = nil
            } else {
                printerStatus = "Cancel failed HTTP \(code)"
            }
        } catch {
            printerStatus = "Cancel error: \(error.localizedDescription)"
        }
    }

    /// GET /api/job
    private func refreshOctoPrintJobStatus() async {
        guard let base = printerBaseURL() else { return }
        var req = URLRequest(url: base.appendingPathComponent("api/job"))
        req.timeoutInterval = 8
        printerHeaders(for: &req)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                if code != 0 { jobMessage = "Status HTTP \(code)" }
                return
            }
            if let state = json["state"] as? String, !state.isEmpty {
                jobState = state
            }
            if let progress = json["progress"] as? [String: Any] {
                if let completion = progress["completion"] as? Double {
                    jobProgress = completion / 100.0
                } else if let completion = progress["completion"] as? Int {
                    jobProgress = Double(completion) / 100.0
                }
            }
            if let job = json["job"] as? [String: Any],
               let file = job["file"] as? [String: Any],
               let name = file["name"] as? String {
                jobMessage = name
            }
            if !jobState.isEmpty {
                printerStatus = "Octo · \(jobState) · \(String(format: "%.0f%%", jobProgress * 100))"
            }
        } catch {
            guard !Task.isCancelled else { return }
            jobMessage = error.localizedDescription
        }
    }

    private func beginProject(savePlates: Bool) {
        Task { @MainActor in
            if savePlates && engine.hasModelsToExport {
                guard await engine.saveProject3MF(allPlates: true) != nil else {
                    operationError = engine.lastMessage
                    return
                }
            }
            guard await engine.startNewProject() else {
                operationError = engine.lastMessage
                return
            }
            projectFiles = []
            mainTab = .prepare
            gizmoMode = .select
            moveMode = false
            measurement.clear()
            plateTouchMode = .orbit
            showPreviewControls = false
            fitCameraRequest = .init()
            status = savePlates ? String(localized: "Saved plates in OrcaSlicer/Projects") : engine.lastMessage
        }
    }

    private var recentFiles: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(engine.recentModelPaths, id: \.self) { key in
                        if let url = RecentProjectFiles.shared.resolve(key) {
                            Button {
                                guard RecentProjectFiles.shared.reachable(url) else {
                                    recentUnavailable = true
                                    return
                                }
                                showRecent = false
                                documents.receive(url)
                            } label: {
                                RecentFileRow(key: key, url: url)
                            }.buttonStyle(.plain)
                            .swipeActions {
                                Button("Remove", role: .destructive) { engine.forgetRecent(key) }
                            }
                        }
                    }
                } footer: {
                    Text("Open a model on the current plate or view a sliced file. Removing an item from this list keeps its file.")
                }
            }
            .navigationTitle("Recent files")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear list") { engine.forgetRecent(); showRecent = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showRecent = false }
                }
            }
            .alert("File unavailable", isPresented: $recentUnavailable) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("The saved copy is missing. Use Open model to select it again in Files.")
            }
        }
    }

    private var fileProjectMenu: AnyView {
        AnyView(NativeProjectMenu { button in
            let models = UIMenu(options: .displayInline, children: [
                UIAction(title: String(localized: "New project…"), image: UIImage(systemName: "doc.badge.plus")) { _ in
                    confirmNewProject = true
                },
                UIAction(title: "Open model…") { _ in requestDocumentPicker(.model(append: false)) },
                UIAction(title: String(localized: "Recent files…"), image: UIImage(systemName: "clock"),
                         attributes: engine.recentModelPaths.isEmpty ? .disabled : []) { _ in showRecent = true },
                UIAction(title: "Add model…") { _ in requestDocumentPicker(.model(append: true)) },
                UIAction(title: String(localized: "Import ZIP Archive…")) { _ in requestDocumentPicker(.modelArchive) },
                UIAction(title: "Add from model library…") { _ in showModelLibrary = true }
            ])
            var sections = [models]
            #if ORCA_BUNDLED_PLUGINS && ORCA_LINKED
            let manage = UIAction(title: String(localized: "Plugins…"), image: UIImage(systemName: "puzzlepiece.extension")) { _ in
                showPlugins = true
            }
            let panel = UIAction(title: String(localized: "Dock Panel Demo"), image: UIImage(systemName: "list.bullet.rectangle"),
                                 attributes: engine.sessionBusy || engine.presetsLoading || isSlicing ? .disabled : []) { _ in
                showDockPanel = true
            }
            sections.append(UIMenu(title: String(localized: "Plugins"), options: .displayInline, children: [manage, panel]))
            #endif
            var presets: [UIMenuElement] = [
                UIAction(title: "Import process preset…") { _ in requestDocumentPicker(.settings(preset: 0)) },
                UIAction(title: "Import filament preset…") { _ in requestDocumentPicker(.settings(preset: 1)) },
                UIAction(title: "Import configuration…") { _ in requestDocumentPicker(.settings(preset: nil)) },
                UIAction(title: "Export user presets…") { [weak button] _ in
                    if let button { exportUserPresetsZip(from: button) }
                },
                UIAction(title: "Export configuration…") { _ in exportShareURL = engine.exportConfigJSON() }
            ]
            if let url = exportShareURL {
                presets.append(UIAction(title: "Share configuration") { [weak button] _ in
                    if let button { NativeProjectMenu.share(url, from: button) }
                })
            }
            var project: [UIMenuElement] = [
                UIAction(title: "Save project…", attributes: engine.hasModelsToExport ? [] : .disabled) { _ in
                    promptProjectName()
                },
                UIAction(title: String(localized: "Save project as…"),
                         attributes: engine.hasModelsToExport && !workspaceActionBusy ? [] : .disabled) { _ in
                    promptProjectName(chooseLocation: true)
                },
                UIAction(title: String(localized: "Publish 3MF…"), attributes: engine.canPublish3MF && !isSlicing ? [] : .disabled) { _ in
                    showPublish3MF = true
                }
            ]
            let exportAttributes: UIMenuElement.Attributes = engine.hasModelsToExport &&
                !engine.sessionBusy && !engine.presetsLoading && !engine.sliceRunning && !isSlicing ? [] : .disabled
            project.append(UIMenu(title: String(localized: "Export models"),
                                  image: UIImage(systemName: "square.and.arrow.up"),
                                  children: OrcaEngine.ModelExportFormat.allCases.map { format in
                UIAction(title: format.title, attributes: exportAttributes) { [weak button] _ in
                    exportModels(format, from: button)
                }
            }))
            if !projectFiles.isEmpty {
                project.append(UIAction(title: projectFiles.count > 1 ? "Share saved plates" : "Share project") { [weak button] _ in
                    if let button { NativeProjectMenu.share(projectFiles, from: button) }
                })
            }
            if engine.gcodeURL != nil && !engine.previewFromFile {
                project.append(UIAction(title: String(localized: "Export sliced file (.gcode.3mf)…")) { [weak button] _ in
                    exportSlicedProject(from: button)
                })
            }
            if mainTab == .preview {
                project.append(UIAction(title: String(localized: "Export toolpaths as OBJ…"),
                    attributes: engine.canExportPreviewToolpaths && !exportingPreviewToolpaths ? [] : .disabled) { [weak button] _ in
                    exportPreviewToolpaths(from: button)
                })
            }
            if !engine.slicedPlates.isEmpty {
                project.append(UIAction(title: String(localized: "Export all sliced plates (.gcode.3mf)…")) { [weak button] _ in
                    exportSlicedProject(allPlates: true, from: button)
                })
            }
            project.append(UIAction(title: "Calibration…") { _ in showCalibration = true })
            return UIMenu(children: sections + [UIMenu(title: String(localized: "Presets and configuration"), children: presets),
                                    UIMenu(options: .displayInline, children: project)])
        }.frame(width: 44, height: 44)
            .sheet(isPresented: $showRecent) { recentFiles }
            .confirmationDialog("Start a new project?", isPresented: $confirmNewProject, titleVisibility: .visible) {
                if engine.hasModelsToExport {
                    Button("Save plates and start new") { beginProject(savePlates: true) }
                }
                Button("Discard project and start new", role: .destructive) { beginProject(savePlates: false) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This resets all plates and Undo history. Save keeps the project in OrcaSlicer/Projects. Incompatible settings require separate plate files. Your current print presets stay selected.")
            }
            .alert(chooseSaveLocation ? String(localized: "Save project as") : String(localized: "Save project"),
                   isPresented: $showProjectName) {
                TextField("Project name", text: $projectName)
                Button(chooseSaveLocation ? String(localized: "Choose location…") : String(localized: "Save")) {
                    Task { await saveNamedProject() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if chooseSaveLocation {
                    Text("Save all plates, then choose a location in Files. Recent files keeps a local copy even if you cancel the picker.")
                } else {
                    Text("Save all plates in OrcaSlicer/Projects. If their settings need separate files, Share sends all of them. Reopen from Recent files.")
                }
            }
            .alert(String(localized: "Model export warning"), isPresented: Binding(
                get: { modelExportWarning != nil },
                set: { if !$0 { modelExportWarning = nil } }
            )) {
                Button("OK", role: .cancel) { modelExportWarning = nil }
            } message: { Text(modelExportWarning ?? "") })
    }

    private var compactControls: AnyView {
        AnyView(HStack(spacing: 8) {
            Button {
                if mainTab == .preview { showPreviewControls.toggle() } else { showPlateInspector = true }
            } label: {
                Image(systemName: mainTab == .preview ? "line.3.horizontal.decrease" : "square.3.layers.3d")
                    .frame(width: 44, height: 44)
            }.accessibilityLabel(mainTab == .preview ? Text("Preview controls") : Text("Objects and tools"))
            if mainTab == .preview, let gcode = engine.gcodeURL {
                ShareLink(item: gcode) {
                    Label("Export G-code", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent).tint(OrcaTheme.accent)
            } else {
                Button(action: sliceNow) {
                    Label("Slice plate", systemImage: "square.3.layers.3d.down.right")
                        .font(.subheadline.weight(.semibold)).lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent).tint(OrcaTheme.accent)
                    .disabled(!engine.hasModel || isSlicing || engine.sessionBusy)
                    .accessibilityIdentifier("slice-plate")
                if engine.plateCount > 1 {
                    Button(action: sliceAll) {
                        Image(systemName: "square.stack.3d.up").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Slice all plates")
                    .accessibilityIdentifier("slice-all")
                }
            }
        }.padding(.horizontal, 8))
    }

    private let handyModels: [(String, [String])] = [
        ("Orca Cube", ["OrcaCube_v2.drc", "OrcaPlug_v2.drc"]),
        ("OrcaSliced Combo", ["OrcaSliced.3mf", "OrcaCube_v2.drc", "OrcaPlug_v2.drc"]),
        ("Orca Badge", ["OrcaBadge.3mf"]),
        ("Orca Tolerance Test", ["OrcaToleranceTest.drc"]),
        ("3DBenchy", ["3DBenchy.drc"]), ("Cali Cat", ["calicat.drc"]),
        ("Autodesk FDM Test", ["ksr_fdmtest_v4.drc"]),
        ("Voron Cube", ["Voron_Design_Cube_v7.drc"]),
        ("Stanford Bunny", ["Stanford_Bunny.drc"]),
        ("Orca String Hell", ["Orca_stringhell.drc"])
    ]

    private var modelLibrary: AnyView {
        AnyView(NavigationStack {
            Form {
                Section("Primitive") {
                    Picker("Shape", selection: $primitiveKind) {
                        ForEach(Array(["Cube", "Cylinder", "Sphere", "Cone", "Torus", "Disc"].enumerated()), id: \.offset) { i, name in
                            Text(name).tag(i)
                        }
                    }.onChange(of: primitiveKind) { kind in primitiveZ = kind == 5 ? "0.2" : "20" }
                    numericField(primitiveKind == 0 ? "Width X (mm)" : primitiveKind == 4 ? "Inner diameter (mm)" : "Diameter (mm)", text: $primitiveX)
                    if primitiveKind == 0 || primitiveKind == 4 {
                        numericField(primitiveKind == 4 ? "Tube diameter (mm)" : "Depth Y (mm)", text: $primitiveY)
                    }
                    if primitiveKind != 2 && primitiveKind != 4 { numericField("Height Z (mm)", text: $primitiveZ) }
                    Button("Add to plate") {
                        guard let x = Float(primitiveX), let y = Float(primitiveY), let z = Float(primitiveZ),
                              [x, y, z].allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 10000 }) else {
                            documents.errorMessage = "Enter dimensions between 0 and 10000 mm."; return
                        }
                        if engine.addPrimitive(kind: primitiveKind, x: x, y: y, z: z) {
                            mainTab = .prepare; fitCameraRequest = .init(); showModelLibrary = false
                        } else { documents.errorMessage = engine.lastMessage }
                    }.accessibilityIdentifier("add-primitive")
                }
                Section("3D text") {
                    TextField("Text", text: $embossText, axis: .vertical)
                        .lineLimit(2...5)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    numericField("Font height (mm)", text: $embossFontHeight)
                    numericField("Thickness (mm)", text: $embossThickness)
                    if !embossError.isEmpty { Text(embossError).font(.caption).foregroundStyle(.red) }
                    Button("Add text") {
                        guard let height = Float(embossFontHeight.replacingOccurrences(of: ",", with: ".")),
                              let thickness = Float(embossThickness.replacingOccurrences(of: ",", with: ".")) else {
                            embossError = String(localized: "Enter a positive font height and thickness")
                            return
                        }
                        embossError = ""
                        Task { @MainActor in
                            if await engine.addText(embossText, fontHeight: height, thickness: thickness) {
                                mainTab = .prepare
                                fitCameraRequest = .init()
                                status = engine.lastMessage
                                showModelLibrary = false
                            } else {
                                embossError = engine.lastMessage
                            }
                        }
                    }.accessibilityIdentifier("add-3d-text")
                }
                Section("Handy models") {
                    ForEach(Array(handyModels.enumerated()), id: \.offset) { _, model in
                        Button(model.0) {
                            showModelLibrary = false
                            Task { @MainActor in
                                for file in model.1 {
                                    guard let root = Bundle.main.resourceURL else { return }
                                    let url = root.appendingPathComponent("handy_models").appendingPathComponent(file)
                                    guard await engine.loadDocumentModel(url: url, append: true, includeSettings: false) else {
                                        documents.errorMessage = engine.lastMessage; return
                                    }
                                }
                                let preferences = UserDefaults.standard
                                let spacing = preferences.double(forKey: "orca.arrange.spacing")
                                let rotate = preferences.bool(forKey: "orca.arrange.allowRotation")
                                let align = (preferences.object(forKey: "orca.arrange.alignToY") as? Bool)
                                    ?? (engine.getOption("printer_structure") == "i3")
                                let placed = await engine.arrange(spacing: (0...100).contains(spacing) ? Float(spacing) : 0,
                                                                  allowRotation: rotate, alignToY: !rotate && align)
                                if !placed { documents.errorMessage = engine.lastMessage }
                                mainTab = .prepare; fitCameraRequest = .init(); status = engine.lastMessage
                            }
                        }
                    }
                }
            }
            .disabled(engine.sessionBusy)
            .interactiveDismissDisabled(engine.sessionBusy)
            .navigationTitle("Add model").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { showModelLibrary = false }.disabled(engine.sessionBusy)
                }
            }
        })
    }

    private func numericField(_ title: String, text: Binding<String>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField(title, text: text).multilineTextAlignment(.trailing)
                .keyboardType(.numbersAndPunctuation).frame(maxWidth: 110)
                .textFieldStyle(.roundedBorder)
        }
    }

    @ViewBuilder
    private var transformTargetPicker: some View {
        let index = engine.selectedObjectIndex
        if engine.objectInstanceCounts.indices.contains(index) {
            let copies = engine.objectInstanceCounts[index]
            let parts = engine.modelPartNames(object: index)
            if copies > 1 || parts.count > 1 {
                Picker("Apply to", selection: $transformTarget) {
                    Text(copies > 1 ? "All copies" : "Whole object").tag(OrcaEngine.TransformTarget.object)
                    if copies > 1 && gizmoMode != .scale {
                        ForEach(0..<copies, id: \.self) { copy in
                            Text("Copy \(copy + 1)").tag(OrcaEngine.TransformTarget.copy(copy))
                        }
                    }
                    if parts.count > 1 {
                        ForEach(Array(parts.enumerated()), id: \.offset) { item in
                            Text("Part \(item.offset + 1) · \(item.element)").tag(OrcaEngine.TransformTarget.part(item.offset))
                        }
                    }
                }
                .accessibilityIdentifier("transform-target")
                if case .part = transformTarget {
                    Text("Edit this part in object coordinates. All copies share the change.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if copies > 1 {
                    Text("Copies can move on the bed or turn around Z separately. They share height, tilt and size.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func applyNumericTransform(_ operation: OrcaEngine.NumericTransform) {
        if engine.applyTransform(operation, target: transformTarget) {
            status = engine.lastMessage
            showPlateInspector = false
        } else {
            operationError = engine.lastMessage
        }
    }

    private var transformEditor: AnyView {
        AnyView(VStack(alignment: .leading, spacing: 12) {
            Text("Transform selection").font(.headline)
            Text(engine.allObjectsSelected ? "All objects" : engine.objectNames.indices.contains(engine.selectedObjectIndex) ? engine.objectNames[engine.selectedObjectIndex] : "Select an object or choose All")
                .font(.caption).foregroundStyle(.secondary)
            Picker("Transform", selection: Binding(get: { [.move, .rotate, .scale].contains(gizmoMode) ? gizmoMode : .move }, set: { gizmoMode = $0 })) {
                Text("Move").tag(GizmoMode.move)
                Text("Rotate").tag(GizmoMode.rotate)
                Text("Scale").tag(GizmoMode.scale)
            }.pickerStyle(.segmented)
                .onChange(of: gizmoMode) { mode in
                    if mode == .move { plateTouchMode = .move }
                    if mode == .rotate { plateTouchMode = .rotate }
                    if mode == .scale {
                        plateTouchMode = .scale
                        if transformTarget.isCopy { transformTarget = .object }
                    }
                }
            transformTargetPicker
            if transformTarget != .object {
                Menu("Edit selection") { modelClipboardMenuItems(target: transformTarget) }
            }
            if gizmoMode == .scale {
                Toggle("Uniform scale", isOn: $uniformScale)
                numericField(uniformScale ? "Scale (%)" : "X scale (%)", text: $scaleX)
                if !uniformScale {
                    numericField("Y scale (%)", text: $scaleY)
                    numericField("Z scale (%)", text: $scaleZ)
                }
                Text("Relative to current size, along the object's local axes.").font(.caption).foregroundStyle(.secondary)
                Button("Apply scale") {
                    let values = uniformScale ? [scaleX, scaleX, scaleX] : [scaleX, scaleY, scaleZ]
                    let factors = values.compactMap { Float($0) }
                    guard factors.count == 3, factors.allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 10000 }) else {
                        documents.errorMessage = "Enter scale percentages between 0 and 10000."; return
                    }
                    applyNumericTransform(.scale(factors[0] / 100, factors[1] / 100, factors[2] / 100))
                }.accessibilityIdentifier("apply-scale")
            } else if gizmoMode == .rotate {
                if transformTarget.isCopy {
                    Text("Rotation axis · Z")
                } else {
                    Picker("Axis", selection: $rotationAxis) { Text("X").tag(0); Text("Y").tag(1); Text("Z").tag(2) }
                        .pickerStyle(.segmented)
                }
                numericField("Rotation (degrees)", text: $rotateAmount)
                Button("Apply rotation") {
                    guard let angle = Float(rotateAmount), angle.isFinite else { documents.errorMessage = "Enter a valid angle."; return }
                    applyNumericTransform(.rotate(transformTarget.isCopy ? 2 : rotationAxis, angle))
                }
            } else {
                numericField("Move X (mm)", text: $moveX)
                numericField("Move Y (mm)", text: $moveY)
                if !transformTarget.isCopy { numericField("Move Z (mm)", text: $moveZ) }
                Button("Apply move") {
                    let values = [moveX, moveY, transformTarget.isCopy ? "0" : moveZ].compactMap { Float($0) }
                    guard values.count == 3, values.allSatisfy({ $0.isFinite }) else { documents.errorMessage = "Enter valid distances."; return }
                    applyNumericTransform(.move(values[0], values[1], values[2]))
                }
            }
        }
        .disabled(!engine.hasObjectSelection || engine.sessionBusy || engine.sliceRunning || engine.presetsLoading)
        .onChange(of: engine.meshRevision) { _ in transformTarget = .object }
        .onChange(of: engine.selectedObjectIndex) { _ in transformTarget = .object }
        .onDisappear { transformTarget = .object })
    }

    @ViewBuilder
    private func modelClipboardMenuItems(target: OrcaEngine.TransformTarget = .object) -> some View {
        let busy = isSlicing || engine.sessionBusy || engine.sliceRunning || engine.presetsLoading
        Button { editModelClipboard(.cut, target: target) } label: {
            Label("Cut", systemImage: "scissors")
        }
        .disabled(busy || !engine.hasObjectSelection)
        .accessibilityIdentifier("cut-model-selection")
        Button { editModelClipboard(.copy, target: target) } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }
        .disabled(busy || !engine.hasObjectSelection)
        .accessibilityIdentifier("copy-model-selection")
        Button { editModelClipboard(.paste, target: target) } label: {
            Label("Paste", systemImage: "clipboard")
        }
        .disabled(busy || !engine.canPasteModel)
        .accessibilityIdentifier("paste-model-selection")
    }

    private func editModelClipboard(_ action: OrcaEngine.ModelClipboardAction, target: OrcaEngine.TransformTarget) {
        Task { @MainActor in
            if await engine.editModelClipboard(action, target: target) {
                status = engine.lastMessage
            } else {
                operationError = engine.lastMessage
            }
        }
    }

    private func openCloneSelection() {
        guard engine.hasObjectSelection, !isSlicing, !engine.sessionBusy, !engine.sliceRunning, !engine.presetsLoading else { return }
        let object = engine.selectedObjectIndex
        let name = engine.objectNames.indices.contains(object) ? engine.objectNames[object] : String(localized: "All objects on this plate")
        selectWorkspace(.prepare)
        chooseGizmo(.select)
        cloneSelection = CloneSelectionTarget(object: object, name: name, plate: engine.currentPlateIndex, revision: engine.meshRevision)
    }

    private var objectPickerRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                objectChip(title: "All", selected: engine.allObjectsSelected) {
                    engine.selectAllObjects(); status = engine.lastMessage
                }
                ForEach(Array(engine.objectNames.enumerated()), id: \.offset) { i, name in
                    objectChip(title: name, selected: engine.selectedObjectIndex == i) {
                        engine.selectedObjectIndex = i
                    }
                }
                toolChip("Duplicate", "plus.square.on.square") {
                    Task { @MainActor in
                        if await engine.duplicateSelected() == false { operationError = engine.lastMessage }
                        status = engine.lastMessage
                    }
                }
                .disabled(!engine.hasObjectSelection)
                toolChip("Copies", "square.stack.3d.up") { showMeshTools = true }
                    .disabled(!engine.objectNames.indices.contains(engine.selectedObjectIndex))
                toolChip("Delete", "trash") {
                    Task { @MainActor in
                        if await engine.deleteSelected() == false { operationError = engine.lastMessage }
                        status = engine.lastMessage
                    }
                }
                .disabled(!engine.hasObjectSelection)
                toolChip("Clear", "xmark.rectangle") {
                    Task { @MainActor in
                        if await engine.clearPlateWithUndo() == false { operationError = engine.lastMessage }
                        status = engine.lastMessage
                    }
                }
                .disabled(!engine.hasModel)
            }
        }
    }

    private func objectChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(selected ? OrcaTheme.accent.opacity(0.25) : OrcaTheme.elevated)
                .foregroundStyle(selected ? OrcaTheme.accent : OrcaTheme.text)
                .clipShape(Capsule())
                .overlay(
                    Capsule().stroke(selected ? OrcaTheme.accent : Color.clear, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    private var copiesMenu: some View {
        let index = engine.selectedObjectIndex
        let count = engine.objectInstanceCounts.indices.contains(index) ? engine.objectInstanceCounts[index] : 0
        return Menu {
            Button("Add instance") { setObjectCopies(count + 1) }.disabled(count >= 1000)
            Button("Fewer instances") { setObjectCopies(count - 1) }.disabled(count < 1)
            Button("Set number of copies…") { showMeshTools = true }
        } label: {
            Label("Copies", systemImage: "square.stack.3d.up")
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12).padding(.vertical, 8)
                .foregroundStyle(OrcaTheme.text).background(OrcaTheme.elevated, in: Capsule())
        }
        .disabled(!engine.objectNames.indices.contains(index) || engine.sessionBusy || engine.sliceRunning || engine.presetsLoading)
        .accessibilityIdentifier("object-copies-menu")
    }

    private func setObjectCopies(_ count: Int) {
        Task { @MainActor in
            if await engine.editMesh(.copies(count)) == false { operationError = engine.lastMessage }
            status = engine.lastMessage
        }
    }

    private var plateTabsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(0..<engine.plateCount, id: \.self) { i in
                    Button {
                        performPlateChange { await engine.selectPlate(i) }
                    } label: {
                        Text("Plate \(i + 1)")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                engine.currentPlateIndex == i
                                    ? OrcaTheme.accent.opacity(0.25)
                                    : OrcaTheme.elevated
                            )
                            .foregroundStyle(
                                engine.currentPlateIndex == i ? OrcaTheme.accent : OrcaTheme.text
                            )
                            .clipShape(Capsule())
                            .overlay(
                                Capsule().stroke(
                                    engine.currentPlateIndex == i ? OrcaTheme.accent : Color.clear,
                                    lineWidth: 1
                                )
                            )
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    performPlateChange { await engine.addPlate() }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .bold))
                        .padding(8)
                        .background(OrcaTheme.elevated)
                        .foregroundStyle(OrcaTheme.accent)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add plate")
                Button {
                    performPlateChange { await engine.duplicateCurrentPlate() }
                } label: {
                    Label("Duplicate plate", systemImage: "plus.square.on.square")
                        .frame(minHeight: 36)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("duplicate-plate")
                if engine.plateCount > 1 {
                    Button("Slice all") {
                        showPlateInspector = false
                        sliceAll()
                    }
                    .buttonStyle(.bordered)
                    Button {
                        confirmPlateDeletion = true
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 12, weight: .bold))
                            .padding(8)
                            .background(OrcaTheme.elevated)
                            .foregroundStyle(OrcaTheme.danger)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove plate")
                    .confirmationDialog("Remove plate \(engine.currentPlateIndex + 1) and its history?",
                                        isPresented: $confirmPlateDeletion, titleVisibility: .visible) {
                        Button("Remove plate", role: .destructive) {
                            performPlateChange { await engine.removeCurrentPlate() }
                        }
                    }
                }
            }
        }
        .disabled(engine.sessionBusy || engine.sliceRunning || engine.presetsLoading)
    }

    private func performPlateChange(_ change: @escaping @MainActor () async -> Bool) {
        Task { @MainActor in
            if await change() {
                moveMode = false
                plateTouchMode = .orbit
                gizmoMode = .select
                fitCameraRequest = .init()
                syncProcessFieldsFromEngine()
            } else {
                documents.errorMessage = engine.lastMessage
            }
            status = engine.lastMessage
        }
    }

    private func openAssembly() {
        guard !workspaceActionBusy else { return }
        guard let snapshot = engine.assemblySnapshot() else {
            status = String(localized: "No solid parts are available for Assembly View.")
            return
        }
        assembly = snapshot
    }

    private var plateToolsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                toolChip(
                    "Drag",
                    "hand.draw",
                    selected: moveMode
                ) {
                    closePlaneCut()
                    moveMode.toggle()
                    plateTouchMode = moveMode ? .move : .orbit
                    status = moveMode
                        ? "Move mode: drag on plate (orbit off)"
                        : "Orbit camera"
                }
                // Desktop gizmo strip (wx GLGizmos)
                ForEach(GizmoMode.allCases, id: \.self) { mode in
                    toolChip(mode.rawValue, gizmoIcon(mode), selected: gizmoMode == mode) {
                        chooseGizmo(mode)
                    }.disabled(mode == .cut && !engine.objectNames.indices.contains(engine.selectedObjectIndex))
                }
                if gizmoMode == .rotate {
                    toolChip("↺ Z45", "rotate.left") {
                        engine.rotateZ(degrees: -45); status = engine.lastMessage
                    }
                    toolChip("↻ Z45", "rotate.right") {
                        engine.rotateZ(degrees: 45); status = engine.lastMessage
                    }
                }
                if gizmoMode == .scale {
                    toolChip("×0.9", "minus.magnifyingglass") {
                        engine.scale(factor: 0.9); status = engine.lastMessage
                    }
                    toolChip("×1.1", "plus.magnifyingglass") {
                        engine.scale(factor: 1.1); status = engine.lastMessage
                    }
                }
                if gizmoMode == .paintBrimEars {
                    brimEarToolChips
                }
                toolChip("Center", "scope") { engine.centerOnBed(); status = engine.lastMessage }
                toolChip("Arrange", "square.grid.2x2", selected: showArrangeOptions) {
                    showArrangeOptions = true
                }
                .disabled(!engine.hasModel || engine.sessionBusy || engine.sliceRunning || engine.presetsLoading)
                .accessibilityIdentifier("arrange-options")
                .accessibilityHint("Choose spacing and rotation for the current plate.")
                .popover(isPresented: $showArrangeOptions) {
                    arrangeControls
                }
                toolChip("Deselect", "xmark.circle") {
                    engine.clearSelection(); status = engine.lastMessage
                }
                toolChip(
                    engine.explodeFactor > 0.001 ? "Restore on bed" : "Spread on bed",
                    engine.explodeFactor > 0.001
                        ? "arrow.down.forward.and.arrow.up.backward"
                        : "arrow.up.backward.and.arrow.down.forward",
                    selected: engine.explodeFactor > 0.001
                ) {
                    let sp = Float(explodeSpacing) ?? 20
                    if engine.explodeFactor > 0.001 {
                        engine.explode(factor: 0, spacingMm: sp)
                    } else {
                        engine.explode(factor: 1.2, spacingMm: sp)
                    }
                    status = engine.lastMessage
                }
                if engine.explodeFactor > 0.001 {
                    toolChip("Spread farther", "plus.magnifyingglass") {
                        let sp = Float(explodeSpacing) ?? 20
                        engine.explode(factor: engine.explodeFactor + 0.5, spacingMm: sp)
                        status = engine.lastMessage
                    }
                }
                toolChip("Orient", "arrow.up.and.down.and.arrow.left.and.right") {
                    engine.autoOrient(); status = engine.lastMessage
                }
                toolChip("Fit bed", "arrow.down.right.and.arrow.up.left") {
                    engine.scaleToFit(); status = engine.lastMessage
                }
                toolChip("↺ Z", "rotate.left") { engine.rotateZ(degrees: -45); status = engine.lastMessage }
                toolChip("↻ Z", "rotate.right") { engine.rotateZ(degrees: 45); status = engine.lastMessage }
                toolChip("↺ X", "rotate.3d") { engine.rotate(axis: 0, degrees: -45); status = engine.lastMessage }
                toolChip("↻ Y", "rotate.3d") { engine.rotate(axis: 1, degrees: 45); status = engine.lastMessage }
                toolChip("Mirror X", "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                    engine.mirror(axis: 0); status = engine.lastMessage
                }
                toolChip("Mirror Y", "arrow.up.and.down.righttriangle.up.righttriangle.down") {
                    engine.mirror(axis: 1); status = engine.lastMessage
                }
                toolChip("×0.5", "minus.magnifyingglass") { engine.scale(factor: 0.5); status = engine.lastMessage }
                toolChip("×2", "plus.magnifyingglass") { engine.scale(factor: 2); status = engine.lastMessage }
                toolChip("←", "arrow.left") { engine.translate(dx: -10, dy: 0); status = engine.lastMessage }
                toolChip("→", "arrow.right") { engine.translate(dx: 10, dy: 0); status = engine.lastMessage }
                toolChip("↑", "arrow.up") { engine.translate(dx: 0, dy: 10); status = engine.lastMessage }
                toolChip("↓", "arrow.down") { engine.translate(dx: 0, dy: -10); status = engine.lastMessage }
            }
        }
    }

    private var activePlateTouchMode: PlateTouchMode {
        mainTab == .prepare ? plateTouchMode : (plateTouchMode == .pan ? .pan : .orbit)
    }

    private var previewAppearance: GCodePathGeometry.Appearance {
        let enabled = realisticView && realisticPreview
        return .init(glossy: enabled && realisticGloss, translucentFilaments: enabled && previewTranslucentFilaments)
    }

    private var plateStage: AnyView {
        AnyView(ZStack {
            PlateSceneView(
                mesh: engine.mesh,
                framingBounds: mainTab == .preview ? engine.previewBounds : nil,
                meshRevision: engine.meshRevision,
                objectMeshes: engine.objectMeshes,
                objectColors: engine.objectFilamentColors,
                paintedFilaments: engine.paintedFilaments,
                filamentColors: engine.projectDisplayColors,
                filamentPaintRevision: engine.filamentPaintRevision,
                collisionVolumePreview: showCollisionVolumes && mainTab == .prepare ? engine.collisionVolumePreview : nil,
                collisionVolumeRevision: engine.collisionVolumeRevision,
                selectedObjectIndex: engine.selectedObjectIndex,
                allowsWholePlateGestures: engine.allObjectsSelected,
                gcodeNode: engine.gcodePathNode,
                showGCode: mainTab == .preview,
                toolheadPosition: engine.previewToolheadPosition,
                toolheadMove: engine.previewToolheadMove,
                toolpathGeometry: engine.displayedGCodeGeometry,
                showToolhead: engine.previewShowToolMarker,
                smoothToolhead: engine.smoothToolheadMovement,
                imexToolheads: engine.previewIMEXToolheads,
                showIMEXFootprints: showIMEXToolheads,
                colorIMEXByFilament: engine.previewColorMode == .filament,
                toolheadEndMove: engine.previewMoveRange?.upperBound,
                showShell: engine.previewShowShell,
                bedSize: mainTab == .preview && engine.previewFromFile ? (engine.previewBedSize ?? engine.bedSize) : engine.bedSize,
                show3DNavigator: show3DNavigator,
                showAxes: showPlateAxes,
                showGridlines: showPlateGridlines,
                objectLabels: mainTab == .prepare && showPrepareLabels && gizmoMode == .select && !moveMode
                    ? engine.prepareObjectLabels : [],
                showOutline: mainTab == .prepare && showPrepareOutline,
                showWireframe: mainTab == .prepare && showPrepareWireframe,
                showXRay: mainTab == .prepare && showPrepareXRay,
                realisticView: realisticView && (mainTab == .prepare || realisticPreview),
                realisticShadowMode: realisticShadowMode,
                realisticOcclusion: realisticOcclusion,
                overhangSettings: viewportOverhangs,
                bedTexturePath: mainTab == .preview && engine.previewFromFile ? nil : engine.bedTexturePath,
                accent: UIColor(red: 0, green: 150 / 255, blue: 136 / 255, alpha: 1),
                touchMode: activePlateTouchMode,
                fitRequest: fitCameraRequest,
                cameraView: cameraView,
                projection: usePerspectiveCamera ? .perspective : .orthographic,
                onCameraView: { selectCameraView($0) },
                onOrbitBegin: {
                    usePerspectiveCamera = cameraViewPolicy.orbit(automatic: autoPerspective,
                        current: usePerspectiveCamera ? .perspective : .orthographic) == .perspective
                },
                rotationAxis: rotationAxis,
                onScaleCommit: { factor, index in
                    engine.scale(factor: factor, index: index)
                    status = engine.lastMessage
                },
                onRotateCommit: { degrees, index in
                    engine.rotate(axis: rotationAxis, degrees: degrees, index: index)
                    status = engine.lastMessage
                },
                measureMode: gizmoMode == .measure && mainTab == .prepare,
                measurement: measurement,
                paintMode: isPaintGizmo && mainTab == .prepare && engine.hasModel && !workspaceActionBusy,
                paintDirection: surfaceTool.isBrush && isFacetPaintGizmo ? paintDirection : .free,
                highlightSupportPaint: gizmoMode == .paintSupport && supportHighlight > 0,
                paintOverlay: currentPaintMask,
                paintOverlayColor: paintOverlayUIColor,
                cutPlane: gizmoMode == .cut && mainTab == .prepare ? planeCut?.preview : nil,
                onDragCommit: { dx, dy, objIdx in
                    // Use index captured at drag start — never rely on post-tap selection
                    let idx = objIdx >= 0 ? objIdx : nil
                    if let idx { engine.selectObject(at: idx) }
                    engine.translate(dx: dx, dy: dy, index: idx, recordUndo: true)
                    status = engine.lastMessage
                },
                onDragLive: { dx, dy in
                    status = String(format: "Drag Δ%.1f, %.1f mm", dx, dy)
                },
                onMeasurePick: { _ = measurement.add($0) },
                onPaintHit: { pt, isBegin in handlePaintHit(pt, isBegin: isBegin) },
                onSelectObject: { idx in
                    if idx < 0 {
                        engine.clearSelection()
                    } else {
                        // Only toggle-deselect on intentional re-tap (not after drag)
                        engine.selectObject(at: idx)
                    }
                    status = engine.lastMessage
                },
                layFaces: activePlateTouchMode == .layOnFace && !workspaceActionBusy &&
                    layFaces?.object == engine.selectedObjectIndex && layFaces?.revision == engine.meshRevision ? layFaces : nil,
                onLayTarget: requestLayFaces,
                onFacePick: { faces, normal in
                    guard !workspaceActionBusy, layFaces?.id == faces.id else { return }
                    Task { @MainActor in
                        guard activePlateTouchMode == .layOnFace, engine.selectedObjectIndex == faces.object,
                              engine.meshRevision == faces.revision, layFaces?.id == faces.id else { return }
                        if await engine.editMesh(.layOnFace(copy: faces.copy, normal: normal)) == false { operationError = engine.lastMessage }
                        status = engine.lastMessage
                    }
                },
                benchmarkSource: sceneBenchmarkSource
            )
            .overlay(alignment: .bottomLeading) {
                if mainTab != .device { viewportCameraControls }
            }
            .overlay(alignment: .topLeading) {
                if mainTab == .prepare, gizmoMode == .cut, let setup = Binding($planeCut) {
                    PlaneCutControls(setup: setup, close: closePlaneCut, apply: applyPlaneCut)
                        .disabled(engine.sessionBusy || engine.sliceRunning || engine.presetsLoading)
                        .padding(8)
                }
            }
            .overlay(alignment: .topTrailing) { previewCommandOverlay }
            .overlay(alignment: .bottom) {
                if mainTab != .device {
                    VStack(spacing: 4) {
                    HStack(spacing: 0) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            viewportPaintChips
                            ForEach(PlateTouchMode.allCases) { mode in
                                if mainTab == .prepare || mode == .orbit || mode == .pan {
                                    toolChip(mode.rawValue, mode.icon, selected: activePlateTouchMode == mode) {
                                        closePlaneCut()
                                        plateTouchMode = mode
                                        gizmoMode = mode == .move ? .move : mode == .rotate ? .rotate : mode == .scale ? .scale : mode == .layOnFace ? .layOnFace : .select
                                        moveMode = mode == .move
                                        engine.clearPaintOverlay()
                                    }
                                }
                            }
                            if mainTab == .prepare {
                                toolChip("Add", "plus") { showModelLibrary = true }.accessibilityIdentifier("model-library-shortcut")
                                toolChip("Transform", "slider.horizontal.3") { showPlateInspector = true }
                                copiesMenu
                                toolChip("Assembly", "cube.transparent.fill") { openAssembly() }
                                    .disabled(!engine.hasModel || workspaceActionBusy)
                                    .accessibilityIdentifier("assembly-view")
                                toolChip("Cut", "scissors", selected: gizmoMode == .cut) { chooseGizmo(.cut) }
                                    .disabled(!engine.objectNames.indices.contains(engine.selectedObjectIndex))
                                    .accessibilityIdentifier("plane-cut-shortcut")
                                toolChip("Mesh tools", "cube.transparent") { showMeshTools = true }
                                    .disabled(!engine.hasModel).accessibilityIdentifier("mesh-tools-shortcut")
                                toolChip("Layer height", "slider.vertical.3") { showLayerHeights = true }
                                    .disabled(!engine.objectNames.indices.contains(engine.selectedObjectIndex))
                                    .accessibilityIdentifier("layer-height-shortcut")
                            }
                        }.padding(8)
                    }.accessibilityIdentifier("viewport-tools")
                    if mainTab == .prepare { viewportPaintMenu }
                    modelInformationMenu
                    toolChip("Home", "house") { selectCameraView(.home) }
                        .accessibilityIdentifier("camera-home").padding(.trailing, 8)
                    }
                    if activePlateTouchMode == .rotate {
                        Picker("Rotation axis", selection: $rotationAxis) {
                            Text("X").tag(0)
                            Text("Y").tag(1)
                            Text("Z").tag(2)
                        }.pickerStyle(.segmented).padding(.horizontal, 8).padding(.bottom, 8)
                    }
                    }.background(.ultraThinMaterial).clipShape(RoundedRectangle(cornerRadius: 12)).padding(8)
                }
            }
            .overlay {
                if mainTab == .preview && engine.gcodeGeometry == nil {
                    VStack(spacing: 12) {
                        Image(systemName: "square.3.layers.3d").font(.largeTitle)
                        Text("Slice the plate to preview toolpaths")
                        Button("Slice plate", action: sliceNow).buttonStyle(.borderedProminent)
                            .disabled(!engine.hasModel || isSlicing)
                    }.padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .overlay(alignment: .topTrailing) {
                gizmoStatusBadges.padding(12)
                    .onChange(of: engine.meshRevision) { _ in
                        measurement.clear()
                        layFaces = nil
                        closePlaneCut()
                        refreshCurrentPaintOverlay()
                    }
                    .onChange(of: engine.selectedObjectIndex) { index in
                        if layFaces?.object != index { layFaces = nil }
                        closePlaneCut()
                    }
                    .onChange(of: activePlateTouchMode) { mode in
                        layFaces = nil
                        let index = engine.selectedObjectIndex
                        if mode == .layOnFace, engine.objectMeshes.indices.contains(index) {
                            requestLayFaces(object: index, triangle: 0)
                        }
                    }
                    .onChange(of: paintOverlaySelection) { _ in refreshCurrentPaintOverlay() }
                    .onChange(of: workspaceActionBusy) { busy in if !busy { refreshCurrentPaintOverlay() } }
                    .onChange(of: gizmoMode) { mode in
                        measurement.clear()
                        if mode != .cut { planeCut = nil }
                    }
            }
            .overlay {
                if mainTab == .device {
                    devicePlaceholder
                }
            }
        })
    }

    @ViewBuilder
    private var previewCommandOverlay: some View {
        if mainTab == .preview, showGCodeWindow, let source = engine.previewSource {
            GeometryReader { viewport in
                let location = source.location(at: engine.previewToolheadMove, upperZ: engine.previewMaxZ,
                    upperLayer: engine.previewLayers.count > 0 ? engine.previewLayers.upper + 1 : nil)
                PreviewGCodeWindow(source: source.file, location: location,
                    showsContext: viewport.size.height >= 320, close: { showGCodeWindow = false })
                    .id(source.file.id)
                    .frame(width: max(0, min(360, viewport.size.width - 16)))
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
    }

    private var modelInformationMenu: some View {
        Menu {
            if mainTab == .preview && engine.previewFromFile {
                if let url = engine.gcodeURL { Text(url.lastPathComponent) }
                Text("G-code preview")
            } else {
                if engine.hasModel && !engine.objectNames.isEmpty {
                    Button { showMeasurements = true } label: {
                        Label("Object information", systemImage: "ruler")
                    }
                    .disabled(engine.sessionBusy || engine.sliceRunning || engine.presetsLoading)
                    .accessibilityIdentifier("object-information")
                }
                if let name = engine.modelName { Text(name) }
                if !engine.boundsText.isEmpty { Text(engine.boundsText) }
                if !engine.selectedPrinter.isEmpty { Text(engine.selectedPrinter) }
            }
            if !status.isEmpty { Text(status) }
            Text(engine.lastSliceStatsText)
            Button("Fit model") { fitCameraRequest = .init() }
        } label: {
            Image(systemName: "info.circle").frame(width: 44, height: 44)
        }.accessibilityLabel(Text("Model and slice information"))
    }

    private var canFitSelection: Bool {
        !(mainTab == .preview && engine.previewFromFile) && engine.objectMeshes.indices.contains(engine.selectedObjectIndex)
    }

    private func selectCameraView(_ view: CameraPreset, fitting target: CameraFitRequest.Target = .content) {
        usePerspectiveCamera = cameraViewPolicy.select(view, automatic: autoPerspective,
            current: usePerspectiveCamera ? .perspective : .orthographic) == .perspective
        cameraView = view
        fitCameraRequest = .init(target)
    }

    private var projectionSelection: Binding<Bool> {
        Binding(get: { usePerspectiveCamera }, set: {
            cameraViewPolicy.reset()
            usePerspectiveCamera = $0
        })
    }

    private var automaticPerspectiveSelection: Binding<Bool> {
        Binding(get: { autoPerspective }, set: {
            cameraViewPolicy.reset()
            autoPerspective = $0
        })
    }

    private var cameraViewMenu: some View {
        Menu("View") { cameraViewMenuItems }.accessibilityIdentifier("camera-view-menu")
    }

    private var viewportCameraControls: some View {
        VStack(spacing: 6) {
            Menu { cameraViewMenuItems } label: { viewportCameraIcon("eye") }
                .accessibilityLabel("View controls")
                .accessibilityIdentifier("viewport-view-menu")
            if showZoomButton {
                Button { selectCameraView(.plate, fitting: canFitSelection ? .selection : .plate) } label: {
                    viewportCameraIcon("magnifyingglass")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Fit view")
                .accessibilityIdentifier("camera-fit-view")
            }
        }
        .padding(.leading, show3DNavigator ? PlateSceneView.navigationCubeSize + 12 : 8)
        .padding(.bottom, PlateSceneView.cameraControlsBottomInset)
    }

    private func viewportCameraIcon(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(OrcaTheme.text)
            .frame(width: 44, height: 44)
            .background(.ultraThinMaterial, in: Circle())
    }

    @ViewBuilder
    private var cameraViewMenuItems: some View {
        Section {
            Toggle("3D Navigator", isOn: $show3DNavigator)
            Toggle("Zoom button", isOn: $showZoomButton)
            Toggle("Axes", isOn: $showPlateAxes)
            Toggle("Gridlines", isOn: $showPlateGridlines)
            Toggle("Realistic View", isOn: $realisticView)
            if mainTab == .preview {
                Toggle("Enable in Preview", isOn: $realisticPreview)
                Toggle("Translucent filaments", isOn: $previewTranslucentFilaments)
                    .disabled(!realisticView || !realisticPreview)
                Toggle("Show G-code Window", isOn: $showGCodeWindow)
                    .disabled(engine.previewSource == nil)
                    .accessibilityIdentifier("preview-gcode-source")
            }
            if mainTab == .preview && engine.previewIMEXToolheads != nil {
                Toggle("Show IDEX/IQEX Toolhead", isOn: $showIMEXToolheads)
                    .accessibilityIdentifier("preview-imex-toolheads")
            }
            if mainTab == .preview && engine.gcodeGeometry?.beltFrame != nil {
                Toggle("Show raw G-code (belt only)", isOn: $engine.previewShowsRawBelt)
                    .accessibilityIdentifier("preview-belt-raw-gcode")
            }
        }
        Section {
            Toggle("Overhangs", isOn: $showPrepareOverhangs)
            Toggle("Outline", isOn: $showPrepareOutline)
            Toggle("Wireframe", isOn: $showPrepareWireframe)
            Toggle("X-Ray", isOn: $showPrepareXRay)
            Toggle("Show all collision volumes", isOn: $showCollisionVolumes)
                .accessibilityIdentifier("prepare-collision-volumes")
            Toggle("Labels", isOn: $showPrepareLabels)
        }
        .disabled(mainTab != .prepare)
        Section {
            Button("Fit plate") { fitCameraRequest = .init(.plate) }
            Button("Fit model") { fitCameraRequest = .init(.content) }
            Button("Fit selection") { fitCameraRequest = .init(.selection) }
                .disabled(!canFitSelection)
            Menu("Camera angle") {
                Button { selectCameraView(.home) } label: { Label("Home view", systemImage: "house") }
                ForEach(CameraPreset.allCases.filter { $0 != .home }, id: \.rawValue) { view in
                    Button("\(view.rawValue) view") { selectCameraView(view) }
                }
            }
        }
        Section {
            Picker("Projection", selection: projectionSelection) {
                Text("Perspective").tag(true)
                Text("Orthographic").tag(false)
            }
            Toggle("Auto Perspective", isOn: automaticPerspectiveSelection)
            Button("Reset window layout") { resetWorkspaceLayout() }
        }
    }

    private var currentPaintMask: PaintMask? {
        guard isPaintGizmo, mainTab == .prepare, paintOverlaySelection != nil,
              activePaintKind != .mmu, !workspaceActionBusy else { return nil }
        return engine.paintOverlayMesh
    }

    @ViewBuilder private var viewportPaintChips: some View {
        if mainTab == .prepare && isFacetPaintGizmo && engine.hasModel {
            paintToolChips.disabled(workspaceActionBusy)
        }
    }

    private var viewportPaintMenu: some View {
        Menu {
            ForEach([GizmoMode.paintSupport, .paintSeam, .paintMMU, .paintFuzzy], id: \.self) { mode in
                Button { chooseGizmo(mode) } label: { Label(mode.rawValue, systemImage: gizmoIcon(mode)) }
            }
            if isPaintGizmo {
                Button("Done painting") { chooseGizmo(.select) }
            }
        } label: {
            Image(systemName: isPaintGizmo ? gizmoIcon(gizmoMode) : "paintbrush.pointed")
                .frame(width: 44, height: 44)
        }
        .disabled(!engine.hasModel || workspaceActionBusy)
        .accessibilityLabel("Paint tools")
        .accessibilityIdentifier("viewport-paint-menu")
    }

    private var mmuPaletteButton: some View {
        let colors = engine.projectFilamentColors
        let current = selectedMMUFilament
        return Button { showMMUPalette = true } label: {
            HStack(spacing: 5) {
                FilamentSwatch(colors: engine.filamentSwatch(current - 1, colors: colors))
                    .frame(width: 18, height: 18)
                Text("Filament \(current)").font(.caption.weight(.semibold))
                Image(systemName: "chevron.down").font(.caption2)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("mmu-paint-palette")
        .accessibilityHint("Choose the filament to paint")
    }

    private var mmuPalette: some View {
        let colors = engine.projectFilamentColors
        let physical = engine.physicalFilamentIndices
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 8)], spacing: 8) {
                        ForEach(0..<min(colors.count, engine.maximumPaintFilaments), id: \.self) { index in
                            Button {
                                chooseMMUFilament(index)
                                showMMUPalette = false
                            } label: {
                                VStack(spacing: 6) {
                                    FilamentSwatch(colors: engine.filamentSwatch(index, colors: colors))
                                        .frame(height: 34)
                                    if physical.contains(index) {
                                        Text("Filament \(index + 1)").font(.caption)
                                    } else {
                                        Text("Mix \(index + 1)").font(.caption)
                                    }
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .tint(paintToolState != 0 && selectedMMUFilament == index + 1 ? OrcaTheme.accent : .secondary)
                            .accessibilityAddTraits(paintToolState != 0 && selectedMMUFilament == index + 1 ? .isSelected : [])
                            .accessibilityIdentifier("mmu-paint-filament-\(index + 1)")
                        }
                    }
                    if !physical.contains(selectedMMUFilament - 1) {
                        NavigationLink("Edit selected mix") {
                            MixedFilamentEditor(engine: engine, slot: selectedMMUFilament - 1)
                        }
                    }
                    NavigationLink("Add mixed filament…") {
                        MixedFilamentEditor(engine: engine, onAdded: chooseMMUFilament)
                    }
                    .disabled(physical.count < 2 || colors.count >= engine.maximumPaintFilaments)
                }
                .padding()
            }
            .navigationTitle("Paint filaments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showMMUPalette = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func chooseMMUFilament(_ index: Int) {
        guard index >= 0, index < engine.maximumPaintFilaments else { return }
        paintMMUExtruder = index + 1
        paintToolState = 1
        status = String(localized: "Paint with filament \(index + 1)")
    }

    @ViewBuilder
    private var supportsAngleFilter: Bool {
        gizmoMode == .paintSupport && (surfaceTool.isBrush || surfaceTool == .smartFill)
    }

    // Desktop get_highlight_angle_limit_deg includes the threshold itself.
    private var supportAngleLimit: Float { supportHighlight > 0 ? min(90, supportHighlight + 1) : 0 }

    private var viewportOverhangs: PrepareOverhangSettings? {
        guard mainTab == .prepare else { return nil }
        if gizmoMode == .paintSupport {
            guard supportAngleLimit > 0 else { return nil }
            return PrepareOverhangSettings(paintLimitDegrees: supportAngleLimit, up: supportUp)
        }
        return showPrepareOverhangs ? PrepareOverhangSettings(option: engine.getOption) : nil
    }

    private var supportPaintMenu: some View {
        Menu {
            Picker("Highlight overhangs", selection: $supportHighlight) {
                Text("Off").tag(Float(0))
                ForEach(1...90, id: \.self) { degrees in Text("\(degrees)°").tag(Float(degrees)) }
            }
            if supportsAngleFilter {
                Toggle("On highlighted overhangs only", isOn: $paintOnlyOverhangs)
                    .disabled(supportHighlight == 0)
            }
        } label: {
            Label(supportHighlight > 0 ? "Overhangs \(supportHighlight.formatted())°" : "Overhangs",
                  systemImage: supportsAngleFilter && paintOnlyOverhangs && supportHighlight > 0
                    ? "line.3.horizontal.decrease.circle.fill" : "angle").frame(minHeight: 44)
        }
        .accessibilityIdentifier("support-paint-overhangs")
    }

    private var paintToolChips: some View {
        Group {
            if gizmoMode == .paintMMU { mmuPaletteButton }
            Menu {
                Picker("Paint tool", selection: $surfaceTool) {
                    ForEach(OrcaEngine.SurfaceTool.allCases) { tool in Text(tool.label).tag(tool) }
                }
            } label: {
                Label(surfaceTool.label, systemImage: "paintbrush.pointed").frame(minHeight: 44)
            }
            .accessibilityIdentifier("surface-paint-tool")
            if gizmoMode == .paintSupport { supportPaintMenu }
            if surfaceTool.isBrush {
                Menu {
                    Picker("Radius", selection: $paintBrushRadius) {
                        ForEach([Float(0.5), 1, 2, 3, 4, 6, 8, 12, 16, 20], id: \.self) { radius in
                            Text("\(radius.formatted()) mm").tag(radius)
                        }
                    }
                } label: {
                    Label("\(paintBrushRadius.formatted()) mm", systemImage: "circle.dashed").frame(minHeight: 44)
                }
                Menu {
                    Picker("Stroke direction", selection: $paintDirection) {
                        ForEach(PaintDirection.allCases, id: \.self) { direction in
                            Text(direction.rawValue).tag(direction)
                        }
                    }
                } label: {
                    Label(paintDirection.rawValue, systemImage: "pencil.and.ruler").frame(minHeight: 44)
                }.accessibilityIdentifier("paint-direction")
            } else if surfaceTool.isFill {
                Menu {
                    Picker("Edge detection angle", selection: $surfaceAngle) {
                        ForEach([Float(0), 5, 10, 15, 20, 30, 45, 60, 75, 90, 120, 180], id: \.self) { angle in
                            Text("\(angle.formatted())°").tag(angle)
                        }
                    }
                } label: {
                    Label("\(surfaceAngle.formatted())°", systemImage: "angle").frame(minHeight: 44)
                }
            }
            if gizmoMode == .paintSupport || gizmoMode == .paintSeam {
                toolChip("Enforce", "plus.circle", selected: paintToolState == 1) {
                    paintToolState = 1; status = "Brush: enforcer"
                }
                toolChip("Block", "minus.circle", selected: paintToolState == 2) {
                    paintToolState = 2; status = "Brush: blocker"
                }
            } else if gizmoMode == .paintFuzzy {
                toolChip("Fuzzy", "scribble.variable", selected: paintToolState == 1) {
                    paintToolState = 1; status = "Brush: fuzzy skin"
                }
            }
            toolChip("Erase", "eraser", selected: paintToolState == 0) {
                paintToolState = 0; status = "Brush: erase"
            }
            toolChip("Fill object", "paintbrush.fill") {
                guard let kind = activePaintKind else { return }
                _ = engine.paintFill(kind: kind, state: currentPaintState)
                status = engine.lastMessage
            }.disabled(engine.paintTarget == nil)
            toolChip("Clear", "trash") {
                guard let kind = activePaintKind else { return }
                _ = engine.paintClear(kind: kind)
                status = engine.lastMessage
            }.disabled(engine.paintTarget == nil)
        }
    }

    @ViewBuilder
    private var brimEarToolChips: some View {
        Group {
            toolChip("Add", "plus.circle", selected: !brimEarErase) {
                brimEarErase = false
                status = "Brim ear: tap to place"
            }
            toolChip("Remove", "minus.circle", selected: brimEarErase) {
                brimEarErase = true
                status = "Brim ear: tap near marker to remove"
            }
            toolChip("R \(String(format: "%.0f", brimEarRadius))", "circle.dashed") {
                if brimEarRadius < 3 { brimEarRadius = 5 }
                else if brimEarRadius < 7 { brimEarRadius = 8 }
                else if brimEarRadius < 12 { brimEarRadius = 12 }
                else { brimEarRadius = 3 }
                status = String(format: "Brim ear radius %.0f mm", brimEarRadius)
            }
            toolChip("Clear", "trash") {
                _ = engine.brimEarClear()
                status = engine.lastMessage
            }
        }
    }

    private var gizmoStatusBadges: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if activePlateTouchMode == .layOnFace && mainTab == .prepare {
                Text(layFaces == nil ? String(localized: "Tap a copy to show its stable faces") :
                    String(localized: "Tap a highlighted face to place it on the bed · drag to orbit"))
                    .font(.caption).padding(8)
                    .background(.regularMaterial, in: Capsule())
            }
            if (moveMode || gizmoMode == .move) && mainTab == .prepare && engine.hasModel {
                Text("Move gizmo · orbit off")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(OrcaTheme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(OrcaTheme.panel.opacity(0.95))
                    .clipShape(Capsule())
            }
            if gizmoMode == .measure && mainTab == .prepare {
                MeasurementControls(measurement: $measurement, inches: $measurementInches)
            }
            if isPaintGizmo && mainTab == .prepare {
                let fallback: String = {
                    if gizmoMode == .paintBrimEars {
                        return "Brim ears · \(engine.brimEarCount) · r=\(String(format: "%.0f", brimEarRadius)) mm"
                    }
                    return "\(gizmoMode.rawValue) · \(surfaceTool.label)"
                }()
                Text(engine.paintStatsText.isEmpty ? fallback : engine.paintStatsText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(OrcaTheme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(OrcaTheme.panel.opacity(0.95))
                    .clipShape(Capsule())
            }
        }
    }

    private func handlePaintHit(_ hit: PlateSceneView.PaintHit, isBegin: Bool) {
        let pt = hit.point
        if gizmoMode == .paintBrimEars {
            // Point markers: only act on stroke begin (tap), not drag samples
            guard isBegin else { return }
            if brimEarErase {
                _ = engine.brimEarRemoveNearest(x: pt.x, y: pt.y, maxDistMm: max(brimEarRadius * 2, 8))
            } else {
                _ = engine.brimEarAdd(x: pt.x, y: pt.y, radiusMm: brimEarRadius)
            }
            status = engine.lastMessage
            return
        }
        guard let kind = activePaintKind, isBegin || !surfaceTool.isFill else { return }
        if isBegin { paintStrokeNeedsUndo = true }
        let result = engine.paintSurface(hit, kind: kind, state: currentPaintState, tool: surfaceTool,
            radius: paintBrushRadius, angle: surfaceAngle, recordUndo: paintStrokeNeedsUndo,
            highlight: supportsAngleFilter && paintOnlyOverhangs ? supportAngleLimit : 0, up: supportUp)
        if result >= 0 { paintStrokeNeedsUndo = false }
        if result != 0 { status = engine.lastMessage }
    }

    private func paintKind(for mode: GizmoMode) -> OrcaEngine.PaintKind? {
        switch mode {
        case .paintSupport: return .support
        case .paintSeam: return .seam
        case .paintMMU: return .mmu
        case .paintFuzzy: return .fuzzy
        default: return nil
        }
    }

    private func gizmoIcon(_ mode: GizmoMode) -> String {
        switch mode {
        case .select: return "cursorarrow"
        case .move: return "arrow.up.and.down.and.arrow.left.and.right"
        case .rotate: return "rotate.3d"
        case .scale: return "arrow.up.left.and.arrow.down.right"
        case .layOnFace: return "cube.transparent"
        case .cut: return "scissors"
        case .measure: return "ruler"
        case .paintSupport: return "paintbrush.pointed"
        case .paintSeam: return "line.diagonal"
        case .paintMMU: return "paintpalette"
        case .paintFuzzy: return "scribble.variable"
        case .paintBrimEars: return "circle.bottomhalf.filled"
        }
    }

    private var selectedDracoBits: Int {
        dracoQuantizationBits.contains(dracoExportBits) ? dracoExportBits : 0
    }

    private var preferencesSheet: AnyView {
        AnyView(NavigationStack {
            List {
                Section("Appearance") {
                    Toggle("Dark mode (forced)", isOn: .constant(true))
                        .listRowBackground(OrcaTheme.panel)
                    labeled("Theme", "Orca desktop dark")
                }
                Section("3D view") {
                    Picker("Projection", selection: projectionSelection) {
                        Text("Perspective").tag(true)
                        Text("Orthographic").tag(false)
                    }
                    Toggle("Auto Perspective", isOn: automaticPerspectiveSelection)
            Button("Reset window layout") { resetWorkspaceLayout() }
                }
                Section("Realistic View") {
                    Toggle("Enable in Preview", isOn: $realisticPreview)
                    Toggle("SSAO ambient occlusion", isOn: $realisticOcclusion)
                    Picker("Shadows", selection: $realisticShadowMode) {
                        Text("Off").tag(PlateShadowMode.off)
                        Text("Static").tag(PlateShadowMode.fixed)
                        Text("Orbit").tag(PlateShadowMode.orbit)
                    }
                    Toggle("Glossy toolpaths", isOn: $realisticGloss)
                    Toggle("Translucent filaments", isOn: $previewTranslucentFilaments)
                    Text("Static keeps the light over the front left of the plate. Orbit moves it with the camera. Ambient occlusion darkens corners. Both effects can slow down large previews.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Setup") {
                    Button("Show setup wizard again") {
                        wizardRequestedFromPreferences = true
                        showPreferences = false
                    }
                    .foregroundStyle(OrcaTheme.accent)
                    .listRowBackground(OrcaTheme.panel)
                    Button("Export user presets (zip)") {
                        exportUserPresetsZip()
                    }
                    .foregroundStyle(OrcaTheme.accent)
                    .listRowBackground(OrcaTheme.panel)
                    if let url = presetBundleShareURL {
                        ShareLink(item: url) {
                            Label("Share \(url.lastPathComponent)", systemImage: "square.and.arrow.up")
                                .foregroundStyle(OrcaTheme.accent)
                        }
                        .listRowBackground(OrcaTheme.panel)
                    }
                }
                Section("Slicing defaults") {
                    labeled("Compatible filter", engine.compatibleOnly ? "On" : "Off")
                    Toggle("Compatible process/filament only", isOn: $engine.compatibleOnly)
                        .listRowBackground(OrcaTheme.panel)
                        .onChange(of: engine.compatibleOnly) { on in
                            engine.setCompatibleOnly(on)
                        }
                }
                Section {
                    Picker("Draco export quality", selection: Binding(get: { selectedDracoBits }, set: { dracoExportBits = $0 })) {
                        Text("Lossless").tag(0)
                        ForEach(dracoQuantizationBits, id: \.self) { bits in
                            Text("\(bits) bits").tag(bits)
                        }
                    }.pickerStyle(.navigationLink).accessibilityIdentifier("draco-export-quality")
                } header: {
                    Text("Export models")
                } footer: {
                    Text("Applies to both DRC exports. A lower bit depth can make smaller files and reduce geometric detail.")
                }
                Section("Paths") {
                    labeled("Data", "Documents/OrcaSlicer")
                    labeled("Profiles", "Bundle · profiles/")
                }
                Section("Engine") {
                    Text(engine.version)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(OrcaTheme.muted)
                        .listRowBackground(OrcaTheme.panel)
                }
            }
            .scrollContentBackground(.hidden)
            .background(OrcaTheme.bg)
            .navigationTitle("Preferences")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { showPreferences = false }
                        .foregroundStyle(OrcaTheme.accent)
                }
            }
        })
    }

    private var aboutSheet: AnyView {
        AnyView(NavigationStack {
            VStack(spacing: 16) {
                Image(systemName: "seal.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(OrcaTheme.accent)
                Text("OrcaSlicer")
                    .font(.title.bold())
                    .foregroundStyle(OrcaTheme.text)
                Text(engine.version)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(OrcaTheme.muted)
                    .multilineTextAlignment(.center)
                Text("Build \(Bundle.main.object(forInfoDictionaryKey: "OrcaBuildRevision") as? String ?? "development")")
                    .font(.caption.monospaced())
                Text("iOS shell (SwiftUI) · official libslic3r engine\nAGPL-3.0 · replaces desktop wxWidgets UI on mobile")
                    .font(.footnote)
                    .foregroundStyle(OrcaTheme.muted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                Spacer()
            }
            .padding(.top, 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(OrcaTheme.bg)
            .navigationTitle("About")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { showAbout = false }
                        .foregroundStyle(OrcaTheme.accent)
                }
            }
        })
    }

    private var objectSettingsSheet: AnyView {
        AnyView(ProcessSettingsBrowser(engine: engine, objects: true, onClose: { showObjectSettings = false }) {
            status = engine.lastMessage
        })
    }

    private func toolChip(
        _ title: String,
        _ systemImage: String,
        selected: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(selected ? OrcaTheme.accent.opacity(0.25) : OrcaTheme.elevated)
            .foregroundStyle(selected ? OrcaTheme.accent : OrcaTheme.text)
            .clipShape(Capsule())
            .overlay(
                Capsule().stroke(selected ? OrcaTheme.accent : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    @State private var layerEditor: OrcaEngine.LayerEditorContext?
    @State private var showLayerJump = false
    @State private var layerJumpText = ""
    private var upperPreviewLayer: Int { engine.previewLayers.upper }
    private var lowerPreviewLayer: Int { engine.previewLayers.lower }
    private var upperLayerBinding: Binding<Double> {
        Binding(get: { Double(upperPreviewLayer) }, set: { value in
            engine.changePreviewLayers { $0.selectUpper(Int(value.rounded())) }
        })
    }

    private func presentLayerJump() {
        layerJumpText = ""
        showLayerJump = true
    }

    private var previewLayerBar: some View {
        VStack(spacing: 2) {
            HStack {
                Button {
                    engine.pauseToolheadPlayback()
                    presentLayerJump()
                } label: {
                    Label("Layer \(upperPreviewLayer + 1) / \(engine.previewLayerHeights.count)", systemImage: "number")
                }
                .accessibilityIdentifier("preview-jump-to-layer")
                .accessibilityHint("Jump to layer")
                .alert("Jump to layer", isPresented: $showLayerJump) {
                    TextField("Layer number", text: $layerJumpText).keyboardType(.numberPad)
                    Button("Go") {
                        if let index = engine.previewLayers.index(for: layerJumpText) {
                            engine.changePreviewLayers { $0.selectUpper(index) }
                        }
                    }.disabled(engine.previewLayers.index(for: layerJumpText) == nil)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Enter a layer from 1 to \(engine.previewLayerHeights.count).")
                }
                Spacer()
                if let height = engine.previewUpperLayerHeight {
                    Text(String.localizedStringWithFormat("Z %.2f mm", height))
                    if !engine.previewFromFile && engine.hasModel && height > 0 {
                        let marked = engine.layerEvents.contains { abs($0.z - Double(height)) < 0.0001 }
                        Button {
                            engine.pauseToolheadPlayback()
                            layerEditor = engine.layerEditor()
                        } label: {
                            Image(systemName: marked ? "pencil.circle.fill" : "plus.circle")
                                .font(.title3).frame(width: 44, height: 36)
                        }
                        .accessibilityLabel(marked ? "Edit layer action" : "Add layer action")
                        .accessibilityIdentifier("preview-layer-action")
                    }
                }
            }.font(.caption.monospacedDigit())
            Slider(value: upperLayerBinding, in: 0...Double(max(1, engine.previewLayerHeights.count - 1)), step: 1)
                .disabled(engine.previewLayerHeights.count < 2).tint(OrcaTheme.accent)
                .accessibilityLabel("Upper preview layer")
        }
        .sheet(item: $layerEditor) { context in
            LayerActionSheet(engine: engine, context: context) { height in
                showPreviewControls = false
                startSlice(allPlates: false, returnToHeight: height)
            }
        }
    }

    // An in-workspace panel keeps all three main tabs reachable even at its
    // largest size. A modal large detent covered them on compact devices.
    private var previewControlsPanel: AnyView {
        AnyView(VStack(spacing: 0) {
            HStack {
                Text("Preview controls").font(.subheadline.weight(.semibold))
                Spacer()
                Button { showPreviewControls = false } label: { Image(systemName: "chevron.down").frame(width: 44, height: 44) }
                    .accessibilityLabel("Hide preview controls")
            }.padding(.horizontal, 16)
                .contentShape(Rectangle())
                .gesture(DragGesture().onEnded { if $0.translation.height > 35 { showPreviewControls = false } })
            ScrollView { layerScrubber }.accessibilityIdentifier("preview-controls-content")
        }.background(OrcaTheme.panel))
    }

    @State private var showMoveDetails = false

    private var toolpathScrubber: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let geometry = engine.gcodeGeometry {
                let range = engine.previewMoveRange ?? (0...0)
                let cursor = engine.previewToolheadMove ?? range.upperBound
                HStack {
                    Button {
                        showMoveDetails.toggle()
                    } label: {
                        Label("Toolhead position", systemImage: showMoveDetails ? "chevron.down" : "chevron.right")
                            .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityIdentifier("toolhead-details")
                    .accessibilityHint("Show or hide the current move properties")
                    Spacer()
                    Text("Move \((cursor + 1).formatted(.number.precision(.fractionLength(0...2)))) / \(geometry.moveCount)")
                        .font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
                }
                HStack(spacing: 8) {
                    Button { engine.stepToolhead(-1) } label: { Image(systemName: "backward.end.fill").frame(width: 44, height: 44) }
                        .accessibilityLabel("Previous toolpath move").disabled(cursor <= range.lowerBound)
                    ManualToolpathScrubber(value: Binding(
                        get: { cursor },
                        set: { engine.scrubToolhead(to: $0) }), range: range,
                        onEditingChanged: { engine.setToolheadScrubbing($0) })
                    Button { engine.stepToolhead(1) } label: { Image(systemName: "forward.end.fill").frame(width: 44, height: 44) }
                        .accessibilityLabel("Next toolpath move").disabled(cursor >= range.upperBound)
                }
                HStack {
                    Button {
                        if engine.previewPlaybackRunning { engine.pauseToolheadPlayback() }
                        else { engine.playToolhead() }
                    } label: {
                        Label(engine.previewPlaybackRunning ? "Pause" : "Play",
                              systemImage: engine.previewPlaybackRunning ? "pause.fill" : "play.fill")
                    }.accessibilityIdentifier("toolhead-playback").disabled(engine.previewMoveRange == nil)
                    Spacer()
                    Picker("Playback speed", selection: $engine.previewPlaybackRate) {
                        Text("1×").tag(1.0)
                        Text("10×").tag(10.0)
                        Text("100×").tag(100.0)
                    }.pickerStyle(.menu)
                }
                if showMoveDetails {
                    if let active = engine.previewToolheadMove, let position = engine.previewToolheadPosition,
                       let details = geometry.moveDetails(at: active) {
                        PreviewMoveDetails(segment: details.segment, length: details.length, position: position,
                            location: engine.previewSource?.location(at: active, upperZ: engine.previewMaxZ, upperLayer: nil))
                    } else {
                        Text("Drag the move slider or press Play to inspect the current move.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle("Smooth toolhead movement", isOn: $engine.smoothToolheadMovement)
                Button("Show complete toolpath") {
                    engine.resetPreviewSequence()
                }
            }
        }
    }

    private func previewVisibilityButton(_ name: String, visible: Bool, change: @escaping () -> Void) -> some View {
        Button(action: change) {
            Image(systemName: visible ? "eye" : "eye.slash").frame(width: 44, height: 44)
        }.buttonStyle(.plain)
            .foregroundStyle(visible ? OrcaTheme.accent : Color.secondary)
            .accessibilityLabel(visible ? Text("Hide \(name)") : Text("Show \(name)"))
    }

    private func massReadout(_ title: LocalizedStringKey, sample: PreviewMassTimeline.Sample,
                             geometry: GCodePathGeometry, color: Color) -> some View {
        let position = geometry.displayPoint(SCNVector3(sample.x, sample.y, sample.z))
        return VStack(alignment: .leading) {
            HStack {
                Circle().fill(color).frame(width: 10, height: 10)
                Text(title)
                Spacer()
                Text(String.localizedStringWithFormat("%.2f g", sample.grams))
            }
            Text(String.localizedStringWithFormat("X %.2f · Y %.2f · Z %.2f mm", position.x, position.y, position.z))
                .monospacedDigit().foregroundStyle(.secondary)
        }.font(.caption)
    }

    private func previewSwatchLabel(_ name: LocalizedStringKey, color: UIColor) -> some View {
        Label { Text(name) } icon: {
            Circle().fill(Color(uiColor: color))
                .overlay(Circle().stroke(.secondary, lineWidth: 1))
                .frame(width: 17, height: 17)
        }
    }

    private func lineTypeName(_ name: String) -> some View {
        Label { Text(name).lineLimit(2) } icon: {
            Circle().fill(Color(uiColor: GCodePathGeometry.color(for: name))).frame(width: 8, height: 8)
        }.gridColumnAlignment(.leading)
    }

    private func lineTypeMetrics(_ stats: GCodePreviewStatistics) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 0) {
            GridRow {
                Text("Line type").gridColumnAlignment(.leading)
                Text("Time")
                Text("%")
                Text("Usage")
                Color.clear.frame(width: 44, height: 1)
            }.fontWeight(.semibold).foregroundStyle(.secondary)
            ForEach(stats.roles) { role in
                GridRow {
                    lineTypeName(role.name)
                    Text(role.seconds > 0 ? GCodePreviewStatistics.duration(role.seconds) : "—")
                    Text(stats.percent(role.seconds))
                        .accessibilityLabel(Text("\(stats.percent(role.seconds)) percent"))
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(role.filament.lengthText)
                        Text(role.filament.weightText).foregroundStyle(.secondary)
                    }
                    previewVisibilityButton(role.name, visible: !engine.previewHiddenFeatures.contains(role.name)) {
                        if !engine.previewHiddenFeatures.insert(role.name).inserted { engine.previewHiddenFeatures.remove(role.name) }
                        engine.requestPreviewLayer()
                    }
                }
            }
            // Desktop places travel before the other non-extrusion events.
            ForEach(stats.moves.sorted { ($0.id == GCodePathGeometry.MoveKind.travel.rawValue ? 0 : $0.id) <
                                         ($1.id == GCodePathGeometry.MoveKind.travel.rawValue ? 0 : $1.id) }) { motion in
                if let kind = GCodePathGeometry.MoveKind(rawValue: motion.id) {
                    GridRow {
                        lineTypeName(kind.label)
                        Text(motion.seconds > 0 ? GCodePreviewStatistics.duration(motion.seconds) : "—")
                        Text(stats.percent(motion.seconds))
                            .accessibilityLabel(Text("\(stats.percent(motion.seconds)) percent"))
                        VStack(alignment: .trailing, spacing: 1) {
                            if motion.distanceMm > 0 { Text(motion.distanceText) }
                            Text(motion.count.formatted()).foregroundStyle(.secondary)
                        }
                        previewVisibilityButton(kind.label, visible: engine.previewEnabledMoves.contains(kind)) {
                            if !engine.previewEnabledMoves.insert(kind).inserted { engine.previewEnabledMoves.remove(kind) }
                            engine.requestPreviewLayer()
                        }
                    }
                }
            }
        }.font(.caption.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func previewEstimation(_ stats: GCodePreviewStatistics) -> some View {
        DisclosureGroup("Total estimation") {
            VStack(spacing: 6) {
                LabeledContent("Total filament", value: "\(stats.totalFilament.lengthText) · \(stats.totalFilament.weightText)")
                LabeledContent("Model filament", value: "\(stats.modelFilament.lengthText) · \(stats.modelFilament.weightText)")
                    .accessibilityIdentifier("preview-model-filament")
                LabeledContent("Cost", value: String.localizedStringWithFormat("%.2f", stats.cost))
                if stats.prepareSeconds > 0 {
                    LabeledContent("Prepare time", value: GCodePreviewStatistics.duration(stats.prepareSeconds))
                }
                LabeledContent("Model printing time", value: GCodePreviewStatistics.duration(max(0, stats.totalSeconds - stats.prepareSeconds)))
                LabeledContent("Total time", value: GCodePreviewStatistics.duration(stats.totalSeconds))
                    .accessibilityIdentifier("preview-estimated-duration")
            }.font(.subheadline.monospacedDigit()).padding(.vertical, 6)
        }.accessibilityIdentifier("preview-estimation")
    }

    private func previewFilamentUsage(_ filament: GCodePreviewStatistics.Filament) -> some View {
        VStack(spacing: 4) {
            LabeledContent("Used", value: "\(filament.total.lengthText) · \(filament.total.weightText)")
            if filament.support.meters > 0 || filament.flushed.meters > 0 || filament.tower.meters > 0 {
                LabeledContent("Model", value: "\(filament.model.lengthText) · \(filament.model.weightText)")
                if filament.support.meters > 0 { LabeledContent("Support", value: "\(filament.support.lengthText) · \(filament.support.weightText)") }
                if filament.flushed.meters > 0 { LabeledContent("Flushed", value: "\(filament.flushed.lengthText) · \(filament.flushed.weightText)") }
                if filament.tower.meters > 0 { LabeledContent("Tower", value: "\(filament.tower.lengthText) · \(filament.tower.weightText)") }
            }
        }.font(.caption.monospacedDigit()).padding(.leading, 16)
    }

    @ViewBuilder
    private var slicedPlateFiles: some View {
        if let archive = engine.previewArchive {
            HStack {
                Text(archive.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Spacer()
                Menu("Plate \(archive.selectedID)") {
                    ForEach(archive.plateIDs, id: \.self) { id in
                        Button("Plate \(id)") {
                            Task { @MainActor in
                                if await engine.loadSlicedArchive(url: archive.url, plateID: id) {
                                    fitCameraRequest = .init()
                                } else { operationError = engine.lastMessage }
                            }
                        }.disabled(id == archive.selectedID)
                    }
                }.disabled(archive.plateIDs.count < 2)
            }.accessibilityIdentifier("sliced-archive-plates")
        }
        if !engine.slicedPlates.isEmpty {
            DisclosureGroup("Sliced plates (\(engine.slicedPlates.count))") {
                let totals = engine.allPlateTotals
                let amount = GCodePreviewStatistics.Amount(meters: totals.meters, grams: totals.grams)
                VStack(spacing: 5) {
                    LabeledContent("Total time", value: GCodePreviewStatistics.duration(totals.seconds))
                    LabeledContent("Total filament", value: "\(amount.lengthText) · \(amount.weightText)")
                    LabeledContent("Cost", value: String.localizedStringWithFormat("%.2f", totals.cost))
                }
                .font(.subheadline.monospacedDigit())
                .accessibilityIdentifier("all-plates-estimation")
                ForEach(engine.slicedPlates) { file in
                    HStack {
                        Button {
                            Task { @MainActor in
                                if await engine.loadGCode(url: file.url) {
                                    fitCameraRequest = .init()
                                    showPreviewControls = false
                                } else {
                                    operationError = engine.lastMessage
                                }
                            }
                        } label: {
                            Label("Plate \(file.id + 1)", systemImage: file.url == engine.gcodeURL ? "checkmark.circle.fill" : "eye")
                        }
                        .disabled(file.url == engine.gcodeURL)
                        Spacer()
                        Text("\(file.layers) layers · \(GCodePreviewStatistics.duration(file.totals.seconds))")
                            .font(.caption).foregroundStyle(.secondary)
                        ShareLink(item: file.url) {
                            Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Export plate \(file.id + 1)")
                    }
                }
                Button { exportSlicedProject(allPlates: true) } label: {
                    Label("Export all sliced plates (.gcode.3mf)", systemImage: "shippingbox")
                }
                .accessibilityIdentifier("export-all-sliced-plates")
                if supportsSlicedPlateUpload {
                    slicedPlateUploadButton
                }
                ShareLink(items: engine.slicedPlates.map(\.url)) {
                    Label("Export all G-code files", systemImage: "square.and.arrow.up.on.square")
                }
            }
            .accessibilityIdentifier("sliced-plate-files")
        }
    }

    private var layerScrubber: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Color by").font(.subheadline.weight(.semibold))
                Spacer()
                Picker("Color by", selection: Binding(
                get: { engine.previewColorMode },
                set: { engine.previewColorMode = $0; engine.requestPreviewLayer() }
            )) {
                ForEach(GCodePathGeometry.ColorMode.allCases) { mode in Text(mode.label).tag(mode) }
            }.pickerStyle(.menu).labelsHidden()
            }

            slicedPlateFiles
            if engine.gcodeURL != nil && !engine.previewFromFile {
                Button { exportSlicedProject() } label: {
                    Label("Export sliced file (.gcode.3mf)", systemImage: "shippingbox")
                }.accessibilityIdentifier("export-sliced-project")
            }
            if engine.gcodeGeometry != nil {
                Button { exportPreviewToolpaths() } label: {
                    if exportingPreviewToolpaths {
                        Label("Exporting toolpaths…", systemImage: "hourglass")
                    } else {
                        Label("Export toolpaths as OBJ", systemImage: "square.and.arrow.up")
                    }
                }
                .disabled(!engine.canExportPreviewToolpaths || exportingPreviewToolpaths)
                .accessibilityIdentifier("export-toolpaths-obj")
            }
            if engine.gcodeGeometry == nil { Text("Slice the plate to preview toolpaths.") }
            else {
                if engine.previewFromFile, engine.previewArchive == nil, engine.slicedPlates.isEmpty, let url = engine.gcodeURL { Text(url.lastPathComponent).font(.headline) }
                Text(engine.lastSliceStatsText).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                if engine.previewIsReduced {
                    Text("Toolpaths are reduced to fit available memory.").font(.caption).foregroundStyle(.secondary)
                }
                toolpathScrubber
                if !engine.layerEvents.isEmpty {
                    DisclosureGroup("Layer actions (\(engine.layerEvents.count))") {
                        ForEach(engine.layerEvents) { event in
                            Button {
                                engine.pauseToolheadPlayback()
                                layerEditor = engine.layerEditor(at: event)
                            } label: {
                                LabeledContent(event.title, value: String.localizedStringWithFormat("Z %.3f mm", event.z))
                            }
                            .padding(.vertical, 6)
                        }
                    }
                }
                Toggle("Single layer", isOn: Binding(get: { engine.previewLayers.isolated }, set: { enabled in
                    engine.changePreviewLayers { $0.showOne(enabled) }
                })).accessibilityIdentifier("preview-single-layer")
                if !engine.previewLayers.isolated {
                    Text("Lower layer \(lowerPreviewLayer + 1)").font(.caption)
                    Slider(value: Binding(get: { Double(lowerPreviewLayer) }, set: { value in
                        engine.changePreviewLayers { $0.selectLower(Int(value.rounded())) }
                    }), in: 0...Double(max(1, engine.previewLayerHeights.count - 1)), step: 1)
                        .disabled(engine.previewLayerHeights.count < 2)
                        .accessibilityLabel("Lower preview layer")
                }
                Button("Show all layers") {
                    engine.resetPreviewSequence()
                    engine.changePreviewLayers { $0.showOne(false) }
                }
            }
            if engine.previewLightweight || (engine.gcodeGeometry?.moveCount ?? 0) > 250_000 {
                Text("Memory-saving preview · all toolpaths retained").font(.caption).foregroundStyle(.secondary)
            }
            if engine.previewBuilding {
                ProgressView("Updating toolpaths…").accessibilityIdentifier("preview-building")
            }
            if let geometry = engine.displayedGCodeGeometry {
                DisclosureGroup("Line types") {
                    HStack {
                        Button("All") { engine.previewHiddenFeatures = []; engine.requestPreviewLayer() }
                        Button("None") { engine.previewHiddenFeatures = Set(geometry.features); engine.requestPreviewLayer() }
                    }.buttonStyle(.bordered)
                    if let stats = engine.previewStatistics { lineTypeMetrics(stats) }
                    else {
                        ForEach(geometry.features, id: \.self) { feature in
                            Toggle(isOn: Binding(get: { !engine.previewHiddenFeatures.contains(feature) }, set: { visible in
                                if visible { engine.previewHiddenFeatures.remove(feature) }
                                else { engine.previewHiddenFeatures.insert(feature) }
                                engine.requestPreviewLayer()
                            })) {
                                lineTypeName(feature)
                            }
                        }
                    }
                }.accessibilityIdentifier("preview-line-types")
                if let stats = engine.previewStatistics { previewEstimation(stats) }
                DisclosureGroup("Options") {
                    if !engine.previewFromFile { Toggle("Model shell", isOn: $engine.previewShowShell) }
                    Toggle("Tool marker", isOn: Binding(get: { engine.previewShowToolMarker }, set: {
                        engine.previewShowToolMarker = $0; engine.requestPreviewLayer()
                    }))
                    Toggle("Center of mass", isOn: Binding(get: { engine.previewShowCenterOfGravity }, set: {
                        engine.previewShowCenterOfGravity = $0; engine.requestPreviewLayer()
                    }))
                    if engine.previewShowCenterOfGravity, let mass = geometry.plateMass {
                        if let final = mass.finished {
                            massReadout("Finished plate", sample: final, geometry: geometry, color: .pink)
                        }
                        if let partial = mass.partial(through: engine.previewMaxZ) {
                            massReadout("Printed through layer", sample: partial, geometry: geometry, color: .cyan)
                        }
                    }
                    ForEach(GCodePathGeometry.MoveKind.allCases.filter { $0 != .extrude }) { kind in
                        Toggle(kind.label, isOn: Binding(get: { engine.previewEnabledMoves.contains(kind) }, set: { visible in
                            if visible { engine.previewEnabledMoves.insert(kind) }
                            else { engine.previewEnabledMoves.remove(kind) }
                            engine.requestPreviewLayer()
                        }))
                    }
                }.accessibilityIdentifier("preview-options")
                DisclosureGroup("Filaments and tools") {
                    ForEach(geometry.toolIDs, id: \.self) { tool in
                        Toggle(isOn: Binding(get: { !engine.previewHiddenTools.contains(tool) }, set: { visible in
                            if visible { engine.previewHiddenTools.remove(tool) }
                            else { engine.previewHiddenTools.insert(tool) }
                            engine.requestPreviewLayer()
                        })) {
                            previewSwatchLabel("Tool \(tool + 1)",
                                color: geometry.toolSwatch(tool, translucent: previewAppearance.translucentFilaments))
                        }
                    }
                    ForEach(geometry.filamentIDs, id: \.self) { filament in
                        Toggle(isOn: Binding(get: { !engine.previewHiddenFilaments.contains(filament) }, set: { visible in
                            if visible { engine.previewHiddenFilaments.remove(filament) }
                            else { engine.previewHiddenFilaments.insert(filament) }
                            engine.requestPreviewLayer()
                        })) {
                            let color = geometry.filamentPalette[filament].map(GCodePathGeometry.filamentSwatch)
                            previewSwatchLabel("Filament \(filament + 1)", color: color ?? .secondaryLabel)
                        }
                    }
                    if let stats = engine.previewStatistics {
                        ForEach(stats.filaments) { filament in
                            Text("Filament \(filament.id + 1)").font(.caption.weight(.semibold))
                            previewFilamentUsage(filament)
                        }
                        LabeledContent("Filament changes", value: stats.filamentChanges.formatted())
                        LabeledContent("Tool changes", value: stats.toolChanges.formatted())
                    }
                }

            }

            if engine.previewColorMode.isNumeric, let geometry = engine.displayedGCodeGeometry {
                let range = geometry.colorRange(for: engine.previewColorMode)
                let unit = engine.previewColorMode.unit
                LinearGradient(colors: [Color(uiColor: GCodePathGeometry.gradientColor(t: 0)),
                    Color(uiColor: GCodePathGeometry.gradientColor(t: 0.25)),
                    Color(uiColor: GCodePathGeometry.gradientColor(t: 0.5)),
                    Color(uiColor: GCodePathGeometry.gradientColor(t: 0.75)),
                    Color(uiColor: GCodePathGeometry.gradientColor(t: 1))], startPoint: .leading, endPoint: .trailing)
                    .frame(height: 8).clipShape(Capsule())
                HStack {
                    Text(String(format: "%.2f %@", range.lowerBound, unit))
                    Spacer()
                    Text(String(format: "%.2f %@", range.upperBound, unit))
                }.font(.caption.monospacedDigit())
            }

            if !engine.lastAvgLayerTimeText.isEmpty {
                Text(engine.lastAvgLayerTimeText).font(.caption.monospaced()).foregroundStyle(OrcaTheme.muted)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(OrcaTheme.panel)
        .overlay(alignment: .top) {
            Rectangle().fill(OrcaTheme.border).frame(height: 1)
        }
    }

    @State private var topShells = "3"
    @State private var bottomShells = "3"
    @State private var supportOn = false
    @State private var brimType = "auto_brim"
    @State private var brimWidth = "5"
    @State private var supportType = "normal(auto)"
    @State private var wallGenerator = "arachne"
    @State private var seamPosition = "aligned"
    @State private var ironingType = "no ironing"
    @State private var infillPattern = "grid"
    @State private var outerWallSpeed = "60"
    @State private var sparseSpeed = "100"
    @State private var filamentDiameter = "1.75"
    @State private var printerSearch = ""
    @State private var processSearch = ""
    @State private var filamentSearch = ""
    @State private var vendorFilter = ""
    @State private var showPrinterPicker = false
    @State private var showProcessPicker = false
    @State private var showFilamentPicker = false
    @State private var filamentSlotForPicker = 0
    @State private var showAllSettings = false
    @State private var userProcessName = ""
    @State private var userFilamentName = ""
    @State private var cutZText = ""
    @State private var simplifyTargetFaces = ""
    @State private var cutPlaneTilt = "0" // degrees from horizontal about X
    @State private var booleanOtherText = ""
    // Calibration sheet fields
    @State private var temperatureMaterial: TemperatureCalibrationMaterial = .pla
    @State private var temperatureRange = CalibrationTowerRange(start: "230", end: "190", step: "5")
    @State private var temperatureResize = true
    @State private var calibPAKind: OrcaEngine.PressureAdvanceKind = .line
    @State private var calibPABowden = false
    @State private var calibPANumbered = true
    @State private var calibPASpeeds = ""
    @State private var calibPAAccelerations = ""
    @State private var calibPAStart = "0"
    @State private var calibPAEnd = "0.1"
    @State private var calibPAStep = "0.002"
    @State private var calibRetractStart = "0"
    @State private var calibRetractEnd = "2"
    @State private var calibRetractStep = "0.1"
    @State private var calibFlowPass = 1
    @State private var calibFlowLinear = true

    private struct CalibrationTowerRange {
        var start: String
        var end: String
        var step: String
    }

    private enum TemperatureCalibrationMaterial: String, CaseIterable {
        case pla = "PLA"
        case absAsa = "ABS/ASA"
        case petg = "PETG"
        case pctg = "PCTG"
        case tpu = "TPU"
        case paCF = "PA-CF"
        case petCF = "PET-CF"
        case custom = "Custom"

        var title: String { self == .custom ? String(localized: "Custom") : rawValue }

        var defaults: CalibrationTowerRange {
            let temperatures: (Int, Int)
            switch self {
            case .pla, .custom: temperatures = (230, 190)
            case .absAsa: temperatures = (270, 230)
            case .petg: temperatures = (250, 230)
            case .pctg: temperatures = (280, 240)
            case .tpu: temperatures = (240, 210)
            case .paCF, .petCF: temperatures = (320, 280)
            }
            return CalibrationTowerRange(start: String(temperatures.0), end: String(temperatures.1), step: "5")
        }
    }

    private var temperatureCalibrationSection: some View {
        Section {
            Picker("Filament type", selection: $temperatureMaterial) {
                ForEach(TemperatureCalibrationMaterial.allCases, id: \.self) { material in
                    Text(material.title).tag(material)
                }
            }
            .accessibilityIdentifier("calibration-temperature-material")
            .onChange(of: temperatureMaterial) { material in
                temperatureRange = material.defaults
                calibrationTowerError = nil
            }
            numericField(String(localized: "Start (°C)"), text: $temperatureRange.start)
            numericField(String(localized: "End (°C)"), text: $temperatureRange.end)
            numericField(String(localized: "Step (°C)"), text: $temperatureRange.step)
            Toggle("Auto-scale for nozzle", isOn: $temperatureResize)
            Button("Load temperature test") { loadTemperatureCalibration() }
                .accessibilityIdentifier("calibration-temperature")
        } header: {
            Text("Temperature tower")
        } footer: {
            Text("Use multiples of 5 °C and a step that divides the temperature range evenly. Each section is engraved with its target temperature.")
        }
    }

    private func loadTemperatureCalibration() {
        let range = temperatureRange
        guard let start = Int32(range.start.trimmingCharacters(in: .whitespacesAndNewlines)),
              let end = Int32(range.end.trimmingCharacters(in: .whitespacesAndNewlines)),
              let step = Int32(range.step.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            calibrationTowerError = String(localized: "Enter whole numbers for start, end, and step.")
            return
        }
        let resize = temperatureResize
        calibrationTowerError = nil
        Task { @MainActor in
            if await engine.prepareTemperatureTower(start: start, end: end, step: step, resize: resize) {
                status = engine.lastMessage
                showCalibration = false
                showProcess = false
                mainTab = .prepare
                fitCameraRequest = .init()
            } else {
                calibrationTowerError = engine.lastMessage
            }
        }
    }

    private struct CalibrationTowerConfirmation {
        let request: OrcaEngine.CalibrationTowerRequest
        let message: String
    }

    @State private var maxFlowRange = CalibrationTowerRange(start: "5", end: "20", step: "0.5")
    @State private var vfaRange = CalibrationTowerRange(start: "40", end: "200", step: "10")
    @State private var vfaResize = true
    @State private var vfaAutoAdjust = true
    @State private var calibrationTowerError: String?
    @State private var calibrationTowerConfirmation: CalibrationTowerConfirmation?

    private func calibrationTowerSection(_ kind: OrcaEngine.CalibrationTowerKind,
                                         range: Binding<CalibrationTowerRange>) -> some View {
        Section {
            numericField(String(localized: "Start (\(kind.unit))"), text: range.start)
            numericField(String(localized: "End (\(kind.unit))"), text: range.end)
            numericField(String(localized: "Step (\(kind.unit))"), text: range.step)
            if kind == .vfa {
                Toggle("Auto-scale for nozzle", isOn: $vfaResize)
                Toggle("Auto-adjust to max volumetric speed", isOn: $vfaAutoAdjust)
                    .disabled(!vfaResize)
            }
            Button("Load test tower") {
                let values = range.wrappedValue
                let parse = { (input: String) in
                    Double(input.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "."))
                }
                guard let start = parse(values.start), let end = parse(values.end), let step = parse(values.step),
                      [start, end, step].allSatisfy(\.isFinite) else {
                    calibrationTowerError = String(localized: "Enter a finite start, end, and step.")
                    return
                }
                loadCalibrationTower(.init(kind: kind, start: start, end: end, step: step,
                                           resize: kind == .maxFlow || vfaResize, autoAdjust: vfaAutoAdjust))
            }
            .accessibilityIdentifier(kind == .maxFlow ? "calibration-max-flow" : "calibration-vfa")
        } header: {
            Text(kind.title)
        }
    }

    private func loadCalibrationTower(_ request: OrcaEngine.CalibrationTowerRequest, acceptAdjustment: Bool = false) {
        calibrationTowerError = nil
        Task { @MainActor in
            switch await engine.prepareCalibrationTower(request, acceptAdjustment: acceptAdjustment) {
            case .prepared:
                status = engine.lastMessage
                showCalibration = false
                showProcess = false
                mainTab = .prepare
                fitCameraRequest = .init()
            case .confirm(let message):
                calibrationTowerConfirmation = CalibrationTowerConfirmation(request: request, message: message)
            case .failed:
                calibrationTowerError = engine.lastMessage
            }
        }
    }

    private struct MotionSweepRange {
        var start: String
        var end: String
    }

    @State private var motionKind: OrcaEngine.MotionCalibrationKind = .frequency
    @State private var motionModel: Int32 = 0
    @State private var motionShaper = ""
    @State private var motionFrequencyX = MotionSweepRange(start: "15", end: "110")
    @State private var motionFrequencyY = MotionSweepRange(start: "15", end: "110")
    @State private var motionFixedDamping = "0.15"
    @State private var motionDampingFrequencyX = "30"
    @State private var motionDampingFrequencyY = "30"
    @State private var motionDampingRange = MotionSweepRange(start: "0", end: "0.40")
    @State private var motionClassicCornering = MotionSweepRange(start: "1", end: "15")
    @State private var motionJunctionDeviation = MotionSweepRange(start: "0", end: "0.25")
    @State private var motionWarningRequest: OrcaEngine.MotionCalibrationRequest?

    private var motionCalibrationSection: some View {
        let capabilities = engine.motionCalibrationCapabilities()
        let isCornering = motionKind == .cornering
        let shaper = capabilities.shapers.contains(motionShaper) ? motionShaper : (capabilities.shapers.first ?? "")
        let model = !isCornering && motionModel == 2 ? 0 : motionModel
        let cornering = capabilities.cornering
        let supported = isCornering ? cornering != nil : !capabilities.shapers.isEmpty

        return Section {
            Picker("Test", selection: $motionKind) {
                ForEach(OrcaEngine.MotionCalibrationKind.allCases, id: \.self) { kind in
                    Text(kind.title).tag(kind)
                }
            }
            .accessibilityIdentifier("calibration-motion-kind")
            if supported {
                Picker("Test model", selection: Binding(get: { model }, set: { motionModel = $0 })) {
                    Text("Ringing Tower").tag(Int32(0))
                    Text("Fast Tower").tag(Int32(1))
                    if isCornering { Text("SCV-V2").tag(Int32(2)) }
                }
                if !isCornering {
                    Picker("Shaper", selection: Binding(get: { shaper }, set: { motionShaper = $0 })) {
                        ForEach(capabilities.shapers, id: \.self) { Text($0).tag($0) }
                    }
                }
                motionCalibrationFields(capabilities)
                Button("Load test tower") {
                    submitMotionCalibration(model: model, shaper: shaper, capabilities: capabilities)
                }
                .accessibilityIdentifier("calibration-motion-load")
                if isCornering {
                    Link("Cornering guide", destination: URL(string: "https://www.orcaslicer.com/wiki/cornering_calib")!)
                } else {
                    Link("Input shaping guide", destination: URL(string: "https://www.orcaslicer.com/wiki/input_shaping_calib")!)
                }
            } else if !engine.sessionBusy {
                Text(isCornering
                     ? String(localized: "Cornering sweeps are available for Klipper, Marlin and Repetier profiles.")
                     : String(localized: "Input shaping sweeps are available for Klipper, RepRapFirmware and Marlin 2 profiles."))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Motion calibration")
        } footer: {
            if supported {
                if let cornering, isCornering {
                    if cornering == .squareCornerVelocity || capabilities.firmware == "marlin2" {
                        Text("Disable input shaping on the printer before the cornering test.")
                    }
                } else {
                    switch capabilities.firmware {
                    case "klipper":
                        Text("Requires Klipper 0.9 or later with [input_shaper] configured.")
                    case "reprapfirmware":
                        Text("Requires RepRapFirmware 3.4 or later. Both axes share the same frequency.")
                    case "marlin2":
                        Text("Requires Marlin 2.1.2 or later with input shaping enabled in firmware. Fixed-time motion is unsupported.")
                    default:
                        EmptyView()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func motionCalibrationFields(_ capabilities: OrcaEngine.MotionCalibrationCapabilities) -> some View {
        switch motionKind {
        case .frequency:
            numericField(capabilities.sharedFrequency ? String(localized: "Start (Hz)") : String(localized: "X start (Hz)"),
                         text: $motionFrequencyX.start)
            numericField(capabilities.sharedFrequency ? String(localized: "End (Hz)") : String(localized: "X end (Hz)"),
                         text: $motionFrequencyX.end)
            if !capabilities.sharedFrequency {
                numericField(String(localized: "Y start (Hz)"), text: $motionFrequencyY.start)
                numericField(String(localized: "Y end (Hz)"), text: $motionFrequencyY.end)
            }
            numericField(String(localized: "Damping ratio"), text: $motionFixedDamping)
        case .damping:
            numericField(capabilities.sharedFrequency ? String(localized: "Frequency (Hz)") : String(localized: "X frequency (Hz)"),
                         text: $motionDampingFrequencyX)
            if !capabilities.sharedFrequency {
                numericField(String(localized: "Y frequency (Hz)"), text: $motionDampingFrequencyY)
            }
            numericField(String(localized: "Start damping ratio"), text: $motionDampingRange.start)
            numericField(String(localized: "End damping ratio"), text: $motionDampingRange.end)
        case .cornering:
            if let cornering = capabilities.cornering {
                let range = cornering == .junctionDeviation ? $motionJunctionDeviation : $motionClassicCornering
                LabeledContent("Motion setting", value: cornering.title)
                numericField(String(localized: "Start (\(cornering.unit))"), text: range.start)
                numericField(String(localized: "End (\(cornering.unit))"), text: range.end)
            }
        }
    }

    private func submitMotionCalibration(model: Int32, shaper: String, capabilities: OrcaEngine.MotionCalibrationCapabilities) {
        var request = OrcaEngine.MotionCalibrationRequest(kind: motionKind, model: model, shaper: shaper)
        let parse = { (input: String) in
            Double(input.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")) ?? .nan
        }
        switch motionKind {
        case .frequency:
            request.start = parse(motionFixedDamping)
            request.xStart = parse(motionFrequencyX.start)
            request.xEnd = parse(motionFrequencyX.end)
            request.yStart = capabilities.sharedFrequency ? request.xStart : parse(motionFrequencyY.start)
            request.yEnd = capabilities.sharedFrequency ? request.xEnd : parse(motionFrequencyY.end)
        case .damping:
            request.start = parse(motionDampingRange.start)
            request.end = parse(motionDampingRange.end)
            request.xStart = parse(motionDampingFrequencyX)
            request.yStart = capabilities.sharedFrequency ? request.xStart : parse(motionDampingFrequencyY)
        case .cornering:
            guard let cornering = capabilities.cornering else { return }
            let junction = cornering == .junctionDeviation
            let range = junction ? motionJunctionDeviation : motionClassicCornering
            request.start = parse(range.start)
            request.end = parse(range.end)
            if request.start >= 0, request.start < request.end,
               request.end > cornering.warningLimit, request.end <= (junction ? 0.3 : 100) {
                motionWarningRequest = request
                return
            }
        }
        loadMotionCalibration(request)
    }

    private func loadMotionCalibration(_ request: OrcaEngine.MotionCalibrationRequest) {
        calibrationTowerError = nil
        Task { @MainActor in
            if await engine.prepareMotionCalibration(request) {
                status = engine.lastMessage
                showCalibration = false
                showProcess = false
                mainTab = .prepare
                fitCameraRequest = .init()
            } else {
                calibrationTowerError = engine.lastMessage
            }
        }
    }

    private var pressureAdvanceSection: some View {
        let belt = engine.getOption("belt_printer") == "1"
        let kind = belt ? OrcaEngine.PressureAdvanceKind.tower : calibPAKind
        return Section {
            if belt {
                Text("Tower is the available pressure advance test for belt printers.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Method", selection: $calibPAKind) {
                    ForEach(OrcaEngine.PressureAdvanceKind.allCases, id: \.self) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .accessibilityIdentifier("calibration-pa-method")
                .onChange(of: calibPAKind) { resetPressureAdvanceRange($0) }
            }
            Picker("Extruder", selection: $calibPABowden) {
                Text("Direct drive").tag(false)
                Text("Bowden").tag(true)
            }
            .onChange(of: calibPABowden) { _ in resetPressureAdvanceRange(kind) }
            numericField(String(localized: "Start pressure advance"), text: $calibPAStart)
            numericField(String(localized: "End pressure advance"), text: $calibPAEnd)
            numericField(String(localized: "Step"), text: $calibPAStep)
            if kind == .line {
                Toggle("Print value labels", isOn: $calibPANumbered)
            }
            if kind == .pattern {
                TextField("Speeds in mm/s, comma-separated", text: $calibPASpeeds).keyboardType(.numbersAndPunctuation)
                TextField("Accelerations in mm/s², comma-separated", text: $calibPAAccelerations).keyboardType(.numbersAndPunctuation)
            }
            Button("Load pressure advance test") { loadPressureAdvance(kind) }
                .accessibilityIdentifier("calibration-pa-load")
            Link("Pressure advance guide", destination: URL(string: "https://www.orcaslicer.com/wiki/pressure_advance_calib")!)
        } header: {
            Text("Pressure advance")
        } footer: {
            if kind == .pattern {
                Text("Leave speeds and accelerations blank to use the profile defaults. Each combination needs space on the current plate.")
            }
        }
    }

    private func resetPressureAdvanceRange(_ kind: OrcaEngine.PressureAdvanceKind) {
        calibPAStart = "0"
        calibPAEnd = calibPABowden ? "1" : (kind == .pattern ? "0.08" : "0.1")
        calibPAStep = calibPABowden ? (kind == .pattern ? "0.05" : "0.02") : (kind == .pattern ? "0.005" : "0.002")
    }

    private func loadPressureAdvance(_ kind: OrcaEngine.PressureAdvanceKind) {
        let number = { (text: String) in
            Double(text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "."))
        }
        let list = { (text: String) -> [Double]? in
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.isEmpty { return [] }
            let items = cleaned.split(separator: ",", omittingEmptySubsequences: false)
            let parsed = items.compactMap { number(String($0)) }
            return parsed.count == items.count ? parsed : nil
        }
        guard let start = number(calibPAStart), let end = number(calibPAEnd), let step = number(calibPAStep),
              let speeds = list(kind == .pattern ? calibPASpeeds : ""),
              let accelerations = list(kind == .pattern ? calibPAAccelerations : "") else {
            calibrationTowerError = String(localized: "Enter a pressure advance range and valid optional speed and acceleration lists.")
            return
        }
        calibrationTowerError = nil
        let request = OrcaEngine.PressureAdvanceRequest(kind: kind, start: start, end: end, step: step,
            printNumbers: calibPANumbered, speeds: speeds, accelerations: accelerations)
        Task { @MainActor in
            if await engine.preparePressureAdvance(request) {
                status = engine.lastMessage
                showCalibration = false
                showProcess = false
                mainTab = .prepare
                fitCameraRequest = .init()
            } else {
                calibrationTowerError = engine.lastMessage
            }
        }
    }

    private var calibrationSheet: AnyView {
        AnyView(NavigationStack {
            List {
                if engine.calibMode != 0 {
                    Section {
                        Text(engine.calibSummary)
                            .foregroundStyle(OrcaTheme.accent)
                            .listRowBackground(OrcaTheme.panel)
                        Button(role: .destructive) {
                            _ = engine.clearCalib()
                            status = engine.lastMessage
                        } label: {
                            Text("Clear calibration mode")
                        }
                        .listRowBackground(OrcaTheme.panel)
                    } header: {
                        Text("Active")
                    }
                }

                temperatureCalibrationSection

                Section {
                    Toggle("Linear (YOLO) flow", isOn: $calibFlowLinear)
                        .tint(OrcaTheme.accent)
                        .listRowBackground(OrcaTheme.panel)
                    Picker("Pass", selection: $calibFlowPass) {
                        Text("Pass 1").tag(1)
                        Text("Pass 2 (fine)").tag(2)
                    }
                    .listRowBackground(OrcaTheme.panel)
                    Button {
                        if engine.prepareFlowRate(pass: calibFlowPass, linear: calibFlowLinear) {
                            status = engine.lastMessage
                            showCalibration = false
                            showProcess = false
                            mainTab = .prepare
                        } else {
                            status = engine.lastMessage
                        }
                    } label: {
                        Text("Load flow-rate test model")
                            .foregroundStyle(OrcaTheme.accent)
                    }
                    .listRowBackground(OrcaTheme.panel)
                } header: {
                    Text("Flow rate")
                } footer: {
                    Text("Official Orca LinearFlow / flowrate-test 3MF · objects use per-modifier print_flow_ratio.")
                        .font(.system(size: 11))
                }

                pressureAdvanceSection

                Section {
                    HStack {
                        Text("Start mm").foregroundStyle(OrcaTheme.muted)
                        TextField("0", text: $calibRetractStart)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(OrcaTheme.text)
                    }
                    .listRowBackground(OrcaTheme.panel)
                    HStack {
                        Text("End mm").foregroundStyle(OrcaTheme.muted)
                        TextField("2", text: $calibRetractEnd)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(OrcaTheme.text)
                    }
                    .listRowBackground(OrcaTheme.panel)
                    HStack {
                        Text("Step mm").foregroundStyle(OrcaTheme.muted)
                        TextField("0.1", text: $calibRetractStep)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(OrcaTheme.text)
                    }
                    .listRowBackground(OrcaTheme.panel)
                    Button {
                        let s = Double(calibRetractStart) ?? 0
                        let e = Double(calibRetractEnd) ?? 2
                        let st = Double(calibRetractStep) ?? 0.1
                        if engine.prepareRetraction(start: s, end: e, step: st) {
                            status = engine.lastMessage
                            showCalibration = false
                            showProcess = false
                            mainTab = .prepare
                        } else {
                            status = engine.lastMessage
                        }
                    } label: {
                        Text("Load retraction tower")
                            .foregroundStyle(OrcaTheme.accent)
                    }
                    .listRowBackground(OrcaTheme.panel)
                } header: {
                    Text("Retraction helper")
                } footer: {
                    Text("Official retraction_tower.drc · retraction length ramps with Z (Calib_Retraction_tower).")
                        .font(.system(size: 11))
                }

                calibrationTowerSection(.maxFlow, range: $maxFlowRange)
                calibrationTowerSection(.vfa, range: $vfaRange)
                motionCalibrationSection
                if let calibrationTowerError {
                    Section { Text(calibrationTowerError).foregroundStyle(.red) }
                }
                if engine.sessionBusy {
                    Section { ProgressView(engine.sessionBusyMessage) }
                }

                Section {
                    Link("Calibration guide", destination: URL(string: "https://www.orcaslicer.com/wiki/calibration_guide")!)
                        .accessibilityIdentifier("calibration-guide")
                    Text("After loading a calibration model: Slice → Preview → Device upload/print. Clear calibration before normal prints.")
                        .font(.system(size: 12))
                        .foregroundStyle(OrcaTheme.muted)
                        .listRowBackground(OrcaTheme.panel)
                }
            }
            .disabled(engine.sessionBusy)
            .interactiveDismissDisabled(engine.sessionBusy)
            .alert("VFA speed limit", isPresented: Binding(
                get: { calibrationTowerConfirmation != nil },
                set: { if !$0 { calibrationTowerConfirmation = nil } }
            ), presenting: calibrationTowerConfirmation) { confirmation in
                Button("Cancel", role: .cancel) { calibrationTowerConfirmation = nil }
                Button("Continue") {
                    calibrationTowerConfirmation = nil
                    loadCalibrationTower(confirmation.request, acceptAdjustment: true)
                }
            } message: { confirmation in
                Text(confirmation.message)
            }
            .confirmationDialog("High cornering value", isPresented: Binding(
                get: { motionWarningRequest != nil },
                set: { if !$0 { motionWarningRequest = nil } }
            ), titleVisibility: .visible, presenting: motionWarningRequest) { request in
                Button("Continue") {
                    motionWarningRequest = nil
                    loadMotionCalibration(request)
                }
                Button("Cancel", role: .cancel) { motionWarningRequest = nil }
            } message: { _ in
                Text("High values may cause layer shifts.")
            }
            .scrollContentBackground(.hidden)
            .background(OrcaTheme.bg)
            .navigationTitle("Calibration")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { showCalibration = false }
                        .foregroundStyle(OrcaTheme.accent)
                }
            }
        })
    }

    private func processSheet(onClose: (() -> Void)? = nil) -> AnyView {
        AnyView(ProcessSettingsBrowser(engine: engine, onClose: onClose, onChanged: {
            syncProcessFieldsFromEngine()
            status = engine.lastMessage
        }))
    }

    private func syncProcessFieldsFromEngine() {
        if let v = engine.getOptionFirst("layer_height") { layerHeight = v }
        if let v = engine.getOptionFirst("wall_loops") { walls = v }
        if let v = engine.getOptionPercent("sparse_infill_density") { infill = v }
        if let v = engine.getOptionFirst("top_shell_layers") { topShells = v }
        if let v = engine.getOptionFirst("bottom_shell_layers") { bottomShells = v }
        if let v = engine.getOptionFirst("brim_width") { brimWidth = v }
        if let v = engine.getOptionFirst("outer_wall_speed") { outerWallSpeed = v }
        if let v = engine.getOptionFirst("sparse_infill_speed") { sparseSpeed = v }
        supportOn = engine.getOptionBool("enable_support")
        brimType = ProcessOptionCatalog.match(
            engine.getOptionFirst("brim_type"),
            in: ProcessOptionCatalog.brimType,
            fallback: "auto_brim"
        )
        supportType = ProcessOptionCatalog.match(
            engine.getOptionFirst("support_type"),
            in: ProcessOptionCatalog.supportType,
            fallback: "normal(auto)"
        )
        wallGenerator = ProcessOptionCatalog.match(
            engine.getOptionFirst("wall_generator"),
            in: ProcessOptionCatalog.wallGenerator,
            fallback: "arachne"
        )
        seamPosition = ProcessOptionCatalog.match(
            engine.getOptionFirst("seam_position"),
            in: ProcessOptionCatalog.seamPosition,
            fallback: "aligned"
        )
        ironingType = ProcessOptionCatalog.match(
            engine.getOptionFirst("ironing_type"),
            in: ProcessOptionCatalog.ironingType,
            fallback: "no ironing"
        )
        infillPattern = ProcessOptionCatalog.match(
            engine.getOptionFirst("sparse_infill_pattern"),
            in: ProcessOptionCatalog.infillPattern,
            fallback: "grid"
        )
        if let v = engine.getOptionFirst("nozzle_temperature") { nozzleTemp = v }
        // Bed temp: try both legacy and Bambu-style keys
        if let v = engine.getOptionFirst("bed_temperature") ?? engine.getOptionFirst("hot_plate_temp") {
            bedTemp = v
        }
        if let v = engine.getOptionFirst("filament_diameter") { filamentDiameter = v }
    }

    /// Official enum dropdown (Picker) for process options like brim_type.
    private func enumPicker(
        title: String,
        selection: Binding<String>,
        choices: [ProcessEnumChoice],
        onChange: @escaping (String) -> Void
    ) -> some View {
        // Write-through binding so pickers apply immediately without fragile onChange paths
        let live = Binding<String>(
            get: { selection.wrappedValue },
            set: { newVal in
                selection.wrappedValue = newVal
                onChange(newVal)
            }
        )
        return VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(OrcaTheme.muted)
            Picker(title, selection: live) {
                ForEach(choices) { c in
                    Text(c.label).tag(c.key)
                }
            }
            .pickerStyle(.menu)
            .tint(OrcaTheme.accent)
        }
        .listRowBackground(OrcaTheme.panel)
    }

    private func labeled(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(OrcaTheme.muted)
            Spacer()
            Text(value).foregroundStyle(OrcaTheme.text).multilineTextAlignment(.trailing)
        }
        .listRowBackground(OrcaTheme.panel)
    }

    private func bedPreset(_ title: String, _ w: Float, _ d: Float) -> some View {
        Button {
            engine.setBedSize(width: w, depth: d, height: engine.bedHeight)
            engine.refreshBedSize()
            status = engine.lastMessage
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(
                    abs(engine.bedSize.x - w) < 0.5 && abs(engine.bedSize.y - d) < 0.5
                        ? OrcaTheme.accent.opacity(0.25)
                        : OrcaTheme.elevated
                )
                .foregroundStyle(OrcaTheme.accent)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func exportModels(_ format: OrcaEngine.ModelExportFormat, from source: UIView?) {
        let dracoBits = Int32(selectedDracoBits)
        Task { @MainActor in
            guard let result = await engine.exportModels(format, dracoBits: dracoBits) else {
                operationError = engine.lastMessage
                return
            }
            NativeProjectMenu.share(result.files, from: source) {
                try? FileManager.default.removeItem(at: result.directory)
                modelExportWarning = result.warning
            }
        }
    }

    private func exportSlicedProject(allPlates: Bool = false, from source: UIView? = nil) {
        Task { @MainActor in
            let result = allPlates ? await engine.exportAllSlicedPlates() : await engine.exportSlicedProject()
            if let file = result {
                NativeProjectMenu.share(file, from: source)
            } else {
                operationError = engine.lastMessage
            }
        }
    }

    private func exportPreviewToolpaths(from source: UIView? = nil) {
        guard !exportingPreviewToolpaths else { return }
        exportingPreviewToolpaths = true
        Task { @MainActor in
            defer { exportingPreviewToolpaths = false }
            do {
                let files = try await engine.exportPreviewToolpaths()
                NativeProjectMenu.share(files, from: source?.window == nil ? nil : source) {
                    if let directory = files.first?.deletingLastPathComponent() {
                        try? FileManager.default.removeItem(at: directory)
                    }
                }
            } catch ToolpathOBJExport.ExportError.noExtrusions {
                operationError = String(localized: "No visible extrusion toolpaths to export.")
            } catch {
                operationError = String(localized: "Unable to export toolpaths. \(error.localizedDescription)")
            }
        }
    }

    private func sliceNow() { startSlice(allPlates: false) }
    private func sliceAll() { startSlice(allPlates: true) }

    private func startSlice(allPlates: Bool, returnToHeight: Double? = nil) {
        guard !isSlicing, !engine.sessionBusy, !engine.presetsLoading, !engine.sliceRunning else { return }
        status = ""
        isSlicing = true
        Task {
            let msg = await engine.slice(allPlates: allPlates)
            await MainActor.run {
                status = msg
                isSlicing = false
                if engine.gcodeURL != nil {
                    mainTab = .preview
                    if allPlates { showPreviewControls = true }
                    if let height = returnToHeight {
                        let belt = engine.gcodeGeometry?.beltFrame
                        if let index = engine.previewLayerHeights.firstIndex(where: { value in
                            abs(Double(belt?.layerHeight(at: value) ?? value) - height) < 0.0001
                        }) {
                            engine.changePreviewLayers { $0.selectUpper(index) }
                        }
                    }
                } else if engine.slicePhase != "Cancelled" {
                    operationError = msg
                }
            }
        }
    }

    private func exportUserPresetsZip(from source: UIView? = nil) {
        let zipURL = engine.exportPresetBundleZip()
        status = engine.lastMessage
        guard let zipURL else { return }
        presetBundleShareURL = zipURL
        NativeProjectMenu.share(zipURL, from: source)
    }

    private func testDocumentPickerWhenReady() {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--test-restore-presets"), engine.startupFinished,
           !engine.presetsLoading, !didTestImport {
            didTestImport = true
            try? engine.presetRelaunchSmokeTest(save: false).write(
                to: FileManager.default.temporaryDirectory.appendingPathComponent("orca-preset-restore-smoke.txt"),
                atomically: true, encoding: .utf8)
            if ProcessInfo.processInfo.arguments.contains("--test-sliced-project") {
                Task { @MainActor in
                    let result = await engine.slicedProjectSmokeTest()
                    if result.hasPrefix("PASS:") {
                        mainTab = .preview
                        showPreviewControls = true
                    }
                    try? result.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("orca-sliced-project-smoke.txt"),
                                      atomically: true, encoding: .utf8)
                }
            }
            return
        }
        #endif
        guard ProcessInfo.processInfo.arguments.contains("--test-document-import"), !didTestImport,
              engine.startupFinished, !engine.presetsLoading else { return }
        didTestImport = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            if ProcessInfo.processInfo.arguments.contains("--test-native-picker") {
                requestDocumentPicker(.model(append: false))
            } else {
                documents.receive(testDocumentFixture, kind: .model(append: false))
            }
        }
    }

    private var testDocumentFixture: URL {
        let arguments = ProcessInfo.processInfo.arguments
        let name: String
        if arguments.contains("--test-desktop-support") { name = "ios-support-smoke.gcode" }
        else if arguments.contains("--test-gcode-import") { name = "ios-gcode-smoke.gcode" }
        else { name = "ios-import-smoke.3mf" }
        return StartupRecovery().dataDirectory.deletingLastPathComponent().appendingPathComponent(name)
    }

    private func requestDocumentPicker(_ kind: DocumentImportKind) {
        showPreviewControls = false
        let request = DocumentImportRequest(kind: kind)
        if showProcess {
            pendingDocumentPicker = request
            showProcess = false
        } else { documentPicker = request }
    }

    private func presentPendingDocumentPicker() {
        documentPicker = pendingDocumentPicker
        pendingDocumentPicker = nil
    }

    private var editingModalPresented: Bool {
        assembly != nil || showMMUPalette ||
        slicedPlateUploadReview != nil || documentPicker != nil || savingProjectToFiles || projectExport != nil || reviewingReplacement || showSpeedDial || showDialArrange || cloneSelection != nil || modelZIPArchive != nil || layerEditor != nil || showRecent || confirmNewProject || showProjectName || showPublish3MF || showSceneBenchmark || showPlugins || showDockPanel || showModelLibrary || showPlateInspector || showMeasurements || showArrangeOptions || showMeshTools || showProcess || showWizard || showCalibration || showObjectSettings || showLayerHeights || showPreferences || wizardRequestedFromPreferences || showAbout || showShortcuts || networkHelp != nil || desktopHelp != nil
    }

    private func importCloudPresetsIfReady() {
        Task { @MainActor in
            // Refresh access even on logout or an offline launch, independently of
            // network completion. Session and slice observers retry after a busy period.
            guard !isSlicing, !processingDocument,
                  engine.updateCatalogOwner(cloudAccount.ownerID ?? "") else { return }
            guard let owner = cloudAccount.ownerID, cloudAccount.lastPresetSync != nil,
                  cloudPresetRevision != cloudAccount.profileRevision, !cloudAccount.busy, !processingDocument,
                  !isSlicing, !engine.sliceRunning, !engine.presetsLoading, !engine.sessionBusy,
                  engine.startupFinished, !editingModalPresented else { return }
            let revision = cloudAccount.profileRevision
            cloudPresetRevision = revision
            let success = await engine.importCloudProfiles(cloudAccount.profiles, owner: owner, adoptedIDs: cloudAccount.uploadedProfileIDs)
            guard cloudAccount.ownerID == owner, cloudAccount.profileRevision == revision else { return }
            cloudAccount.profileImportMessage = engine.lastMessage
            if !success { status = engine.lastMessage }
        }
    }

    private func importZIPModels(_ archive: ModelZIPArchive, selected: [ModelZIPArchive.Member]) async -> String? {
        guard !processingDocument, !isSlicing, !engine.sessionBusy, !engine.presetsLoading else {
            return String(localized: "Finish the current operation before importing models.")
        }
        processingDocument = true
        defer { processingDocument = false }
        let extracted: [URL]
        do {
            extracted = try await Task.detached(priority: .userInitiated) { try archive.extract(selected) }.value
        } catch { return error.localizedDescription }
        var importedCount = 0
        var failures: [String] = []
        for (url, member) in zip(extracted, selected) {
            if await engine.loadDocumentModel(url: url, append: true, includeSettings: false) {
                importedCount += 1
                engine.rememberRecent(url: url)
            } else {
                failures.append(member.path)
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            }
        }
        if importedCount == 0 {
            return String(localized: "No models could be imported. \(engine.lastMessage)")
        }
        fitCameraRequest = .init()
        mainTab = .prepare
        status = importedCount == 1 ? String(localized: "Imported one model from ZIP.") :
            String(localized: "Imported \(importedCount) models from ZIP.")
        syncProcessFieldsFromEngine()
        if !failures.isEmpty {
            let names = failures.joined(separator: ", ")
            documents.errorMessage = String(localized: "Some models could not be imported. \(names)")
        }
        modelZIPArchive = nil
        return nil
    }

    private enum ReplacementDecision { case saveFirst, replace, cancel }

    private func replacementPanel(_ document: ImportedDocument) -> some View {
        NavigationStack {
            Form {
                Section {
                    Text(document.url.lastPathComponent).font(.headline)
                    if document.replacesProject {
                        Text("Opening this 3MF replaces all plates and their Undo histories. Save keeps the project in OrcaSlicer/Projects. Incompatible settings require separate plate files.")
                    } else {
                        Text("This replaces the active plate and its Undo history. Other plates stay in the project.")
                    }
                }
                Section {
                    if document.replacesProject ? engine.hasModelsToExport : engine.hasModel {
                        Button(document.replacesProject ? "Save plates and open" : "Save plate and open") {
                            replacementDecision = .saveFirst
                            reviewingReplacement = false
                        }
                        .accessibilityIdentifier("save-and-open-model")
                    }
                    Button("Open without saving", role: .destructive) {
                        replacementDecision = .replace
                        reviewingReplacement = false
                    }
                    .accessibilityIdentifier("replace-open-model")
                }
            }
            .navigationTitle(document.replacesProject ? "Open project?" : "Replace plate?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { reviewingReplacement = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func finishReplacementReview() {
        let decision = replacementDecision
        replacementDecision = .cancel
        let document = replacementDocument
        replacementDocument = nil
        guard let document, decision != .cancel else {
            processingDocument = false
            importPendingDocuments()
            importCloudPresetsIfReady()
            return
        }
        importStagedDocument(document, saveFirst: decision == .saveFirst)
    }

    private func importPendingDocuments() {
        guard !processingDocument, !isSlicing, !engine.sliceRunning, operationError == nil, documents.errorMessage.isEmpty,
              !engine.presetsLoading, !engine.sessionBusy, engine.startupFinished, !editingModalPresented,
              let document = documents.takeNext() else { return }
        processingDocument = true
        if document.replacementScope(activeHasModel: engine.hasModel, projectHasModels: engine.hasModelsToExport,
                                     canUndoOrRedo: engine.canUndo || engine.canRedo ||
                                        (document.replacesProject && engine.hasInactivePlateHistory)) != nil {
            replacementDocument = document
            replacementDecision = .cancel
            reviewingReplacement = true
            return
        }
        importStagedDocument(document, saveFirst: false)
    }

    private func importStagedDocument(_ document: ImportedDocument, saveFirst: Bool) {
        Task { @MainActor in
            if saveFirst {
                guard await engine.saveProject3MF(allPlates: document.replacesProject) != nil else {
                    operationError = engine.lastMessage
                    processingDocument = false
                    return
                }
            }
            var success = false
            switch document.kind {
            case .automatic: break // Resolved before staging.
            case .modelArchive:
                do {
                    let url = document.url
                    modelZIPArchive = try await Task.detached(priority: .userInitiated) { try ModelZIPArchive.read(url) }.value
                } catch { documents.errorMessage = error.localizedDescription }
                processingDocument = false
                if modelZIPArchive == nil { importPendingDocuments() }
                return
            case .toolpath:
                if DocumentImportStore.isSlicedArchive(document.url) {
                    success = await engine.loadSlicedArchive(url: document.url)
                    if success, let archive = engine.previewArchive { showPreviewControls = archive.plateIDs.count > 1 }
                } else {
                    success = await engine.loadGCode(url: document.url)
                }
                status = engine.lastMessage
                if success { fitCameraRequest = .init(); engine.rememberRecent(url: document.url) }
            case .model(let append):
                success = await engine.loadDocumentModel(url: document.url, append: append)
                status = engine.lastMessage
                if success {
                    projectFiles = []
                    engine.rememberRecent(url: document.url)
                    var failed = [String]()
                    // The first project owns the plate settings. Later models
                    // contribute geometry only and cannot replace its printer.
                    for next in document.additionalModels {
                        if await engine.loadDocumentModel(url: next, append: true, includeSettings: false) {
                            engine.rememberRecent(url: next)
                        } else { failed.append(next.lastPathComponent) }
                    }
                    if !failed.isEmpty {
                        documents.errorMessage = String(localized: "Could not add these models. \(failed.joined(separator: ", "))")
                    }
                    if !document.additionalModels.isEmpty {
                        let count = 1 + document.additionalModels.count - failed.count
                        status = String(localized: "Imported \(count) models")
                    }
                    fitCameraRequest = .init()
                }
            case .settings(let preset):
                success = await engine.importConfigJSON(url: document.url, asUserPreset: preset)
                status = engine.lastMessage
            }
            if !success { documents.errorMessage = status }
            syncProcessFieldsFromEngine()
            if success, case .toolpath = document.kind { mainTab = .preview }
            else { mainTab = .prepare }
            if ProcessInfo.processInfo.arguments.contains("--test-document-import"), success,
               engine.hasModel, engine.objectCount == 1 {
                #if ORCA_BUNDLED_PLUGINS
                if ProcessInfo.processInfo.arguments.contains("--test-bundled-plugin") {
                    let passed = await Task.detached { NativePostProcessing.bundledPluginSmokeTest() }.value
                    let result = passed ? "PASS: bundled plugin and Zmod checksum" : "FAIL: bundled plugin"
                    try? result.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("orca-plugin-smoke.txt"),
                                      atomically: true, encoding: .utf8)
                }
                #endif
                if ProcessInfo.processInfo.arguments.contains("--test-instance-history") {
                    try? await engine.instanceHistorySmokeTest().write(
                        to: FileManager.default.temporaryDirectory.appendingPathComponent("orca-instance-history-smoke.txt"),
                        atomically: true, encoding: .utf8)
                }
                if ProcessInfo.processInfo.arguments.contains("--test-session-gate") {
                    try? await engine.sessionGateSmokeTest().write(
                        to: FileManager.default.temporaryDirectory.appendingPathComponent("orca-session-gate-smoke.txt"),
                        atomically: true, encoding: .utf8)
                }
                #if targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("--test-save-presets") {
                    try? engine.presetRelaunchSmokeTest(save: true).write(
                        to: FileManager.default.temporaryDirectory.appendingPathComponent("orca-preset-save-smoke.txt"),
                        atomically: true, encoding: .utf8)
                }
                #endif
                try? "PASS: app document inbox imported a 3MF model".write(
                    to: FileManager.default.temporaryDirectory.appendingPathComponent("orca-document-import-smoke.txt"),
                    atomically: true, encoding: .utf8)
            }
            if ProcessInfo.processInfo.arguments.contains("--test-show-settings") {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    showProcess = true
                }
            }
            processingDocument = false
            importPendingDocuments()
            importCloudPresetsIfReady()
        }
    }

}

struct AssemblySnapshot: Identifiable {
    struct Part {
        let mesh: MeshGeometry
        let offset: SIMD3<Float>
        let color: UIColor
        let title: String
    }

    let id = UUID()
    let parts: [Part]

    func bounds(offsets: [SIMD3<Float>]) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var high = -low
        for (part, offset) in zip(parts, offsets) {
            low = simd_min(low, part.mesh.min + offset)
            high = simd_max(high, part.mesh.max + offset)
        }
        return (low, high)
    }
}

private struct AssemblyWorkspace: View {
    let snapshot: AssemblySnapshot
    @Environment(\.dismiss) private var dismiss
    @State private var ratio: Float = 1
    @State private var measuring = false
    @State private var measurement = PlateMeasurement()
    @AppStorage("orca.inspectorInches") private var inches = false
    @State private var selection = -1
    @State private var camera = CameraPreset.home
    @State private var fit = CameraFitRequest()
    @State private var mode = PlateTouchMode.orbit
    @State private var xRay = false
    @State private var wireframe = false

    private var canSeparate: Bool {
        snapshot.parts.contains { $0.offset != .zero }
    }

    private var scene: some View {
        let offsets = snapshot.parts.map { $0.offset * (ratio - 1) }
        return PlateSceneView(mesh: nil, framingBounds: snapshot.bounds(offsets: offsets),
            objectMeshes: snapshot.parts.map(\.mesh), objectColors: snapshot.parts.map(\.color),
            assemblyOffsets: offsets, selectedObjectIndex: selection, allowsWholePlateGestures: false,
            showAxes: false, showGridlines: false, showWireframe: wireframe, showXRay: xRay,
            touchMode: mode, fitRequest: fit, cameraView: camera,
            onCameraView: { camera = $0; fit = .init() }, measureMode: measuring, measurement: measurement,
            onMeasurePick: { _ = measurement.add($0) }, onSelectObject: { selection = $0 })
            .overlay(alignment: .topTrailing) {
                if measuring {
                    MeasurementControls(measurement: $measurement, inches: $inches, hasBed: false).padding(8)
                }
            }
            .onChange(of: ratio) { _ in measurement.clear() }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                scene
                HStack {
                    Picker("Gesture", selection: $mode) {
                        Text("Orbit").tag(PlateTouchMode.orbit)
                        Text("Pan").tag(PlateTouchMode.pan)
                    }.pickerStyle(.segmented).frame(maxWidth: 180)
                    Button {
                        measuring.toggle()
                        measurement.clear()
                    } label: {
                        Image(systemName: "ruler").frame(width: 44, height: 44)
                    }.accessibilityLabel("Measure parts")
                        .accessibilityValue(measuring ? "On" : "Off")
                        .foregroundStyle(measuring ? Color.accentColor : Color.primary)
                    Spacer(minLength: 0)
                    Menu {
                        Picker("Part", selection: $selection) {
                            Text("All parts").tag(-1)
                            ForEach(snapshot.parts.indices, id: \.self) { index in
                                Text(snapshot.parts[index].title).tag(index)
                            }
                        }
                        Button("Fit selection") { fit = .init(.selection) }.disabled(selection < 0)
                        Toggle("X-Ray", isOn: $xRay)
                        Toggle("Wireframe", isOn: $wireframe)
                    } label: {
                        Label(snapshot.parts.indices.contains(selection) ? snapshot.parts[selection].title : String(localized: "Parts"),
                              systemImage: "square.3.layers.3d").lineLimit(1)
                    }
                }.padding(.horizontal).frame(minHeight: 44)
                if canSeparate {
                    HStack {
                        Text("Explode")
                        Slider(value: $ratio, in: 1...3, step: 0.01) { editing in
                            if !editing { fit = .init() }
                        }.accessibilityLabel("Explosion ratio")
                        Text(String(format: "%.2f×", ratio)).monospacedDigit()
                    }.padding(.horizontal).padding(.bottom, 6)
                } else {
                    Text("These parts have no assembly offsets.").font(.footnote)
                        .foregroundStyle(.secondary).padding(.bottom, 6)
                }
            }
            .navigationTitle("Assembly View")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Back") { dismiss() }.accessibilityIdentifier("assembly-back")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        camera = .home
                        ratio = 1
                        measurement.clear()
                        selection = -1
                        fit = .init()
                    } label: { Label("Reset view", systemImage: "house") }
                    .accessibilityIdentifier("assembly-reset")
                }
            }
        }.preferredColorScheme(.dark)
    }
}

private struct PreviewMoveDetails: View {
    let segment: GCodePathGeometry.Segment
    let length: Float
    let position: SCNVector3
    let location: GCodePreviewJobSource.Location?

    private func measurement(_ value: Float, digits: Int, unit: String = "") -> String {
        guard value.isFinite else { return "—" }
        return value.formatted(.number.precision(.fractionLength(digits))) + (unit.isEmpty ? "" : " " + unit)
    }

    var body: some View {
        let metrics = segment.metrics
        VStack(alignment: .leading, spacing: 5) {
            Text("X \(measurement(position.x, digits: 3))   Y \(measurement(position.y, digits: 3))   Z \(measurement(position.z, digits: 3)) mm")
                .fontWeight(.semibold)
                .accessibilityIdentifier("toolhead-xyz")
            LabeledContent("Type", value: segment.kind.label)
            if let location {
                if let layer = location.layerNumber { LabeledContent("Layer", value: String(layer)) }
                LabeledContent("G-code line", value: String(location.lineID))
            }
            if segment.kind == .extrude {
                LabeledContent("Line type", value: segment.feature)
                LabeledContent("Width", value: measurement(segment.width, digits: 3, unit: "mm"))
                LabeledContent("Height", value: measurement(segment.height, digits: 3, unit: "mm"))
                LabeledContent("Flow rate", value: measurement(metrics.flow, digits: 3, unit: "mm³/s"))
                LabeledContent("Actual flow rate", value: measurement(metrics.actualFlow, digits: 3, unit: "mm³/s"))
            }
            if !segment.kind.isMarker {
                LabeledContent("Length", value: measurement(length, digits: 3, unit: "mm"))
                LabeledContent("Speed", value: measurement(segment.feedrate / 60, digits: 1, unit: "mm/s"))
                LabeledContent("Actual speed", value: measurement(metrics.actualSpeed, digits: 1, unit: "mm/s"))
                LabeledContent("Acceleration", value: measurement(metrics.acceleration, digits: 0, unit: "mm/s²"))
                LabeledContent("Jerk", value: measurement(metrics.jerk, digits: 1, unit: "mm/s"))
            }
            LabeledContent("Fan speed", value: measurement(metrics.fan, digits: 0, unit: "%"))
            LabeledContent("Temperature", value: measurement(metrics.temperature, digits: 0, unit: "°C"))
            LabeledContent("Pressure advance", value: measurement(metrics.pressureAdvance, digits: 4))
            if metrics.layerTime > 0 { LabeledContent("Layer time", value: measurement(metrics.layerTime, digits: 2, unit: "s")) }
        }
        .font(.caption.monospacedDigit())
    }
}

private struct PreviewGCodeWindow: View {
    let source: GCodePreviewSource
    let location: GCodePreviewJobSource.Location?
    let showsContext: Bool
    let close: () -> Void
    @State private var rows: [GCodePreviewSource.Line] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("G-code").font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                if let number = location?.layerNumber {
                    Text("Layer \(number)").font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("gcode-command-layer")
                }
                Button(action: close) {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Hide G-code Window")
                .accessibilityIdentifier("hide-gcode-window")
            }
            .padding(.leading, 12)
            if let location {
                let center = Int(location.lineID)
                let visible = rows.filter { abs($0.id - center) <= (showsContext ? 1 : 0) }
                ScrollView(.horizontal) {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                        ForEach(visible) { line in
                            let selected = line.id == center
                            GridRow {
                                Text(line.id.formatted(.number.grouping(.never))).foregroundStyle(OrcaTheme.accent)
                                    .gridColumnAlignment(.trailing)
                                    .accessibilityHidden(true)
                                Text(verbatim: line.text).lineLimit(1).fixedSize()
                                    .foregroundStyle(line.text.hasPrefix(";") ? Color.secondary : Color.primary)
                                    .accessibilityIdentifier(selected ? "selected-gcode-command" : "gcode-command-\(line.id)")
                                    .accessibilityValue(Text(String(line.id)))
                            }
                            .background(selected ? OrcaTheme.accent.opacity(0.16) : Color.clear)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    .font(.caption.monospaced())
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                }
                .accessibilityIdentifier("preview-gcode-source-lines")
            } else {
                Text("No G-code command at this position.").font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.bottom, 8)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("preview-gcode-window")
        .onAppear(perform: refreshRows)
        .onChange(of: location?.lineID) { _ in refreshRows() }
    }

    private func refreshRows() {
        guard let line = location?.lineID else { return }
        // Decode only when a new cursor command needs text outside the current
        // window. Fractional playback updates on the same line reuse the rows.
        let center = Int(line)
        if let first = rows.first, let last = rows.last,
           first.id <= max(1, center - 1), last.id >= min(source.lineCount, center + 1) { return }
        rows = source.lines(around: line)
    }
}

/// Speed Dial stores stable action IDs only. Look the action up again after
/// dismissal so a stale selection cannot run against a newly busy session.
private struct WorkspaceAction: Identifiable {
    let id: String
    let title: String
    let section: String
    let keywords: String
    let enabled: Bool
    let run: @MainActor () -> Void

    func matches(_ query: String) -> Bool {
        let text = [title, section, keywords].joined(separator: " ")
        return query.split(whereSeparator: { $0.isWhitespace }).allSatisfy {
            text.localizedStandardContains(String($0))
        }
    }
}

private enum SlicedPlateUploadRoute: Equatable {
    case http(OrcaRootView.PrinterHostType, URL, String)
    case flashforge(URL, String, String, leveling: Bool, useStation: Bool, toolSlots: [Int])
    case flashforgeTCP(URL)
    case storage(SlicedPlateStorageRoute)

    var kind: String {
        switch self {
        case .http(let host, _, _): return host.rawValue
        case .flashforge: return OrcaRootView.PrinterHostType.flashforge.rawValue
        case .flashforgeTCP: return OrcaRootView.PrinterHostType.flashforgeTCP.rawValue
        case .storage(let destination): return destination.kind
        }
    }

    var endpoint: URL {
        switch self {
        case .http(_, let endpoint, _), .flashforge(let endpoint, _, _, _, _, _), .flashforgeTCP(let endpoint):
            return endpoint
        case .storage(let destination): return destination.endpoint
        }
    }

    var location: String? {
        if case .storage(let destination) = self { return destination.location }
        return nil
    }
}

private enum SlicedPlateUploadError: LocalizedError {
    case flashforgeProfile

    var errorDescription: String? {
        String(localized: "This plate needs a slicing profile that matches the Flashforge printer.")
    }
}

private struct SlicedPlateUploadReview: Identifiable {
    let id = UUID()
    let route: SlicedPlateUploadRoute
    let items: [SlicedPlateUploadBatch.Item]
}

@MainActor
private struct SlicedPlateUploadSheet: View {
    typealias Batch = SlicedPlateUploadBatch
    let review: SlicedPlateUploadReview
    let isCurrent: () -> Bool
    let upload: (Batch.Item, Batch.Validation) async throws -> Batch.Receipt
    let setBusy: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<Int>
    @State private var outcomes: [Int: Batch.Outcome] = [:]
    @State private var sending: Task<Void, Never>?
    @State private var reviewExpired = false

    init(review: SlicedPlateUploadReview, isCurrent: @escaping () -> Bool,
         upload: @escaping (Batch.Item, Batch.Validation) async throws -> Batch.Receipt,
         setBusy: @escaping (Bool) -> Void) {
        self.review = review
        self.isCurrent = isCurrent
        self.upload = upload
        self.setBusy = setBusy
        _selection = State(initialValue: Set(review.items.map(\.id)))
    }

    private var pending: [Batch.Item] {
        Batch.pending(review.items, selected: selection, outcomes: outcomes)
    }

    private var uploaded: Int { outcomes.values.filter(\.succeeded).count }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(review.route.kind)
                    Text(review.route.endpoint.absoluteString)
                        .font(.footnote.monospaced())
                    if let location = review.route.location {
                        LabeledContent("Storage destination", value: location)
                    }
                    Text("The selected G-code files will be uploaded to storage.")
                        .font(.footnote)
                } header: {
                    Text("Destination")
                }
                Section {
                    ForEach(review.items) { item in
                        Toggle(isOn: Binding(get: { selection.contains(item.id) }, set: { selected in
                            if selected { selection.insert(item.id) } else { selection.remove(item.id) }
                        })) {
                            itemLabel(item)
                        }
                        .disabled(sending != nil || !(outcomes[item.id]?.permitsRetry ?? true))
                    }
                } header: {
                    Text("Plates")
                }
                Section {
                    if reviewExpired || !isCurrent() {
                        Text("The sliced files or destination changed. Close this review and send a new batch.")
                            .foregroundStyle(.secondary)
                    } else if sending != nil {
                        ProgressView("Uploading selected files…")
                    } else if !pending.isEmpty {
                        Button(outcomes.isEmpty ? "Upload selected files" : "Retry remaining files") {
                            sendPending()
                        }
                        .accessibilityIdentifier("confirm-sliced-plate-upload")
                    }
                    Text("\(selection.count) selected · \(uploaded) uploaded")
                        .font(.footnote.monospacedDigit())
                    if outcomes.values.contains(where: { outcome in
                        if case .unconfirmed = outcome { return true }
                        return false
                    }) && sending == nil {
                        Text("Check the destination for files whose upload was unconfirmed before sending them again.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Send sliced plates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(sending != nil)
                }
            }
        }
        .interactiveDismissDisabled(sending != nil)
        .onDisappear { sending?.cancel() }
    }

    private func itemLabel(_ item: Batch.Item) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Plate \(item.id + 1)")
            Text(item.source.lastPathComponent).lineLimit(1).truncationMode(.middle)
            switch outcomes[item.id] {
            case .uploaded(let receipt):
                Text("Uploaded \(receipt.filename)").foregroundStyle(.green)
                if let warning = receipt.warning {
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            case .failed(let message):
                Text("Upload failed. \(message)").foregroundStyle(.red)
            case .unconfirmed(let message):
                Text("Upload unconfirmed. \(message)").foregroundStyle(.orange)
            case nil:
                Text(ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
    }

    private func sendPending() {
        let items = pending
        guard sending == nil, !reviewExpired, !items.isEmpty else { return }
        setBusy(true)
        sending = Task { @MainActor in
            defer {
                setBusy(false)
                sending = nil
            }
            reviewExpired = await Batch.run(items, isCurrent: isCurrent, upload: upload) { item, outcome in
                outcomes[item.id] = outcome
            } == false
        }
    }
}

private struct RecentFileRow: View {
    let key: String
    let url: URL
    @State private var details: RecentFileDetails?
    @State private var didLoad = false

    var body: some View {
        let toolpath = DocumentImportStore.isSlicedArchive(url) ||
            DocumentImportStore.toolpathExtensions.contains(url.pathExtension.lowercased())
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(OrcaTheme.elevated)
                if let bytes = details?.thumbnail, let image = UIImage(data: bytes) {
                    Image(uiImage: image).resizable().scaledToFit().padding(3)
                } else {
                    Image(systemName: toolpath ? "square.3.layers.3d" : "cube")
                        .foregroundStyle(OrcaTheme.accent)
                }
            }
            .frame(width: 68, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(url.lastPathComponent).lineLimit(2)
                if let details {
                    Text(summary(details)).font(.caption).foregroundStyle(.secondary)
                    let bytes = ByteCountFormatter.string(fromByteCount: Int64(details.byteCount), countStyle: .file)
                    if let modified = details.modified {
                        Text("\(bytes) · \(modified.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text(bytes).font(.caption2).foregroundStyle(.secondary)
                    }
                } else if didLoad {
                    Text("File unavailable").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .task(id: key) {
            let result = await RecentFilePreviewStore.shared.details(for: key)
            guard !Task.isCancelled else { return }
            details = result
            didLoad = true
        }
    }

    private func summary(_ details: RecentFileDetails) -> String {
        switch details.kind {
        case .project: String(localized: "3MF project")
        case .published: String(localized: "Published 3MF")
        case .slicedProject:
            details.plates > 0
                ? String(localized: "Sliced 3MF · Plates \(details.plates)")
                : String(localized: "Sliced 3MF")
        case .gcode:
            if let layers = details.layers {
                String(localized: "G-code · Layers \(layers)")
            } else { String(localized: "G-code") }
        case .model: url.pathExtension.uppercased()
        }
    }
}

private struct WorkspaceSpeedDial: View {
    let actions: [WorkspaceAction]
    let select: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("orca.actionFavorites") private var favoriteIDs = ""
    @AppStorage("orca.actionHistory") private var recentIDs = ""
    @State private var query = ""
    @State private var confirming: WorkspaceAction?

    private var favorites: [String] { favoriteIDs.split(separator: "|").map(String.init) }
    private var recent: [String] { recentIDs.split(separator: "|").map(String.init) }
    private var sections: [(title: String, rows: [WorkspaceAction])] {
        let matches = actions.filter { $0.matches(query) }
        var used = Set<String>()
        func pick(_ ids: [String]) -> [WorkspaceAction] {
            ids.compactMap { id in
                guard used.insert(id).inserted else { return nil }
                return matches.first { $0.id == id }
            }
        }
        let pinned = pick(favorites)
        let last = pick(recent)
        return [(String(localized: "Favorites"), pinned), (String(localized: "Recent"), last),
                (String(localized: "Actions"), matches.filter { !used.contains($0.id) })].filter { !$0.1.isEmpty }
    }

    private func dispatch(_ action: WorkspaceAction) {
        guard action.enabled else { return }
        recentIDs = ([action.id] + recent.filter { $0 != action.id }).prefix(8).joined(separator: "|")
        select(action.id)
        dismiss()
    }

    private func row(_ action: WorkspaceAction) -> some View {
        let pinned = favorites.contains(action.id)
        return HStack {
            Button {
                if action.id.hasPrefix("plugin.") { confirming = action }
                else { dispatch(action) }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(action.title)
                    Text(action.section).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!action.enabled)
            .accessibilityIdentifier("action-" + action.id)
            Button {
                favoriteIDs = (pinned ? favorites.filter { $0 != action.id } : favorites + [action.id]).joined(separator: "|")
            } label: {
                Image(systemName: pinned ? "star.fill" : "star")
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(pinned ? Text("Unpin \(action.title)") : Text("Pin \(action.title)"))
            .accessibilityIdentifier("favorite-" + action.id)
        }
    }

    var body: some View {
        let results = sections
        return NavigationStack {
            List {
                if results.isEmpty { Text("No matching actions").foregroundStyle(.secondary) }
                ForEach(results.indices, id: \.self) { index in
                    Section(results[index].title) {
                        ForEach(results[index].rows) { action in row(action) }
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search actions")
            .navigationTitle("Speed Dial")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .alert("Run plugin?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                   presenting: confirming) { action in
                Button("Run") { dispatch(action) }
                Button("Cancel", role: .cancel) {}
            } message: { action in Text(action.title) }
        }
    }
}

@MainActor
private struct ModelZIPPicker: View {
    @Environment(\.dismiss) private var dismiss
    let archive: ModelZIPArchive
    let onImport: ([ModelZIPArchive.Member]) async -> String?
    @State private var selection: Set<Int32>
    @State private var importing = false
    @State private var issue: String?

    init(archive: ModelZIPArchive, onImport: @escaping ([ModelZIPArchive.Member]) async -> String?) {
        self.archive = archive
        self.onImport = onImport
        _selection = State(initialValue: archive.members.count == 1 ? Set(archive.members.map(\.id)) : [])
    }

    var body: some View {
        let members = archive.members.filter { selection.contains($0.id) }
        let bytes = members.reduce(UInt64(0)) { $0 + $1.size }
        let overLimit = bytes > ModelZIPArchive.maximumSelectionBytes
        return NavigationStack {
            List {
                Section(archive.source.lastPathComponent) {
                    ForEach(archive.members) { member in
                        let selected = selection.contains(member.id)
                        Button {
                            if selected { selection.remove(member.id) } else { selection.insert(member.id) }
                            issue = nil
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(member.path)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(member.size), countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                if overLimit || issue != nil {
                    Text(overLimit ? ModelZIPArchive.Failure.limit.localizedDescription : issue ?? "")
                        .foregroundStyle(.red)
                }
            }
            .disabled(importing)
            .navigationTitle("Import ZIP Archive")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(importing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(importing ? "Importing…" : "Import") {
                        importing = true
                        Task {
                            issue = await onImport(members)
                            importing = false
                        }
                    }
                    .disabled(importing || members.isEmpty || overLimit)
                    .accessibilityIdentifier("import-selected-zip-models")
                }
            }
        }
        .interactiveDismissDisabled(importing)
    }
}

@MainActor
private struct LayerActionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var engine: OrcaEngine
    let context: OrcaEngine.LayerEditorContext
    let onSaved: (Double) -> Void
    @State private var kind: Int
    @State private var filament: Int
    @State private var custom: String
    @State private var issue: String?
    @State private var saving = false

    init(engine: OrcaEngine, context: OrcaEngine.LayerEditorContext, onSaved: @escaping (Double) -> Void) {
        self.engine = engine
        self.context = context
        self.onSaved = onSaved
        let event = context.existing
        let selected = event?.kind ?? (context.pause ? 1 : 4)
        _kind = State(initialValue: (1...4).contains(selected) ? selected : 4)
        _filament = State(initialValue: event?.filament ?? ((context.filaments.first ?? 0) + 1))
        _custom = State(initialValue: event?.kind == 4 ? event?.text ?? "" : "")
    }

    private var valid: Bool {
        guard !context.sequential, !saving else { return false }
        switch kind {
        case 1: return context.pause
        case 2: return context.filaments.count > 1 && context.filaments.contains(filament - 1)
        case 3: return context.template
        case 4: return !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                         custom.utf8.count <= 65536 && !custom.utf8.contains(0)
        default: return false
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if context.layer > 0 { LabeledContent("Layer", value: String(context.layer)) }
                    LabeledContent("Height", value: String.localizedStringWithFormat("%.3f mm", context.height))
                    if let existing = context.existing { LabeledContent("Current action", value: existing.title) }
                } footer: {
                    Text("This runs at the start of the layer. Saving re-slices the active plate and replaces any previous action at this height.")
                }
                if context.sequential {
                    Text("Change Print sequence to By layer before inserting a layer action.")
                } else {
                    Section {
                        Picker("Action", selection: $kind) {
                            Text("Add pause").tag(1)
                            if context.filaments.count > 1 || kind == 2 { Text("Change filament").tag(2) }
                            if context.template || kind == 3 { Text("Custom template").tag(3) }
                            Text("Custom G-code").tag(4)
                        }
                        if kind == 2 {
                            Picker("Filament", selection: $filament) {
                                ForEach(context.filaments, id: \.self) { slot in
                                    Text("\(slot + 1) · \(engine.filamentSlotName(slot))").tag(slot + 1)
                                }
                            }
                        } else if kind == 4 {
                            TextField("Enter custom G-code", text: $custom, axis: .vertical)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .font(.body.monospaced()).lineLimit(4...12)
                                .accessibilityIdentifier("layer-custom-gcode")
                        } else {
                            let code = engine.getOption(kind == 1 ? "machine_pause_gcode" : "template_custom_gcode") ?? ""
                            if code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text("Set this command in Printer → Machine G-code first.")
                            } else {
                                Text(code).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                    }
                    Button("Save and slice plate") { save(kind) }
                        .disabled(!valid).accessibilityIdentifier("save-layer-action")
                }
                if context.existing != nil {
                    Button("Delete action and slice plate", role: .destructive) { save(-1) }
                }
                if saving { ProgressView("Saving layer action…") }
                if let issue { Text(issue).foregroundStyle(.red) }
            }
            .disabled(saving)
            .navigationTitle("Layer action")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func save(_ action: Int) {
        guard !saving else { return }
        saving = true
        Task { @MainActor in
            if await engine.updateLayerAction(context, kind: action, filament: filament, text: action == 4 ? custom : "") {
                dismiss()
                onSaved(context.height)
            } else {
                issue = engine.lastMessage
                saving = false
            }
        }
    }
}

@MainActor
private struct CrealityPrintStartSheet: View {
    let plan: CrealityPrintStartPlan
    let onStart: (CrealityPrintMaterialSelection, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var useCFS: Bool
    @State private var slots: [Int: CrealityPrintSlot.ID]
    @State private var calibrate = false

    init(plan: CrealityPrintStartPlan, onStart: @escaping (CrealityPrintMaterialSelection, Bool) -> Void) {
        self.plan = plan
        self.onStart = onStart
        _useCFS = State(initialValue: !plan.slots.isEmpty)
        _slots = State(initialValue: Dictionary(uniqueKeysWithValues: plan.filaments.compactMap { filament in
            plan.suggestedSlot(for: filament).map { (filament.id, $0) }
        }))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Printer and file") {
                    Text(plan.job.endpoint.absoluteString)
                    Text(plan.filePath).font(.caption).textSelection(.enabled)
                }
                Section("Filament source") {
                    if plan.canUseSpool && !plan.slots.isEmpty {
                        Picker("Feed filament from", selection: $useCFS) {
                            Text("Creality Filament System").tag(true)
                            Text("Spool holder").tag(false)
                        }
                    }
                    if useCFS {
                        ForEach(plan.filaments) { filament in
                            slotPicker(for: filament)
                        }
                    } else if plan.slots.isEmpty {
                        Text("Spool holder")
                    }
                }
                if plan.supportsCFS {
                    Toggle("Calibrate before printing", isOn: $calibrate)
                }
            }
            .navigationTitle("Start Creality print")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start print") { onStart(useCFS ? .cfs(slots) : .spool, calibrate) }
                        .disabled(useCFS ? !plan.canMap(slots) : !plan.canUseSpool)
                }
            }
        }
    }

    private func slotPicker(for filament: CrealityPrintFilament) -> some View {
        let material = filament.materialType.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Unknown material")
        let selection = Binding(get: { slots[filament.id] }, set: { slots[filament.id] = $0 })
        return Picker(selection: selection) {
            Text("Choose a slot").tag(nil as CrealityPrintSlot.ID?)
            ForEach(plan.slots) { slot in
                Text("\(slot.label) · \(slot.materialType) · \(slot.color)")
                    .tag(Optional(slot.id))
            }
        } label: {
            HStack {
                if let color = filament.color {
                    Circle().fill(Color(uiColor: FilamentColor.uiColor(color))).frame(width: 16, height: 16)
                }
                Text("Filament \(filament.id + 1) · \(material)")
            }
        }
    }
}

private struct ArrangeOptionsPanel: View {
    @ObservedObject var engine: OrcaEngine
    let arrange: @MainActor (Float, Bool, Bool) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @AppStorage("orca.arrange.spacing") private var spacing = 0.0
    @AppStorage("orca.arrange.allowRotation") private var allowRotation = false
    @AppStorage("orca.arrange.alignToY") private var savedAlignment: Bool?
    @State private var isArranging = false
    @State private var errorMessage: String?

    private var alignToY: Binding<Bool> {
        Binding(
            get: { savedAlignment ?? (engine.getOption("printer_structure") == "i3") },
            set: { savedAlignment = $0 }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("Spacing")
                        TextField("Spacing", value: $spacing, format: .number.precision(.fractionLength(0...2)))
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("Spacing in millimeters")
                            .accessibilityIdentifier("arrange-spacing")
                        Text("mm")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    Slider(value: $spacing, in: 0...100)
                        .accessibilityLabel("Spacing")
                        .accessibilityValue(Text("\(spacing, format: .number.precision(.fractionLength(0...2))) millimeters"))
                } footer: {
                    Text("0 means auto spacing.")
                }
                Section {
                    Toggle("Auto rotate for arrangement", isOn: $allowRotation)
                        .onChange(of: allowRotation) { if $0 { savedAlignment = false } }
                    Toggle("Align to Y axis", isOn: alignToY)
                        .disabled(allowRotation)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(OrcaTheme.danger)
                }
                Section {
                    Button("Reset") {
                        spacing = 0
                        allowRotation = false
                        savedAlignment = nil
                        errorMessage = nil
                    }
                }
            }
            .disabled(isArranging)
            .navigationTitle("Arrange options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isArranging)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        let distance = Float(spacing), rotate = allowRotation, align = alignToY.wrappedValue
                        isArranging = true
                        errorMessage = nil
                        Task {
                            let success = await arrange(distance, rotate, align)
                            isArranging = false
                            if success { dismiss() }
                            else { errorMessage = engine.lastMessage }
                        }
                    } label: {
                        Text(isArranging ? LocalizedStringKey("Arranging…") : LocalizedStringKey("Arrange"))
                    }
                    .disabled(isArranging || !(0...100).contains(spacing))
                    .accessibilityIdentifier("arrange-apply")
                }
            }
        }
        .frame(idealWidth: 390, idealHeight: 420)
        .interactiveDismissDisabled(isArranging)
    }
}

private struct LayerHeightPanel: View {
    @ObservedObject var engine: OrcaEngine
    let objectIndex: Int
    var onChanged: () -> Void
    @State private var profile: OrcaEngine.LayerHeightProfile?
    @State private var quality = 0.5
    @State private var radius = 5
    @State private var keepMinimum = false
    @State private var failure: String?
    @State private var brush = OrcaEngine.LayerHeightBrush.thinner
    @State private var brushWidth = 2.0
    @State private var brushZ = 0.0
    @State private var stroke: [Double] = []
    @GestureState private var brushing = false

    var body: some View {
        Form {
            if engine.objectNames.indices.contains(objectIndex) {
                Section("Object") { Text(engine.objectNames[objectIndex]) }
            }
            if let profile {
                Section("Layer height along object") {
                    Picker("Brush", selection: $brush) {
                        ForEach(OrcaEngine.LayerHeightBrush.allCases, id: \.self) { action in
                            switch action {
                            case .thicker: Text("Thicker layers").tag(action)
                            case .thinner: Text("Thinner layers").tag(action)
                            case .restore: Text("Toward default height").tag(action)
                            case .smooth: Text("Smooth the band").tag(action)
                            }
                        }
                    }
                    Stepper(value: $brushWidth, in: 1.5...10, step: 0.5) {
                        Text("Brush width: \(brushWidth.formatted(.number.precision(.fractionLength(1)))) mm")
                    }
                    profileChart(profile)
                    Text("Drag on the graph to brush a band of layers.")
                        .font(.caption).foregroundStyle(.secondary)
                    Slider(value: $brushZ, in: 0...profile.objectHeight, step: min(0.1, profile.objectHeight))
                        .accessibilityLabel("Brush position")
                        .accessibilityValue(Text("\(brushZ.formatted(.number.precision(.fractionLength(0...2)))) millimeters above the base"))
                    Button("Apply brush at Z \(brushZ.formatted(.number.precision(.fractionLength(0...2)))) mm") {
                        run(.brush(brush, width: brushWidth, positions: [brushZ]))
                    }
                    if profile.custom {
                        Text("Custom layer heights").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Using process and object layer heights").font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Printer limits: \(profile.minimum.formatted(.number.precision(.fractionLength(2...3))))–\(profile.maximum.formatted(.number.precision(.fractionLength(2...3)))) mm")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Adaptive") {
                Slider(value: $quality, in: 0...1).accessibilityLabel("Quality and speed balance")
                HStack { Text("Finer detail"); Spacer(); Text("Faster print") }.font(.caption)
                Button("Apply adaptive layer heights") { run(.adaptive(Float(quality))) }
                Text("Uses the model's surfaces and your printer's layer-height limits.")
                    .font(.caption).foregroundStyle(.secondary)
            }.disabled(profile == nil)
            Section("Smooth") {
                Stepper("Radius: \(radius)", value: $radius, in: 1...10)
                Toggle("Keep thin layers", isOn: $keepMinimum)
                Button("Smooth layer heights") { run(.smooth(radius: radius, keepMinimum: keepMinimum)) }
            }.disabled(profile == nil)
            Section {
                Button("Reset layer heights", role: .destructive) { run(.reset) }
                Text("Changes affect only this object. Slice again to see the resulting layers. Save 3MF to keep the profile; Undo restores the previous one.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let failure {
                Section { Text(failure).foregroundStyle(.red); Button("Reload layer heights") { Task { await reload() } } }
            }
        }
        .disabled(engine.sessionBusy)
        .tint(OrcaTheme.accent)
        .navigationTitle("Variable layer height").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(engine.sessionBusy)
        .overlay {
            if engine.sessionBusy { ProgressView(engine.sessionBusyMessage).padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16)) }
        }
        .onChange(of: brushing) { active in if !active { stroke.removeAll() } }
        .task(id: [objectIndex, engine.meshRevision]) { await reload() }
    }

    private func profileChart(_ profile: OrcaEngine.LayerHeightProfile) -> some View {
        let bounds = profile.points.reduce((profile.minimum, profile.maximum)) { (min($0.0, $1.y), max($0.1, $1.y)) }
        let width = max(bounds.1 - bounds.0, 0.001)
        return VStack(spacing: 6) {
            Text("Top · \(profile.objectHeight.formatted(.number.precision(.fractionLength(1...2)))) mm")
                .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
            GeometryReader { geometry in
                let size = geometry.size
                let currentZ = (brushing ? stroke.last : nil) ?? brushZ
                let lowZ = max(0, ((brushing ? stroke.min() : nil) ?? brushZ) - brushWidth / 2)
                let highZ = min(profile.objectHeight, ((brushing ? stroke.max() : nil) ?? brushZ) + brushWidth / 2)
                let y = { (z: Double) in (1 - CGFloat(z / profile.objectHeight)) * size.height }
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(OrcaTheme.accent.opacity(brushing ? 0.25 : 0.12))
                        .frame(height: max(0, y(lowZ) - y(highZ))).offset(y: y(highZ))
                    Path { path in
                        for (index, point) in profile.points.enumerated() {
                            let position = CGPoint(x: CGFloat((point.y - bounds.0) / width) * size.width, y: y(point.x))
                            if index == 0 { path.move(to: position) } else { path.addLine(to: position) }
                        }
                    }.stroke(OrcaTheme.accent, lineWidth: 2)
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: y(currentZ)))
                        path.addLine(to: CGPoint(x: size.width, y: y(currentZ)))
                    }.stroke(.secondary, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                }
                .clipped()
                .contentShape(Rectangle())
                .highPriorityGesture(brushGesture(objectHeight: profile.objectHeight, chartHeight: size.height))
            }
            .frame(height: 200).padding(6).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Text("\(bounds.0.formatted(.number.precision(.fractionLength(2...3)))) mm")
                Spacer()
                Text("\(bounds.1.formatted(.number.precision(.fractionLength(2...3)))) mm")
            }.font(.caption)
            Text("Bottom · 0 mm").font(.caption).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Layer height profile. Object height: \(profile.objectHeight) mm."))
    }

    private func brushGesture(objectHeight: Double, chartHeight: CGFloat) -> some Gesture {
        let position = { (y: CGFloat) in objectHeight * Double(1 - min(1, max(0, y / max(1, chartHeight)))) }
        return DragGesture(minimumDistance: 0)
            .updating($brushing) { _, active, _ in active = true }
            .onChanged { value in
                if stroke.isEmpty { stroke.append(position(value.startLocation.y)) }
                let z = position(value.location.y)
                if let previous = stroke.last, abs(z - previous) >= 0.05 * brushWidth, stroke.count < 4095 {
                    stroke.append(z)
                }
            }
            .onEnded { value in
                let end = position(value.location.y)
                let samples = (stroke.isEmpty ? [position(value.startLocation.y)] : stroke) + [end]
                stroke.removeAll()
                brushZ = end
                run(.brush(brush, width: brushWidth, positions: samples))
            }
    }

    @MainActor
    private func reload() async {
        let value = await engine.layerHeightProfile(object: objectIndex)
        if let value {
            brushZ = profile == nil ? value.objectHeight / 2 : min(brushZ, value.objectHeight)
        }
        profile = value
        failure = value == nil ? engine.lastMessage : nil
    }

    private func run(_ action: OrcaEngine.LayerHeightEdit) {
        Task { @MainActor in
            if await engine.editMesh(.layerHeights(object: objectIndex, action: action)) { onChanged(); await reload() }
            else { failure = engine.lastMessage }
        }
    }
}

private struct MeasurementControls: View {
    @Binding var measurement: PlateMeasurement
    @Binding var inches: Bool
    var hasBed = true

    private var prompt: String {
        if let angle = measurement.angle { return String(format: "%.2f°", angle) }
        if let distance = measurement.distance { return String(format: "%.3f %@", distance / divisor, inches ? "in" : "mm") }
        switch measurement.mode {
        case .faces: return measurement.picks.isEmpty ? (hasBed ? "Tap a face or the bed" : "Tap a face") : "Tap the second face"
        case .distance: return measurement.picks.isEmpty ? "Tap the first point" : "Tap the second point"
        case .angle: return ["Tap the first point", "Tap the angle vertex", "Tap the third point"][min(2, measurement.picks.count)]
        }
    }

    private var divisor: Float { inches ? 25.4 : 1 }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            HStack(spacing: 0) {
                Menu {
                    Picker("Measure", selection: $measurement.mode) {
                        ForEach(PlateMeasurement.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if measurement.mode != .faces {
                        Picker("Snap to", selection: $measurement.snap) {
                            ForEach(PlateMeasurement.Snap.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    }
                    Toggle("Use inches", isOn: $inches)
                } label: {
                    Label(measurement.mode == .faces ? "Face angle" : measurement.snap.rawValue,
                          systemImage: "ruler").font(.caption.bold()).frame(minHeight: 44)
                }.accessibilityLabel("Measure options")
                Button { measurement.clear() } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                }.accessibilityLabel("Clear measurement").disabled(measurement.picks.isEmpty)
            }
            Text(prompt).font(.subheadline.bold().monospacedDigit())
                .accessibilityIdentifier("measure-result")
            if let d = measurement.delta {
                Text(String(format: "ΔX %.2f  Y %.2f  Z %.2f", d.x / divisor, d.y / divisor, d.z / divisor))
                    .font(.caption2.monospacedDigit()).padding(.top, 3)
            }
        }.padding(.horizontal, 10).padding(.bottom, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

@MainActor
private struct SelectionMeasurementsPanel: View {
    @ObservedObject var engine: OrcaEngine
    @Environment(\.dismiss) private var dismiss
    @AppStorage("orca.inspectorInches") private var inches = false
    @State private var object: Int
    @State private var instance = 0
    @State private var part = -1
    @State private var parts: [String] = []
    @State private var info: OrcaEngine.SelectionMeasurements?

    init(engine: OrcaEngine) {
        self.engine = engine
        _object = State(initialValue: max(0, engine.selectedObjectIndex))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Object", selection: Binding(get: { object }, set: { index in
                        object = index
                        part = -1
                        instance = 0
                    })) {
                        ForEach(engine.objectNames.indices, id: \.self) { i in
                            Text(engine.objectNames[i]).tag(i)
                        }
                    }
                    if engine.objectInstanceCounts.indices.contains(object), engine.objectInstanceCounts[object] > 1 {
                        Picker("Copy", selection: $instance) {
                            ForEach(0..<engine.objectInstanceCounts[object], id: \.self) { i in
                                Text("Copy \(i + 1)").tag(i)
                            }
                        }
                    }
                    if parts.count > 1 {
                        Picker("Part", selection: $part) {
                            Text("Entire object").tag(-1)
                            ForEach(parts.indices, id: \.self) { i in Text(parts[i]).tag(i) }
                        }
                    }
                }
                if engine.sessionBusy {
                    ProgressView("Measuring selection…")
                } else if let info {
                    Section {
                        Picker("Units", selection: $inches) {
                            Text("Millimeters").tag(false)
                            Text("Inches").tag(true)
                        }.pickerStyle(.segmented)
                        let factor = inches ? 25.4 : 1.0
                        let size = info.size / factor
                        LabeledContent("Size (X × Y × Z)") {
                            Text([size.x, size.y, size.z].map(formatted).joined(separator: " × ") + (inches ? " in" : " mm"))
                                .multilineTextAlignment(.trailing)
                        }
                        LabeledContent("Volume", value: formatted(info.volume / (factor * factor * factor)) + (inches ? " in³" : " mm³"))
                        LabeledContent("Triangles", value: info.triangles.formatted())
                        LabeledContent("Open edges", value: info.openEdges.formatted())
                    } footer: {
                        if info.openEdges > 0 { Text("Open edges can make the reported volume unreliable. Check the mesh before slicing.") }
                    }
                } else {
                    Text("Measurements unavailable for this selection.")
                }
            }
            .navigationTitle("Object information")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .disabled(engine.sessionBusy)
        .interactiveDismissDisabled(engine.sessionBusy)
        .task(id: [object, instance, part]) {
            let selection = (object, instance, part)
            info = nil
            parts = engine.modelPartNames(object: selection.0)
            let result = await engine.selectionMeasurements(object: selection.0, instance: selection.1, part: selection.2)
            if !Task.isCancelled && selection == (object, instance, part) { info = result }
        }
    }

    private func formatted(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...(inches ? 5 : 3))))
    }

}

private struct CloneSelectionTarget: Identifiable {
    let id = UUID()
    let object: Int
    let name: String
    let plate: Int
    let revision: Int
}

private struct CloneSelectionPanel: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var engine: OrcaEngine
    let target: CloneSelectionTarget
    let onComplete: () -> Void
    @AppStorage("orca.clone.autoArrange") private var autoArrange = true
    @AppStorage("orca.arrange.spacing") private var arrangeSpacing = 0.0
    @AppStorage("orca.arrange.allowRotation") private var allowRotation = false
    @AppStorage("orca.arrange.alignToY") private var savedAlignment: Bool?
    @State private var copies = "1"
    @State private var instance = -1
    @State private var failure: String?

    private var copyCount: Int {
        engine.objectInstanceCounts.indices.contains(target.object) ? engine.objectInstanceCounts[target.object] : 0
    }

    private var count: Int? {
        guard let value = Int(copies), (1...1000).contains(value) else { return nil }
        return value
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Selection") {
                    Text(verbatim: target.name)
                    if copyCount > 1 {
                        Picker("Copy to clone", selection: $instance) {
                            Text("Whole object").tag(-1)
                            ForEach(0..<copyCount, id: \.self) { index in Text("Copy \(index + 1)").tag(index) }
                        }.pickerStyle(.navigationLink)
                    }
                }
                Section {
                    TextField("Additional copies (1–1000)", text: $copies)
                        .keyboardType(.numberPad).accessibilityIdentifier("clone-copy-count")
                    Toggle("Auto arrange plate after cloning", isOn: $autoArrange)
                    Button("Clone") { if let count { run(copies: count, fill: false) } }
                        .disabled(count == nil).accessibilityIdentifier("apply-clone-selection")
                }
                if target.object >= 0 {
                    Section {
                        Button("Fill bed with instances") { run(copies: 0, fill: true) }
                            .accessibilityIdentifier("fill-bed-with-instances")
                    } footer: {
                        Text("Fill adds linked instances of this object to the active plate.")
                    }
                }
                if engine.sessionBusy { ProgressView(engine.sessionBusyMessage) }
            }
            .disabled(engine.sessionBusy)
            .navigationTitle("Clone Selected")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(engine.sessionBusy)
                }
            }
            .alert("Clone failed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(failure ?? "") }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(engine.sessionBusy)
    }

    private func run(copies: Int, fill: Bool) {
        Task { @MainActor in
            guard engine.hasObjectSelection, target.object == engine.selectedObjectIndex,
                  target.plate == engine.currentPlateIndex, target.revision == engine.meshRevision else {
                failure = String(localized: "The selection changed. Close this dialog and select the models again.")
                return
            }
            let spacing = (0...100).contains(arrangeSpacing) ? Float(arrangeSpacing) : 0
            let align = savedAlignment ?? (engine.getOption("printer_structure") == "i3")
            if await engine.editMesh(.clone(object: target.object, instance: instance, copies: copies,
                                            autoArrange: autoArrange, fill: fill, spacing: spacing,
                                            allowRotation: allowRotation, alignToY: !allowRotation && align)) {
                onComplete()
            } else {
                failure = engine.lastMessage
            }
        }
    }
}

private struct PlaneCutSetup {
    let object: Int
    let revision: Int
    let min: SIMD3<Float>
    let max: SIMD3<Float>
    var axis = 2
    var position = ""
    var azimuth = "0"
    var elevation = "45"
    var keepUpper = true
    var keepLower = true

    private var center: SIMD3<Float> { (min + max) * 0.5 }
    var defaultPosition: String { axis == 3 ? "0" : String(format: "%.3f", center[axis]) }

    var preview: PlaneCutPreview? {
        let parse = { (text: String) in Float(text.replacingOccurrences(of: ",", with: ".")) }
        let normal: SIMD3<Float>
        var point = center
        if axis == 3 {
            guard let a = parse(azimuth), (-180...180).contains(a),
                  let e = parse(elevation), (-90...90).contains(e),
                  let offset = parse(position.isEmpty ? "0" : position), offset.isFinite else { return nil }
            let azimuth = a * .pi / 180, elevation = e * .pi / 180
            normal = SIMD3(cos(elevation) * cos(azimuth), cos(elevation) * sin(azimuth), sin(elevation))
            point += offset * normal
        } else {
            guard let coord = position.isEmpty ? center[axis] : parse(position), coord.isFinite else { return nil }
            var axisNormal = SIMD3<Float>.zero
            axisNormal[axis] = 1
            normal = axisNormal
            point[axis] = coord
        }
        let size = max - min
        let halfSpan = simd_dot(SIMD3(abs(normal.x), abs(normal.y), abs(normal.z)), size) * 0.5
        guard abs(simd_dot(normal, point - center)) < halfSpan else { return nil }
        return PlaneCutPreview(point: point, normal: normal, sideLength: simd_length(size) * 1.05)
    }
}

private struct PlaneCutControls: View {
    @Binding var setup: PlaneCutSetup
    @State private var expanded = true
    let close: () -> Void
    let apply: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Cut by plane").font(.headline)
                Spacer()
                Button { expanded.toggle() } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                }.accessibilityLabel(expanded ? "Collapse cut controls" : "Expand cut controls")
                Button(action: close) { Image(systemName: "xmark.circle.fill") }
                    .accessibilityLabel("Close cut controls")
            }
            if expanded { fields }
        }
        .padding(12).frame(maxWidth: 300)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .onChange(of: setup.axis) { _ in setup.position = "" }
    }

    @ViewBuilder private var fields: some View {
        Picker("Plane orientation", selection: $setup.axis) {
            Text("X").tag(0); Text("Y").tag(1); Text("Z").tag(2); Text("Angled").tag(3)
        }.pickerStyle(.segmented)
        if setup.axis == 3 {
            numberField("Azimuth (−180° to 180°)", hint: "0", text: $setup.azimuth, id: "cut-azimuth")
            numberField("Elevation (−90° to 90°)", hint: "45", text: $setup.elevation, id: "cut-elevation")
            Text("Angles set the normal direction. Offset moves the plane from the center along the normal.")
                .font(.caption).foregroundStyle(.secondary)
        }
        numberField(setup.axis == 3 ? "Offset (mm)" : "Position (mm)",
                    hint: setup.defaultPosition, text: $setup.position, id: "cut-position")
        Toggle("Keep upper half", isOn: $setup.keepUpper)
            .accessibilityHint("The half in the direction of the plane normal")
        Toggle("Keep lower half", isOn: $setup.keepLower)
            .accessibilityHint("The half on the opposite side of the plane normal")
        if setup.preview == nil {
            Text("Enter valid angles and a plane position that crosses the object.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Button("Cut selected object", action: apply)
            .buttonStyle(.borderedProminent)
            .disabled(setup.preview == nil || (!setup.keepUpper && !setup.keepLower))
            .accessibilityIdentifier("apply-plane-cut")
    }

    private func numberField(_ title: LocalizedStringKey, hint: String, text: Binding<String>, id: String) -> some View {
        LabeledContent(title) {
            TextField(title, text: text, prompt: Text(verbatim: hint))
                .keyboardType(.numbersAndPunctuation).multilineTextAlignment(.trailing)
                .accessibilityIdentifier(id)
        }
    }
}

private struct MeshToolsPanel: View {
    @ObservedObject var engine: OrcaEngine
    var openCut: () -> Void
    var onComplete: () -> Void
    @State private var targetFaces = "0"
    @State private var simplifyByDetail = false
    @State private var simplifyDetail: OrcaEngine.SimplifyDetail = .medium
    @State private var otherObject = -1
    @State private var booleanOperation = 0
    @State private var removeOther = true
    @State private var failure: String?
    @State private var partNames: [String] = []
    @State private var selectedPart = 0
    @State private var dropSplitObjects = true
    @State private var copyCount = "1"
    @State private var textureMap: TextureMap?
    @State private var chooseTexture = false
    @State private var importingTexture = false
    @State private var textureDepth = "0.4"
    @State private var textureTileSize = "12.5"
    @State private var textureRefinement = "0.6"
    @State private var textureProjection = OrcaEngine.TextureProjection.triplanar
    @State private var invertTexture = false

    private struct TextureMap {
        let name: String
        let png: Data
    }

    private var hasSelection: Bool { engine.objectNames.indices.contains(engine.selectedObjectIndex) }
    private var currentCopies: Int {
        engine.objectInstanceCounts.indices.contains(engine.selectedObjectIndex) ? engine.objectInstanceCounts[engine.selectedObjectIndex] : 0
    }
    private var secondObject: Int {
        if engine.objectNames.indices.contains(otherObject), otherObject != engine.selectedObjectIndex { return otherObject }
        return engine.objectNames.indices.first(where: { $0 != engine.selectedObjectIndex }) ?? -1
    }

    var body: some View {
        Form {
            Section("Selection") {
                Picker("Object", selection: Binding(get: {
                    engine.hasObjectSelection ? engine.selectedObjectIndex : -2
                }, set: { index in
                    if index == -2 { engine.clearSelection() }
                    else { engine.selectedObjectIndex = index }
                })) {
                    Text("No selection").tag(-2)
                    Text("All objects").tag(-1)
                    ForEach(Array(engine.objectNames.enumerated()), id: \.offset) { i, name in Text(name).tag(i) }
                }
                if !hasSelection { Text("Select one object for split, simplify, cut and boolean operations.").font(.caption) }
                if hasSelection {
                    Picker("Model part", selection: $selectedPart) {
                        if partNames.isEmpty { Text("No solid model parts selected").tag(0) }
                        ForEach(Array(partNames.enumerated()), id: \.offset) { index, name in
                            Text("\(index + 1): \(name)").tag(index)
                        }
                    }
                }
            }
            Section("Copies") {
                LabeledContent("Current copies", value: currentCopies.formatted())
                HStack {
                    Button("Add instance") { run(.copies(currentCopies + 1)) }
                        .disabled(currentCopies >= 1000).accessibilityIdentifier("add-instance")
                    Spacer()
                    Button("Fewer instances") { run(.copies(currentCopies - 1)) }
                        .disabled(currentCopies < 1).accessibilityIdentifier("fewer-instances")
                }.buttonStyle(.bordered)
                TextField("Total copies (0–1000)", text: $copyCount).keyboardType(.numberPad)
                Button("Set number of copies") {
                    guard let count = Int(copyCount), (0...1000).contains(count) else {
                        failure = String(localized: "Choose a copy count between 0 and 1000"); return
                    }
                    run(.copies(count))
                }.accessibilityIdentifier("set-object-copies")
                Text("Copies share this object's parts, paint and settings. Use Duplicate for an independent object. A count of 0 removes the object; Undo restores it. Arrange positions the copies on the bed.")
                    .font(.caption).foregroundStyle(.secondary)
            }.disabled(!hasSelection)
            Section("Repair") {
                Button(hasSelection ? "Repair selected object" : "Repair all objects") { run(.repair) }.accessibilityIdentifier("repair-mesh")
                Text("Repair uses the engine's mesh repair tools. It cannot reconstruct every damaged model.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Simplify") {
                Picker("Simplify by", selection: $simplifyByDetail) {
                    Text("Triangle count").tag(false)
                    Text("Detail level").tag(true)
                }.pickerStyle(.segmented).accessibilityIdentifier("simplify-mode")
                if simplifyByDetail {
                    Picker("Detail level", selection: $simplifyDetail) {
                        ForEach(OrcaEngine.SimplifyDetail.allCases) { level in Text(level.title).tag(level) }
                    }
                    .accessibilityIdentifier("simplify-detail-level")
                    Button("Simplify selected part") {
                        run(.simplifyDetail(object: engine.selectedObjectIndex, part: selectedPart, level: simplifyDetail))
                    }
                    .disabled(!partNames.indices.contains(selectedPart))
                    .accessibilityIdentifier("simplify-selected-part")
                } else {
                    TextField("Triangles per part (0 = half)", text: $targetFaces).keyboardType(.numberPad)
                    Button("Simplify selected object") {
                        guard let target = Int(targetFaces), target == 0 || (target >= 4 && target <= Int(Int32.max)) else {
                            failure = "Enter 0 or a triangle count of at least 4."; return
                        }
                        run(.simplify(target))
                    }
                }
            }.disabled(!hasSelection)
            textureDisplacementSection
            Section("Split") {
                Toggle("Drop new objects to bed", isOn: $dropSplitObjects)
                Button("Split to objects") { run(.split(toObjects: true, part: 0, dropToBed: dropSplitObjects)) }
                    .accessibilityIdentifier("split-to-objects")
                Text("Creates independent objects. Turn off Drop to keep floating parts at their current height.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("Splitting to objects removes modifier volumes. Undo restores the original object.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Split to parts") { run(.split(toObjects: false, part: selectedPart, dropToBed: false)) }
                    .disabled(partNames.isEmpty).accessibilityIdentifier("split-to-parts")
                Text("Separates disconnected pieces inside the same object, preserving their placement.")
                    .font(.caption).foregroundStyle(.secondary)
            }.disabled(!hasSelection)
            Section("Cut") {
                Button("Open cut tool", action: openCut)
            }.disabled(!hasSelection)
            Section("Boolean") {
                Picker("Second object", selection: Binding(get: { secondObject }, set: { otherObject = $0 })) {
                    ForEach(Array(engine.objectNames.enumerated()).filter { $0.offset != engine.selectedObjectIndex }, id: \.offset) { i, name in
                        Text(name).tag(i)
                    }
                }
                Picker("Operation", selection: $booleanOperation) {
                    Text("Union").tag(0); Text("Subtract").tag(1); Text("Intersect").tag(2)
                }.pickerStyle(.segmented)
                Toggle("Remove second object", isOn: $removeOther)
                Button("Apply boolean") { run(.boolean(other: secondObject, operation: booleanOperation, removeOther: removeOther)) }
                Text("Subtract removes the second object's volume from the selected object.").font(.caption).foregroundStyle(.secondary)
            }.disabled(!hasSelection || engine.objectCount < 2)
        }
        .disabled(engine.sessionBusy)
        .navigationTitle("Mesh tools").navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(engine.sessionBusy)
        .overlay {
            if engine.sessionBusy {
                ProgressView(engine.sessionBusyMessage).padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .onAppear { refreshParts(); copyCount = String(currentCopies) }
        .onChange(of: engine.selectedObjectIndex) { _ in refreshParts(); copyCount = String(currentCopies) }
        .onChange(of: engine.objectInstanceCounts) { _ in copyCount = String(currentCopies) }
        .onChange(of: engine.sessionBusy) { busy in if !busy { refreshParts() } }
        .fileImporter(isPresented: $chooseTexture, allowedContentTypes: [.png]) { result in
            switch result {
            case .success(let url): importTextureMap(url)
            case .failure: failure = String(localized: "Could not open a PNG height map")
            }
        }
        .alert("Mesh operation failed", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }

    private var textureDisplacementSection: some View {
        Section("Texture displacement") {
            Button("Choose PNG height map…") { chooseTexture = true }
                .disabled(importingTexture)
            if importingTexture { ProgressView("Reading height map…") }
            if let textureMap { Text(verbatim: textureMap.name).font(.caption) }
            LabeledContent("Depth (mm)") {
                TextField("Depth", text: $textureDepth).keyboardType(.numbersAndPunctuation).multilineTextAlignment(.trailing)
            }
            LabeledContent("Tile size (mm)") {
                TextField("Tile size", text: $textureTileSize).keyboardType(.numbersAndPunctuation).multilineTextAlignment(.trailing)
            }
            LabeledContent("Refinement (mm, 0 = automatic)") {
                TextField("Refinement", text: $textureRefinement).keyboardType(.numbersAndPunctuation).multilineTextAlignment(.trailing)
            }
            Picker("Projection", selection: $textureProjection) {
                ForEach(OrcaEngine.TextureProjection.allCases) { projection in
                    Text(projection.title).tag(projection)
                }
            }
            Toggle("Invert height map", isOn: $invertTexture)
            Text("Bakes relief into the selected part’s geometry for slicing and export. Its copies share the relief.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Bake texture displacement") {
                guard let textureMap,
                      let depth = Float(textureDepth.replacingOccurrences(of: ",", with: ".")),
                      let tileSize = Float(textureTileSize.replacingOccurrences(of: ",", with: ".")),
                      let refinement = Float(textureRefinement.replacingOccurrences(of: ",", with: ".")) else {
                    failure = String(localized: "Enter a valid depth, tile size and refinement")
                    return
                }
                run(.textureDisplacement(part: selectedPart, png: textureMap.png, depth: depth,
                    tileSize: tileSize, refinement: refinement, projection: textureProjection, invert: invertTexture))
            }
            .disabled(textureMap == nil || importingTexture)
            .accessibilityIdentifier("bake-texture-displacement")
        }
        .disabled(!hasSelection || partNames.isEmpty)
    }

    private func importTextureMap(_ url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        textureMap = nil
        importingTexture = true
        Task { @MainActor in
            defer {
                if accessing { url.stopAccessingSecurityScopedResource() }
                importingTexture = false
            }
            do {
                let png = try await Task.detached(priority: .userInitiated) {
                    let staged = try DocumentImportStore.temporary.copy(url)
                    defer {
                        if staged != url { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
                    }
                    let size = try staged.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    guard let size, size <= 80 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
                    return try Data(contentsOf: staged, options: .mappedIfSafe)
                }.value
                textureMap = TextureMap(name: url.lastPathComponent, png: png)
            } catch {
                failure = String(localized: "Choose a readable 8-bit PNG height map up to 4096 × 4096 pixels and 80 MiB.")
            }
        }
    }

    private func run(_ edit: OrcaEngine.MeshEdit) {
        Task { @MainActor in
            if await engine.editMesh(edit) { onComplete() }
            else { failure = engine.lastMessage }
        }
    }

    private func refreshParts() {
        guard !engine.sessionBusy else { return }
        partNames = engine.modelPartNames(object: engine.selectedObjectIndex)
        if !partNames.indices.contains(selectedPart) { selectedPart = 0 }
    }
}

private struct OrcaLogoMark: View {
    var body: some View {
        Group {
            #if canImport(UIKit)
            if let ui = UIImage(named: "OrcaSlicerLogo") {
                Image(uiImage: ui)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: "seal.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(OrcaTheme.accent)
            }
            #else
            Image("OrcaSlicerLogo").resizable().scaledToFit()
            #endif
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityLabel("OrcaSlicer")
    }
}

#Preview {
    OrcaRootView(cloudAccount: OrcaCloudAccount()).preferredColorScheme(.dark)
}
