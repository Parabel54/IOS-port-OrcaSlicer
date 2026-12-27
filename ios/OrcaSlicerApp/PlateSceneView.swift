// SceneKit prepare view: build plate + real mesh from libslic3r + G-code paths.
// Coordinate convention:
//   libslic3r is Z-up (XY bed). SceneKit is Y-up.
//   All print geometry lives under "content" node rotated R_x(-90°):
//     (x, y, z)_slic3r  →  (x, z, -y)_scenekit
//   so the bed stays a simple XY plane and the grid always sits under the model.

import SwiftUI
import SceneKit
import simd
import ObjectiveC
import Metal
import UIKit

/// Retain the exact images sampled by the standalone simulator assertions.
private func recordGraphicsFixture(_ image: CGImage, named name: String) {
    #if targetEnvironment(simulator)
    guard ProcessInfo.processInfo.environment["ORCA_GRAPHICS_SOURCE"] != nil,
          let data = UIImage(cgImage: image).pngData() else { return }
    do {
        try data.write(to: FileManager.default.temporaryDirectory.appendingPathComponent(name + ".png"), options: .atomic)
    } catch { NSLog("Cannot write graphics fixture %@: %@", name, error.localizedDescription) }
    #endif
}

enum FilamentColor {
    static func uiColor(_ hex: String) -> UIColor {
        let text = String(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#\" ")).prefix(6))
        let value = UInt32(text, radix: 16) ?? 0x009688
        return UIColor(red: CGFloat((value >> 16) & 255)/255, green: CGFloat((value >> 8) & 255)/255,
                       blue: CGFloat(value & 255)/255, alpha: 1)
    }
}

struct CollisionVolumePreview: Decodable, Equatable {
    let positions: [Float]
    let indices: [UInt32]
    let footprint: [Float]
    let colors: [Float]
}

/// Native MMU annotations retain their own subdivided topology and filament ID.
/// Keep them under the corresponding object so live transforms move both.
struct PaintedFilamentRegion {
    var objectIndex: Int
    var filamentIndex: Int
    var mesh: MeshGeometry
}

struct PrepareObjectLabel: Equatable {
    let objectIndex: Int
    let instanceIndex: Int
    let title: String
    let center: SIMD3<Float>
}

private final class PrepareLabelOverlay: UIView {
    private final class Chip: UILabel {
        override func drawText(in rect: CGRect) { super.drawText(in: rect.insetBy(dx: 6, dy: 2)) }
    }

    private var labels: [PrepareObjectLabel] = []
    private var widths: [CGFloat] = []
    private var chips: [Chip] = []
    private var font = UIFont.preferredFont(forTextStyle: .caption1)
    private var selection = -1

    func update(_ labels: [PrepareObjectLabel], selection: Int) -> Bool {
        let changed = self.labels != labels
        let selectionChanged = self.selection != selection
        self.selection = selection
        if changed {
            self.labels = labels
            widths.removeAll()
        }
        return changed || selectionChanged
    }

    func project(in view: SCNView) {
        guard let camera = view.pointOfView, let lens = camera.camera,
              let content = view.scene?.rootNode.childNode(withName: "content", recursively: false),
              bounds.width > 20, bounds.height > 20 else {
            chips.forEach { $0.isHidden = true }
            return
        }
        let preferredFont = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: view.traitCollection)
        if widths.isEmpty || font != preferredFont {
            font = preferredFont
            widths = labels.map { ceil(($0.title as NSString).size(withAttributes: [.font: font]).width) + 12 }
        }

        // The camera uses SceneKit's vertical field of view. Read model transforms
        // so layout follows the current gesture even before SceneKit commits its frame.
        let plateToEye = camera.simdWorldTransform.inverse * content.simdWorldTransform
        let orthographic = lens.usesOrthographicProjection
        let scale = orthographic ? Float(lens.orthographicScale)
            : tan(Float(lens.fieldOfView) * .pi / 360)
        let pointsPerUnitAtDepthOne = Float(bounds.height) / (2 * scale)
        let near = Float(lens.zNear), far = Float(lens.zFar)
        let maxWidth = min(300, bounds.width * 0.65)
        let chipHeight = min(ceil(font.lineHeight) + 4, bounds.height - 8)
        let visible = labels.enumerated().compactMap { index, label -> (index: Int, center: CGPoint, depth: Float, selected: Bool)? in
            let eye = plateToEye * SIMD4(label.center, 1)
            let depth = -eye.z
            guard depth >= near, depth <= far else { return nil }
            let pointsPerUnit = orthographic ? pointsPerUnitAtDepthOne : pointsPerUnitAtDepthOne / depth
            let center = CGPoint(x: bounds.midX + CGFloat(eye.x * pointsPerUnit),
                                 y: bounds.midY - CGFloat(eye.y * pointsPerUnit))
            guard bounds.contains(center) else { return nil }
            return (index, center, depth, label.objectIndex == selection)
        }.sorted { lhs, rhs in
            if lhs.selected != rhs.selected { return lhs.selected }
            return lhs.depth == rhs.depth ? lhs.index < rhs.index : lhs.depth < rhs.depth
        }
        var frames: [CGRect] = []
        for item in visible {
            let width = min(maxWidth, widths[item.index])
            let x = min(max(item.center.x - width / 2, 4), bounds.width - width - 4)
            let y = min(max(item.center.y - chipHeight / 2, 4), bounds.height - chipHeight - 4)
            let frame = CGRect(x: x, y: y, width: width, height: chipHeight).integral
            // Give the selected object and the nearest copies first claim on overlapping space.
            guard !frames.contains(where: { $0.intersects(frame.insetBy(dx: -2, dy: -2)) }) else { continue }
            if chips.count == frames.count {
                let chip = Chip()
                chip.textAlignment = .center
                chip.lineBreakMode = .byTruncatingMiddle
                chip.textColor = .white
                chip.backgroundColor = UIColor(white: 0.10, alpha: 0.92)
                chip.layer.cornerRadius = 4
                chip.clipsToBounds = true
                chip.isAccessibilityElement = true
                addSubview(chip)
                chips.append(chip)
            }
            let chip = chips[frames.count]
            let label = labels[item.index]
            if chip.text != label.title { chip.text = label.title }
            if chip.font != font { chip.font = font }
            chip.accessibilityIdentifier = "prepare-label-\(label.objectIndex)-\(label.instanceIndex)"
            chip.layer.borderWidth = item.selected ? 2 : 1
            chip.layer.borderColor = (item.selected ? UIColor.systemOrange : UIColor(white: 0.75, alpha: 1)).cgColor
            chip.frame = frame
            chip.isHidden = false
            frames.append(frame)
        }
        chips.dropFirst(frames.count).forEach { $0.isHidden = true }
    }
}

/// Pause display work without tearing down GPU resources during background/exit.
/// The scene is released only when the representable is actually dismantled.
private final class PlateSCNView: SCNView {
    private var observers: [NSObjectProtocol] = []
    private var labelOverlay: PrepareLabelOverlay?
    weak var outlineMaterial: SCNMaterial? {
        didSet {
            if outlineMaterial !== oldValue { updateOutlineWidth() }
        }
    }

    override init(frame: CGRect, options: [String: Any]? = nil) {
        super.init(frame: frame, options: options)
        observeLifecycle()
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        observeLifecycle()
    }
    private func observeLifecycle() {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setRenderingActive(false)
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setRenderingActive(true)
            }
        ]
    }
    func setRenderingActive(_ active: Bool) {
        isPlaying = active
        scene?.isPaused = !active
        if active { invalidateLabelProjection() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateOutlineWidth()
        if let labelOverlay {
            labelOverlay.frame = bounds
            labelOverlay.project(in: self)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            invalidateLabelProjection()
        }
    }

    func setObjectLabels(_ labels: [PrepareObjectLabel], selection: Int, navigator: UIView?) {
        guard !labels.isEmpty else {
            labelOverlay?.removeFromSuperview()
            labelOverlay = nil
            return
        }
        if labelOverlay == nil {
            let overlay = PrepareLabelOverlay(frame: bounds)
            overlay.isUserInteractionEnabled = false
            if let navigator { insertSubview(overlay, belowSubview: navigator) }
            else { addSubview(overlay) }
            labelOverlay = overlay
        }
        if labelOverlay?.update(labels, selection: selection) == true { setNeedsLayout() }
    }

    func invalidateLabelProjection() {
        if labelOverlay != nil { setNeedsLayout() }
    }

    private func updateOutlineWidth() {
        outlineMaterial?.setValue(Float(6 / max(bounds.height, 1)), forKey: "orcaOutlineClipWidth")
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
}

enum PlateTouchMode: String, CaseIterable, Identifiable {
    case orbit = "Orbit", pan = "Pan", move = "Move", rotate = "Rotate", scale = "Scale", layOnFace = "Lay on face", select = "Select"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .orbit: return "globe"
        case .pan: return "hand.draw"
        case .move: return "arrow.up.and.down.and.arrow.left.and.right"
        case .rotate: return "rotate.3d"
        case .scale: return "arrow.up.left.and.arrow.down.right"
        case .layOnFace: return "cube.transparent"
        case .select: return "cursorarrow"
        }
    }
}

enum CameraPreset: String, CaseIterable {
    case front = "Front", right = "Right", back = "Back", left = "Left", top = "Top", bottom = "Bottom", home = "Home", plate = "Plate"
    var direction: SIMD3<Float> {
        switch self {
        case .front: return SIMD3(0, 0, 1)
        case .back: return SIMD3(0, 0, -1)
        case .right: return SIMD3(1, 0, 0)
        case .left: return SIMD3(-1, 0, 0)
        case .top: return SIMD3(0, 1, 0)
        case .bottom: return SIMD3(0, -1, 0)
        case .home: return simd_normalize(SIMD3(0.55, 0.65, 0.8))
        case .plate: return simd_normalize(SIMD3(0, 1, 1))
        }
    }

    var orientation: simd_quatf {
        let backward = direction
        let up: SIMD3<Float> = self == .top ? SIMD3(0, 0, -1) : self == .bottom ? SIMD3(0, 0, 1) : SIMD3(0, 1, 0)
        let right = simd_normalize(simd_cross(up, backward))
        let upward = simd_cross(backward, right)
        // An orthonormal camera basis also handles the exact 180-degree Back
        // view, where a look-at rotation can retain the previous orientation.
        return simd_quatf(simd_float3x3(columns: (right, upward, backward)))
    }
}

enum CameraProjection {
    case perspective, orthographic
}

struct CameraFitRequest: Equatable {
    enum Target: Equatable { case content, plate, selection }

    let target: Target
    private let id = UUID()

    init(_ target: Target = .content) { self.target = target }
}

enum PaintDirection: String, CaseIterable {
    case free = "Freehand", vertical = "Vertical", horizontal = "Horizontal"

    func constrain(_ point: CGPoint, from anchor: CGPoint?) -> CGPoint {
        guard let anchor else { return point }
        switch self {
        case .vertical: return CGPoint(x: anchor.x, y: point.y)
        case .horizontal: return CGPoint(x: point.x, y: anchor.y)
        case .free: return point
        }
    }
}

struct PrepareOverhangSettings: Equatable, Sendable {
    let normalLimit: Float
    let up: SIMD3<Float>

    init(paintLimitDegrees: Float, up: SIMD3<Float>) {
        normalLimit = -cos(paintLimitDegrees * .pi / 180)
        self.up = up
    }

    init(option: (String) -> String?) {
        func absolute(_ key: String, relativeTo reference: Double, default fallback: Double) -> Double {
            guard let value = option(key)?.trimmingCharacters(in: .whitespaces),
                  let number = Double(value.trimmingCharacters(in: CharacterSet(charactersIn: "%"))), number.isFinite
            else { return fallback }
            return value.hasSuffix("%") ? reference * number / 100 : number
        }
        let angle: Double
        let degrees = absolute("support_threshold_angle", relativeTo: 1, default: 30)
        if degrees > 0 {
            angle = min(degrees + 1, 89) * .pi / 180
        } else if option("support_type")?.hasPrefix("tree") == true {
            angle = .pi / 6
        } else {
            let diameters: [Double] = option("nozzle_diameter")?.split(separator: ",").map {
                let diameter = Double($0.trimmingCharacters(in: .whitespaces)) ?? 0.4
                return diameter.isFinite && diameter > 0 ? diameter : 0.4
            } ?? []
            let wallTool = max(1, option("outer_wall_filament_id").flatMap(Int.init) ?? 1) - 1
            let diameter = diameters.indices.contains(wallTool) ? diameters[wallTool] : (diameters.first ?? 0.4)
            let width = absolute("outer_wall_line_width", relativeTo: diameter, default: 0)
            let defaultWidth = absolute("line_width", relativeTo: diameter, default: 0)
            let perimeter = width > 0 ? width : (defaultWidth > 0 ? defaultWidth : diameter)
            let overlap = absolute("support_threshold_overlap", relativeTo: perimeter, default: perimeter / 2)
            let offset = max(0, perimeter - overlap)
            let height = absolute("layer_height", relativeTo: 1, default: 0.2)
            angle = offset <= 0.0001 ? 89 * .pi / 180 : min(atan(max(0, height) / offset), 89 * .pi / 180)
        }
        normalLimit = Float(-cos(angle))
        let x = absolute("build_plate_tilt_x", relativeTo: 1, default: 0) * .pi / 180
        let y = absolute("build_plate_tilt_y", relativeTo: 1, default: 0) * .pi / 180
        up = simd_normalize(SIMD3(Float(tan(y)), Float(tan(x)), 1))
    }

    func facets(in mesh: MeshGeometry, cancelled: () -> Bool = { false }) -> (overhangs: [UInt32], contacts: [UInt32]) {
        func point(_ index: UInt32) -> SIMD3<Float> {
            let offset = 3 * Int(index)
            return SIMD3(mesh.positions[offset], mesh.positions[offset + 1], mesh.positions[offset + 2])
        }
        var overhangs: [UInt32] = [], contacts: [UInt32] = []
        for face in 0..<(mesh.indices.count / 3) {
            if face % 4096 == 0, cancelled() { return ([], []) }
            let offset = face * 3
            let i = mesh.indices[offset], j = mesh.indices[offset + 1], k = mesh.indices[offset + 2]
            guard max(i, max(j, k)) < mesh.vertexCount else { continue }
            let a = point(i), b = point(j), c = point(k)
            let normal = simd_cross(b - a, c - a)
            let length = simd_length(normal)
            guard length > 0.0000001 else { continue }
            if max(abs(a.z), max(abs(b.z), abs(c.z))) < 0.1 {
                contacts.append(contentsOf: [i, j, k])
            } else if simd_dot(normal, up) / length < normalLimit - 0.0001 {
                overhangs.append(contentsOf: [i, j, k])
            }
        }
        return (overhangs, contacts)
    }
}

/// Desktop Camera::auto_type only returns to perspective after an automatic
/// face view. A manual projection choice cancels that automatic transition.
struct CameraViewPolicy {
    private var automaticallyAligned = false

    mutating func select(_ view: CameraPreset, automatic: Bool, current: CameraProjection) -> CameraProjection {
        guard automatic else { reset(); return current }
        if view != .home && view != .plate { automaticallyAligned = true; return .orthographic }
        return orbit(automatic: automatic, current: current)
    }

    mutating func orbit(automatic: Bool, current: CameraProjection) -> CameraProjection {
        let next: CameraProjection = automatic && automaticallyAligned ? .perspective : current
        reset()
        return next
    }

    mutating func reset() { automaticallyAligned = false }
}

/// Incremental deltas keep the cursor fixed when changing scrubbing precision.
struct ToolpathScrubGesture {
    enum Precision {
        case normal, fine, veryFine, moveByMove
        var label: String {
            switch self {
            case .normal: return "Drag up/down for finer control"
            case .fine: return "Fine scrubbing"
            case .veryFine: return "Very fine scrubbing"
            case .moveByMove: return "Move by move"
            }
        }
    }
    var value: Double
    let origin: CGPoint
    var previous: CGPoint
    private(set) var precision: Precision = .normal

    mutating func update(to point: CGPoint, width: CGFloat, range: ClosedRange<Double>) -> Double {
        guard point.x.isFinite, point.y.isFinite, width > 0 else { return value }
        let distance = abs(point.y - origin.y)
        precision = distance < 36 ? .normal : distance < 72 ? .fine : distance < 108 ? .veryFine : .moveByMove
        let scale: Double
        switch precision {
        case .normal: scale = (range.upperBound - range.lowerBound) / Double(width)
        case .fine: scale = (range.upperBound - range.lowerBound) / Double(width) * 0.1
        case .veryFine: scale = (range.upperBound - range.lowerBound) / Double(width) * 0.01
        case .moveByMove: scale = 0.125
        }
        value = max(range.lowerBound, min(range.upperBound, value + Double(point.x - previous.x) * scale))
        previous = point
        return value
    }
}

struct ManualToolpathScrubber: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var onEditingChanged: (Bool) -> Void
    @State private var precision: ToolpathScrubGesture.Precision = .normal

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            NativeSlider(value: $value, range: range, onEditingChanged: onEditingChanged,
                         onPrecision: { precision = $0 }).frame(height: 44)
            Text(precision.label).font(.caption).foregroundStyle(.secondary)
        }
    }

    private struct NativeSlider: UIViewRepresentable {
        @Binding var value: Double
        let range: ClosedRange<Double>
        var onEditingChanged: (Bool) -> Void
        var onPrecision: (ToolpathScrubGesture.Precision) -> Void

        func makeUIView(context: Context) -> PrecisionSlider {
            let slider = PrecisionSlider()
            slider.minimumValue = 0; slider.maximumValue = 1
            slider.minimumTrackTintColor = UIColor(red: 0, green: 150/255, blue: 136/255, alpha: 1)
            slider.accessibilityLabel = "Toolpath move"
            slider.accessibilityHint = "Drag sideways. Move your finger above or below the slider for finer control. Adjust by one move with VoiceOver."
            return slider
        }
        func updateUIView(_ slider: PrecisionSlider, context: Context) {
            slider.range = range
            slider.cursor = value
            slider.changed = { value = $0 }
            slider.editing = onEditingChanged
            slider.precisionChanged = onPrecision
            slider.refresh()
        }
        static func dismantleUIView(_ slider: PrecisionSlider, coordinator: ()) {
            slider.changed = nil; slider.editing = nil; slider.precisionChanged = nil
        }
    }

    final class PrecisionSlider: UISlider {
        var range: ClosedRange<Double> = 0...1
        var cursor = 0.0
        var changed: ((Double) -> Void)?
        var editing: ((Bool) -> Void)?
        var precisionChanged: ((ToolpathScrubGesture.Precision) -> Void)?
        private var gesture: ToolpathScrubGesture?

        override init(frame: CGRect) {
            super.init(frame: frame)
            addTarget(self, action: #selector(nativeValueChanged), for: .valueChanged)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func refresh() {
            let span = range.upperBound - range.lowerBound
            isEnabled = span > 0
            setValue(span > 0 ? Float((cursor - range.lowerBound) / span) : 0, animated: false)
            accessibilityValue = "Move \((max(0, cursor + 1)).formatted(.number.precision(.fractionLength(0...2)))) of \(Int(range.upperBound) + 1)"
        }
        private func report(_ next: Double) {
            cursor = max(range.lowerBound, min(range.upperBound, next))
            refresh()
            changed?(cursor)
        }
        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            let point = touch.location(in: self)
            gesture = ToolpathScrubGesture(value: cursor, origin: point, previous: point)
            guard super.beginTracking(touch, with: event) else { gesture = nil; return false }
            refresh()
            editing?(true)
            return true
        }
        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard var state = gesture else { return false }
            let width = trackRect(forBounds: bounds).width - thumbRect(forBounds: bounds,
                trackRect: trackRect(forBounds: bounds), value: value).width
            let next = state.update(to: touch.location(in: self), width: max(1, width), range: range)
            gesture = state
            precisionChanged?(state.precision)
            report(next)
            return true
        }
        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            super.endTracking(touch, with: event)
            finish()
        }
        override func cancelTracking(with event: UIEvent?) {
            super.cancelTracking(with: event)
            finish()
        }
        private func finish() {
            gesture = nil
            precisionChanged?(.normal)
            editing?(false)
        }
        @objc private func nativeValueChanged() {
            // Retain native accessibility/test adjustments as well as touches.
            guard gesture == nil else { return }
            report(range.lowerBound + Double(value) * (range.upperBound - range.lowerBound))
            editing?(false)
        }
        override func accessibilityIncrement() {
            report(floor(cursor) + 1); editing?(false)
        }
        override func accessibilityDecrement() {
            report(ceil(cursor) - 1); editing?(false)
        }
    }
}

/// Interactive build plate with official-engine mesh geometry + optional G-code paths.
struct LayFacePreview: Sendable {
    let id = UUID()
    let object: Int
    let revision: Int
    var copy: Int32 = -1
    var vertices: [SIMD3<Float>] = []
    var indices: [UInt32] = []
    // SceneKit reports triangle indices in element order. Each triangle points
    // back to its native hull normal, independent of the display offset.
    var normals: [SIMD3<Float>] = []

    mutating func append(normal: SIMD3<Float>, xyz: UnsafePointer<Float>, count: Int) {
        guard count >= 3 else { return }
        let base = UInt32(vertices.count)
        for i in 0..<count { vertices.append(SIMD3(xyz[3*i], xyz[3*i+1], xyz[3*i+2])) }
        for i in 1..<(count - 1) {
            indices.append(contentsOf: [base, base + UInt32(i), base + UInt32(i+1)])
            normals.append(normal)
        }
    }
}

struct PlaneCutPreview: Equatable, Sendable {
    let point: SIMD3<Float>
    let normal: SIMD3<Float>
    let sideLength: Float
}

/// Each native mask export owns a snapshot. Copies of the viewport can identify
/// the same mask without comparing every vertex on the main thread.
final class PaintMask: Sendable {
    let mesh: MeshGeometry

    init(_ mesh: MeshGeometry) { self.mesh = mesh }
}

enum PlateShadowMode: String {
    case off, fixed = "static", orbit
}

struct PlateSceneView: UIViewRepresentable {
    static let cameraControlsBottomInset: CGFloat = 112
    static let navigationCubeSize: CGFloat = 84

    var mesh: MeshGeometry?
    var framingBounds: (min: SIMD3<Float>, max: SIMD3<Float>)? = nil
    var meshRevision: Int = 0
    /// Per-object meshes for tap-to-select (same order as engine.objectNames).
    var objectMeshes: [MeshGeometry] = []
    var objectColors: [UIColor] = []
    /// Assembly parts are already in assembled world space. Move the nodes only.
    var assemblyOffsets: [SIMD3<Float>]? = nil
    var paintedFilaments: [PaintedFilamentRegion] = []
    var filamentColors: [UIColor] = []
    var filamentPaintRevision: Int = 0
    var collisionVolumePreview: CollisionVolumePreview?
    var collisionVolumeRevision = 0
    private static let collisionVolumeCategory = 1 << 2
    private static let imexToolheadCategory = 1 << 3
    private static let cutPlaneCategory = 1 << 4

    var selectedObjectIndex: Int = -1
    var allowsWholePlateGestures: Bool = true
    var gcodeNode: SCNNode? = nil
    var showGCode: Bool = false
    var toolheadPosition: SCNVector3?
    var toolheadMove: Double? = nil
    var toolpathGeometry: GCodePathGeometry? = nil
    var showToolhead = false
    var smoothToolhead = true
    var imexToolheads: PreviewIMEXToolheads?
    var showIMEXFootprints = true
    var colorIMEXByFilament = false
    var toolheadEndMove: Double?
    var showShell: Bool = false
    var bedSize: SIMD2<Float> = SIMD2(220, 220)
    var show3DNavigator = true
    var showAxes = true
    var showGridlines = true
    var objectLabels: [PrepareObjectLabel] = []
    var showOutline = false
    var showWireframe = false
    var showXRay = false
    var realisticView = false
    var realisticShadowMode: PlateShadowMode = .off
    var realisticOcclusion = false
    var overhangSettings: PrepareOverhangSettings?
    /// Optional machine bed texture / cover PNG path (from system profiles)
    var bedTexturePath: String? = nil
    var accent: UIColor = UIColor(red: 0, green: 150 / 255, blue: 136 / 255, alpha: 1)
    /// Prepare tab: pan on bed plane moves selected object(s) in mm (slic3r XY).
    var touchMode: PlateTouchMode = .orbit
    var fitRequest = CameraFitRequest()
    var cameraView: CameraPreset = .home
    var projection: CameraProjection = .perspective
    var onCameraView: ((CameraPreset) -> Void)? = nil
    var onOrbitBegin: (() -> Void)? = nil
    var rotationAxis: Int = 2
    /// Tap object to select; drag on object to move (without requiring Move gizmo).
    var selectMode: Bool { [.select, .move, .rotate, .scale, .layOnFace].contains(touchMode) }
    var moveMode: Bool { touchMode == .move }
    var onScaleCommit: ((Float, Int) -> Void)? = nil
    var onRotateCommit: ((Float, Int) -> Void)? = nil
    /// Measure gizmo: tap places points in slic3r XYZ (mm).
    var measureMode: Bool = false
    var measurement = PlateMeasurement()
    /// Paint gizmo: tap/drag paints facets via libslic3r FacetsAnnotation.
    var paintMode: Bool = false
    var paintDirection: PaintDirection = .free
    var highlightSupportPaint = false
    var needsTapGesture: Bool { measureMode || paintMode || selectMode || assemblyOffsets != nil }
    var hidesOverhangs: Bool { showGCode || (paintMode ? !highlightSupportPaint : showXRay) }
    /// Painted facet overlay mesh (world slic3r coords)
    var paintOverlay: PaintMask? = nil
    /// Overlay color for current paint kind
    var paintOverlayColor: UIColor = UIColor(red: 0.2, green: 0.85, blue: 0.35, alpha: 0.85)
    var cutPlane: PlaneCutPreview? = nil
    /// Called when a drag ends: Δx, Δy mm and the object index that was dragged (-1 = all).
    var onDragCommit: ((Float, Float, Int) -> Void)? = nil
    /// Live visual feedback during drag (optional status text).
    var onDragLive: ((Float, Float) -> Void)? = nil
    /// Measure tap in slic3r coordinates (x,y,z mm).
    var onMeasurePick: ((PlateMeasurement.Pick) -> Void)? = nil
    /// Paint hit in slic3r XYZ mm (first stroke of a gesture sets recordUndo via parent).
    struct PaintHit {
        let object: Int
        let face: Int
        let point: SIMD3<Float>
        let eye: SIMD3<Float>
    }
    var onPaintHit: ((PaintHit, Bool /*isBegin*/) -> Void)? = nil
    /// User tapped an object on the plate (-1 = empty bed / deselect).
    var onSelectObject: ((Int) -> Void)? = nil
    var layFaces: LayFacePreview?
    var onLayTarget: ((Int, Int) -> Void)?
    var onFacePick: ((LayFacePreview, SIMD3<Float>) -> Void)? = nil
    var benchmarkSource: SceneBenchmarkSource? = nil

    /// Run on the simulator main thread against a real SceneKit camera.
    static func cameraSmokeTest(includePreview: Bool = true, includePaint: Bool = true, onFailure: ((String) -> Void)? = nil) -> Bool {
        func fail(_ detail: String, line: Int = #line) -> Bool {
            let message = "Camera assertion \(line): " + detail
            onFailure?(message); NSLog("%@", message)
            return false
        }
        var policy = CameraViewPolicy()
        guard policy.select(.top, automatic: false, current: .perspective) == .perspective,
              policy.select(.front, automatic: true, current: .perspective) == .orthographic,
              policy.orbit(automatic: true, current: .orthographic) == .perspective,
              policy.select(.right, automatic: true, current: .perspective) == .orthographic else { return fail("automatic projection policy") }
        policy.reset() // Explicit manual orthographic choice.
        guard policy.orbit(automatic: true, current: .orthographic) == .orthographic,
              policy.select(.home, automatic: true, current: .orthographic) == .orthographic,
              policy.select(.bottom, automatic: true, current: .perspective) == .orthographic,
              policy.select(.home, automatic: true, current: .orthographic) == .perspective else { return fail("manual projection policy") }
        let view = PlateSCNView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.scene = SCNScene()
        view.setRenderingActive(false)
        guard view.scene?.isPaused == true, !view.isPlaying else { return fail("render pause state") }
        view.setRenderingActive(true)
        guard view.scene?.isPaused == false else { return fail("render resume state") }
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.position = SCNVector3(50, 60, 80)
        camera.look(at: SCNVector3Zero)
        view.scene?.rootNode.addChildNode(camera)
        view.pointOfView = camera
        view.defaultCameraController.pointOfView = camera
        view.defaultCameraController.automaticTarget = false
        view.defaultCameraController.target = SCNVector3Zero
        view.defaultCameraController.interactionMode = .orbitTurntable
        let coordinator = Coordinator()
        coordinator.installGestures(on: view)
        guard coordinator.panGesture?.maximumNumberOfTouches == 1, coordinator.pinchGesture != nil else { return fail("one-finger pan and pinch recognizers") }
        let distance = simd_length(SIMD3<Float>(50, 60, 80))
        coordinator.zoom(scale: 2, view: view)
        SCNTransaction.flush()
        guard abs(simd_length(SIMD3<Float>(camera.position.x, camera.position.y, camera.position.z)) - distance / 2) < 0.01 else { return fail("pinch distance \(simd_length(camera.simdPosition)) expected \(distance / 2)") }
        let panPoint = view.unprojectPoint(SCNVector3(150, 200, view.projectPoint(SCNVector3Zero).z))
        let before = camera.position
        coordinator.cameraDrag(delta: CGPoint(x: 35, y: 25), view: view, mode: .pan)
        SCNTransaction.flush()
        let panProjected = view.projectPoint(panPoint)
        guard abs(panProjected.x - 185) < 0.5, abs(panProjected.y - 225) < 0.5 else {
            return fail("perspective pan followed \(panProjected), expected (185,225)")
        }
        let target = view.defaultCameraController.target
        guard abs(camera.position.x - before.x - target.x) < 0.01,
              abs(camera.position.y - before.y - target.y) < 0.01,
              abs(target.x) + abs(target.y) + abs(target.z) > 0.01 else { return fail("pan camera \(camera.position) target \(target)") }
        let beforeOrbit = camera.position
        coordinator.cameraDrag(delta: CGPoint(x: 60, y: 20), view: view, mode: .orbit)
        let afterOrbit = camera.position
        let offset = SIMD3<Float>(afterOrbit.x - target.x, afterOrbit.y - target.y, afterOrbit.z - target.z)
        guard abs(simd_length(offset) - distance / 2) < 0.1,
              abs(afterOrbit.x - beforeOrbit.x) + abs(afterOrbit.z - beforeOrbit.z) > 0.01 else { return fail("orbit radius \(simd_length(offset)) expected \(distance / 2)") }
        // A zero-distance touch must preserve both framing and orientation.
        let orientation = camera.simdOrientation
        coordinator.cameraDrag(delta: .zero, view: view, mode: .orbit)
        guard simd_length(camera.simdPosition - SIMD3<Float>(afterOrbit.x, afterOrbit.y, afterOrbit.z)) < 0.001,
              abs(simd_dot(orientation.vector, camera.simdOrientation.vector)) > 0.9999 else { return fail("stationary orbit changed camera position/orientation") }
        let originalSize = view.bounds.size
        let startPosition = camera.simdPosition
        let startOrientation = camera.simdOrientation
        coordinator.cameraDrag(delta: CGPoint(x: originalSize.width * 0.1, y: 0), view: view, mode: .orbit)
        let phonePosition = camera.simdPosition
        camera.simdPosition = startPosition
        camera.simdOrientation = startOrientation
        view.frame.size = CGSize(width: 1024, height: 1366)
        coordinator.cameraDrag(delta: CGPoint(x: 102.4, y: 0), view: view, mode: .orbit)
        guard simd_length(camera.simdPosition - phonePosition) < 0.01 else { return fail("normalized phone/tablet orbit delta \(simd_length(camera.simdPosition - phonePosition))") }
        coordinator.cameraDrag(delta: CGPoint(x: -102.4, y: 0), view: view, mode: .orbit)
        guard simd_length(camera.simdPosition - startPosition) < 0.01 else { return fail("reverse orbit delta \(simd_length(camera.simdPosition - startPosition))") }
        // Projection queries read the presentation tree. Commit synthetic
        // changes just as the real view does between rendered input frames.
        SCNTransaction.flush()
        let anchor = CGPoint(x: 400, y: 500)
        let depth = view.projectPoint(view.defaultCameraController.target).z
        let focus = view.unprojectPoint(SCNVector3(Float(anchor.x), Float(anchor.y), depth))
        coordinator.zoom(scale: 1.5, view: view, anchor: anchor)
        SCNTransaction.flush()
        let projected = view.projectPoint(focus)
        guard abs(projected.x - Float(anchor.x)) < 0.5,
              abs(projected.y - Float(anchor.y)) < 0.5 else { return fail("perspective pinch anchor \(projected) expected \(anchor)") }
        let probe = view.defaultCameraController.target
        let probeOffset = camera.simdWorldRight * 5
        let projectionProbe = SCNVector3(probe.x + probeOffset.x, probe.y + probeOffset.y, probe.z + probeOffset.z)
        let perspectivePoint = view.projectPoint(projectionProbe)
        let beforeProjection = camera.simdPosition
        coordinator.setProjection(.orthographic, view: view)
        SCNTransaction.flush()
        let orthographicPoint = view.projectPoint(projectionProbe)
        guard camera.camera?.usesOrthographicProjection == true,
              simd_length(camera.simdPosition - beforeProjection) < 0.001,
              abs(perspectivePoint.x - orthographicPoint.x) < 0.5,
              abs(perspectivePoint.y - orthographicPoint.y) < 0.5 else { return fail("perspective/orthographic span \(perspectivePoint) -> \(orthographicPoint), FOV \(camera.camera?.fieldOfView ?? 0)") }
        let orthoScale = camera.camera?.orthographicScale ?? 0
        let orthoDepth = view.projectPoint(probe).z
        let orthoFocus = view.unprojectPoint(SCNVector3(Float(anchor.x), Float(anchor.y), orthoDepth))
        coordinator.zoom(scale: 1.5, view: view, anchor: anchor)
        SCNTransaction.flush()
        let zoomedFocus = view.projectPoint(orthoFocus)
        guard abs((camera.camera?.orthographicScale ?? 0) - orthoScale / 1.5) < 0.001,
              abs(zoomedFocus.x - Float(anchor.x)) < 0.5,
              abs(zoomedFocus.y - Float(anchor.y)) < 0.5 else { return fail("orthographic pinch anchor \(zoomedFocus) expected \(anchor), scale \(camera.camera?.orthographicScale ?? 0) expected \(orthoScale / 1.5)") }
        let beforePan = camera.simdPosition
        let oldTarget = view.defaultCameraController.target
        coordinator.cameraDrag(delta: CGPoint(x: 30, y: -15), view: view, mode: .pan)
        let pannedTarget = view.defaultCameraController.target
        let shift = SIMD3<Float>(pannedTarget.x - oldTarget.x, pannedTarget.y - oldTarget.y, pannedTarget.z - oldTarget.z)
        guard simd_length(camera.simdPosition - beforePan - shift) < 0.001, simd_length(shift) > 0.001 else { return fail("orthographic pan shift \(shift)") }
        let center = SIMD3<Float>(pannedTarget.x, pannedTarget.y, pannedTarget.z)
        let side = center + camera.simdWorldRight * 5
        SCNTransaction.flush()
        let beforeSwitch = view.projectPoint(SCNVector3(side.x, side.y, side.z))
        coordinator.setProjection(.perspective, view: view)
        SCNTransaction.flush()
        let afterSwitch = view.projectPoint(SCNVector3(side.x, side.y, side.z))
        guard camera.camera?.usesOrthographicProjection == false,
              abs(beforeSwitch.x - afterSwitch.x) < 0.5,
              abs(beforeSwitch.y - afterSwitch.y) < 0.5 else { return fail("orthographic/perspective span \(beforeSwitch) -> \(afterSwitch)") }
        let finalTarget = view.defaultCameraController.target
        camera.position = SCNVector3(finalTarget.x, finalTarget.y + 100, finalTarget.z + 0.01)
        camera.look(at: finalTarget)
        let top = camera.simdPosition
        coordinator.cameraDrag(delta: .zero, view: view, mode: .orbit)
        coordinator.cameraDrag(delta: CGPoint(x: 10, y: 0), view: view, mode: .orbit)
        guard abs(camera.simdPosition.y - top.y) < 0.001 else { return fail("pole orbit changed Y from \(top.y) to \(camera.simdPosition.y)") }
        camera.name = "camera"
        coordinator.frameCamera(view: view, minimum: SIMD3(0, 0, 990), maximum: SIMD3(10, 10, 1010))
        SCNTransaction.flush()
        let raisedTarget = view.defaultCameraController.target
        guard abs(raisedTarget.y - 1000) < 0.001, camera.position.y > raisedTarget.y else { return fail("raised framing target \(raisedTarget) camera \(camera.position)") }
        for preset in CameraPreset.allCases {
            coordinator.frameCamera(view: view, minimum: SIMD3(0, 0, 990), maximum: SIMD3(10, 10, 1010), preset: preset)
            SCNTransaction.flush()
            let center = SIMD3<Float>(5, 1000, -5)
            let direction = simd_normalize(camera.simdPosition - center)
            guard simd_dot(direction, preset.direction) > 0.999,
                  simd_dot(camera.simdOrientation.act(SIMD3<Float>(0, 0, -1)), -preset.direction) > 0.999 else {
                return fail("preset \(preset) direction \(direction), orientation \(camera.simdOrientation), expected \(preset.direction)")
            }
        }
        for size in [CGSize(width: 390, height: 600), CGSize(width: 1024, height: 768)] {
            view.frame.size = size
            for projection in [CameraProjection.perspective, .orthographic] {
                coordinator.setProjection(projection, view: view)
                SCNTransaction.flush()
                for preset in CameraPreset.allCases {
                    coordinator.frameCamera(view: view, minimum: SIMD3(0, 0, 990), maximum: SIMD3(10, 10, 1010), preset: preset)
                    SCNTransaction.flush()
                    for x in [Float(0), 10] {
                        for y in [Float(0), 10] {
                            for z in [Float(990), 1010] {
                                let point = view.projectPoint(SCNVector3(x, z, -y))
                                guard point.x >= 0, point.x <= Float(size.width),
                                      point.y >= 0, point.y <= Float(size.height), point.z >= 0, point.z <= 1 else {
                                    let pose = camera.simdTransform
                                    let presented = camera.presentation.simdTransform
                                    let center = view.projectPoint(SCNVector3(5, 1000, -5))
                                    SCNTransaction.flush()
                                    let settled = view.projectPoint(SCNVector3(x, z, -y))
                                    return fail("bounds \(size) \(projection) \(preset), point \(point), settled \(settled), source (\(x),\(y),\(z)), center \(center), pose \(pose), presented \(presented), near/far \(camera.camera?.zNear ?? 0)/\(camera.camera?.zFar ?? 0)")
                                }
                            }
                        }
                    }
                }
            }
        }
        var plate = PlateSceneView(framingBounds: (SIMD3(0, 0, 0), SIMD3(20, 40, 60)))
        let bed = plate.makeBedNode(size: plate.bedSize, accent: plate.accent)
        guard let axes = bed.childNode(withName: "bed-axes", recursively: false), axes.childNodes.count == 3,
              let grid = bed.childNode(withName: "bed-gridlines", recursively: false), grid.childNodes.count == 2,
              !axes.isHidden, !grid.isHidden else { return fail("default plate decoration visibility") }
        plate.showAxes = false
        plate.updateBedVisibility(bed)
        guard axes.isHidden, !grid.isHidden else { return fail("axes visibility does not affect gridlines") }
        plate.showGridlines = false
        plate.showAxes = true
        plate.updateBedVisibility(bed)
        guard !axes.isHidden, grid.isHidden, !bed.isHidden else { return fail("gridline visibility leaves axes and plate available") }

        coordinator.view = view
        coordinator.setNavigationCubeVisible(false, on: view)
        guard coordinator.navigationCube == nil else { return fail("hidden navigator is built eagerly") }
        coordinator.setNavigationCubeVisible(true, on: view)
        guard let cube = coordinator.navigationCube, !cube.isHidden else { return fail("navigator is visible") }
        coordinator.setNavigationCubeVisible(false, on: view)
        guard cube.isHidden else { return fail("navigator is hidden") }
        coordinator.setNavigationCubeVisible(true, on: view)
        guard coordinator.navigationCube === cube, !cube.isHidden else { return fail("navigator reuses its scene") }

        let selected = MeshGeometry(positions: [], indices: [], min: SIMD3(1, 2, 3), max: SIMD3(3, 6, 9))
        plate.objectMeshes = [selected]
        plate.selectedObjectIndex = 0
        let targets: [(CameraFitRequest.Target, SIMD3<Float>)] = [(.content, SIMD3(10, 30, -20)),
            (.plate, SIMD3(110, 0, -110)), (.selection, SIMD3(2, 6, -4))]
        for (target, center) in targets {
            let bounds = plate.fitBounds(for: target)
            coordinator.frameCamera(view: view, minimum: bounds.min, maximum: bounds.max)
            let actual = view.defaultCameraController.target
            guard simd_distance(SIMD3(actual.x, actual.y, actual.z), center) < 0.001 else { return fail("frame target \(target)") }
        }
        guard layFaceOverlaySmokeTest() else { return fail("Lay on Face overlay geometry and picking") }
        guard prepareModesSmokeTest(fail: fail) else { return false }
        guard prepareLabelsSmokeTest(fail: fail) else { return false }
        guard prepareOutlineSmokeTest() else { return fail("Prepare selection outline") }
        guard cutPlaneSmokeTest() else { return fail("Prepare cut overlay orientation and hit-test isolation") }
        return (!includePaint || filamentPaintSmokeTest()) && (!includePreview || GCodePathGeometry.previewSmokeTest())

    }

    private static func prepareLabelsSmokeTest(fail: (String, Int) -> Bool) -> Bool {
        let view = PlateSCNView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.scene = PlateSceneView().makeScene()
        view.pointOfView = view.scene?.rootNode.childNode(withName: "camera", recursively: false)
        let coordinator = Coordinator()
        coordinator.frameCamera(view: view, minimum: SIMD3(30, 30, 0), maximum: SIMD3(120, 70, 20), preset: .top)
        let labels = [
            PrepareObjectLabel(objectIndex: 0, instanceIndex: 0, title: "Model (1)", center: SIMD3(50, 50, 10)),
            PrepareObjectLabel(objectIndex: 0, instanceIndex: 1, title: "Model (2)", center: SIMD3(100, 50, 10)),
            PrepareObjectLabel(objectIndex: 1, instanceIndex: 0, title: "Selected", center: SIMD3(50, 50, 10)),
            PrepareObjectLabel(objectIndex: 2, instanceIndex: 0, title: "Offscreen", center: SIMD3(-1000, 50, 10)),
            PrepareObjectLabel(objectIndex: 3, instanceIndex: 0, title: "Behind camera", center: SIMD3(75, 50, 2000))
        ]
        func visibleChips() -> [UILabel] {
            view.subviews.compactMap { $0 as? PrepareLabelOverlay }.flatMap { overlay in
                overlay.subviews.compactMap { $0 as? UILabel }.filter { !$0.isHidden }
            }
        }
        for projection in [CameraProjection.perspective, .orthographic] {
            coordinator.setProjection(projection, view: view)
            view.setObjectLabels(labels, selection: 0, navigator: nil)
            SCNTransaction.flush()
            view.layoutIfNeeded()
            let chips = visibleChips()
            guard chips.compactMap(\.text) == ["Model (1)", "Model (2)"] else {
                return fail("Prepare labels do not distinguish visible copies in \(projection)", #line)
            }
            let expected = view.projectPoint(SCNVector3(50, 10, -50))
            guard abs(chips[0].center.x - CGFloat(expected.x)) < 2,
                  abs(chips[0].center.y - CGFloat(expected.y)) < 2,
                  let overlay = chips[0].superview,
                  let hit = view.hitTest(chips[0].center, with: nil),
                  !hit.isDescendant(of: overlay) else {
                return fail("Prepare label projection or touch passthrough in \(projection)", #line)
            }
        }
        view.setObjectLabels(labels, selection: 1, navigator: nil)
        view.layoutIfNeeded()
        guard visibleChips().compactMap(\.text) == ["Selected", "Model (2)"],
              let before = visibleChips().first?.center else { return fail("Prepare label selection priority", #line) }
        coordinator.cameraDrag(delta: CGPoint(x: 24, y: 20), view: view, mode: .pan)
        SCNTransaction.flush()
        view.layoutIfNeeded()
        guard let after = visibleChips().first?.center, abs(after.x - before.x - 24) < 2,
              abs(after.y - before.y - 20) < 2 else { return fail("Prepare labels follow camera pan", #line) }
        view.setObjectLabels([], selection: -1, navigator: nil)
        return visibleChips().isEmpty || fail("Prepare labels are removed when hidden", #line)
    }

    private static func layFaceOverlaySmokeTest() -> Bool {
        var target = LayFacePreview(object: 2, revision: 3)
        let first = SIMD3<Float>(0, 1, 0), second = SIMD3<Float>(0, 0, 1)
        let quad: [Float] = [0,0,1, 4,0,1, 4,8,1, 0,8,1]
        let triangle: [Float] = [0,0,5, 4,0,5, 2,8,5]
        quad.withUnsafeBufferPointer { target.append(normal: first, xyz: $0.baseAddress!, count: 4) }
        triangle.withUnsafeBufferPointer { target.append(normal: second, xyz: $0.baseAddress!, count: 3) }
        let coordinator = Coordinator(), content = SCNNode()
        coordinator.updateLayFaces(in: content, preview: target, partColor: .black)
        guard let node = content.childNodes.first, let geometry = node.geometry, let material = geometry.firstMaterial,
              geometry.materials.count == 1, material.diffuse.contents as? UIColor == Coordinator.layFaceTint,
              material.readsFromDepthBuffer,
              geometry.firstMaterial?.writesToDepthBuffer == false,
              geometry.elements.first?.primitiveCount == 3,
              node.categoryBitMask & Coordinator.selectableCategories == 0,
              target.normals == [first, first, second] else { return false }
        // SCNNode's segment query takes String keys. SCNSceneRenderer's
        // screen-space query takes SCNHitTestOption keys directly.
        let options: [String: Any] = [
            SCNHitTestOption.categoryBitMask.rawValue: node.categoryBitMask,
            SCNHitTestOption.backFaceCulling.rawValue: false,
            SCNHitTestOption.searchMode.rawValue: SCNHitTestSearchMode.all.rawValue
        ]
        let hits = content.hitTestWithSegment(from: SCNVector3(2, 3, 10), to: SCNVector3(2, 3, 0), options: options)
        guard let nearest = hits.max(by: { $0.worldCoordinates.z < $1.worldCoordinates.z }),
              nearest.node === node, nearest.faceIndex == 2 else { return false }
        coordinator.updateLayFaces(in: content, preview: target, partColor: .white)
        guard content.childNodes.first === node, node.geometry === geometry, geometry.firstMaterial === material,
              material.diffuse.contents as? UIColor == Coordinator.lightPartLayFaceTint else { return false }
        coordinator.updateLayFaces(in: content, preview: nil, partColor: .white)
        return content.childNodes.isEmpty
    }

    private static func prepareModesSmokeTest(fail: (String, Int) -> Bool) -> Bool {
        let settings = PrepareOverhangSettings { _ in nil }
        let overlap = PrepareOverhangSettings { key in
            ["support_threshold_angle": "0", "nozzle_diameter": "0.8,0.4", "outer_wall_filament_id": "2"][key]
        }
        let tree = PrepareOverhangSettings { key in ["support_threshold_angle": "0", "support_type": "tree(auto)"][key] }
        guard abs(settings.normalLimit + cos(Float.pi * 31 / 180)) < 0.0001,
              abs(overlap.normalLimit + sqrt(0.5)) < 0.0001,
              abs(tree.normalLimit + cos(Float.pi / 6)) < 0.0001 else {
            return fail("Prepare overhang normal limits: default \(settings.normalLimit), overlap \(overlap.normalLimit), tree \(tree.normalLimit)", #line)
        }
        let mesh = MeshGeometry(positions: [0,0,1, 1,0,1, 0,1,1, 0,0,0, 1,0,0, 0,1,0, 0,0,2],
            indices: [0,1,2, 0,2,1, 3,4,5, 0,1,6], min: .zero, max: SIMD3(1, 1, 2))
        let anchor = CGPoint(x: 7, y: 4), next = CGPoint(x: 12, y: 13)
        var assembly = PlateSceneView(mesh: nil)
        assembly.assemblyOffsets = [.zero]
        guard assembly.needsTapGesture,
              PaintDirection.free.constrain(next, from: anchor) == next,
              PaintDirection.vertical.constrain(next, from: anchor) == CGPoint(x: 7, y: 13),
              PaintDirection.horizontal.constrain(next, from: anchor) == CGPoint(x: 12, y: 4),
              PaintDirection.vertical.constrain(next, from: nil) == next else {
            return fail("Assembly selection or brush axis constraint", #line)
        }
        let faces = settings.facets(in: mesh)
        guard faces.overhangs == [0,2,1], faces.contacts == [3,4,5] else {
            return fail("Prepare classified overhang indices \(faces.overhangs), contact indices \(faces.contacts)", #line)
        }
        let object = mesh.makeNode(color: .systemTeal)
        guard let geometry = object.geometry else { return fail("Prepare mesh has no SceneKit geometry", #line) }
        let analysis = Coordinator.overhangNode(geometry, faces: faces, color: .systemTeal)
        guard analysis.childNodes.count == 2,
              analysis.childNodes.allSatisfy({ $0.geometry?.elements.first?.primitiveCount == 1 }) else {
            return fail("Prepare analysis expected one triangle for each of the two face groups", #line)
        }
        let viewport = Coordinator()
        let content = SCNNode()
        let mask = PaintMask(mesh)
        viewport.updatePaintOverlay(in: content, mask: mask, color: .systemTeal)
        guard let overlay = content.childNodes.first, let overlayGeometry = overlay.geometry,
              let material = overlayGeometry.firstMaterial else { return fail("Paint overlay missing", #line) }
        for _ in 0..<64 { viewport.updatePaintOverlay(in: content, mask: mask, color: .systemTeal) }
        viewport.updatePaintOverlay(in: content, mask: mask, color: .systemOrange)
        guard content.childNodes.count == 1, content.childNodes.first === overlay,
              overlay.geometry === overlayGeometry, overlayGeometry.firstMaterial === material,
              material.diffuse.contents as? UIColor == .systemOrange, !material.writesToDepthBuffer else {
            return fail("Repeated paint overlay updates must retain geometry and material", #line)
        }
        viewport.updatePaintOverlay(in: content, mask: PaintMask(mesh), color: .systemTeal)
        guard overlay.parent == nil, content.childNodes.count == 1 else { return fail("Paint mask replacement", #line) }
        viewport.updatePaintOverlay(in: content, mask: nil, color: .systemTeal)
        guard content.childNodes.isEmpty else { return fail("Paint mask removal", #line) }
        let model = SCNNode()
        model.addChildNode(object)
        var prefs = PlateSceneView()
        prefs.showWireframe = true
        prefs.showXRay = true
        viewport.updatePrepareModes(model, view: prefs, rebuilt: true)
        guard let wire = object.childNode(withName: "prepare-wireframe", recursively: false), !wire.isHidden,
              wire.geometry?.firstMaterial?.fillMode == .lines,
              wire.geometry?.elements.first?.primitiveCount == geometry.elements.first?.primitiveCount,
              geometry.firstMaterial?.writesToDepthBuffer == false else {
            return fail("Prepare expected a visible full-mesh wireframe and disabled X-Ray depth writes", #line)
        }
        prefs.paintMode = true
        viewport.updatePrepareModes(model, view: prefs, rebuilt: false)
        guard geometry.firstMaterial?.writesToDepthBuffer == true, !wire.isHidden else {
            return fail("Paint mode should restore depth writes and keep wireframe visible", #line)
        }
        prefs.paintMode = false
        prefs.showGCode = true
        viewport.updatePrepareModes(model, view: prefs, rebuilt: false)
        guard geometry.firstMaterial?.writesToDepthBuffer == true, wire.isHidden else {
            return fail("G-code mode should restore depth writes and hide wireframe", #line)
        }

        guard let device = MTLCreateSystemDefaultDevice() else { return fail("X-Ray fixture has no Metal device", #line) }
        let scene = SCNScene()
        scene.background.contents = UIColor.black
        for (z, color) in [(Float(0), UIColor.green), (Float(0.5), UIColor.red)] {
            let plane = SCNPlane(width: 1.5, height: 1.5)
            let material = SCNMaterial()
            material.diffuse.contents = color
            Coordinator.setPrepareMaterial(material, xRay: true, realistic: false)
            plane.materials = [material]
            let node = SCNNode(geometry: plane)
            node.position.z = z
            scene.rootNode.addChildNode(node)
        }
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 1
        camera.position = SCNVector3(0, 0, 4)
        scene.rootNode.addChildNode(camera)
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        let size = 32
        guard let image = renderer.snapshot(atTime: 0, with: CGSize(width: size, height: size), antialiasingMode: .none).cgImage else {
            return fail("X-Ray renderer produced no image", #line)
        }
        recordGraphicsFixture(image, named: "prepare-xray")
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: size, height: size, bitsPerComponent: 8,
                bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
                return fail("X-Ray fixture could not create an RGBA readback context", #line)
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            let center = (size * size / 2 + size / 2) * 4
            let r = Int(bytes[center]), g = Int(bytes[center + 1]), b = Int(bytes[center + 2])
            guard (20...205).contains(r), (20...205).contains(g), b < 20 else {
                return fail("X-Ray overlap RGB (\(r), \(g), \(b)) expected red and green in 20...205 and blue below 20", #line)
            }
            return true
        }
    }

    static func realisticViewSmokeTest() -> Bool {
        var prefs = PlateSceneView()
        let scene = prefs.makeScene()
        guard let key = scene.rootNode.childNode(withName: "key-light", recursively: false)?.light,
              key.castsShadow else { return false }
        prefs.realisticView = true
        prefs.updateShadows(in: scene)
        guard !key.castsShadow else { return false }
        guard let camera = scene.rootNode.childNode(withName: "camera", recursively: false),
              let lens = camera.camera,
              let sun = scene.rootNode.childNode(withName: "key-light", recursively: false),
              lens.screenSpaceAmbientOcclusionIntensity == 0 else { return false }
        prefs.realisticShadowMode = .fixed
        prefs.realisticOcclusion = true
        prefs.updateShadows(in: scene)
        guard key.castsShadow, sun.parent === scene.rootNode,
              lens.screenSpaceAmbientOcclusionIntensity > 0 else { return false }
        let back = SIMD3<Float>(0, 0, 1)
        let world = sun.simdWorldOrientation.act(back)
        camera.simdEulerAngles = SIMD3(0, 0.9, 0)
        guard simd_distance(world, simd_normalize(SIMD3<Float>(-0.4, 1, 0.6))) < 0.0001,
              simd_distance(world, sun.simdWorldOrientation.act(back)) < 0.0001 else { return false }
        prefs.realisticShadowMode = .orbit
        prefs.updateShadows(in: scene)
        let beforeOrbit = sun.simdWorldOrientation.act(back)
        camera.simdEulerAngles = SIMD3(0, -0.4, 0)
        let expected = camera.simdWorldOrientation.act(simd_normalize(SIMD3<Float>(-0.4574957, 0.4574957, 0.7624929)))
        guard sun.parent === camera, sun.light === key, key.castsShadow,
              simd_distance(beforeOrbit, expected) > 0.1,
              simd_distance(expected, sun.simdWorldOrientation.act(back)) < 0.0001 else { return false }
        prefs.showXRay = true
        prefs.updateShadows(in: scene)
        guard !key.castsShadow, sun.parent === scene.rootNode,
              lens.screenSpaceAmbientOcclusionIntensity == 0 else { return false }
        prefs.showXRay = false

        let mesh = MeshGeometry(positions: [0,0,0, 1,0,0, 0,1,0], indices: [0,1,2],
            min: .zero, max: SIMD3(1, 1, 0))
        let model = SCNNode()
        let object = mesh.makeNode(color: .systemTeal)
        model.addChildNode(object)
        let paint = makeFilamentPaintNode(
            regions: [PaintedFilamentRegion(objectIndex: 0, filamentIndex: 0, mesh: mesh)],
            colors: [.red], fallback: .white)
        object.addChildNode(paint)
        guard let base = object.geometry?.firstMaterial,
              let coat = paint.childNodes.first?.geometry?.firstMaterial else { return false }
        let viewport = Coordinator()
        viewport.updatePrepareModes(model, view: prefs, rebuilt: false)
        guard base.lightingModel == .phong, coat.lightingModel == .phong,
              base.diffuse.contents as? UIColor == .systemTeal,
              coat.diffuse.contents as? UIColor == .red else { return false }
        prefs.showXRay = true
        viewport.updatePrepareModes(model, view: prefs, rebuilt: false)
        guard base.lightingModel == .constant, coat.lightingModel == .constant,
              !base.writesToDepthBuffer, !coat.writesToDepthBuffer else { return false }
        prefs.paintMode = true
        viewport.updatePrepareModes(model, view: prefs, rebuilt: false)
        guard base.lightingModel == .blinn, base.writesToDepthBuffer else { return false }
        prefs.paintMode = false
        prefs.showXRay = false
        viewport.updatePrepareModes(model, view: prefs, rebuilt: false)
        guard base.lightingModel == .phong, base.writesToDepthBuffer,
              base.shaderModifiers == nil else { return false }
        prefs.realisticView = false
        viewport.updatePrepareModes(model, view: prefs, rebuilt: false)
        return base.lightingModel == .blinn && coat.lightingModel == .blinn
    }

    private static func prepareOutlineSmokeTest() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        let viewport = Coordinator()
        let scene = SCNScene()
        scene.background.contents = UIColor.black
        let model = SCNNode()
        scene.rootNode.addChildNode(model)
        let cube = MeshGeometry(positions: [
            -0.3,-0.3,-0.3, 0.3,-0.3,-0.3, 0.3,0.3,-0.3, -0.3,0.3,-0.3,
            -0.3,-0.3,0.3, 0.3,-0.3,0.3, 0.3,0.3,0.3, -0.3,0.3,0.3
        ], indices: [0,2,1, 0,3,2, 4,5,6, 4,6,7, 0,1,5, 0,5,4,
                     1,2,6, 1,6,5, 2,3,7, 2,7,6, 3,0,4, 3,4,7],
           min: SIMD3(repeating: -0.3), max: SIMD3(repeating: 0.3))
        for index in 0..<2 {
            let object = cube.makeNode(color: .green)
            object.geometry?.firstMaterial?.lightingModel = .constant
            object.name = "object_\(index)"
            object.position.x = index == 0 ? -0.5 : 0.5
            model.addChildNode(object)
        }
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 1
        camera.position = SCNVector3(0, 0, 4)
        scene.rootNode.addChildNode(camera)
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        let size = 64
        func brightPixels(_ frame: String) -> (left: Int, right: Int)? {
            SCNTransaction.flush()
            let rect = CGRect(x: 0, y: 0, width: size, height: size)
            guard let image = renderer.snapshot(atTime: 0, with: rect.size, antialiasingMode: .none).cgImage else { return nil }
            recordGraphicsFixture(image, named: frame)
            var pixels = [UInt8](repeating: 0, count: size * size * 4)
            return pixels.withUnsafeMutableBytes { bytes in
                guard let context = CGContext(data: bytes.baseAddress, width: size, height: size, bitsPerComponent: 8,
                    bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
                context.draw(image, in: rect)
                var left = 0, right = 0
                for pixel in 0..<(size * size) {
                    let base = pixel * 4
                    if bytes[base] > 225, bytes[base + 1] > 225, bytes[base + 2] > 225 {
                        if pixel % size < size / 2 { left += 1 } else { right += 1 }
                    }
                }
                // The opaque green surface should cover the interior of each part.
                for x in [size / 4, size * 3 / 4] {
                    let base = (size * size / 2 + x) * 4
                    guard bytes[base] < 100, bytes[base + 1] > 100 else { return nil }
                }
                return (left, right)
            }
        }
        var prefs = PlateSceneView()
        prefs.selectedObjectIndex = 0
        guard viewport.updateSelectionOutline(model, view: prefs) == nil,
              let baseline = brightPixels("outline-clear"), baseline.left == 0, baseline.right == 0 else { return false }
        prefs.showOutline = true
        guard let first = viewport.updateSelectionOutline(model, view: prefs),
              first.parent === model.childNodes[0],
              first.geometry?.elements.first?.primitiveCount == first.parent?.geometry?.elements.first?.primitiveCount,
              viewport.updateSelectionOutline(model, view: prefs) === first else { return false }
        first.geometry?.firstMaterial?.setValue(Float(6) / Float(size), forKey: "orcaOutlineClipWidth")
        guard let selectedLeft = brightPixels("outline-left"), selectedLeft.left > 10, selectedLeft.right == 0 else { return false }

        prefs.selectedObjectIndex = 1
        guard let second = viewport.updateSelectionOutline(model, view: prefs),
              first.parent == nil, second.parent === model.childNodes[1] else { return false }
        second.geometry?.firstMaterial?.setValue(Float(6) / Float(size), forKey: "orcaOutlineClipWidth")
        guard let selectedRight = brightPixels("outline-right"), selectedRight.left == 0, selectedRight.right > 10 else { return false }

        prefs.showXRay = true
        guard viewport.updateSelectionOutline(model, view: prefs) == nil, second.parent == nil else { return false }
        prefs.showXRay = false
        prefs.paintMode = true
        guard viewport.updateSelectionOutline(model, view: prefs) == nil else { return false }
        prefs.paintMode = false
        prefs.showGCode = true
        guard viewport.updateSelectionOutline(model, view: prefs) == nil else { return false }
        prefs.showGCode = false
        guard let restored = viewport.updateSelectionOutline(model, view: prefs) else { return false }
        prefs.selectedObjectIndex = -1
        return viewport.updateSelectionOutline(model, view: prefs) == nil && restored.parent == nil
    }

    func makeUIView(context: Context) -> SCNView {
        let view = PlateSCNView(frame: .zero)
        view.scene = makeScene()
        view.backgroundColor = UIColor(red: 0x2D / 255, green: 0x2D / 255, blue: 0x31 / 255, alpha: 1)
        view.allowsCameraControl = false
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .multisampling4X
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.inertiaEnabled = true
        view.defaultCameraController.maximumVerticalAngle = 89
        view.defaultCameraController.minimumVerticalAngle = 5
        if let cam = view.scene?.rootNode.childNode(withName: "camera", recursively: false) {
            view.pointOfView = cam
        }
        context.coordinator.view = view
        context.coordinator.parent = self
        context.coordinator.lastBed = bedSize
        context.coordinator.lastTexture = bedTexturePath ?? ""
        context.coordinator.installGestures(on: view)
        context.coordinator.setNavigationCubeVisible(show3DNavigator, on: view)
        return view
    }

    static func dismantleUIView(_ view: SCNView, coordinator: Coordinator) {
        coordinator.stopToolheadMotion()
        coordinator.overhangTask?.cancel()
        coordinator.parent?.benchmarkSource?.detach(view)
        view.isPlaying = false
        view.scene?.isPaused = true
        view.delegate = nil
        view.gestureRecognizers?.forEach { view.removeGestureRecognizer($0) }
        coordinator.parent = nil
        coordinator.view = nil
        view.scene = nil
    }

    func updateUIView(_ view: SCNView, context: Context) {
        if let previous = context.coordinator.parent,
           previous.touchMode != touchMode || previous.rotationAxis != rotationAxis ||
            previous.paintMode != paintMode || previous.measureMode != measureMode {
            // Cancel through the previous mode before switching ownership.
            context.coordinator.panGesture?.isEnabled = false
        }
        context.coordinator.parent = self
        guard let scene = view.scene,
              let content = scene.rootNode.childNode(withName: "content", recursively: false)
        else { return }
        updateShadows(in: scene)
        context.coordinator.setProjection(projection, view: view)
        context.coordinator.setNavigationCubeVisible(show3DNavigator, on: view)

        // One recognizer owns one-finger gestures. SceneKit's built-in
        // recognizers otherwise compete with object dragging and pinch zoom.
        view.allowsCameraControl = false
        context.coordinator.panGesture?.isEnabled = true
        context.coordinator.tapGesture?.isEnabled = needsTapGesture

        // Bed size / texture recreate if missing or changed
        context.coordinator.updateRuler(in: content, picks: measureMode ? measurement.picks : [])
        let texKey = bedTexturePath ?? ""
        let bedMissing = content.childNode(withName: "bed", recursively: false) == nil
        if bedMissing
            || context.coordinator.lastBed.x != bedSize.x
            || context.coordinator.lastBed.y != bedSize.y
            || context.coordinator.lastTexture != texKey {
            content.childNode(withName: "bed", recursively: false)?.removeFromParentNode()
            let bed = makeBedNode(size: bedSize, accent: accent, texturePath: bedTexturePath)
            bed.name = "bed"
            content.addChildNode(bed)
            context.coordinator.lastBed = bedSize
            context.coordinator.lastTexture = texKey
            // Re-frame when bed changes so plate stays in view
            if let mesh {
                context.coordinator.frameCamera(view: view, minimum: mesh.min, maximum: mesh.max)
            } else {
                context.coordinator.frameCameraOnBed(view: view, bedSize: bedSize)
            }
        }
        if let bed = content.childNode(withName: "bed", recursively: false) {
            bed.isHidden = assemblyOffsets != nil
            updateBedVisibility(bed)
        }

        let visibleCutPlane = showGCode ? nil : cutPlane
        if context.coordinator.lastCutPlane != visibleCutPlane {
            content.childNode(withName: "cut-plane", recursively: false)?.removeFromParentNode()
            if let visibleCutPlane { content.addChildNode(Self.makeCutPlane(visibleCutPlane)) }
            context.coordinator.lastCutPlane = visibleCutPlane
        }

        let collisionRevision = collisionVolumePreview == nil || showGCode ? nil : collisionVolumeRevision
        if context.coordinator.lastCollisionVolumeRevision != collisionRevision {
            content.childNode(withName: "collision-volumes", recursively: false)?.removeFromParentNode()
            if collisionRevision != nil, let preview = collisionVolumePreview {
                content.addChildNode(Self.makeCollisionVolumeNode(preview))
            }
            context.coordinator.lastCollisionVolumeRevision = collisionRevision
        }

        // Mesh model(s) — per-object nodes for hit-test/select; skip rebuild while dragging.
        // Include full AABB so instance translate always invalidates the SceneKit nodes.
        let perKey = objectMeshes.enumerated().map { i, m in
            String(format: "%d:%d:%.3f,%.3f,%.3f,%.3f,%.3f,%.3f",
                   i, m.vertexCount,
                   m.min.x, m.min.y, m.min.z, m.max.x, m.max.y, m.max.z)
        }.joined(separator: "|")
        let meshKey = (mesh.map {
            String(format: "c:%d:%.3f,%.3f,%.3f,%.3f",
                   $0.vertexCount, $0.min.x, $0.min.y, $0.max.x, $0.max.y)
        } ?? "nil") + "|objs=\(perKey)|revision=\(meshRevision)"
        let rebuildModel = !context.coordinator.isDragging && context.coordinator.lastMeshKey != meshKey
        if rebuildModel {
            content.childNode(withName: "model", recursively: false)?.removeFromParentNode()
            let root = SCNNode()
            root.name = "model"
            if !objectMeshes.isEmpty {
                for (i, om) in objectMeshes.enumerated() {
                    guard om.vertexCount > 0 else { continue }
                    let selected = (i == selectedObjectIndex)
                    let color = objectColors.indices.contains(i) ? objectColors[i] : accent
                    let node = om.makeNode(color: color)
                    node.name = "object_\(i)"
                    if selected {
                        node.geometry?.firstMaterial?.emission.contents = UIColor(
                            red: 0.10, green: 0.10, blue: 0.10, alpha: 1
                        )
                    }
                    root.addChildNode(node)
                }
                content.addChildNode(root)
            } else if let mesh {
                let node = mesh.makeNode(color: objectColors.first ?? accent)
                node.name = "object_0"
                root.addChildNode(node)
                content.addChildNode(root)
            }
            context.coordinator.lastMeshKey = meshKey
            context.coordinator.visualOffset = .zero
        } else if !context.coordinator.isDragging {
            // Selection highlight only (no full rebuild)
            if let root = content.childNode(withName: "model", recursively: false) {
                for child in root.childNodes {
                    guard let name = child.name, name.hasPrefix("object_"),
                          let idx = Int(name.dropFirst("object_".count)) else { continue }
                    let selected = idx == selectedObjectIndex
                    child.geometry?.firstMaterial?.diffuse.contents = objectColors.indices.contains(idx) ? objectColors[idx] : accent
                    child.geometry?.firstMaterial?.emission.contents = selected
                        ? UIColor(red: 0.10, green: 0.10, blue: 0.10, alpha: 1)
                        : UIColor.black
                }
            }
        }

        if let assemblyOffsets, let model = content.childNode(withName: "model", recursively: false) {
            for child in model.childNodes {
                guard let name = child.name, name.hasPrefix("object_"),
                      let index = Int(name.dropFirst("object_".count)), assemblyOffsets.indices.contains(index) else { continue }
                child.simdPosition = assemblyOffsets[index]
            }
        }

        if rebuildModel || context.coordinator.lastFilamentPaintRevision != filamentPaintRevision {
            if let model = content.childNode(withName: "model", recursively: false) {
                let grouped = Dictionary(grouping: paintedFilaments, by: \.objectIndex)
                for object in model.childNodes {
                    guard let name = object.name, name.hasPrefix("object_"),
                          let index = Int(name.dropFirst("object_".count)) else { continue }
                    object.childNode(withName: "filamentPaint", recursively: false)?.removeFromParentNode()
                    let colors = Self.makeFilamentPaintNode(regions: grouped[index] ?? [], colors: filamentColors,
                        fallback: objectColors.indices.contains(index) ? objectColors[index] : accent)
                    object.addChildNode(colors)
                }
                context.coordinator.lastFilamentPaintRevision = filamentPaintRevision
            }
        }

        if let model = content.childNode(withName: "model", recursively: false) {
            context.coordinator.updatePrepareModes(model, view: self, rebuilt: rebuildModel)
            let outline = context.coordinator.updateSelectionOutline(model, view: self)
            (view as? PlateSCNView)?.outlineMaterial = outline?.geometry?.firstMaterial
        }

        if context.coordinator.lastFitRequest != fitRequest {
            let bounds = fitBounds(for: fitRequest.target)
            context.coordinator.frameCamera(view: view, minimum: bounds.min, maximum: bounds.max, preset: cameraView)
            context.coordinator.lastFitRequest = fitRequest
        }

        // Reuse the existing scene subtree for camera/selection UI updates.
        let previewID = gcodeNode.map { ObjectIdentifier($0) }
        if context.coordinator.lastPreviewID != previewID || context.coordinator.lastShowGCode != showGCode {
            context.coordinator.stopToolheadMotion()
            content.childNode(withName: "gcode", recursively: false)?.removeFromParentNode()
            if showGCode, let gcodeNode {
                let clone = gcodeNode.clone()
                clone.name = "gcode"
                GCodePathGeometry.copyCursorRenderer(from: gcodeNode, to: clone)
                clone.eulerAngles = SCNVector3Zero
                content.addChildNode(clone)
            }
            context.coordinator.lastPreviewID = previewID
            context.coordinator.lastShowGCode = showGCode
        }
        let preview = content.childNode(withName: "gcode", recursively: false)
        let imex = context.coordinator.updateIMEXToolheads(preview == nil ? nil : imexToolheads, in: content)
        if let preview {
            let markerPosition = toolheadPosition
                ?? (imex == nil ? nil : toolheadEndMove.flatMap { toolpathGeometry?.position(atMove: $0) })
                ?? GCodePathGeometry.endPoint(in: preview)
            imex?.setAppearance(visible: showToolhead && markerPosition != nil,
                footprints: showIMEXFootprints, filament: colorIMEXByFilament)
            var marker = preview.childNode(withName: "scrub-toolhead", recursively: false)
            if marker == nil, showToolhead, let position = markerPosition {
                let node = SCNNode()
                if imex == nil {
                    let sphere = SCNSphere(radius: 1)
                    sphere.segmentCount = 12
                    let material = SCNMaterial()
                    material.diffuse.contents = UIColor.systemYellow
                    material.lightingModel = .constant
                    sphere.materials = [material]
                    node.geometry = sphere
                }
                node.name = "scrub-toolhead"
                node.position = position
                marker = node
                preview.addChildNode(node)
            }
            marker?.isHidden = !showToolhead || imex != nil
            if showToolhead, let marker, let position = markerPosition {
                context.coordinator.moveToolhead(marker, position: position, move: toolheadMove,
                    geometry: toolpathGeometry, smooth: smoothToolhead, preview: preview)
            } else {
                context.coordinator.stopToolheadMotion()
                GCodePathGeometry.updateCursor(on: preview, through: toolheadMove)
            }
        } else { context.coordinator.stopToolheadMotion() }
        if let model = content.childNode(withName: "model", recursively: false) {
            model.isHidden = showGCode && !showShell
            model.opacity = showGCode ? 0.15 : 1
        }
        (view as? PlateSCNView)?.setObjectLabels(showGCode ? [] : objectLabels,
            selection: selectedObjectIndex, navigator: context.coordinator.navigationCube)

        let visibleLayFaces = touchMode == .layOnFace && !showGCode ? layFaces : nil
        let facePartColor = visibleLayFaces.flatMap { objectColors.indices.contains($0.object) ? objectColors[$0.object] : nil } ?? accent
        context.coordinator.updateLayFaces(in: content, preview: visibleLayFaces, partColor: facePartColor)
        context.coordinator.updatePaintOverlay(in: content, mask: paintOverlay, color: paintOverlayColor)
        benchmarkSource?.attach(view, preparedToolpaths: gcodeNode, showShell: showShell)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private static func makeCutPlane(_ preview: PlaneCutPreview) -> SCNNode {
        let plane = SCNPlane(width: CGFloat(preview.sideLength), height: CGFloat(preview.sideLength))
        let fill = SCNMaterial()
        fill.diffuse.contents = UIColor.systemOrange.withAlphaComponent(0.32)
        fill.isDoubleSided = true
        fill.lightingModel = .constant
        fill.writesToDepthBuffer = false
        plane.materials = [fill]
        let node = SCNNode(geometry: plane)
        node.name = "cut-plane"
        node.categoryBitMask = cutPlaneCategory
        node.castsShadow = false
        node.renderingOrder = 8
        node.simdPosition = preview.point
        node.simdOrientation = simd_quatf(from: SIMD3(0, 0, 1), to: simd_normalize(preview.normal))

        let half = preview.sideLength * 0.5
        let corners = [SCNVector3(-half, -half, 0), SCNVector3(half, -half, 0),
                       SCNVector3(half, half, 0), SCNVector3(-half, half, 0)]
        let edges = SCNGeometryElement(indices: [UInt16(0), 1, 1, 2, 2, 3, 3, 0], primitiveType: .line)
        let outline = SCNGeometry(sources: [SCNGeometrySource(vertices: corners)], elements: [edges])
        let material = SCNMaterial()
        material.diffuse.contents = UIColor.systemOrange
        material.lightingModel = .constant
        material.writesToDepthBuffer = false
        outline.materials = [material]
        let border = SCNNode(geometry: outline)
        border.categoryBitMask = cutPlaneCategory
        border.castsShadow = false
        border.renderingOrder = 9
        node.addChildNode(border)
        return node
    }

    private static func cutPlaneSmokeTest() -> Bool {
        let point = SIMD3<Float>(4, 7, 12)
        let normal = simd_normalize(SIMD3<Float>(1, -2, 3))
        let overlay = makeCutPlane(PlaneCutPreview(point: point, normal: normal, sideLength: 20))
        guard overlay.simdPosition == point,
              simd_distance(overlay.simdOrientation.act(SIMD3(0, 0, 1)), normal) < 0.001,
              let plane = overlay.geometry as? SCNPlane, plane.width == 20, plane.height == 20,
              plane.firstMaterial?.isDoubleSided == true, plane.firstMaterial?.writesToDepthBuffer == false,
              overlay.categoryBitMask & Coordinator.selectableCategories == 0,
              let border = overlay.childNodes.first,
              border.geometry?.elements.first?.primitiveCount == 4 else { return false }
        return border.categoryBitMask & Coordinator.selectableCategories == 0
    }

    fileprivate final class IMEXToolheadRenderer {
        private struct Head {
            let anchor: SCNNode
            let nozzle: SCNMaterial
            let footprint: SCNNode?
        }

        private static let palette = ["#FFFFFF", "#F0E442", "#D55E00", "#CC79A7"].map(FilamentColor.uiColor)
        let plan: PreviewIMEXToolheads
        let root = SCNNode()
        private let heads: [Head]
        private var usesFilament: Bool?
        private var showsFootprints: Bool?

        init(plan: PreviewIMEXToolheads) {
            self.plan = plan
            let nozzle = SCNCone(topRadius: 1.25, bottomRadius: 0, height: 3)
            nozzle.radialSegmentCount = 12
            let box = plan.hasFootprints ? SCNBox(width: CGFloat(plan.width), height: CGFloat(plan.depth),
                length: CGFloat(plan.boxHeight), chamferRadius: 0) : nil
            heads = plan.carriages.map { carriage in
                let anchor = SCNNode()
                let nozzleMaterial = SCNMaterial()
                nozzleMaterial.lightingModel = .constant
                let tip = SCNNode(geometry: nozzle.copy() as? SCNGeometry)
                tip.geometry?.materials = [nozzleMaterial]
                tip.eulerAngles.x = .pi / 2
                tip.position.z = plan.zOffset + 2
                tip.categoryBitMask = PlateSceneView.imexToolheadCategory
                tip.castsShadow = false
                anchor.addChildNode(tip)
                var footprint: SCNNode?
                if let geometry = box?.copy() as? SCNGeometry {
                    let material = SCNMaterial()
                    material.lightingModel = .lambert
                    material.writesToDepthBuffer = false
                    geometry.materials = [material]
                    let node = SCNNode(geometry: geometry)
                    let center = plan.boxCenterOffset(for: carriage)
                    node.position = SCNVector3(center.x, center.y, center.z)
                    node.categoryBitMask = PlateSceneView.imexToolheadCategory
                    node.castsShadow = false
                    node.renderingOrder = 2
                    anchor.addChildNode(node)
                    footprint = node
                }
                return Head(anchor: anchor, nozzle: nozzleMaterial, footprint: footprint)
            }
            for head in heads { root.addChildNode(head.anchor) }
        }

        func setAppearance(visible: Bool, footprints: Bool, filament: Bool) {
            root.isHidden = !visible
            if usesFilament != filament {
                usesFilament = filament
                for index in heads.indices {
                    let paletteColor = Self.palette[index % Self.palette.count]
                    let color = filament ? plan.carriages[index].filamentColor.map(FilamentColor.uiColor) : nil
                    heads[index].nozzle.diffuse.contents = color ?? paletteColor
                    heads[index].footprint?.geometry?.firstMaterial?.diffuse.contents = (color ?? paletteColor)
                        .withAlphaComponent(0.65)
                }
            }
            if showsFootprints != footprints {
                showsFootprints = footprints
                for head in heads { head.footprint?.isHidden = !footprints }
            }
        }

        func move(to primary: SCNVector3) {
            for index in heads.indices {
                let p = plan.carriages[index].position(relativeTo: SIMD3(primary.x, primary.y, primary.z))
                heads[index].anchor.position = SCNVector3(p.x, p.y, p.z)
            }
        }
    }

    static func imexToolheadSmokeTest() -> Bool {
        let primary = PreviewIMEXToolheads.Carriage(physicalHead: 0, mirrorX: false, mirrorY: false,
            xTerm: 0, yTerm: 0, boxOffsetX: 0, boxOffsetY: -6, filamentColor: "#26A69A")
        let secondary = PreviewIMEXToolheads.Carriage(physicalHead: 1, mirrorX: true, mirrorY: false,
            xTerm: 200, yTerm: 0, boxOffsetX: -8, boxOffsetY: -6, filamentColor: nil)
        let renderer = IMEXToolheadRenderer(plan: PreviewIMEXToolheads(width: 8, depth: 6,
            zOffset: 0.25, carriages: [primary, secondary]))
        guard renderer.root.childNodes.count == 2 else { return false }
        let head = renderer.root.childNodes[1]
        guard head.childNodes.count == 2,
              let footprint = head.childNodes[1].geometry as? SCNBox,
              let material = footprint.firstMaterial else { return false }
        let node = head.childNodes[1]
        renderer.setAppearance(visible: true, footprints: true, filament: false)
        renderer.move(to: SCNVector3(20, 33, 0.5))
        guard head.simdPosition == SIMD3(180, 33, 0.5),
              node.simdPosition == SIMD3(-4, -3, 4.25),
              footprint.width == 8, footprint.height == 6, footprint.length == 8,
              !node.isHidden, !renderer.root.isHidden,
              node.categoryBitMask & Coordinator.selectableCategories == 0 else { return false }
        renderer.move(to: SCNVector3(28, 34, 0.75))
        renderer.setAppearance(visible: true, footprints: false, filament: true)
        return head.simdPosition == SIMD3(172, 34, 0.75)
            && node.isHidden && !head.childNodes[0].isHidden
            && node.geometry === footprint && footprint.firstMaterial === material
    }

    private static func makeCollisionVolumeNode(_ preview: CollisionVolumePreview) -> SCNNode {
        let root = SCNNode()
        root.name = "collision-volumes"
        root.categoryBitMask = collisionVolumeCategory

        func source(_ data: [Float], semantic: SCNGeometrySource.Semantic, components: Int) -> SCNGeometrySource {
            SCNGeometrySource(data: data.withUnsafeBytes { Data($0) }, semantic: semantic,
                vectorCount: data.count / components, usesFloatComponents: true, componentsPerVector: components,
                bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                dataStride: components * MemoryLayout<Float>.size)
        }

        func add(_ sources: [SCNGeometrySource], _ indices: [UInt32],
                 primitive: SCNGeometryPrimitiveType, size: Int, color: UIColor, order: Int) {
            let element = SCNGeometryElement(data: indices.withUnsafeBytes { Data($0) },
                primitiveType: primitive, primitiveCount: indices.count / size,
                bytesPerIndex: MemoryLayout<UInt32>.size)
            let geometry = SCNGeometry(sources: sources, elements: [element])
            let material = SCNMaterial()
            material.diffuse.contents = color
            material.lightingModel = .constant
            material.isDoubleSided = true
            material.writesToDepthBuffer = false
            geometry.materials = [material]
            let node = SCNNode(geometry: geometry)
            node.castsShadow = false
            node.categoryBitMask = collisionVolumeCategory
            node.renderingOrder = order
            root.addChildNode(node)
        }

        if !preview.indices.isEmpty {
            add([source(preview.positions, semantic: .vertex, components: 3)], preview.indices,
                primitive: .triangles, size: 3, color: UIColor(white: 0.52, alpha: 0.38), order: 2)
        }
        let footprintCount = preview.footprint.count / 3
        if footprintCount > 0 && preview.colors.count == footprintCount * 4 {
            add([source(preview.footprint, semantic: .vertex, components: 3),
                 source(preview.colors, semantic: .color, components: 4)], Array(0..<UInt32(footprintCount)),
                primitive: .line, size: 2, color: .white, order: 3)
        }
        return root
    }

    static func collisionVolumeSmokeTest() -> Bool {
        let data = CollisionVolumePreview(
            positions: [-1,-1,0.6, 1,-1,0.6, 0,1,0.6], indices: [0,1,2],
            footprint: [-1,-1,0.026, 1,-1,0.026], colors: [1,0,0,1, 1,0,0,1])
        let overlay = makeCollisionVolumeNode(data)
        guard overlay.childNodes.count == 2, let prism = overlay.childNodes.first,
              prism.geometry?.elements.first?.primitiveCount == 1,
              prism.geometry?.firstMaterial?.writesToDepthBuffer == false,
              !prism.castsShadow,
              overlay.childNodes.last?.geometry?.elements.first?.primitiveType == .line else { return false }

        let view = SCNView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        let scene = SCNScene()
        let part = SCNNode(geometry: SCNPlane(width: 2, height: 2))
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 2
        camera.position.z = 10
        scene.rootNode.addChildNode(part)
        scene.rootNode.addChildNode(overlay)
        scene.rootNode.addChildNode(camera)
        view.scene = scene
        view.pointOfView = camera
        let target = CGPoint(x: 32, y: 32)
        let volumeHits = view.hitTest(target, options: [
            .categoryBitMask: collisionVolumeCategory, .searchMode: SCNHitTestSearchMode.all.rawValue])
        let modelHits = view.hitTest(target, options: [
            .categoryBitMask: Coordinator.selectableCategories, .searchMode: SCNHitTestSearchMode.all.rawValue])
        return volumeHits.contains { $0.node === prism } &&
            modelHits.first?.node === part && !modelHits.contains { $0.node === prism }
    }

    private static func makeFilamentPaintNode(regions: [PaintedFilamentRegion], colors: [UIColor], fallback: UIColor) -> SCNNode {
        let root = SCNNode()
        root.name = "filamentPaint"
        for region in regions {
            let color = colors.indices.contains(region.filamentIndex) ? colors[region.filamentIndex] : fallback
            let node = region.mesh.makeNode(color: color)
            node.name = "filament_\(region.filamentIndex)"
            node.renderingOrder = 1
            // A small normal offset avoids coplanar flicker while retaining depth
            // testing; rear painted faces must not show through the model.
            node.geometry?.shaderModifiers = [.geometry: "_geometry.position.xyz += _geometry.normal * 0.01;"]
            root.addChildNode(node)
        }
        return root
    }

    static func filamentPaintSmokeTest() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        let scene = SCNScene()
        scene.background.contents = UIColor.black
        let left = MeshGeometry(positions: [-1.8,-1,0, -0.2,-1,0, -1,1,0], indices: [0,1,2],
            min: SIMD3(-1.8,-1,0), max: SIMD3(-0.2,1,0))
        let right = MeshGeometry(positions: [0.2,-1,0, 1.8,-1,0, 1,1,0], indices: [0,1,2],
            min: SIMD3(0.2,-1,0), max: SIMD3(1.8,1,0))
        var colors = [UIColor](repeating: .blue, count: 32)
        colors[0] = .red; colors[31] = .green
        let object = SCNNode()
        let paint = makeFilamentPaintNode(regions: [
            PaintedFilamentRegion(objectIndex: 0, filamentIndex: 0, mesh: left),
            PaintedFilamentRegion(objectIndex: 0, filamentIndex: 31, mesh: right)
        ], colors: colors, fallback: .white)
        object.addChildNode(paint)
        scene.rootNode.addChildNode(object)
        object.position.x = 7
        guard abs(paint.convertPosition(SCNVector3Zero, to: nil).x - 7) < 0.001 else { return false }
        object.position.x = 0
        // Isolate material/color mapping from lighting; the production geometry
        // and normal-offset shader still run through the real GPU.
        for node in paint.childNodes { node.geometry?.firstMaterial?.lightingModel = .constant }
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 2
        camera.position.z = 10
        scene.rootNode.addChildNode(camera)
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene; renderer.pointOfView = camera
        guard let image = renderer.snapshot(atTime: 0, with: CGSize(width: 64, height: 64), antialiasingMode: .none).cgImage else { return false }
        recordGraphicsFixture(image, named: "painted-filaments")
        var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 64, height: 64, bitsPerComponent: 8,
                bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
            let a = (32 * 64 + 16) * 4, b = (32 * 64 + 48) * 4
            return bytes[a] > 180 && bytes[a+1] < 50 && bytes[a+2] < 50 &&
                bytes[b] < 50 && bytes[b+1] > 180 && bytes[b+2] < 50
        }
    }

    private func makeScene() -> SCNScene {
        let scene = SCNScene()

        // Lights (SceneKit world / Y-up)
        let ambient = SCNNode()
        ambient.light = {
            let l = SCNLight()
            l.type = .ambient
            l.intensity = 500
            l.color = UIColor.white
            return l
        }()
        scene.rootNode.addChildNode(ambient)

        let key = SCNNode()
        key.name = "key-light"
        key.light = {
            let l = SCNLight()
            l.type = .directional
            l.intensity = 900
            l.shadowMode = .deferred
            l.shadowColor = UIColor.black.withAlphaComponent(0.35)
            return l
        }()
        key.eulerAngles = SCNVector3(-Float.pi / 3.2, Float.pi / 4.5, 0)
        key.position = SCNVector3(0, 400, 200)
        scene.rootNode.addChildNode(key)

        let fill = SCNNode()
        fill.light = {
            let l = SCNLight()
            l.type = .directional
            l.intensity = 280
            return l
        }()
        fill.eulerAngles = SCNVector3(-Float.pi / 6, -Float.pi / 3, 0)
        scene.rootNode.addChildNode(fill)

        // Content root: Z-up → Y-up
        let content = SCNNode()
        content.name = "content"
        content.eulerAngles = SCNVector3(-Float.pi / 2, 0, 0)
        scene.rootNode.addChildNode(content)

        // Build plate (XY in slic3r / content space)
        let bed = makeBedNode(size: bedSize, accent: accent, texturePath: bedTexturePath)
        bed.name = "bed"
        content.addChildNode(bed)

        // Camera in SceneKit world space
        let cam = SCNNode()
        cam.name = "camera"
        cam.camera = SCNCamera()
        cam.camera?.zNear = 0.5
        cam.camera?.zFar = 8000
        cam.camera?.fieldOfView = 42
        cam.camera?.projectionDirection = .vertical
        // Default 3/4 view of a 220mm plate (slic3r center 110,110 → world 110, 0, -110)
        let cx = bedSize.x * 0.5
        let cy = bedSize.y * 0.5
        cam.position = SCNVector3(cx + 180, 200, -cy + 220)
        cam.look(at: SCNVector3(cx, 0, -cy))
        scene.rootNode.addChildNode(cam)
        updateShadows(in: scene)
        return scene
    }

    private func updateShadows(in scene: SCNScene) {
        let root = scene.rootNode
        guard let camera = root.childNode(withName: "camera", recursively: false),
              let key = root.childNode(withName: "key-light", recursively: false) ??
                  camera.childNode(withName: "key-light", recursively: false),
              let light = key.light, let lens = camera.camera else { return }
        let enabled = realisticView && !showXRay && !paintMode
        let mode: PlateShadowMode = enabled ? realisticShadowMode : .off
        let castsShadow = !realisticView || mode != .off
        if light.castsShadow != castsShadow { light.castsShadow = castsShadow }
        // Keep the directional light in camera coordinates for Orbit. It then
        // follows gestures without observing every frame or allocating lights.
        let owner = mode == .orbit ? camera : root
        if key.parent !== owner {
            key.removeFromParentNode()
            owner.addChildNode(key)
        }
        switch mode {
        case .off:
            let original = SIMD3<Float>(-.pi / 3.2, .pi / 4.5, 0)
            if simd_distance(key.simdEulerAngles, original) > 0.0001 { key.simdEulerAngles = original }
        case .fixed, .orbit:
            // Desktop GLCanvas3D static direction, converted from Z-up to
            // SceneKit Y-up, or its camera-relative light_dir_eye for Orbit.
            let direction: SIMD3<Float> = mode == .fixed
                ? SIMD3(-0.4, 1, 0.6) : SIMD3(-0.4574957, 0.4574957, 0.7624929)
            let rotation = simd_quatf(from: SIMD3(0, 0, 1), to: simd_normalize(direction))
            if abs(simd_dot(key.simdOrientation.vector, rotation.vector)) < 0.999999 {
                key.simdOrientation = rotation
            }
        }
        // SceneKit's SSAO radius is expressed in scene units (millimeters).
        let intensity: CGFloat = enabled && realisticOcclusion ? 0.55 : 0
        if lens.screenSpaceAmbientOcclusionIntensity != intensity {
            if intensity > 0 { lens.screenSpaceAmbientOcclusionRadius = 2.5 }
            lens.screenSpaceAmbientOcclusionIntensity = intensity
        }
    }

    /// Bed in content/Z-up space: SCNPlane is already XY, no extra rotation.
    private func makeBedNode(size: SIMD2<Float>, accent: UIColor, texturePath: String? = nil) -> SCNNode {
        let w = CGFloat(size.x)
        let h = CGFloat(size.y)
        let plane = SCNPlane(width: w, height: h)
        plane.widthSegmentCount = 1
        plane.heightSegmentCount = 1

        let mat = SCNMaterial()
        if let texturePath, let img = UIImage(contentsOfFile: texturePath) {
            mat.diffuse.contents = img
            mat.roughness.contents = 0.85
            mat.metalness.contents = 0.05
        } else {
            mat.diffuse.contents = UIColor(red: 0.18, green: 0.19, blue: 0.21, alpha: 1)
            mat.roughness.contents = 0.9
            mat.metalness.contents = 0.08
        }
        mat.isDoubleSided = true
        mat.locksAmbientWithDiffuse = true
        plane.materials = [mat]

        let node = SCNNode(geometry: plane)
        // Center of plate in XY (slic3r printable origin usually 0,0)
        node.position = SCNVector3(size.x * 0.5, size.y * 0.5, -0.02)

        // Grid over plate (lighter when textured so logo stays readable)
        let hasTex = texturePath != nil && !(texturePath ?? "").isEmpty
        let grid = makeGridNode(size: size, muted: hasTex)
        grid.name = "bed-gridlines"
        node.addChildNode(grid)
        node.addChildNode(makeAxesNode(size: size))
        updateBedVisibility(node)

        // Teal rim slightly larger, behind plate surface
        let rim = SCNPlane(width: w + 2.0, height: h + 2.0)
        let rimMat = SCNMaterial()
        rimMat.diffuse.contents = accent.withAlphaComponent(0.45)
        rimMat.isDoubleSided = true
        rimMat.lightingModel = .constant
        rim.materials = [rimMat]
        let rimNode = SCNNode(geometry: rim)
        rimNode.position = SCNVector3(0, 0, -0.08)
        node.addChildNode(rimNode)

        // Origin marker (0,0 corner) — small accent cube
        let origin = SCNBox(width: 4, height: 4, length: 1.5, chamferRadius: 0)
        let oMat = SCNMaterial()
        oMat.diffuse.contents = accent
        oMat.lightingModel = .constant
        origin.materials = [oMat]
        let originNode = SCNNode(geometry: origin)
        // Plane local: (-w/2, -h/2) is bed (0,0)
        originNode.position = SCNVector3(-size.x * 0.5 + 2, -size.y * 0.5 + 2, 0.8)
        node.addChildNode(originNode)

        return node
    }

    private func updateBedVisibility(_ bed: SCNNode) {
        if let grid = bed.childNode(withName: "bed-gridlines", recursively: false), grid.isHidden == showGridlines {
            grid.isHidden = !showGridlines
        }
        if let axes = bed.childNode(withName: "bed-axes", recursively: false), axes.isHidden == showAxes {
            axes.isHidden = !showAxes
        }
    }

    private func makeAxesNode(size: SIMD2<Float>) -> SCNNode {
        let axes = SCNNode()
        axes.name = "bed-axes"
        axes.position = SCNVector3(-size.x / 2, -size.y / 2, 0.04)
        let length = max(size.x, size.y) * 0.1
        let directions: [SIMD3<Float>] = [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
        let colors = [FilamentColor.uiColor("ff3c5b"), FilamentColor.uiColor("64c818"), FilamentColor.uiColor("2f88e9")]
        for (direction, color) in zip(directions, colors) {
            let cylinder = SCNCylinder(radius: CGFloat(length / 75), height: CGFloat(length))
            cylinder.radialSegmentCount = 16
            let material = SCNMaterial()
            material.diffuse.contents = color
            material.lightingModel = .constant
            cylinder.materials = [material]
            let axis = SCNNode(geometry: cylinder)
            axis.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: direction)
            axis.simdPosition = direction * (length / 2)
            axes.addChildNode(axis)
        }
        return axes
    }

    private func fitBounds(for target: CameraFitRequest.Target) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        if target == .selection, objectMeshes.indices.contains(selectedObjectIndex) {
            let selected = objectMeshes[selectedObjectIndex]
            if let assemblyOffsets, assemblyOffsets.indices.contains(selectedObjectIndex) {
                let offset = assemblyOffsets[selectedObjectIndex]
                return (selected.min + offset, selected.max + offset)
            }
            return (selected.min, selected.max)
        }
        if target == .content {
            if let framingBounds { return framingBounds }
            if let mesh { return (mesh.min, mesh.max) }
        }
        return (.zero, SIMD3(bedSize.x, bedSize.y, 0))
    }

    private func makeGridNode(size: SIMD2<Float>, muted: Bool = false) -> SCNNode {
        let parent = SCNNode()
        let step: Float = 10
        var verts: [SCNVector3] = []
        let x0: Float = -size.x * 0.5
        let y0: Float = -size.y * 0.5
        let x1 = x0 + size.x
        let y1 = y0 + size.y

        var x = x0
        while x <= x1 + 0.01 {
            verts.append(SCNVector3(x, y0, 0.05))
            verts.append(SCNVector3(x, y1, 0.05))
            x += step
        }
        var y = y0
        while y <= y1 + 0.01 {
            verts.append(SCNVector3(x0, y, 0.05))
            verts.append(SCNVector3(x1, y, 0.05))
            y += step
        }

        // Major every 50mm (brighter)
        var majorVerts: [SCNVector3] = []
        x = x0
        while x <= x1 + 0.01 {
            if abs(x.truncatingRemainder(dividingBy: 50)) < 0.01 || abs(x) < 0.01 {
                majorVerts.append(SCNVector3(x, y0, 0.06))
                majorVerts.append(SCNVector3(x, y1, 0.06))
            }
            x += step
        }
        y = y0
        while y <= y1 + 0.01 {
            if abs(y.truncatingRemainder(dividingBy: 50)) < 0.01 || abs(y) < 0.01 {
                majorVerts.append(SCNVector3(x0, y, 0.06))
                majorVerts.append(SCNVector3(x1, y, 0.06))
            }
            y += step
        }

        func lineNode(from verts: [SCNVector3], alpha: CGFloat) -> SCNNode {
            guard verts.count >= 2 else { return SCNNode() }
            let src = SCNGeometrySource(vertices: verts)
            var indices: [Int32] = []
            for i in 0..<(verts.count / 2) {
                indices.append(Int32(i * 2))
                indices.append(Int32(i * 2 + 1))
            }
            let idxData = Data(bytes: indices, count: indices.count * MemoryLayout<Int32>.size)
            let elem = SCNGeometryElement(
                data: idxData,
                primitiveType: .line,
                primitiveCount: indices.count / 2,
                bytesPerIndex: MemoryLayout<Int32>.size
            )
            let geo = SCNGeometry(sources: [src], elements: [elem])
            let mat = SCNMaterial()
            mat.diffuse.contents = UIColor.white.withAlphaComponent(alpha)
            mat.lightingModel = .constant
            mat.isDoubleSided = true
            geo.materials = [mat]
            return SCNNode(geometry: geo)
        }

        let minorA: CGFloat = muted ? 0.06 : 0.14
        let majorA: CGFloat = muted ? 0.14 : 0.32
        parent.addChildNode(lineNode(from: verts, alpha: minorA))
        parent.addChildNode(lineNode(from: majorVerts, alpha: majorA))
        return parent
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var view: SCNView?
        weak var navigationCube: SCNView?
        var parent: PlateSceneView?
        var lastMeshKey: String = ""
        private var rulerPicks: [PlateMeasurement.Pick] = []

        private static let layFaceCategory = 1 << 6
        private weak var layFaceNode: SCNNode?
        private var layFaceID: UUID?

        // Desktop flatten-plane color, with a charcoal alternative on light filament.
        fileprivate static let layFaceTint = UIColor(red: 0.96, green: 0.93, blue: 0.93, alpha: 0.5)
        fileprivate static let lightPartLayFaceTint = UIColor(white: 0.18, alpha: 0.55)

        fileprivate func updateLayFaces(in content: SCNNode, preview: LayFacePreview?, partColor: UIColor) {
            guard let preview, !preview.indices.isEmpty else {
                layFaceNode?.removeFromParentNode()
                layFaceID = nil
                return
            }
            let tint = Self.isLightPart(partColor) ? Self.lightPartLayFaceTint : Self.layFaceTint
            if layFaceID == preview.id, let node = layFaceNode, node.parent === content {
                if let material = node.geometry?.firstMaterial, material.diffuse.contents as? UIColor != tint {
                    material.diffuse.contents = tint
                }
                return
            }
            layFaceNode?.removeFromParentNode()
            layFaceID = preview.id
            let source = SCNGeometrySource(vertices: preview.vertices.map { SCNVector3($0.x, $0.y, $0.z) })
            let faces = SCNGeometryElement(indices: preview.indices, primitiveType: .triangles)
            let geometry = SCNGeometry(sources: [source], elements: [faces])
            let material = SCNMaterial()
            material.lightingModel = .constant
            material.diffuse.contents = tint
            material.isDoubleSided = true
            material.writesToDepthBuffer = false
            geometry.materials = [material]
            let node = SCNNode(geometry: geometry)
            node.name = "lay-on-face-candidates"
            node.categoryBitMask = Self.layFaceCategory
            node.renderingOrder = 9
            content.addChildNode(node)
            layFaceNode = node
        }

        private weak var displayedPaintMask: PaintMask?

        func updatePaintOverlay(in content: SCNNode, mask: PaintMask?, color: UIColor) {
            let previous = content.childNode(withName: "paintOverlay", recursively: false)
            guard let mask, mask.mesh.vertexCount > 0 else {
                previous?.removeFromParentNode()
                displayedPaintMask = nil
                return
            }
            if displayedPaintMask === mask, let previous {
                if let material = previous.geometry?.firstMaterial, material.diffuse.contents as? UIColor != color {
                    material.diffuse.contents = color
                }
                return
            }
            let node = mask.mesh.makeNode(color: color)
            node.name = "paintOverlay"
            node.renderingOrder = 10
            node.geometry?.firstMaterial?.writesToDepthBuffer = false
            node.geometry?.firstMaterial?.transparencyMode = .singleLayer
            previous?.removeFromParentNode()
            content.addChildNode(node)
            displayedPaintMask = mask
        }

        func updateRuler(in content: SCNNode, picks: [PlateMeasurement.Pick]) {
            guard picks != rulerPicks else { return }
            rulerPicks = picks
            content.childNode(withName: "plate-measurement", recursively: false)?.removeFromParentNode()
            guard !picks.isEmpty else { return }
            let group = SCNNode()
            group.name = "plate-measurement"
            let vertices = picks.map { SCNVector3($0.point.x, $0.point.y, $0.point.z) }
            let material = SCNMaterial()
            material.lightingModel = .constant
            material.diffuse.contents = UIColor.systemOrange
            material.readsFromDepthBuffer = false
            material.writesToDepthBuffer = false
            if vertices.count > 1 {
                let indices: [Int32] = vertices.count == 2 ? [0, 1] : [0, 1, 1, 2]
                let lines = SCNGeometry(sources: [SCNGeometrySource(vertices: vertices)],
                    elements: [SCNGeometryElement(indices: indices, primitiveType: .line)])
                lines.materials = [material]
                let line = SCNNode(geometry: lines)
                line.renderingOrder = 300
                group.addChildNode(line)
            }
            let bead = SCNSphere(radius: 0.8)
            bead.segmentCount = 10
            bead.materials = [material]
            for point in vertices {
                let marker = SCNNode(geometry: bead)
                marker.position = point
                marker.renderingOrder = 301
                group.addChildNode(marker)
            }
            content.addChildNode(group)
        }
        var lastFilamentPaintRevision = -1
        var lastCollisionVolumeRevision: Int?
        var lastCutPlane: PlaneCutPreview?
        private static let outlineCategory = 1 << 1
        fileprivate static let selectableCategories = ~(outlineCategory | PlateSceneView.collisionVolumeCategory
            | PlateSceneView.imexToolheadCategory | PlateSceneView.cutPlaneCategory | layFaceCategory)
        private weak var selectionOutline: SCNNode?
        var overhangTask: Task<Void, Never>?
        private var lastOverhangSettings: PrepareOverhangSettings?
        private var hadPrepareModes = false
        private var toolheadTimer: Timer?
        private var displayedToolheadMove: Double?
        private var requestedToolheadMove: Double?

        private var imexToolheadRenderer: IMEXToolheadRenderer?

        fileprivate func updateIMEXToolheads(_ plan: PreviewIMEXToolheads?, in content: SCNNode) -> IMEXToolheadRenderer? {
            if imexToolheadRenderer?.plan == plan { return imexToolheadRenderer }
            imexToolheadRenderer?.root.removeFromParentNode()
            imexToolheadRenderer = nil
            guard let plan, plan.hasParallelCarriages else { return nil }
            let renderer = IMEXToolheadRenderer(plan: plan)
            content.addChildNode(renderer.root)
            imexToolheadRenderer = renderer
            stopToolheadMotion()
            return renderer
        }

        func stopToolheadMotion() {
            toolheadTimer?.invalidate()
            toolheadTimer = nil
            displayedToolheadMove = nil
            requestedToolheadMove = nil
        }

        func moveToolhead(_ marker: SCNNode, position: SCNVector3, move: Double?,
                          geometry: GCodePathGeometry?, smooth: Bool, preview: SCNNode) {
            guard let move, move.isFinite, let geometry, smooth,
                  let start = displayedToolheadMove else {
                stopToolheadMotion()
                marker.position = position
                imexToolheadRenderer?.move(to: position)
                GCodePathGeometry.updateCursor(on: preview, through: move)
                displayedToolheadMove = move
                requestedToolheadMove = move
                return
            }
            guard requestedToolheadMove != move else { return }
            toolheadTimer?.invalidate()
            requestedToolheadMove = move
            let began = ProcessInfo.processInfo.systemUptime
            // Interpolate the move cursor, then sample the real polyline. A
            // position tween would cut across corners and disconnected paths.
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self, weak marker, weak preview] timer in
                guard let self, let marker, let preview else { timer.invalidate(); return }
                let t = min(1, (ProcessInfo.processInfo.systemUptime - began) / 0.08)
                let cursor = start + (move - start) * t
                if let point = geometry.position(atMove: cursor) {
                    marker.position = point
                    self.imexToolheadRenderer?.move(to: point)
                }
                GCodePathGeometry.updateCursor(on: preview, through: cursor)
                self.displayedToolheadMove = cursor
                if t >= 1 { timer.invalidate(); self.toolheadTimer = nil }
            }
            toolheadTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        var lastPreviewID: ObjectIdentifier?
        var lastShowGCode = false
        var lastBed: SIMD2<Float> = SIMD2(0, 0)
        var lastTexture: String = ""
        var lastFitRequest: CameraFitRequest?
        var pinchGesture: UIPinchGestureRecognizer?
        private var rotateDegrees: Float = 0
        private var rotationNode: SCNNode?
        var panGesture: UIPanGestureRecognizer?
        var tapGesture: UITapGestureRecognizer?
        var isDragging = false
        /// Accumulated visual offset in slic3r XY mm applied to model node while dragging
        var visualOffset: SIMD2<Float> = .zero
        /// Object index captured at drag begin (survives accidental deselect before commit)
        var dragObjectIndex: Int = -1
        /// Ignore bed-tap deselect right after a drag (iOS often delivers a tap after pan end)
        var suppressSelectUntil: TimeInterval = 0
        private var dragStartBedXY: SIMD2<Float>?
        private var lastBedXY: SIMD2<Float>?
        private var paintStrokeHasHit = false
        private var lastPaintScreen: CGPoint?

        func updatePrepareModes(_ model: SCNNode, view: PlateSceneView, rebuilt: Bool) {
            let xRay = view.showXRay && !view.paintMode && !view.showGCode
            let showWireframe = view.showWireframe && !view.showGCode
            let hideAnalysis = view.hidesOverhangs
            let realistic = view.realisticView && !view.showGCode && !view.paintMode
            let active = xRay || realistic || showWireframe || view.overhangSettings != nil
            guard active || hadPrepareModes else { return }
            hadPrepareModes = active
            for object in model.childNodes {
                guard let geometry = object.geometry, let material = geometry.firstMaterial else { continue }
                Self.setPrepareMaterial(material, xRay: xRay, realistic: realistic)
                if let paint = object.childNode(withName: "filamentPaint", recursively: false) {
                    for region in paint.childNodes {
                        if let material = region.geometry?.firstMaterial {
                            Self.setPrepareMaterial(material, xRay: xRay, realistic: realistic)
                        }
                    }
                }
                let color = material.diffuse.contents as? UIColor ?? view.accent
                var lines = object.childNode(withName: "prepare-wireframe", recursively: false)
                if lines == nil, showWireframe {
                    let overlay = SCNGeometry(sources: geometry.sources, elements: geometry.elements)
                    let stroke = SCNMaterial()
                    stroke.fillMode = .lines
                    stroke.lightingModel = .constant
                    stroke.writesToDepthBuffer = false
                    overlay.materials = [stroke]
                    overlay.shaderModifiers = [.geometry: "_geometry.position.xyz += _geometry.normal * 0.02;"]
                    let node = SCNNode(geometry: overlay)
                    node.name = "prepare-wireframe"
                    node.renderingOrder = 3
                    object.addChildNode(node)
                    lines = node
                }
                if let lines {
                    if lines.isHidden == showWireframe { lines.isHidden = !showWireframe }
                    let stroke = lines.geometry?.firstMaterial
                    if stroke?.diffuse.contents as? UIColor != color { stroke?.diffuse.contents = color }
                }
                if let analysis = object.childNode(withName: "prepare-overhangs", recursively: false) {
                    if analysis.isHidden != hideAnalysis { analysis.isHidden = hideAnalysis }
                    let fill = analysis.childNode(withName: "unsupported", recursively: false)?.geometry?.firstMaterial
                    let tint = Self.overhangColor(color)
                    if fill?.diffuse.contents as? UIColor != tint { fill?.diffuse.contents = tint }
                }
            }

            guard rebuilt || lastOverhangSettings != view.overhangSettings else { return }
            lastOverhangSettings = view.overhangSettings
            overhangTask?.cancel()
            overhangTask = nil
            for object in model.childNodes {
                object.childNode(withName: "prepare-overhangs", recursively: false)?.removeFromParentNode()
            }
            guard let settings = view.overhangSettings else { return }
            let meshes = view.objectMeshes.isEmpty ? [view.mesh].compactMap { $0 } : view.objectMeshes
            let work = Task.detached(priority: .userInitiated) {
                meshes.map { settings.facets(in: $0, cancelled: { Task.isCancelled }) }
            }
            overhangTask = Task { @MainActor [weak model, weak self] in
                let facets = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard !Task.isCancelled, let model, let view = self?.parent, model.parent != nil else { return }
                for (index, mesh) in facets.enumerated() {
                    guard let object = model.childNode(withName: "object_\(index)", recursively: false),
                          let geometry = object.geometry else { continue }
                    let color = geometry.firstMaterial?.diffuse.contents as? UIColor ?? view.accent
                    let node = Self.overhangNode(geometry, faces: mesh, color: color)
                    node.isHidden = view.hidesOverhangs
                    object.addChildNode(node)
                }
                self?.overhangTask = nil
            }
        }

        private static func isLightPart(_ color: UIColor) -> Bool {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
            color.getRed(&red, green: &green, blue: &blue, alpha: nil)
            return 0.2126 * red + 0.7152 * green + 0.0722 * blue > 0.75
        }

        func updateSelectionOutline(_ model: SCNNode, view: PlateSceneView) -> SCNNode? {
            let showOutline = view.showOutline && !view.showGCode && !view.showXRay && !view.paintMode
            let object = showOutline && view.selectedObjectIndex >= 0
                ? model.childNode(withName: "object_\(view.selectedObjectIndex)", recursively: false) : nil
            if selectionOutline?.parent !== object {
                selectionOutline?.removeFromParentNode()
                selectionOutline = nil
            }
            guard let object, let source = object.geometry else { return nil }

            let color = source.firstMaterial?.diffuse.contents as? UIColor ?? view.accent
            let tint = Self.isLightPart(color) ? UIColor(red: 0.11, green: 0.165, blue: 0.208, alpha: 1) : .white
            if let outline = selectionOutline {
                let stroke = outline.geometry?.firstMaterial
                if stroke?.diffuse.contents as? UIColor != tint { stroke?.diffuse.contents = tint }
                return outline
            }

            let geometry = SCNGeometry(sources: source.sources, elements: source.elements)
            let stroke = SCNMaterial()
            stroke.diffuse.contents = tint
            stroke.lightingModel = .constant
            stroke.cullMode = .front
            stroke.readsFromDepthBuffer = true
            stroke.writesToDepthBuffer = false
            // Expand back faces in the view plane. The original surface masks the
            // interior, and clip W keeps the rim width uniform at different depths.
            stroke.shaderModifiers = [.geometry: """
                #pragma arguments
                float orcaOutlineClipWidth;
                #pragma body
                float2 normalXY = (float4(_geometry.normal, 0.0) * scn_node.inverseModelViewTransform).xy;
                float lengthXY = length(normalXY);
                if (lengthXY > 0.0001) {
                    float4 viewPosition = scn_node.modelViewTransform * _geometry.position;
                    float clipW = (scn_frame.projectionTransform * viewPosition).w;
                    float2 offset = normalXY / lengthXY * orcaOutlineClipWidth * clipW / scn_frame.projectionTransform[1][1];
                    _geometry.position += scn_node.inverseModelViewTransform * float4(offset, 0.0, 0.0);
                }
                """]
            stroke.setValue(Float(0), forKey: "orcaOutlineClipWidth")
            geometry.materials = [stroke]
            let outline = SCNNode(geometry: geometry)
            outline.name = "prepare-outline"
            outline.categoryBitMask = Self.outlineCategory
            outline.renderingOrder = 4
            outline.castsShadow = false
            object.addChildNode(outline)
            selectionOutline = outline
            return outline
        }

        private static let standardMaterial = SCNMaterial()

        static func setPrepareMaterial(_ material: SCNMaterial, xRay: Bool, realistic: Bool) {
            let lighting: SCNMaterial.LightingModel = xRay ? .constant : (realistic ? .phong : .blinn)
            if material.lightingModel != lighting {
                material.lightingModel = lighting
                material.specular.contents = lighting == .phong ? UIColor(white: 0.32, alpha: 1) : standardMaterial.specular.contents
                material.shininess = lighting == .phong ? 32 : standardMaterial.shininess
            }
            guard material.isDoubleSided != xRay else { return }
            material.isDoubleSided = xRay
            material.writesToDepthBuffer = !xRay
            material.transparency = xRay ? 0.99 : 1
            material.shaderModifiers = xRay ? [.fragment: """
                #pragma transparent
                #pragma body
                float orcaXRayFacing = abs(dot(normalize(_surface.normal), normalize(_surface.view)));
                // SceneKit blends premultiplied output, so attenuate RGB and alpha together.
                _output.color *= 0.65 - 0.53 * orcaXRayFacing * orcaXRayFacing;
                """] : nil
        }

        private static func overhangColor(_ base: UIColor) -> UIColor {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            base.getRed(&r, green: &g, blue: &b, alpha: &a)
            return UIColor(red: (r + 0.78) / 2, green: g / 2, blue: b / 2, alpha: 1)
        }

        static func overhangNode(_ source: SCNGeometry, faces: (overhangs: [UInt32], contacts: [UInt32]), color: UIColor) -> SCNNode {
            let root = SCNNode()
            root.name = "prepare-overhangs"
            let groups = [(faces.overhangs, "unsupported", overhangColor(color)),
                          (faces.contacts, "contact", UIColor(red: 0.73, green: 1, blue: 1, alpha: 1))]
            for (indices, name, color) in groups where !indices.isEmpty {
                let element = SCNGeometryElement(data: indices.withUnsafeBytes { Data($0) }, primitiveType: .triangles,
                    primitiveCount: indices.count / 3, bytesPerIndex: MemoryLayout<UInt32>.size)
                let geometry = SCNGeometry(sources: source.sources, elements: [element])
                let material = SCNMaterial()
                material.diffuse.contents = color
                material.writesToDepthBuffer = false
                geometry.materials = [material]
                geometry.shaderModifiers = [.geometry: "_geometry.position.xyz += _geometry.normal * 0.015;"]
                let node = SCNNode(geometry: geometry)
                node.name = name
                node.renderingOrder = 1
                root.addChildNode(node)
            }
            return root
        }

        func installGestures(on view: SCNView) {
            if panGesture == nil {
                let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
                pan.maximumNumberOfTouches = 1
                pan.delegate = self
                pan.minimumNumberOfTouches = 1
                pan.isEnabled = true
                view.addGestureRecognizer(pan)
                panGesture = pan
            }
            if pinchGesture == nil {
                let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
                pinch.delegate = self
                view.addGestureRecognizer(pinch)
                pinchGesture = pinch
            }
            if tapGesture == nil {
                let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
                tap.isEnabled = false
                if let panGesture { tap.require(toFail: panGesture) }
                view.addGestureRecognizer(tap)
                tapGesture = tap
            }
        }

        @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            if gesture.state == .began {
                panGesture?.isEnabled = false
                panGesture?.isEnabled = true
            }
            guard gesture.numberOfTouches == 2, gesture.state == .changed, let view else { return }
            zoom(scale: Float(gesture.scale), view: view, anchor: gesture.location(in: view))
            gesture.scale = 1
        }

        func zoom(scale: Float, view: SCNView, anchor: CGPoint? = nil) {
            guard let camera = view.pointOfView, let lens = camera.camera else { return }
            let controller = view.defaultCameraController
            let target = SIMD3<Float>(controller.target.x, controller.target.y, controller.target.z)
            let distance = simd_length(camera.simdPosition - target)
            guard distance > 0, scale.isFinite, scale > 0 else { return }
            let ratio: Float
            if lens.usesOrthographicProjection {
                let previous = Float(lens.orthographicScale)
                guard previous > 0 else { return }
                let next = min(max(previous / scale, 0.05), 20000)
                ratio = next / previous
                // Update after unprojecting the original anchor below.
            } else { ratio = min(max(distance / scale, 0.5), 20000) / distance }
            // Keep the point under the pinch centroid stationary on screen.
            var focus = target
            if let anchor {
                let depth = view.projectPoint(controller.target).z
                let world = view.unprojectPoint(SCNVector3(Float(anchor.x), Float(anchor.y), depth))
                focus = SIMD3<Float>(world.x, world.y, world.z)
            }
            let nextTarget = focus + (target - focus) * ratio
            if lens.usesOrthographicProjection {
                lens.orthographicScale *= Double(ratio)
                camera.simdPosition += nextTarget - target
            } else {
                camera.simdPosition = focus + (camera.simdPosition - focus) * ratio
                lens.zNear = min(lens.zNear, Double(distance * ratio) / 100)
                lens.zFar = max(lens.zFar, Double(distance * ratio) * 3)
            }
            controller.target = SCNVector3(nextTarget.x, nextTarget.y, nextTarget.z)
            (view as? PlateSCNView)?.invalidateLabelProjection()
        }

        /// Match the visible span at the current target; changing projection
        /// must preserve the user's pan, zoom and orientation.
        func setProjection(_ projection: CameraProjection, view: SCNView) {
            guard let camera = view.pointOfView, let lens = camera.camera else { return }
            let orthographic = projection == .orthographic
            guard lens.usesOrthographicProjection != orthographic else { return }
            let target = view.defaultCameraController.target
            let center = SIMD3<Float>(target.x, target.y, target.z)
            let offset = camera.simdPosition - center
            let distance = simd_length(offset)
            guard distance > 0 else { return }
            let tangent = tan(Double(lens.fieldOfView) * .pi / 360)
            guard tangent > 0 else { return }
            if orthographic {
                lens.orthographicScale = Double(distance) * tangent
            } else {
                let nextDistance = Float(lens.orthographicScale / tangent)
                camera.simdPosition = center + offset * (nextDistance / distance)
                lens.zNear = min(lens.zNear, Double(nextDistance) / 100)
                lens.zFar = max(lens.zFar, Double(nextDistance) * 3)
            }
            lens.usesOrthographicProjection = orthographic
            (view as? PlateSCNView)?.invalidateLabelProjection()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let cube = navigationCube, let touched = touch.view else { return true }
            return !touched.isDescendant(of: cube)
        }

        func setNavigationCubeVisible(_ visible: Bool, on view: SCNView) {
            if visible, navigationCube == nil { installNavigationCube(on: view) }
            guard let cube = navigationCube, cube.isHidden == visible else { return }
            cube.isHidden = !visible
            if visible { updateNavigationCube() }
        }

        private func installNavigationCube(on view: SCNView) {
            let cube = PlateSCNView(frame: .zero)
            cube.scene = SCNScene()
            cube.backgroundColor = .clear
            cube.isPlaying = false
            cube.translatesAutoresizingMaskIntoConstraints = false
            cube.accessibilityLabel = "Navigation cube"
            cube.isAccessibilityElement = true
            let box = SCNBox(width: 1, height: 1, length: 1, chamferRadius: 0.025)
            let faces: [CameraPreset] = [.front, .right, .back, .left, .top, .bottom]
            box.materials = faces.map { face in
                let material = SCNMaterial()
                material.lightingModel = .constant
                material.diffuse.contents = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 128)).image { context in
                    UIColor(white: 0.24, alpha: 1).setFill()
                    context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
                    let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 24), .foregroundColor: UIColor.white]
                    let text = face.rawValue as NSString
                    let size = text.size(withAttributes: attributes)
                    text.draw(at: CGPoint(x: (128-size.width)/2, y: (128-size.height)/2), withAttributes: attributes)
                }
                return material
            }
            cube.scene?.rootNode.addChildNode(SCNNode(geometry: box))
            let camera = SCNNode()
            camera.camera = SCNCamera()
            camera.camera?.usesOrthographicProjection = true
            camera.camera?.orthographicScale = 0.9
            cube.scene?.rootNode.addChildNode(camera)
            cube.pointOfView = camera
            cube.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(cubeTapped(_:))))
            cube.accessibilityCustomActions = CameraPreset.allCases.map { preset in
                UIAccessibilityCustomAction(name: preset.rawValue) { [weak self] _ in
                    self?.selectCamera(preset)
                    return true
                }
            }
            view.addSubview(cube)
            NSLayoutConstraint.activate([
                // Match desktop's lower-left navigator and leave iOS/Metal HUDs clear.
                cube.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
                cube.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -PlateSceneView.cameraControlsBottomInset),
                cube.widthAnchor.constraint(equalToConstant: PlateSceneView.navigationCubeSize),
                cube.heightAnchor.constraint(equalToConstant: PlateSceneView.navigationCubeSize)
            ])
            navigationCube = cube
            updateNavigationCube()
        }

        @objc private func cubeTapped(_ gesture: UITapGestureRecognizer) {
            guard let cube = navigationCube,
                  let hit = cube.hitTest(gesture.location(in: cube), options: nil).first else { return }
            let faces: [CameraPreset] = [.front, .right, .back, .left, .top, .bottom]
            guard faces.indices.contains(hit.geometryIndex) else { return }
            selectCamera(faces[hit.geometryIndex])
        }

        func selectCamera(_ preset: CameraPreset) {
            guard let view, let parent else { return }
            if let select = parent.onCameraView { select(preset); return }
            let bounds = parent.fitBounds(for: .content)
            frameCamera(view: view, minimum: bounds.min, maximum: bounds.max, preset: preset)
        }

        private func updateNavigationCube() {
            guard let source = view?.pointOfView, let cube = navigationCube, !cube.isHidden, let camera = cube.pointOfView else { return }
            camera.simdOrientation = source.simdOrientation
            camera.simdPosition = source.simdOrientation.act(SIMD3<Float>(0, 0, 3))
            cube.setNeedsDisplay()
        }

        private func cameraPan(_ gesture: UIPanGestureRecognizer, view: SCNView, mode: PlateTouchMode) {
            // Consume the recognizer's initial movement too; subsequent changes
            // are incremental so crossing its recognition threshold cannot jump.
            guard gesture.state == .began || gesture.state == .changed else { return }
            if gesture.state == .began && mode == .orbit { parent?.onOrbitBegin?() }
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)
            cameraDrag(delta: delta, view: view, mode: mode)
            updateNavigationCube()
        }

        func cameraDrag(delta: CGPoint, view: SCNView, mode: PlateTouchMode) {
            guard let camera = view.pointOfView, delta.x.isFinite, delta.y.isFinite else { return }
            let controller = view.defaultCameraController
            let target = SIMD3<Float>(controller.target.x, controller.target.y, controller.target.z)
            let offset = camera.simdPosition - target
            let distance = simd_length(offset)
            guard distance > 0 else { return }
            if mode == .orbit {
                // One screen width/height is half a turn on every device. Keep
                // the existing target after panning; never reframe on touch-down.
                let yaw = simd_quatf(angle: -Float(delta.x / max(view.bounds.width, 1)) * .pi,
                                     axis: SIMD3<Float>(0, 1, 0))
                let elevation = asinf(min(max(offset.y / distance, -1), 1))
                let requested = Float(delta.y / max(view.bounds.height, 1)) * Float.pi
                let limit = Float.pi * 0.47
                // Preserve an existing top/bottom view: clamping must prevent
                // moving farther past a pole, never snap a valid saved framing.
                let lower = min(-limit, elevation)
                let upper = max(limit, elevation)
                let next = min(max(elevation + requested, lower), upper)
                let right = yaw.act(camera.simdWorldRight)
                let pitch = simd_quatf(angle: -(next - elevation), axis: right)
                let rotation = pitch * yaw
                camera.simdPosition = target + rotation.act(offset)
                camera.simdOrientation = simd_normalize(rotation * camera.simdOrientation)
            } else {
                // Unprojection respects the real projection/FOV and aspect ratio.
                let center = view.projectPoint(controller.target)
                let a = view.unprojectPoint(center)
                let b = view.unprojectPoint(SCNVector3(center.x + Float(delta.x), center.y + Float(delta.y), center.z))
                let shift = SIMD3<Float>(a.x - b.x, a.y - b.y, a.z - b.z)
                camera.simdPosition += shift
                let next = target + shift
                controller.target = SCNVector3(next.x, next.y, next.z)
            }
            (view as? PlateSCNView)?.invalidateLabelProjection()
        }

        private func transformObject(_ gesture: UIPanGestureRecognizer, view: SCNView, parent: PlateSceneView) {
            switch gesture.state {
            case .began:
                dragObjectIndex = hitObjectIndex(view: view, screen: gesture.location(in: view)) ?? parent.selectedObjectIndex
                guard dragObjectIndex >= 0 || parent.allowsWholePlateGestures else { return }
                guard let model = view.scene?.rootNode.childNode(withName: "content", recursively: false)?.childNode(withName: "model", recursively: false) else { return }
                if dragObjectIndex >= 0 { parent.onSelectObject?(dragObjectIndex) }
                rotationNode = dragObjectIndex >= 0 ? model.childNode(withName: "object_\(dragObjectIndex)", recursively: false) : model
                let mesh = dragObjectIndex >= 0 && dragObjectIndex < parent.objectMeshes.count ? parent.objectMeshes[dragObjectIndex] : parent.mesh
                if let mesh {
                    let center = (mesh.min + mesh.max) * 0.5
                    rotationNode?.pivot = SCNMatrix4MakeTranslation(center.x, center.y, center.z)
                    rotationNode?.position = SCNVector3(center.x, center.y, center.z)
                }
                rotateDegrees = 0
                isDragging = true
            case .changed:
                guard isDragging else { return }
                rotateDegrees = Float(gesture.translation(in: view).x / max(view.bounds.width, 1)) * 180
                if parent.touchMode == .scale {
                    let factor = expf(Float(-gesture.translation(in: view).y / max(view.bounds.height, 1)) * logf(4))
                    let clamped = max(0.01, min(100, factor))
                    rotationNode?.scale = SCNVector3(clamped, clamped, clamped)
                    return
                }
                let angle = rotateDegrees * Float.pi / 180
                switch parent.rotationAxis {
                case 0: rotationNode?.eulerAngles.x = angle
                case 1: rotationNode?.eulerAngles.y = angle
                default: rotationNode?.eulerAngles.z = angle
                }
            case .ended, .cancelled, .failed:
                let scale = rotationNode?.scale.x ?? 1
                let scaling = parent.touchMode == .scale
                let commit = gesture.state == .ended && isDragging &&
                    (scaling ? abs(scale - 1) > 0.001 : abs(rotateDegrees) > 0.1)
                rotationNode?.transform = SCNMatrix4Identity
                rotationNode?.pivot = SCNMatrix4Identity
                rotationNode = nil
                isDragging = false
                suppressSelectUntil = Date().timeIntervalSince1970 + 0.35
                if commit {
                    if scaling { parent.onScaleCommit?(scale, dragObjectIndex) }
                    else { parent.onRotateCommit?(rotateDegrees, dragObjectIndex) }
                }
                dragObjectIndex = -1
            default: break
            }
        }

        /// SceneKit world → slic3r XYZ under content R_x(-90°)
        private func slic3rFromWorld(_ w: SCNVector3) -> SIMD3<Float> {
            SIMD3<Float>(w.x, -w.z, w.y)
        }

        private func measureHit(view: SCNView, screen: CGPoint, parent: PlateSceneView) -> PlateMeasurement.Pick? {
            let hits = view.hitTest(screen, options: [
                SCNHitTestOption.categoryBitMask: Self.selectableCategories,
                SCNHitTestOption.searchMode: SCNHitTestSearchMode.all.rawValue
            ])
            // SceneKit returns all hits in near-to-far order. Only a direct
            // object mesh has face indices matching the measurement buffer.
            guard let hit = hits.first(where: {
                $0.node.parent?.name == "model" && $0.node.name?.hasPrefix("object_") == true
            }), let name = hit.node.name,
                  let index = Int(name.dropFirst("object_".count)) else { return nil }
            let mesh = parent.objectMeshes.indices.contains(index) ? parent.objectMeshes[index] : parent.mesh
            guard let mesh else { return nil }
            let snap: PlateMeasurement.Snap = parent.measurement.mode == .faces ? .surface : parent.measurement.snap
            let offset = parent.assemblyOffsets.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            return PlateMeasurement.pick(slic3rFromWorld(hit.worldCoordinates), face: hit.faceIndex,
                positions: mesh.positions, indices: mesh.indices, snap: snap, offset: offset ?? .zero)
        }

        private func paintHit(view: SCNView, screen: CGPoint) -> PaintHit? {
            guard let camera = view.pointOfView?.presentation else { return nil }
            let hits = view.hitTest(screen, options: [
                SCNHitTestOption.categoryBitMask: Self.selectableCategories,
                SCNHitTestOption.searchMode: SCNHitTestSearchMode.all.rawValue
            ])
            // Only base meshes preserve the native face order. A paint overlay
            // may be offset or subdivided and cannot be used as a face index.
            guard let hit = hits.first(where: {
                $0.node.parent?.name == "model" && $0.node.name?.hasPrefix("object_") == true
            }), let name = hit.node.name, let index = Int(name.dropFirst("object_".count)),
                  hit.faceIndex >= 0 else { return nil }
            let point = slic3rFromWorld(hit.worldCoordinates)
            var eye = slic3rFromWorld(camera.worldPosition)
            if camera.camera?.usesOrthographicProjection == true {
                // Orthographic rays are parallel even near the viewport edges.
                eye = point + slic3rFromWorld(camera.convertVector(SCNVector3(0, 0, 1), to: nil))
            }
            return PaintHit(object: index, face: hit.faceIndex, point: point, eye: eye)
        }

        /// Resolve object index from SceneKit hit (node name object_N)
        private func hitObjectIndex(view: SCNView, screen: CGPoint) -> Int? {
            hitObject(view: view, screen: screen)?.index
        }

        private func hitObject(view: SCNView, screen: CGPoint) -> (index: Int, point: SIMD3<Float>)? {
            let hits = view.hitTest(screen, options: [
                SCNHitTestOption.categoryBitMask: Self.selectableCategories,
                SCNHitTestOption.searchMode: SCNHitTestSearchMode.all.rawValue
            ])
            for h in hits {
                var n: SCNNode? = h.node
                while let node = n {
                    if let name = node.name, name.hasPrefix("object_"),
                       let idx = Int(name.dropFirst("object_".count)) {
                        return (idx, slic3rFromWorld(h.worldCoordinates))
                    }
                    if node.name == "model" { break }
                    n = node.parent
                }
            }
            return nil
        }

        @objc private func handleTap(_ gr: UITapGestureRecognizer) {
            guard let view = view, let parent = parent else { return }
            // After a drag, iOS often synthesizes a tap — ignore briefly so we don't deselect
            if Date().timeIntervalSince1970 < suppressSelectUntil {
                return
            }
            let screen = gr.location(in: view)
            if parent.touchMode == .layOnFace {
                // Walk front-to-back; another object's base mesh occludes gizmos behind it.
                let hits = view.hitTest(screen, options: [.searchMode: SCNHitTestSearchMode.all.rawValue,
                    .categoryBitMask: Self.selectableCategories | Self.layFaceCategory])
                guard let camera = view.pointOfView?.presentation else { return }
                func cameraZ(_ hit: SCNHitTestResult) -> Float {
                    camera.convertPosition(hit.worldCoordinates, from: nil).z
                }
                for hit in hits.sorted(by: { cameraZ($0) > cameraZ($1) }) {
                    if hit.node === layFaceNode, let preview = parent.layFaces, preview.id == layFaceID,
                       preview.normals.indices.contains(hit.faceIndex) {
                        parent.onFacePick?(preview, preview.normals[hit.faceIndex])
                        break
                    }
                    if hit.node.parent?.name == "model", let name = hit.node.name,
                       name.hasPrefix("object_"), let index = Int(name.dropFirst("object_".count)) {
                        parent.onLayTarget?(index, hit.faceIndex)
                        break
                    }
                }
                return
            }
            if parent.paintMode {
                if let p = paintHit(view: view, screen: screen) {
                    parent.onPaintHit?(p, true)
                }
                return
            }
            if parent.measureMode {
                if let pick = measureHit(view: view, screen: screen, parent: parent) {
                    parent.onMeasurePick?(pick)
                } else if parent.assemblyOffsets == nil,
                          parent.measurement.mode == .faces || parent.measurement.snap == .surface,
                          let bedXY = projectToBedXY(view: view, screen: screen),
                          bedXY.x >= 0, bedXY.y >= 0, bedXY.x <= parent.bedSize.x, bedXY.y <= parent.bedSize.y {
                    parent.onMeasurePick?(.init(point: SIMD3(bedXY.x, bedXY.y, 0), normal: SIMD3(0, 0, 1)))
                }
                return
            }
            // Tap object on plate → select; tap empty bed → deselect
            if parent.selectMode || parent.assemblyOffsets != nil {
                if let idx = hitObjectIndex(view: view, screen: screen) {
                    parent.onSelectObject?(idx)
                } else {
                    parent.onSelectObject?(-1)
                }
            }
        }

        @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let view = view, let parent = parent else { return }
            let pt = gr.location(in: view)

            // Paint brush stroke
            if parent.paintMode {
                switch gr.state {
                case .began:
                    isDragging = true
                    paintStrokeHasHit = false
                    view.allowsCameraControl = false
                    lastPaintScreen = nil
                    fallthrough
                case .changed:
                    let pt = parent.paintDirection.constrain(pt, from: lastPaintScreen)
                    if let last = lastPaintScreen {
                        let dx = pt.x - last.x, dy = pt.y - last.y
                        if dx * dx + dy * dy < 36 { return }
                    }
                    if let p = paintHit(view: view, screen: pt) {
                        // A drag may enter the model after beginning on the bed.
                        lastPaintScreen = pt
                        parent.onPaintHit?(p, !paintStrokeHasHit)
                        paintStrokeHasHit = true
                    }
                case .ended, .cancelled, .failed:
                    isDragging = false
                    paintStrokeHasHit = false
                    lastPaintScreen = nil
                    view.allowsCameraControl = false
                default:
                    break
                }
                return
            }

            if parent.touchMode == .orbit || parent.touchMode == .pan || parent.touchMode == .layOnFace {
                cameraPan(gr, view: view, mode: parent.touchMode == .layOnFace ? .orbit : parent.touchMode)
                return
            }
            if parent.touchMode == .rotate || parent.touchMode == .scale {
                transformObject(gr, view: view, parent: parent)
                return
            }
            guard parent.moveMode else { return }

            switch gr.state {
            case .began:
                // Prefer hit on object — select it, then drag. Move gizmo also allows bed drag.
                if let idx = hitObjectIndex(view: view, screen: pt) {
                    dragObjectIndex = idx
                    parent.onSelectObject?(idx)
                } else if parent.selectedObjectIndex >= 0 || parent.allowsWholePlateGestures {
                    // Empty-bed drags only move a selection.
                    dragObjectIndex = parent.selectedObjectIndex
                } else {
                    // Select mode on empty bed: fail this pan so SceneKit orbit can run
                    gr.state = .failed
                    return
                }
                guard let bedXY = projectToBedXY(view: view, screen: pt) else {
                    gr.state = .failed
                    return
                }
                isDragging = true
                view.allowsCameraControl = false
                dragStartBedXY = bedXY
                lastBedXY = bedXY
                visualOffset = .zero

            case .changed:
                guard isDragging,
                      let start = dragStartBedXY,
                      let bedXY = projectToBedXY(view: view, screen: pt)
                else { return }
                let total = SIMD2(bedXY.x - start.x, bedXY.y - start.y)
                visualOffset = total
                applyVisualOffset(total, selectedIndex: dragObjectIndex)
                lastBedXY = bedXY
                parent.onDragLive?(total.x, total.y)

            case .ended, .cancelled, .failed:
                let total = visualOffset
                let wasDragging = isDragging
                let objIdx = dragObjectIndex
                isDragging = false
                dragStartBedXY = nil
                lastBedXY = nil
                // Keep visual offset until engine commits + mesh rebuild (avoids snap-to-old-pose)
                if gr.state == .ended, wasDragging, abs(total.x) > 0.05 || abs(total.y) > 0.05 {
                    // Suppress synthetic tap that would deselect right after drag
                    suppressSelectUntil = Date().timeIntervalSince1970 + 0.35
                    parent.onDragCommit?(total.x, total.y, objIdx)
                    // Clear visual offset after a tick — mesh should already include the move
                    DispatchQueue.main.async {
                        self.applyVisualOffset(.zero, selectedIndex: objIdx)
                        self.visualOffset = .zero
                        self.dragObjectIndex = -1
                    }
                } else {
                    applyVisualOffset(.zero, selectedIndex: objIdx)
                    visualOffset = .zero
                    dragObjectIndex = -1
                }
                view.allowsCameraControl = false

            default:
                break
            }
        }

        /// Ray → world Y=0 (bed) → slic3r XY under content R_x(-90).
        private func projectToBedXY(view: SCNView, screen: CGPoint) -> SIMD2<Float>? {
            // Unproject near/far along the view ray
            let near = view.unprojectPoint(SCNVector3(Float(screen.x), Float(screen.y), 0))
            let far = view.unprojectPoint(SCNVector3(Float(screen.x), Float(screen.y), 1))
            let dx = far.x - near.x
            let dy = far.y - near.y
            let dz = far.z - near.z
            // Intersect ray with world Y = 0 (content bed after R_x(-90))
            if abs(dy) < 1e-6 { return nil }
            let t = -near.y / dy
            if t < 0 || t > 1.5 { return nil } // slightly allow beyond far
            let wx = near.x + dx * t
            let wz = near.z + dz * t
            // World (x, 0, z) ← content (x, y, 0) with content R_x(-90): (x,z,-y) ⇒ y = -z
            let slic3rX = wx
            let slic3rY = -wz
            return SIMD2(slic3rX, slic3rY)
        }

        private func applyVisualOffset(_ offset: SIMD2<Float>, selectedIndex: Int = -1) {
            guard let content = view?.scene?.rootNode.childNode(withName: "content", recursively: false),
                  let model = content.childNode(withName: "model", recursively: false)
            else { return }
            // Offset only the selected object node when possible; else whole group
            if selectedIndex >= 0,
               let obj = model.childNode(withName: "object_\(selectedIndex)", recursively: false) {
                obj.position = SCNVector3(offset.x, offset.y, 0)
                // Reset siblings
                for child in model.childNodes where child.name != "object_\(selectedIndex)" {
                    child.position = SCNVector3Zero
                }
            } else {
                model.position = SCNVector3(offset.x, offset.y, 0)
            }
        }

        func frameCameraOnBed(view: SCNView, bedSize: SIMD2<Float>) {
            frameCamera(view: view, minimum: .zero, maximum: SIMD3(bedSize.x, bedSize.y, 0))
        }

        func frameCamera(view: SCNView, minimum: SIMD3<Float>, maximum: SIMD3<Float>, preset: CameraPreset = .home) {
            guard let cam = view.scene?.rootNode.childNode(withName: "camera", recursively: false) else { return }

            // Mesh in slic3r Z-up under content; world after R_x(-90): (x, z, -y)
            let mx = (minimum.x + maximum.x) * 0.5
            let my = (minimum.y + maximum.y) * 0.5
            let mz = (minimum.z + maximum.z) * 0.5
            let modelWorld = SCNVector3(mx, mz, -my)

            let target = modelWorld
            let dx = maximum.x - minimum.x
            let dy = maximum.y - minimum.y
            let dz = maximum.z - minimum.z
            let radius = max(sqrtf(dx * dx + dy * dy + dz * dz) * 0.5, 0.5)
            let aspect = max(Float(view.bounds.width / max(view.bounds.height, 1)), 0.2)
            let verticalHalfAngle = Float((cam.camera?.fieldOfView ?? 42) * Double.pi / 360.0)
            let limitingAngle = min(verticalHalfAngle, atanf(tanf(verticalHalfAngle) * aspect))
            let dist = max(radius / sinf(limitingAngle) * 1.15, 3)
            cam.camera?.zNear = max(Double(dist) / 1000, 0.01)
            cam.camera?.zFar = max(Double(dist + radius * 3), 100)
            cam.camera?.orthographicScale = Double(radius * 1.15 / min(aspect, 1))

            view.pointOfView = cam
            view.defaultCameraController.pointOfView = cam
            view.defaultCameraController.automaticTarget = false
            view.defaultCameraController.target = target
            cam.simdPosition = SIMD3(target.x, target.y, target.z) + preset.direction * dist
            cam.simdOrientation = preset.orientation
            (view as? PlateSCNView)?.invalidateLabelProjection()
            updateNavigationCube()
        }
    }
}

// MARK: - Mesh from C API

struct MeshGeometry: Sendable {
    var positions: [Float] // xyz * n  (slic3r Z-up)
    var indices: [UInt32]
    var min: SIMD3<Float>
    var max: SIMD3<Float>

    var vertexCount: Int { positions.count / 3 }

    /// Node lives under "content" (Z-up) — no extra euler rotation.
    func makeNode(color: UIColor) -> SCNNode {
        let vcount = vertexCount
        guard vcount > 0, !indices.isEmpty else { return SCNNode() }

        let posData = Data(bytes: positions, count: positions.count * MemoryLayout<Float>.size)
        let source = SCNGeometrySource(
            data: posData,
            semantic: .vertex,
            vectorCount: vcount,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )

        var normals = [Float](repeating: 0, count: positions.count)
        let triCount = indices.count / 3
        for t in 0..<triCount {
            let i0 = Int(indices[t * 3])
            let i1 = Int(indices[t * 3 + 1])
            let i2 = Int(indices[t * 3 + 2])
            guard i0 < vcount, i1 < vcount, i2 < vcount else { continue }
            let ax = positions[i0 * 3], ay = positions[i0 * 3 + 1], az = positions[i0 * 3 + 2]
            let bx = positions[i1 * 3], by = positions[i1 * 3 + 1], bz = positions[i1 * 3 + 2]
            let cx = positions[i2 * 3], cy = positions[i2 * 3 + 1], cz = positions[i2 * 3 + 2]
            let ux = bx - ax, uy = by - ay, uz = bz - az
            let vx = cx - ax, vy = cy - ay, vz = cz - az
            var nx: Float = uy * vz - uz * vy
            var ny: Float = uz * vx - ux * vz
            var nz: Float = ux * vy - uy * vx
            let lenSq: Float = nx * nx + ny * ny + nz * nz
            let len: Float = lenSq > 0.0000001 ? sqrtf(lenSq) : 0.0001
            nx /= len; ny /= len; nz /= len
            for i in [i0, i1, i2] {
                normals[i * 3] += nx
                normals[i * 3 + 1] += ny
                normals[i * 3 + 2] += nz
            }
        }
        for i in 0..<vcount {
            let nx: Float = normals[i * 3]
            let ny: Float = normals[i * 3 + 1]
            let nz: Float = normals[i * 3 + 2]
            let lenSq: Float = nx * nx + ny * ny + nz * nz
            let len: Float = lenSq > 0.0000001 ? sqrtf(lenSq) : 0.0001
            normals[i * 3] = nx / len
            normals[i * 3 + 1] = ny / len
            normals[i * 3 + 2] = nz / len
        }
        let nData = Data(bytes: normals, count: normals.count * MemoryLayout<Float>.size)
        let nSource = SCNGeometrySource(
            data: nData,
            semantic: .normal,
            vectorCount: vcount,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<Float>.size * 3
        )

        let idxData = Data(bytes: indices, count: indices.count * MemoryLayout<UInt32>.size)
        let element = SCNGeometryElement(
            data: idxData,
            primitiveType: .triangles,
            primitiveCount: triCount,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geo = SCNGeometry(sources: [source, nSource], elements: [element])
        let mat = SCNMaterial()
        mat.diffuse.contents = color
        mat.metalness.contents = 0.12
        mat.roughness.contents = 0.48
        mat.isDoubleSided = false
        geo.materials = [mat]

        // No eulerAngles — parent "content" already converts Z-up → Y-up
        return SCNNode(geometry: geo)
    }
}

// MARK: - G-code path preview (slic3r Z-up; parent content rotates)

struct GCodePathGeometry {
    struct Appearance: Equatable, Sendable {
        var glossy = false
        var translucentFilaments = false
    }

    // Names and metrics follow libvgcode::EViewType; Z height is an extra mobile view.
    enum ColorMode: String, CaseIterable, Identifiable {
        case summary, feature, filament, speed, actualSpeed, acceleration, jerk
        case layerHeight, lineWidth, flow, actualFlow, layerTime, layerTimeLog
        case fan, temperature, pressureAdvance, tool, height
        var id: String { rawValue }
        var label: String {
            switch self {
            case .summary: return "Summary"
            case .feature: return "Line type"
            case .filament: return "Filament"
            case .height: return "Z height"
            case .layerHeight: return "Layer height"
            case .lineWidth: return "Line width"
            case .speed: return "Speed"
            case .actualSpeed: return "Actual speed"
            case .acceleration: return "Acceleration"
            case .jerk: return "Jerk"
            case .flow: return "Flow"
            case .actualFlow: return "Actual flow"
            case .layerTime: return "Layer time"
            case .layerTimeLog: return "Layer time (log)"
            case .fan: return "Fan speed"
            case .temperature: return "Temperature"
            case .pressureAdvance: return "Pressure advance"
            case .tool: return "Tool"
            }
        }
        var unit: String {
            switch self {
            case .speed, .actualSpeed, .jerk: return "mm/s"
            case .acceleration: return "mm/s²"
            case .flow, .actualFlow: return "mm³/s"
            case .layerTime, .layerTimeLog, .pressureAdvance: return "s"
            case .fan: return "%"
            case .temperature: return "°C"
            case .height, .layerHeight, .lineWidth: return "mm"
            default: return ""
            }
        }
        var isNumeric: Bool { ![.summary, .feature, .filament, .tool].contains(self) }
    }

    // Stable values exported by GCodeProcessor (not inferred from feature names).
    enum MoveKind: Int, CaseIterable, Identifiable {
        case retract = 1, unretract, seam, toolChange, colorChange, pause, custom, travel, wipe, extrude
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .retract: return "Retractions"
            case .unretract: return "Unretractions"
            case .seam: return "Seams"
            case .toolChange: return "Tool changes"
            case .colorChange: return "Color changes"
            case .pause: return "Pause prints"
            case .custom: return "Custom G-code"
            case .travel: return "Travels"
            case .wipe: return "Wipes"
            case .extrude: return "Extrusions"
            }
        }
        var isMarker: Bool { rawValue < Self.travel.rawValue }
    }

    struct Metrics: Equatable {
        var massPerMM: Float = 0
        var actualSpeed: Float = 0
        var flow: Float = 0
        var actualFlow: Float = 0
        var fan: Float = 0
        var temperature: Float = 0
        var pressureAdvance: Float = 0
        var acceleration: Float = 0
        var jerk: Float = 0
        var layerTime: Float = 0
        var tool: Int = 0
        var colorID: Int = 0
        var rgba: UInt32 = 0x009688ff
        var opaqueFilamentLayer = false
    }

    struct Segment {
        var points: [SCNVector3]
        var feature: String
        /// Extrusion width mm from official `;WIDTH:` comments (0 = travel / unknown)
        var width: Float
        /// Feedrate mm/min from last F word on the segment (0 if unknown)
        var feedrate: Float
        var height: Float = 0.2
        var kind: MoveKind = .extrude
        var metrics = Metrics()
        var firstMove: Int = 0
        var lastMove: Int = 0
        var beltLayer: Float? = nil
        // Cursor positions of Z/sequence-clipped endpoints. Interior vertices
        // still correspond to consecutive original moves.
        var startPosition: Double? = nil
        var endPosition: Double? = nil

        func cursor(at point: Int) -> Double {
            if point == 0, let startPosition { return startPosition }
            if point == points.count - 1, let endPosition { return endPosition }
            return Double(firstMove + point - 1)
        }

        func edge(at value: Double) -> Int {
            var low = 1, high = points.count
            while low < high {
                let middle = (low + high) / 2
                if cursor(at: middle) <= value { low = middle + 1 } else { high = middle }
            }
            return max(0, min(points.count - 2, low - 1))
        }
    }
    var segments: [Segment]
    var zMin: Float = 0
    var zMax: Float = 0
    var feedMin: Float = 0
    var feedMax: Float = 0
    var widthRange: ClosedRange<Float> = 0...1
    var layerHeightRange: ClosedRange<Float> = 0...1
    /// Default line width when WIDTH comment missing (from nozzle / line_width)
    var defaultWidth: Float = 0.45
    var metricRanges: [ColorMode: ClosedRange<Float>] = [:]
    var featureNames: [String] = []
    var toolIDs: [Int] = []
    var filamentIDs: [Int] = []
    var filamentPalette: [Int: UInt32] = [:]
    var translucentToolPalette: [UInt32] = []
    var centerOfGravity: SCNVector3?
    var plateMass: PreviewMassTimeline?
    var printedCenter: SCNVector3?
    var boundsMin: SIMD3<Float>?
    var boundsMax: SIMD3<Float>?
    var beltFrame: PreviewBeltFrame?
    var showRawBelt = false
    var designedBoundsMin: SIMD3<Float>? = nil
    var designedBoundsMax: SIMD3<Float>? = nil
    var designedHeightRange: ClosedRange<Float>? = nil

    var displayBounds: (min: SIMD3<Float>, max: SIMD3<Float>)? {
        if !showRawBelt, let min = designedBoundsMin, let max = designedBoundsMax { return (min, max) }
        if let min = boundsMin, let max = boundsMax { return (min, max) }
        return nil
    }

    func displayPoint(_ point: SCNVector3) -> SCNVector3 {
        guard !showRawBelt, let beltFrame else { return point }
        let p = beltFrame.designedPosition(SIMD3(point.x, point.y, point.z))
        return SCNVector3(p.x, p.y, p.z)
    }

    func includes(_ segment: Segment, minZ: Float, maxZ: Float) -> Bool {
        if let layer = segment.beltLayer {
            // Start/end moves can sit outside the extrusion stops in the slider.
            let stop = min(zMax, max(zMin, layer))
            return stop >= minZ && stop <= maxZ
        }
        guard let a = segment.points.first, let b = segment.points.last else { return false }
        return max(a.z, b.z) >= minZ - 0.001 && min(a.z, b.z) <= maxZ + 0.001
    }

    func moveRange(minZ: Float, maxZ: Float, cancelled: () -> Bool = { false }) -> ClosedRange<Double>? {
        guard let first = segments.first(where: { cancelled() || includes($0, minZ: minZ, maxZ: maxZ) }),
              !cancelled(),
              let last = segments.last(where: { cancelled() || includes($0, minZ: minZ, maxZ: maxZ) }),
              !cancelled(), first.firstMove <= last.lastMove else { return nil }
        return Double(first.firstMove - 1)...Double(last.lastMove)
    }

    var features: [String] { featureNames }
    var moveCount: Int { (segments.last?.lastMove ?? -1) + 1 }

    /// Feature group used by preview toggles (wall / infill / support / travel / other).
    enum FeatureGroup: String, CaseIterable, Identifiable {
        case wall
        case infill
        case support
        case travel
        case other
        var id: String { rawValue }
        var label: String {
            switch self {
            case .wall: return "Wall"
            case .infill: return "Infill"
            case .support: return "Support"
            case .travel: return "Travel"
            case .other: return "Other"
            }
        }
    }

    static func group(for feature: String) -> FeatureGroup {
        let f = feature.lowercased()
        if f.contains("travel") || f.contains("move") || f.contains("wipe") {
            return .travel
        }
        if f.contains("support") {
            return .support
        }
        if f.contains("wall") || f.contains("perimeter") || f.contains("external") {
            return .wall
        }
        if f.contains("infill") || f.contains("sparse") || f.contains("internal")
            || f.contains("solid") || f.contains("top") || f.contains("bottom")
            || f.contains("bridge") || f.contains("skin") {
            return .infill
        }
        if f.contains("skirt") || f.contains("brim") || f.contains("ironing") {
            return .other
        }
        return .other
    }

    private func segment(atMove value: Double) -> Segment? {
        guard !segments.isEmpty, value.isFinite else { return nil }
        var low = 0, high = segments.count
        while low < high {
            let mid = (low + high) / 2
            if Double(segments[mid].lastMove) < value { low = mid + 1 } else { high = mid }
        }
        return segments[min(low, segments.count - 1)]
    }

    /// Look up the executing edge without copying or walking the full move list.
    /// At an integer cursor the edge that just finished still owns the readout.
    func moveDetails(at value: Double) -> (segment: Segment, length: Float)? {
        guard value > -1, let index = Int(exactly: value.rounded(.up)),
              let segment = segment(atMove: value),
              index >= segment.firstMove, index <= segment.lastMove else { return nil }
        let edge = index - segment.firstMove
        guard segment.points.indices.contains(edge + 1) else { return nil }
        let a = segment.points[edge], b = segment.points[edge + 1]
        let delta = SIMD3<Float>(b.x - a.x, b.y - a.y, b.z - a.z)
        return (segment, simd_length(delta))
    }

    func position(atMove value: Double) -> SCNVector3? {
        guard let segment = segment(atMove: value), let last = segment.points.last else { return nil }
        let offset = max(0, min(Double(segment.points.count - 1), value - Double(segment.firstMove) + 1))
        let index = Int(offset)
        guard index + 1 < segment.points.count else { return displayPoint(last) }
        let a = segment.points[index], b = segment.points[index + 1], t = Float(offset - Double(index))
        return displayPoint(SCNVector3(a.x + (b.x-a.x)*t, a.y + (b.y-a.y)*t, a.z + (b.z-a.z)*t))
    }

    /// Advance along commanded feedrates without building a second per-move
    /// timeline. Cursor -1 is the start of the first move; integers are ends.
    /// Dwell/acceleration are not simulated. Bound zero-length marker work.
    func advanceToolhead(from value: Double, seconds: Double) -> Double {
        guard value.isFinite, seconds.isFinite, seconds > 0, !segments.isEmpty else { return value }
        let end = Double(moveCount - 1)
        var cursor = max(-1, min(value, end)), remaining = seconds
        var low = 0, high = segments.count
        while low < high {
            let mid = (low + high) / 2
            if Double(segments[mid].lastMove) <= cursor { low = mid + 1 } else { high = mid }
        }
        var steps = 0
        for segment in segments.dropFirst(low) {
            guard segment.points.count > 1 else { continue }
            cursor = max(cursor, Double(segment.firstMove - 1))
            let offset = max(0, cursor - Double(segment.firstMove) + 1)
            let edge = min(segment.points.count - 1, Int(offset))
            for index in edge..<(segment.points.count - 1) {
                if steps >= 4096 { return cursor }
                steps += 1
                let a = segment.points[index], b = segment.points[index + 1]
                let dx = Double(b.x - a.x), dy = Double(b.y - a.y), dz = Double(b.z - a.z)
                let speed = Double(segment.feedrate) / 60
                let duration = speed.isFinite && speed > 0 ? sqrt(dx*dx + dy*dy + dz*dz) / speed : 0
                let move = Double(segment.firstMove + index)
                let fraction = max(0, min(1, cursor - move + 1))
                let needed = duration * (1 - fraction)
                if needed > remaining {
                    return min(end, move - 1 + fraction + remaining / duration)
                }
                remaining -= needed
                cursor = move
                if remaining <= 0 { return min(end, cursor) }
            }
        }
        return end
    }

    func filtered(minZ: Float = -.greatestFiniteMagnitude, maxZ: Float, enabledGroups: Set<FeatureGroup>? = nil, hiddenFeatures: Set<String> = [],
                  enabledMoves: Set<MoveKind>? = nil, hiddenTools: Set<Int> = [], hiddenFilaments: Set<Int> = [], throughMove: Int = .max, throughPosition: Double? = nil, cancelled: () -> Bool = { false }) -> GCodePathGeometry {
        var out: [Segment] = []
        visitFilteredSegments(minZ: minZ, maxZ: maxZ, enabledGroups: enabledGroups, hiddenFeatures: hiddenFeatures,
            enabledMoves: enabledMoves, hiddenTools: hiddenTools, hiddenFilaments: hiddenFilaments,
            throughMove: throughMove, throughPosition: throughPosition, cancelled: cancelled) {
            out.append($0)
            return true
        }
        return GCodePathGeometry(
            segments: out, zMin: zMin, zMax: zMax,
            feedMin: feedMin, feedMax: feedMax, widthRange: widthRange, layerHeightRange: layerHeightRange, defaultWidth: defaultWidth, metricRanges: metricRanges, featureNames: featureNames, toolIDs: toolIDs, filamentIDs: filamentIDs, filamentPalette: filamentPalette, translucentToolPalette: translucentToolPalette, centerOfGravity: centerOfGravity,
            plateMass: plateMass, printedCenter: plateMass?.partial(through: maxZ).map { SCNVector3($0.x, $0.y, $0.z) },
            boundsMin: boundsMin, boundsMax: boundsMax, beltFrame: beltFrame, showRawBelt: showRawBelt,
            designedBoundsMin: designedBoundsMin, designedBoundsMax: designedBoundsMax, designedHeightRange: designedHeightRange
        )
    }

    func visitFilteredSegments(minZ: Float, maxZ: Float, enabledGroups: Set<FeatureGroup>? = nil,
                               hiddenFeatures: Set<String> = [], enabledMoves: Set<MoveKind>? = nil,
                               hiddenTools: Set<Int> = [], hiddenFilaments: Set<Int> = [],
                               throughMove: Int = .max, throughPosition: Double? = nil,
                               cancelled: () -> Bool = { false },
                               _ visit: (Segment) throws -> Bool) rethrows {
        let limit = throughPosition.map { $0.isFinite ? min($0, Double(throughMove)) : Double(throughMove) } ?? Double(throughMove)
        for source in segments {
            if cancelled() { break }
            if Double(source.firstMove) - 1 >= limit { break }
            if source.kind == .extrude && (hiddenFeatures.contains(source.feature) ||
                hiddenTools.contains(source.metrics.tool) || hiddenFilaments.contains(source.metrics.colorID)) { continue }
            if let enabledMoves, !enabledMoves.contains(source.kind) { continue }
            var seg = source
            if Double(source.lastMove) > limit, !source.points.isEmpty {
                let offset = max(0, min(Double(source.points.count - 1), limit - Double(source.firstMove) + 1))
                let whole = Int(offset), fraction = Float(offset - Double(whole))
                seg.points = Array(source.points.prefix(whole + 1))
                if fraction > 0, whole + 1 < source.points.count {
                    let a = source.points[whole], b = source.points[whole + 1]
                    seg.points.append(SCNVector3(a.x + (b.x-a.x)*fraction,
                        a.y + (b.y-a.y)*fraction, a.z + (b.z-a.z)*fraction))
                }
                seg.lastMove = Int(ceil(limit))
                seg.endPosition = limit
            }
            if let enabled = enabledGroups {
                let g = Self.group(for: seg.feature)
                if !enabled.contains(g) { continue }
            }
            if seg.beltLayer != nil {
                if includes(seg, minZ: minZ, maxZ: maxZ), try !visit(seg) { return }
                continue
            }
            // Whole runs need no copied points. Most planar paths take this branch.
            if seg.points.count > 1, seg.points.allSatisfy({ $0.z >= minZ && $0.z <= maxZ }) {
                if try !visit(seg) { return }
                continue
            }
            // Keep separate runs when a path exits/re-enters the Z range;
            // filtering vertices alone would draw a false connecting extrusion.
            var run: [SCNVector3] = []
            var runStart = 0.0, runEnd = 0.0
            func flush() throws -> Bool {
                if run.count > 1 {
                    var clipped = seg
                    clipped.points = run
                    clipped.firstMove = Int(floor(runStart)) + 1
                    clipped.lastMove = Int(ceil(runEnd))
                    clipped.startPosition = runStart
                    clipped.endPosition = runEnd
                    run.removeAll(keepingCapacity: true)
                    return try visit(clipped)
                }
                run.removeAll(keepingCapacity: true)
                return true
            }
            for (edge, pair) in zip(seg.points, seg.points.dropFirst()).enumerated() {
                if edge.isMultiple(of: 4096), cancelled() { return }
                let (a, b) = pair
                let dz = b.z - a.z
                var lo: Float = 0, hi: Float = 1
                if abs(dz) < 0.000001 {
                    if a.z < minZ - 0.001 || a.z > maxZ + 0.001 {
                        if try !flush() { return }
                        continue
                    }
                } else {
                    let t0 = (minZ - a.z) / dz, t1 = (maxZ - a.z) / dz
                    lo = max(0, min(t0, t1)); hi = min(1, max(t0, t1))
                    if lo > hi {
                        if try !flush() { return }
                        continue
                    }
                }
                let start = SCNVector3(a.x + (b.x - a.x) * lo, a.y + (b.y - a.y) * lo, a.z + dz * lo)
                let end = SCNVector3(a.x + (b.x - a.x) * hi, a.y + (b.y - a.y) * hi, a.z + dz * hi)
                if let last = run.last, abs(last.x - start.x) + abs(last.y - start.y) + abs(last.z - start.z) > 0.001,
                   try !flush() { return }
                let edgeStart = seg.cursor(at: edge), span = seg.cursor(at: edge + 1) - edgeStart
                if run.isEmpty { run.append(start); runStart = edgeStart + span * Double(lo) }
                run.append(end)
                runEnd = edgeStart + span * Double(hi)
                if hi < 1, try !flush() { return }
            }
            if try !flush() { return }
        }
    }

    /// Check actual GPU color conversion: raw byte attributes previously rendered
    /// a white model despite passing all topology and buffer-layout assertions.
    private static func compactColorSample(glossy: Bool, rgba: UInt32? = nil,
                                           translucent: Bool = false) -> SIMD4<Int32>? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let scene = SCNScene()
        scene.background.contents = rgba == nil ? UIColor.black : UIColor.blue
        var path = Segment(points: [SCNVector3(-1, 0, 0), SCNVector3(1, 0, 0)],
            feature: "Outer wall", width: 1, feedrate: 1200)
        if let rgba { path.metrics.rgba = rgba }
        scene.rootNode.addChildNode(GCodePathGeometry(segments: [path]).makeNode(color: .white,
            colorMode: rgba == nil ? .feature : .filament, lightweight: true, glossy: glossy,
            translucentFilaments: translucent))
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 1
        camera.position = SCNVector3(0, 0, 4)
        scene.rootNode.addChildNode(camera)
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        guard let image = renderer.snapshot(atTime: 0, with: CGSize(width: 32, height: 32), antialiasingMode: .none).cgImage else { return nil }
        var pixels = [UInt8](repeating: 0, count: 32 * 32 * 4)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 32, height: 32, bitsPerComponent: 8,
                bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 32))
            let offset = (16 * 32 + 16) * 4
            return SIMD4(Int32(bytes[offset]), Int32(bytes[offset + 1]), Int32(bytes[offset + 2]), Int32(bytes[offset + 3]))
        }
    }

    private static func compactColorSmokeTest() -> Bool {
        guard let color = compactColorSample(glossy: false) else { return false }
        // Allow color-management differences, while rejecting white, black
        // and swapped channels for the desktop orange outer-wall palette.
        return color.x > 150 && color.x > color.y + 10 && color.y > color.z + 10 && color.w > 200
    }

    static func realisticToolpathsSmokeTest() -> Bool {
        let wall = Segment(points: [SCNVector3Zero, SCNVector3(10, 0, 0)], feature: "Outer wall",
            width: 0.4, feedrate: 600, firstMove: 0, lastMove: 0)
        let travel = Segment(points: [SCNVector3(10, 0, 0), SCNVector3(20, 0, 0)], feature: "Travel",
            width: 0, feedrate: 1200, kind: .travel, firstMove: 1, lastMove: 1)
        let paths = GCodePathGeometry(segments: [wall, travel])
        for lightweight in [false, true] {
            let root = paths.makeNode(color: .white, lightweight: lightweight, glossy: true, trackCursor: true)
            guard let renderer = cursorRenderer(for: root), renderer.batches.count == 2,
                  let bead = root.childNodes.first?.geometry,
                  bead.sources(for: .normal).isEmpty == lightweight,
                  bead.firstMaterial?.lightingModel == (lightweight ? .constant : .phong),
                  root.childNodes[1].geometry?.firstMaterial?.lightingModel == .constant else { return false }
            updateCursor(on: root, through: -0.5)
            let partial = root.childNode(withName: "partial-toolpath", recursively: false)?.geometry
            guard let partial, partial.firstMaterial === bead.firstMaterial,
                  partial.sources(for: .normal).isEmpty == lightweight,
                  abs(partial.boundingBox.max.x - 5) < 0.001,
                  renderer.batches.allSatisfy({ $0.element.primitiveRange.length == 0 }) else { return false }
        }
        guard let standard = compactColorSample(glossy: false),
              let glossy = compactColorSample(glossy: true) else { return false }
        return glossy.z > standard.z && glossy.x > glossy.y && glossy.y > glossy.z && glossy.w == standard.w
            && translucentToolpathsSmokeTest()
    }

    private static func translucentToolpathsSmokeTest() -> Bool {
        var wall = Segment(points: [SCNVector3Zero, SCNVector3(10, 0, 0)], feature: "Outer wall",
            width: 0.4, feedrate: 600, firstMove: 0, lastMove: 0)
        let solid = wall
        wall.metrics.rgba = 0xff000000
        let translucent = wall
        wall.metrics.opaqueFilamentLayer = true
        let paths = GCodePathGeometry(segments: [translucent], translucentToolPalette: [0xff000080])
        guard paths.beadAppearance(for: translucent, mode: .feature, translucent: true).opacity == 255,
              paths.beadAppearance(for: translucent, mode: .tool, translucent: true).opacity == 128,
              paths.beadAppearance(for: wall, mode: .summary, translucent: true).opacity == 255,
              paths.beadAppearance(for: solid, mode: .filament, translucent: true).opacity == 255 else { return false }
        for lightweight in [true, false] {
            let root = paths.makeNode(color: .white, colorMode: .filament, lightweight: lightweight,
                                      translucentFilaments: true, trackCursor: true)
            guard let material = root.childNodes.first?.geometry?.firstMaterial,
                  material.blendMode == .alpha, material.readsFromDepthBuffer, !material.writesToDepthBuffer,
                  abs(material.transparency - 26.0 / 255) < 0.0001,
                  let renderer = cursorRenderer(for: root), renderer.batches.count == 1 else { return false }
            updateCursor(on: root, through: -0.5)
            let partial = root.childNode(withName: "partial-toolpath", recursively: false)?.geometry
            guard partial?.firstMaterial === material, renderer.batches[0].element.primitiveRange.length == 0,
                  abs((partial?.boundingBox.max.x ?? -1) - 5) < 0.001 else { return false }
            updateCursor(on: root, through: 0)
            guard renderer.batches[0].element.primitiveRange.length > 0 else { return false }
        }
        guard let opaque = compactColorSample(glossy: false, rgba: 0xff000080),
              let blended = compactColorSample(glossy: false, rgba: 0xff000080, translucent: true) else { return false }
        // The blue background must be visible through the red bead only when enabled.
        return opaque.x > 120 && opaque.z < 20 && blended.x > 20 && blended.z > opaque.z + 30
    }

    static func layeredBeadGPUSmokeTest(snapshotURL: URL? = nil) -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        let scene = SCNScene()
        scene.background.contents = UIColor.black
        let layers = (1...6).map { layer in
            let z = Float(layer) * 0.18
            return Segment(points: [SCNVector3(-2, 0, z), SCNVector3(2, 0, z)],
                feature: "Outer wall", width: 0.45, feedrate: 1200, height: 0.18,
                metrics: Metrics(rgba: 0x00bdb5ff), firstMove: layer - 1, lastMove: layer - 1)
        }
        let node = GCodePathGeometry(segments: layers).makeNode(color: .white, colorMode: .filament, lightweight: true)
        guard let mesh = node.childNodes.first?.geometry,
              mesh.sources(for: .normal).isEmpty,
              mesh.sources(for: .vertex).first?.vectorCount == layers.count * 8 else { return false }
        scene.rootNode.addChildNode(node)
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = 0.8
        camera.position = SCNVector3(0, -5, 0.54)
        camera.look(at: SCNVector3(0, 0, 0.54), up: SCNVector3(0, 0, 1), localFront: SCNVector3(0, 0, -1))
        scene.rootNode.addChildNode(camera)
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene; renderer.pointOfView = camera
        let size = 96
        let snapshot = renderer.snapshot(atTime: 0, with: CGSize(width: size, height: size), antialiasingMode: .none)
        if let snapshotURL {
            guard let png = snapshot.pngData() else { return false }
            do { try png.write(to: snapshotURL, options: .atomic) }
            catch { NSLog("Cannot write layered bead snapshot: %@", error.localizedDescription); return false }
        }
        guard let image = snapshot.cgImage else { return false }
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: size, height: size, bitsPerComponent: 8,
                bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            let greens = (0..<size).compactMap { row -> Int? in
                let offset = (row * size + size / 2) * 4
                let r = Int(bytes[offset]), g = Int(bytes[offset + 1]), b = Int(bytes[offset + 2])
                return g > r + 30 && b > r + 30 ? g : nil
            }
            let variation = (greens.max() ?? 0) - (greens.min() ?? 0)
            let rises = zip(greens, greens.dropFirst()).filter { $1 > $0 + 2 }.count
            let falls = zip(greens, greens.dropFirst()).filter { $0 > $1 + 2 }.count
            NSLog("Layered compact GPU: %ld teal pixels, contrast %ld, rising %ld, falling %ld", greens.count, variation, rises, falls)
            // Adjacent walls keep their input filament hue with a repeated
            // cross-section highlight. A uniformly colored box fails both.
            return greens.count >= 24 && variation >= 22 && rises >= 4 && falls >= 4
        }
    }

    static func progressiveCursorSmokeTest() -> Bool {
        let wall = Segment(points: [SCNVector3Zero, SCNVector3(10,0,0), SCNVector3(10,10,0)],
            feature: "Outer wall", width: 0.4, feedrate: 600, firstMove: 0, lastMove: 1)
        let travel = Segment(points: [SCNVector3(20,10,0), SCNVector3(40,10,0)],
            feature: "Travel", width: 0, feedrate: 1200, kind: .travel, firstMove: 2, lastMove: 2)
        let source = GCodePathGeometry(segments: [wall, travel]).filtered(maxZ: 1)
        let node = source.makeNode(color: .white, trackCursor: true)
        guard let renderer = cursorRenderer(for: node),
              renderer.batches.count == 2,
              renderer.visibleRanges == [-1.0...2.0],
              let partial = node.childNode(withName: "partial-toolpath", recursively: false) else { return false }
        let original = node.childNodes.compactMap(\.geometry).map { ObjectIdentifier($0) }
        updateCursor(on: node, through: -1)
        guard renderer.batches.allSatisfy({ $0.element.primitiveRange.length == 0 }), partial.geometry == nil else { return false }
        updateCursor(on: node, through: 0.5)
        guard renderer.batches[0].element.primitiveRange.length == 10,
              renderer.batches[1].element.primitiveRange.length == 0,
              let bead = partial.geometry, bead.elements.first?.primitiveType == .triangles,
              abs(bead.boundingBox.max.y - 5) < 0.001 else { return false }
        updateCursor(on: node, through: 1.5)
        guard renderer.batches[0].element.primitiveRange.length == renderer.batches[0].element.primitiveCount,
              renderer.batches[1].element.primitiveRange.length == 0,
              partial.geometry?.elements.first?.primitiveType == .line,
              abs((partial.geometry?.boundingBox.max.x ?? -1) - 30) < 0.001 else { return false }
        updateCursor(on: node, through: 0)
        guard renderer.batches[0].element.primitiveRange.length == 10, partial.geometry == nil else { return false }
        updateCursor(on: node, through: nil)
        guard renderer.batches.allSatisfy({ $0.element.primitiveRange.length == $0.element.primitiveCount }),
              node.childNodes.compactMap(\.geometry).map({ ObjectIdentifier($0) }) == original,
              partial.geometry == nil else { return false }
        let rise = Segment(points: [SCNVector3Zero, SCNVector3(10,0,2)],
            feature: "Support", width: 0.4, feedrate: 600, firstMove: 20, lastMove: 20)
        let originalRise = GCodePathGeometry(segments: [rise])
        let selected = originalRise.filtered(minZ: 0.5, maxZ: 1.5)
        guard selected.segments.first?.startPosition == 19.25, selected.segments.first?.endPosition == 19.75 else { return false }
        let clipped = selected.makeNode(color: .white, trackCursor: true, cursorSource: originalRise)
        updateCursor(on: clipped, through: 19.5)
        guard let tip = clipped.childNode(withName: "partial-toolpath", recursively: false)?.geometry,
              abs(tip.boundingBox.max.z - 1) < 0.001 else { return false }
        updateCursor(on: clipped, through: 19.2)
        guard clipped.childNode(withName: "partial-toolpath", recursively: false)?.geometry == nil else { return false }
        let originalTimeline = GCodePathGeometry(segments: [wall, travel])
        let travelOnly = originalTimeline.filtered(maxZ: 1, enabledMoves: [.travel])
            .makeNode(color: .white, trackCursor: true, cursorSource: originalTimeline)
        updateCursor(on: travelOnly, through: 0.5)
        guard travelOnly.childNode(withName: "partial-toolpath", recursively: false)?.geometry == nil else { return false }
        updateCursor(on: travelOnly, through: 1.5)
        return abs((travelOnly.childNode(withName: "partial-toolpath", recursively: false)?.geometry?.boundingBox.max.x ?? -1) - 30) < 0.001
    }

    static func progressiveGPUSmokeTest() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        let scene = SCNScene(); scene.background.contents = UIColor.black
        let path = Segment(points: [SCNVector3(-1,0,0), SCNVector3(1,0,0)],
            feature: "Outer wall", width: 1, feedrate: 1200)
        let source = GCodePathGeometry(segments: [path]).makeNode(color: .white, lightweight: true, trackCursor: true)
        let node = source.clone(); copyCursorRenderer(from: source, to: node)
        scene.rootNode.addChildNode(node)
        let camera = SCNNode(); camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true; camera.camera?.orthographicScale = 1
        camera.position = SCNVector3(0,0,4)
        scene.rootNode.addChildNode(camera)
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene; renderer.pointOfView = camera
        func intensity(_ x: Int, frame: String? = nil) -> Int {
            SCNTransaction.flush()
            guard let image = renderer.snapshot(atTime: 0, with: CGSize(width: 32, height: 32), antialiasingMode: .none).cgImage else { return -1 }
            if let frame { recordGraphicsFixture(image, named: frame) }
            var bytes = [UInt8](repeating: 0, count: 32 * 32 * 4)
            return bytes.withUnsafeMutableBytes { buffer in
                guard let context = CGContext(data: buffer.baseAddress, width: 32, height: 32, bitsPerComponent: 8,
                    bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return -1 }
                context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 32))
                return Int(buffer[(16 * 32 + x) * 4])
            }
        }
        updateCursor(on: node, through: -1)
        let before = intensity(8)
        NSLog("Progressive GPU before: %ld", before)
        guard (0..<30).contains(before) else { return false }
        updateCursor(on: node, through: -0.5)
        let left = intensity(8, frame: "cursor-half"), right = intensity(24)
        NSLog("Progressive GPU half edge: left %ld right %ld", left, right)
        guard left > 150, (0..<30).contains(right) else { return false }
        updateCursor(on: node, through: nil)
        guard intensity(24, frame: "cursor-full") > 150 else { return false }
        node.removeFromParentNode()
        let two = Segment(points: [SCNVector3(-1,0,0), SCNVector3Zero, SCNVector3(1,0,0)],
            feature: "Outer wall", width: 1, feedrate: 1200, firstMove: 0, lastMove: 1)
        let prefix = GCodePathGeometry(segments: [two]).makeNode(color: .white, lightweight: true, trackCursor: true)
        scene.rootNode.addChildNode(prefix)
        updateCursor(on: prefix, through: 0.25)
        let completed = intensity(8), future = intensity(28)
        NSLog("Progressive GPU nonempty prefix: completed %ld future %ld", completed, future)
        return completed > 150 && (0..<30).contains(future)
    }

    private static func beltFrameSmokeTest() -> Bool {
        let metadata = """
        {"machine_to_designed":[-1,0,0,220,0,-0.5,1,-18,0,0.5,0,0],"layer_heights":{"1":0.2,"4":0.8}}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let frame = try? decoder.decode(PreviewBeltFrame.self, from: Data(metadata.utf8)) else { return false }
        let first = Segment(points: [SCNVector3(10, 10, 22), SCNVector3(20, 14, 24)],
            feature: "Outer wall", width: 0.45, feedrate: 1200, firstMove: 0, lastMove: 0, beltLayer: 1)
        let second = Segment(points: [SCNVector3(20, 14, 24), SCNVector3(30, 12, 22)],
            feature: "Outer wall", width: 0.45, feedrate: 1200, firstMove: 1, lastMove: 1, beltLayer: 4)
        var designed = GCodePathGeometry(segments: [first, second], zMin: 1, zMax: 4, beltFrame: frame)
        designed.prepareColorRanges()
        var raw = designed
        raw.showRawBelt = true
        guard frame.layerHeight(at: 1) == 0.2, frame.layerHeight(at: 4) == 0.8,
              frame.layerHeight(at: 2) == nil,
              let designedCursor = designed.position(atMove: -0.5),
              let rawCursor = raw.position(atMove: -0.5),
              designedCursor.x == 205, designedCursor.y == -1, designedCursor.z == 6,
              rawCursor.x == 15, rawCursor.y == 12, rawCursor.z == 23,
              designed.displayBounds?.min.x == 190, raw.displayBounds?.min.x == 10,
              designed.colorRange(for: .height) == 6...6.5, raw.colorRange(for: .height) == 23...23,
              designed.advanceToolhead(from: -1, seconds: 0.2) == raw.advanceToolhead(from: -1, seconds: 0.2),
              designed.moveCount == raw.moveCount else { return false }
        let designedLayer = designed.filtered(minZ: 1, maxZ: 1)
        let rawLayer = raw.filtered(minZ: 1, maxZ: 1)
        guard designedLayer.segments.map(\.lastMove) == [0],
              rawLayer.segments.map(\.lastMove) == [0],
              raw.filtered(minZ: 4, maxZ: 4).segments.map(\.lastMove) == [1] else { return false }
        let designedNode = designedLayer.makeNode(color: .white, trackCursor: true)
        let rawNode = rawLayer.makeNode(color: .white, trackCursor: true)
        guard let designedBatch = designedNode.childNode(withName: "toolpath-batch", recursively: false),
              let rawBatch = rawNode.childNode(withName: "toolpath-batch", recursively: false) else { return false }
        return designedBatch.boundingBox.min.x > 199 && rawBatch.boundingBox.max.x < 21 &&
            endPoint(in: designedNode)?.z == 7 && endPoint(in: rawNode)?.z == 24
    }

    static func previewSmokeTest(includeProgressive: Bool = true, onFailure: ((String) -> Void)? = nil) -> Bool {
        func fail(_ phase: String, line: Int = #line) -> Bool {
            let message = "Preview geometry failed at \(phase), line \(line)"
            onFailure?(message)
            NSLog("%@", message)
            return false
        }
        guard beltFrameSmokeTest() else { return fail("belt coordinates") }
        let motion = Segment(points: [SCNVector3(0,0,0), SCNVector3(10,0,0), SCNVector3(20,0,0)],
                             feature: "Outer wall", width: 0.4, feedrate: 600, firstMove: 0, lastMove: 1)
        guard let halfway = GCodePathGeometry(segments: [motion]).position(atMove: 0.5),
              abs(halfway.x - 15) < 0.001 else { return fail("half move") }

        let motionCorner = Segment(points: [SCNVector3(0,0,0), SCNVector3(10,0,0), SCNVector3(10,10,0)],
                             feature: "Outer wall", width: 0.4, feedrate: 600, firstMove: 0, lastMove: 1)
        let travel = Segment(points: [SCNVector3(20,10,0), SCNVector3(40,10,0)],
                             feature: "Travel", width: 0, feedrate: 1200, firstMove: 2, lastMove: 2)
        let timeline = GCodePathGeometry(segments: [motionCorner, travel])
        let cursor = timeline.advanceToolhead(from: -1, seconds: 1.5)
        guard abs(cursor - 0.5) < 0.0001, let motionPoint = timeline.position(atMove: cursor),
              abs(motionPoint.x - 10) < 0.001, abs(motionPoint.y - 5) < 0.001,
              abs(timeline.advanceToolhead(from: cursor, seconds: 1) - 1.5) < 0.0001,
              timeline.advanceToolhead(from: 2, seconds: 1) == 2,
              timeline.advanceToolhead(from: -1, seconds: 100) == 2,
              timeline.advanceToolhead(from: cursor, seconds: 0) == cursor,
              timeline.position(atMove: .nan) == nil else { return fail("motion timing") }
        var zero = travel
        zero.points = [SCNVector3Zero, SCNVector3Zero]
        zero.firstMove = 0; zero.lastMove = 0; zero.feedrate = 0
        guard GCodePathGeometry(segments: [zero]).advanceToolhead(from: -1, seconds: 1) == 0 else { return fail("zero length") }

        let partial = timeline.filtered(maxZ: 1, throughPosition: cursor)
        guard let tip = partial.segments.last?.points.last,
              abs(tip.x - 10) < 0.001, abs(tip.y - 5) < 0.001,
              timeline.filtered(maxZ: 1, throughPosition: -1).segments.isEmpty,
              timeline.filtered(maxZ: 1, throughMove: 0).segments.last?.points.count == 2 else { return fail("partial path") }
        let gestureOrigin = CGPoint(x: 150, y: 20)
        var scrub = ToolpathScrubGesture(value: 500_000, origin: gestureOrigin, previous: gestureOrigin)
        let fullRange = 0.0...1_000_000.0
        guard abs(scrub.update(to: CGPoint(x: 180, y: 20), width: 300, range: fullRange) - 600_000) < 0.001,
              scrub.update(to: CGPoint(x: 180, y: 140), width: 300, range: fullRange) == 600_000,
              scrub.update(to: CGPoint(x: 188, y: 140), width: 300, range: fullRange) == 600_001,
              scrub.update(to: CGPoint(x: 180, y: 140), width: 300, range: fullRange) == 600_000,
              scrub.update(to: CGPoint(x: 180, y: 20), width: 300, range: fullRange) == 600_000,
              scrub.update(to: CGPoint(x: 900, y: 20), width: 300, range: fullRange) == 1_000_000 else { return fail("drag precision") }
        let accessibleScrubber = ManualToolpathScrubber.PrecisionSlider()
        accessibleScrubber.range = fullRange; accessibleScrubber.cursor = 600_000
        accessibleScrubber.accessibilityIncrement()
        guard accessibleScrubber.cursor == 600_001 else { return fail("increment") }
        accessibleScrubber.accessibilityDecrement()
        guard accessibleScrubber.cursor == 600_000 else { return fail("decrement") }
        accessibleScrubber.range = -1...1; accessibleScrubber.cursor = 0
        accessibleScrubber.accessibilityDecrement()
        guard accessibleScrubber.cursor == -1 else { return fail("lower endpoint") }
        accessibleScrubber.accessibilityIncrement()
        guard accessibleScrubber.cursor == 0 else { return fail("first move") }

        let path = Segment(points: [SCNVector3(0, 0, 0), SCNVector3(1, 0, 2), SCNVector3(2, 0, 0)],
                           feature: "Outer wall", width: 0.45, feedrate: 1200, height: 0.3)
        let clipped = GCodePathGeometry(segments: [path]).filtered(minZ: 1, maxZ: 1.5)
        guard clipped.segments.count == 2,
              clipped.segments.allSatisfy({ $0.points.allSatisfy({ $0.z >= 1 && $0.z <= 1.5 }) }) else { return fail("layer clipping") }
        let bead = Segment(points: [SCNVector3(0, 0, 1), SCNVector3(10, 0, 1)],
                           feature: "Outer wall", width: 0.45, feedrate: 1200, height: 0.3)
        let support = Segment(points: [SCNVector3(0, 0, 0.2), SCNVector3(10, 0, 0.2)], feature: "Support", width: 0.4,
                              feedrate: 1200, height: 0.2, metrics: Metrics(rgba: 0x15a5d9ff))
        var supportSource = GCodePathGeometry(segments: [support])
        supportSource.prepareColorRanges()
        supportSource.plateMass = PreviewMassTimeline([
            .init(layer: 1, grams: 1, x: 5, y: 0, z: 0.1),
            .init(layer: 2, grams: 2, x: 6, y: 1, z: 0.2)
        ], heights: [0: 0.2, 1: 0.4])
        let supportPaths = supportSource.filtered(maxZ: 0.2, enabledMoves: [.extrude])
        guard supportPaths.printedCenter?.x == 5, supportSource.filtered(maxZ: 0.4).printedCenter == nil,
              supportPaths.segments.count == 1, supportPaths.filamentPalette == [0: 0x15a5d9ff],
              supportPaths.color(for: support, mode: .summary).isEqual(supportPaths.color(for: support, mode: .filament)),
              !supportPaths.color(for: support, mode: .summary).isEqual(supportPaths.color(for: support, mode: .feature)),
              !supportPaths.makeNode(color: .white).childNodes.isEmpty,
              !supportPaths.makeNode(color: .white, lightweight: true).childNodes.isEmpty else { return fail("support visibility and colors") }
        let compact = GCodePathGeometry(segments: [bead]).makeNode(color: .white, lightweight: true)
        guard let compactMesh = compact.childNodes.first?.geometry,
              compactMesh.elements.first?.primitiveType == .triangles,
              compactMesh.elements.first?.bytesPerIndex == 2,
              compactMesh.sources(for: .normal).isEmpty,
              compactMesh.sources(for: .color).count == 1,
              compactMesh.sources(for: .vertex).first?.vectorCount == 8,
              compactColorSmokeTest(),
              !includeProgressive || (progressiveCursorSmokeTest() && progressiveGPUSmokeTest()) else { return fail("compact mesh") }
        let node = GCodePathGeometry(segments: [bead]).makeNode(color: .white)
        guard let geometry = node.childNodes.first else { return fail("bead node") }
        let bounds = geometry.boundingBox
        guard bounds.max.z - bounds.min.z >= 0.29 && bounds.max.y - bounds.min.y >= 0.44 else { return fail("bead bounds") }
        guard let mesh = geometry.geometry, let source = mesh.sources(for: .vertex).first,
              let element = mesh.elements.first else { return fail("bead mesh") }
        let topIndices = element.data.withUnsafeBytes { bytes in
            // The two start-cap triangles precede the first top surface.
            (6..<9).map { Int(bytes.loadUnaligned(fromByteOffset: $0 * element.bytesPerIndex, as: UInt16.self)) }
        }
        func point(_ index: Int) -> SIMD3<Float> {
            source.data.withUnsafeBytes { bytes in
                let offset = source.dataOffset + index * source.dataStride
                return SIMD3<Float>(bytes.loadUnaligned(fromByteOffset: offset, as: Float.self),
                    bytes.loadUnaligned(fromByteOffset: offset + 4, as: Float.self),
                    bytes.loadUnaligned(fromByteOffset: offset + 8, as: Float.self))
            }
        }
        let topNormal = simd_cross(point(topIndices[1]) - point(topIndices[0]), point(topIndices[2]) - point(topIndices[0]))
        guard topNormal.z > 0 else { return fail("bead winding") }
        // A corner between sampled vertices must survive a long toolpath.
        let corner = Segment(points: (0..<8002).map {
            SCNVector3(Float($0) * 0.01, $0 == 1 ? 100 : 0, 1)
        }, feature: "Outer wall", width: 0.45, feedrate: 1200)
        let longPath = GCodePathGeometry(segments: [corner]).makeNode(color: .white)
        guard (longPath.childNodes.first?.boundingBox.max.y ?? 0) >= 99 else { return fail("corner retention") }
        var thick = bead
        thick.width = 0.8; thick.height = 0.4
        let colors = GCodePathGeometry(segments: [bead, thick], zMin: 0, zMax: 2, widthRange: 0.45...0.8, layerHeightRange: 0.3...0.4)
        guard !colors.color(for: bead, mode: .layerHeight).isEqual(colors.color(for: thick, mode: .layerHeight)),
              !colors.color(for: bead, mode: .lineWidth).isEqual(colors.color(for: thick, mode: .lineWidth)),
              colors.filtered(minZ: 1, maxZ: 1).widthRange == colors.widthRange,
              colors.filtered(minZ: 1, maxZ: 1).colorRange(for: .height) == colors.colorRange(for: .height) else { return fail("color ranges") }
        // Reproduces the resource explosion without requiring a private project:
        // the old renderer creates 20,000 nodes/materials for this fixture.
        let many = GCodePathGeometry(segments: Array(repeating: bead, count: 20_000)).makeNode(color: .white)
        let materials = Set(many.childNodes.flatMap { $0.geometry?.materials ?? [] }.map { ObjectIdentifier($0) })
        guard many.childNodes.count < 20, materials.count == 1 else { return fail("batched materials") }
        let vertices = many.childNodes.reduce(0) { $0 + ($1.geometry?.sources(for: .vertex).first?.vectorCount ?? 0) }
        guard vertices == 20_000 * 8 else { return fail("batched vertices") }
        var detailed = bead
        detailed.metrics = Metrics(massPerMM: 1, actualSpeed: 12, flow: 5, actualFlow: 3, fan: 50, temperature: 215,
                                   pressureAdvance: 0.04, acceleration: 1000, jerk: 8, layerTime: 30, tool: 1, colorID: 2)
        detailed.firstMove = 0; detailed.lastMove = 1
        detailed.points.append(SCNVector3(10, 10, 1))
        var elevated = detailed
        elevated.firstMove = 2
        elevated.lastMove = 3
        elevated.points = elevated.points.map { SCNVector3($0.x, $0.y, 3) }
        elevated.feature = "Support interface"
        let twoLevels = GCodePathGeometry(segments: [detailed, elevated])
        guard twoLevels.moveDetails(at: -1) == nil, twoLevels.moveDetails(at: .nan) == nil,
              twoLevels.moveDetails(at: 3.1) == nil,
              twoLevels.moveDetails(at: 1)?.segment.feature == detailed.feature,
              let active = twoLevels.moveDetails(at: 1.125),
              active.segment.feature == "Support interface", active.segment.metrics.temperature == 215,
              abs(active.length - 10) < 0.0001,
              twoLevels.moveDetails(at: 0.5)?.segment.metrics.actualSpeed == 12 else { return fail("move detail boundary") }
        guard twoLevels.moveRange(minZ: 3, maxZ: 3) == 1...3,
              twoLevels.moveRange(minZ: 4, maxZ: 4) == nil,
              twoLevels.moveRange(minZ: 0, maxZ: 4, cancelled: { true }) == nil else { return fail("layer range") }
        var data = GCodePathGeometry(segments: [detailed])
        data.prepareColorRanges()
        guard data.colorRange(for: .actualSpeed) == 12...12,
              data.colorRange(for: .layerTime) == 30...30,
              abs((data.centerOfGravity?.x ?? -1) - 7.5) < 0.001,
              abs((data.centerOfGravity?.y ?? -1) - 2.5) < 0.001,
              data.makeNode(color: .white, showToolMarker: true, showCenterOfGravity: true).childNodes.count == 3,
              data.filtered(maxZ: 1, hiddenFeatures: ["Outer wall"]).segments.isEmpty,
              data.filtered(maxZ: 1, hiddenTools: [1]).segments.isEmpty,
              data.filtered(maxZ: 1, hiddenFilaments: [2]).segments.isEmpty,
              data.filtered(maxZ: 1, throughMove: 0).segments.first?.points.count == 2,
              data.makeNode(color: .white, cancelled: { true }).childNodes.isEmpty else { return fail("metrics and filters") }
        var marker = bead
        marker.kind = .seam; marker.points = [SCNVector3(1, 1, 1), SCNVector3(1, 1, 1)]
        let markers = GCodePathGeometry(segments: [marker])
        guard markers.filtered(maxZ: 1, enabledMoves: [.extrude]).segments.isEmpty &&
            markers.filtered(maxZ: 1, enabledMoves: [.seam]).makeNode(color: .white).childNodes.count == 1 else { return fail("seam markers") }
        return true
    }

    // Desktop libvgcode default palette, keyed by the processor's role labels.
    private static let featurePalette: [String: UInt32] = [
            "undefined": 0xe6b3b3, "inner wall": 0xffe64d, "outer wall": 0xff7d38,
            "overhang wall": 0x1f1fff, "sparse infill": 0xb03029,
            "internal solid infill": 0x9654cc, "top surface": 0xf04040,
            "ironing": 0xff8c69, "bridge": 0x4d80ba, "internal bridge": 0x4d80ba,
            "gap infill": 0xffffff, "skirt": 0x00876e, "support": 0x00ff00,
            "support interface": 0x008000, "prime tower": 0xb3e3ab, "custom": 0x5ed194,
            "bottom surface": 0x665cc7, "brim": 0x003b6e, "support transition": 0x004000,
            "multiple": 0x808080, "travels": 0x38489b, "travel": 0x38489b, "wipes": 0xffff00,
            "retractions": 0xcd22d6, "unretractions": 0x49adcf, "seams": 0xe6e6e6,
            "tool changes": 0xc1be63, "color changes": 0xda948b,
            "pause prints": 0x52f083, "custom g-code": 0xe2d243
    ]
    static func color(for feature: String) -> UIColor {
        let rgb = featurePalette[feature.lowercased()] ?? 0x009688
        return UIColor(red: CGFloat((rgb >> 16) & 255) / 255,
                       green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    /// Heatmap blue→cyan→green→yellow→red for t in 0…1.
    static func gradientColor(t: Float, alpha: CGFloat = 1) -> UIColor {
        let x = max(0, min(1, CGFloat(t)))
        let r: CGFloat, g: CGFloat, b: CGFloat
        if x < 0.25 {
            let u = x / 0.25
            r = 0.15; g = 0.35 + 0.45 * u; b = 0.95
        } else if x < 0.5 {
            let u = (x - 0.25) / 0.25
            r = 0.15 + 0.1 * u; g = 0.80; b = 0.95 - 0.55 * u
        } else if x < 0.75 {
            let u = (x - 0.5) / 0.25
            r = 0.25 + 0.70 * u; g = 0.80; b = 0.40 - 0.25 * u
        } else {
            let u = (x - 0.75) / 0.25
            r = 0.95; g = 0.80 - 0.55 * u; b = 0.15
        }
        return UIColor(red: r, green: g, blue: b, alpha: alpha)
    }

    func value(for seg: Segment, mode: ColorMode) -> Float {
        switch mode {
        case .height:
            guard let a = seg.points.first, let b = seg.points.last else { return zMin }
            return (displayPoint(a).z + displayPoint(b).z) * 0.5
        case .layerHeight: return seg.height
        case .lineWidth: return seg.width
        case .speed: return seg.feedrate / 60
        case .actualSpeed: return seg.metrics.actualSpeed
        case .flow: return seg.metrics.flow
        case .actualFlow: return seg.metrics.actualFlow
        case .fan: return seg.metrics.fan
        case .temperature: return seg.metrics.temperature
        case .pressureAdvance: return seg.metrics.pressureAdvance
        case .acceleration: return seg.metrics.acceleration
        case .jerk: return seg.metrics.jerk
        case .layerTime, .layerTimeLog: return seg.metrics.layerTime
        default: return 0
        }
    }

    mutating func prepareColorRanges() {
        var features = Set<String>(), tools = Set<Int>()
        filamentPalette.removeAll(keepingCapacity: true)
        var weighted = SIMD3<Double>.zero, mass = 0.0
        var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var high = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var designedLow = low, designedHigh = high
        var designedZMin = Float.greatestFiniteMagnitude, designedZMax = -Float.greatestFiniteMagnitude
        // Same model-only exclusions as libvgcode's center-of-gravity marker.
        let excluded: Set<String> = ["Skirt", "Brim", "Support", "Support interface", "Support transition", "Prime tower", "Custom"]
        for seg in segments where seg.kind == .extrude {
            features.insert(seg.feature)
            tools.insert(seg.metrics.tool)
            filamentPalette[seg.metrics.colorID] = seg.metrics.rgba
            for p in seg.points {
                let value = SIMD3<Float>(p.x, p.y, p.z)
                low = simd_min(low, value); high = simd_max(high, value)
                if let beltFrame {
                    let displayed = beltFrame.designedPosition(value)
                    designedLow = simd_min(designedLow, displayed)
                    designedHigh = simd_max(designedHigh, displayed)
                }
            }
            if let beltFrame, let a = seg.points.first, let b = seg.points.last {
                let lo = beltFrame.designedPosition(SIMD3(a.x, a.y, a.z)).z
                let hi = beltFrame.designedPosition(SIMD3(b.x, b.y, b.z)).z
                let z = (lo + hi) * 0.5
                designedZMin = min(designedZMin, z); designedZMax = max(designedZMax, z)
            }
            if excluded.contains(seg.feature) { continue }
            for (a, b) in zip(seg.points, seg.points.dropFirst()) {
                let delta = SIMD3<Double>(Double(b.x-a.x), Double(b.y-a.y), Double(b.z-a.z))
                let weight = simd_length(delta) * Double(seg.metrics.massPerMM)
                weighted += SIMD3<Double>(Double(a.x+b.x), Double(a.y+b.y), Double(a.z+b.z)) * (0.5 * weight)
                mass += weight
            }
        }
        featureNames = features.sorted(); toolIDs = tools.sorted(); filamentIDs = filamentPalette.keys.sorted()
        boundsMin = low.x <= high.x ? low : nil
        boundsMax = low.x <= high.x ? high : nil
        designedBoundsMin = designedLow.x <= designedHigh.x ? designedLow : nil
        designedBoundsMax = designedLow.x <= designedHigh.x ? designedHigh : nil
        designedHeightRange = designedZMin <= designedZMax ? designedZMin...designedZMax : nil
        if mass > 0 {
            let p = weighted / mass
            centerOfGravity = SCNVector3(Float(p.x), Float(p.y), Float(p.z))
        }

        for mode in ColorMode.allCases where mode.isNumeric {
            var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
            for seg in segments where seg.kind == .extrude {
                let v: Float
                if mode == .height, let a = seg.points.first, let b = seg.points.last {
                    v = (a.z + b.z) * 0.5
                } else {
                    v = value(for: seg, mode: mode)
                }
                if v.isFinite { lo = min(lo, v); hi = max(hi, v) }
            }
            metricRanges[mode] = lo <= hi ? lo...hi : 0...0
        }
    }

    func colorRange(for mode: ColorMode) -> ClosedRange<Float> {
        if mode == .height, !showRawBelt, let designedHeightRange { return designedHeightRange }
        if let range = metricRanges[mode] { return range }
        switch mode {
        case .height: return min(zMin, zMax)...max(zMin, zMax)
        case .layerHeight: return layerHeightRange
        case .lineWidth: return widthRange
        case .speed: return (min(feedMin, feedMax) / 60)...(max(feedMin, feedMax) / 60)
        default: return 0...1
        }
    }

    static func filamentSwatch(_ rgba: UInt32) -> UIColor {
        UIColor(red: CGFloat((rgba >> 24) & 255) / 255,
                green: CGFloat((rgba >> 16) & 255) / 255,
                blue: CGFloat((rgba >> 8) & 255) / 255, alpha: 1)
    }

    static func toolSwatch(_ index: Int) -> UIColor {
        gradientColor(t: Float(index % 8) / 7)
    }

    func color(for seg: Segment, mode: ColorMode) -> UIColor {
        if seg.kind != .extrude { return Self.color(for: seg.feature) }
        switch mode {
        case .feature: return Self.color(for: seg.feature)
        case .summary, .filament:
            return Self.filamentSwatch(seg.metrics.rgba)
        case .tool:
            return Self.toolSwatch(seg.metrics.tool)
        default: break
        }
        let range = colorRange(for: mode)
        let v = value(for: seg, mode: mode)
        if mode == .layerTimeLog {
            let lo = log1pf(max(0, range.lowerBound)), hi = log1pf(max(0, range.upperBound))
            return Self.gradientColor(t: (log1pf(max(0, v)) - lo) / max(0.001, hi - lo))
        }
        return Self.gradientColor(t: (v - range.lowerBound) / max(0.001, range.upperBound - range.lowerBound))
    }

    func hasTranslucentFilaments(in mode: ColorMode) -> Bool {
        switch mode {
        case .summary, .filament: return filamentPalette.values.contains { $0 & 255 < 255 }
        case .tool: return !translucentToolPalette.isEmpty
        default: return false
        }
    }

    func toolSwatch(_ tool: Int, translucent: Bool) -> UIColor {
        guard translucent, translucentToolPalette.indices.contains(tool),
              translucentToolPalette[tool] & 255 < 255 else { return Self.toolSwatch(tool) }
        return Self.translucentSwatch(translucentToolPalette[tool])
    }

    private static func translucentSwatch(_ rgba: UInt32) -> UIColor {
        // Desktop 3DScene lifts dark translucent colors to keep shadows legible.
        if (rgba >> 24) < 51 && ((rgba >> 16) & 255) < 51 && ((rgba >> 8) & 255) < 51 {
            let alpha = max(0.1, CGFloat(UInt8(truncatingIfNeeded: rgba)) / 255)
            return UIColor(white: 0.2 + 0.3 * (1 - alpha), alpha: 1)
        }
        return filamentSwatch(rgba)
    }

    private func beadAppearance(for segment: Segment, mode: ColorMode, translucent: Bool) -> (color: UIColor, opacity: UInt8) {
        let rgba: UInt32
        if !translucent {
            return (color(for: segment, mode: mode), 255)
        }
        switch mode {
        case .summary, .filament:
            rgba = segment.metrics.opaqueFilamentLayer ? 0x808080ff : segment.metrics.rgba
        case .tool:
            let tool = segment.metrics.tool
            rgba = translucentToolPalette.indices.contains(tool) ? translucentToolPalette[tool] : 255
        default:
            return (color(for: segment, mode: mode), 255)
        }
        let alpha = UInt8(truncatingIfNeeded: rgba)
        if alpha == 255 {
            let color = segment.metrics.opaqueFilamentLayer && (mode == .summary || mode == .filament) ?
                Self.filamentSwatch(rgba) : self.color(for: segment, mode: mode)
            return (color, 255)
        }
        // Desktop keeps clear colors visible at 10% opacity, rounded to a byte.
        return (Self.translucentSwatch(rgba), max(26, alpha))
    }

    /// Reuse two materials for opaque jobs and one additional material per
    /// distinct translucent opacity. SceneKit resource cleanup is quadratic
    /// when a job allocates a separate material for every individual path.
    func makeNode(color: UIColor, colorMode: ColorMode = .feature, showToolMarker: Bool = false, showCenterOfGravity: Bool = false, lightweight: Bool = false, glossy: Bool = false, translucentFilaments: Bool = false, trackCursor: Bool = false, cursorSource: GCodePathGeometry? = nil, cancelled: () -> Bool = { false }) -> SCNNode {
        let root = SCNNode()
        root.name = "gcode"
        let solid = SCNMaterial()
        solid.diffuse.contents = UIColor.white
        solid.lightingModel = lightweight ? .constant : (glossy ? .phong : .lambert)
        if glossy && !lightweight {
            solid.specular.contents = UIColor(white: 0.45, alpha: 1)
            solid.shininess = 32
        }
        solid.isDoubleSided = true
        let lines = SCNMaterial()
        lines.diffuse.contents = UIColor.white
        lines.lightingModel = .constant
        let materials = BeadMaterials(solid: solid)
        var beads = Batch(material: solid, primitive: .triangles, includeNormals: !lightweight, bakedGloss: lightweight && glossy)
        var travels = Batch(material: lines, primitive: .line, includeNormals: false)
        var blending: [UInt8: Batch] = [:]
        var blendingVertices = 0
        let cursorRenderer = trackCursor ? CursorRenderer(geometry: cursorSource ?? self, visible: segments,
            mode: colorMode, materials: materials, lines: lines, lightweight: lightweight, glossy: glossy,
            translucent: translucentFilaments) : nil
        func flushBlending() {
            for opacity in blending.keys.sorted() {
                blending[opacity]?.flush(into: root, cursorRenderer: cursorRenderer)
            }
            blending.removeAll(keepingCapacity: true)
            blendingVertices = 0
        }
        for seg in segments {
            if cancelled() { return SCNNode() }
            guard seg.points.count > 1 else { continue }
            if seg.kind != .extrude || seg.width <= 0.01 {
                let rgba = self.color(for: seg, mode: colorMode)
                if seg.kind.isMarker, let point = seg.points.last {
                    let p = displayPoint(point)
                    // Batched cross markers, never one sphere/material per event.
                    let r: Float = seg.kind == .seam ? 0.35 : 0.65
                    let ends = [SCNVector3(p.x-r,p.y,p.z), SCNVector3(p.x+r,p.y,p.z),
                                SCNVector3(p.x,p.y-r,p.z), SCNVector3(p.x,p.y+r,p.z),
                                SCNVector3(p.x,p.y,p.z-r), SCNVector3(p.x,p.y,p.z+r)]
                    travels.appendLines(ends, color: rgba)
                    if trackCursor { travels.recordCut(at: seg.cursor(at: seg.points.count - 1)) }
                } else {
                    for (edge, pair) in zip(seg.points, seg.points.dropFirst()).enumerated() {
                        let (a, b) = pair
                        travels.appendLines([displayPoint(a), displayPoint(b)], color: rgba.withAlphaComponent(seg.kind == .extrude ? 1 : 0.65))
                        if trackCursor { travels.recordCut(at: seg.cursor(at: edge + 1)) }
                        if travels.vertexCount >= 32768 { travels.flush(into: root, cursorRenderer: cursorRenderer) }
                    }
                }
                if travels.vertexCount >= 32768 { travels.flush(into: root, cursorRenderer: cursorRenderer) }
            } else {
                // Split only at a shared endpoint; every original corner survives.
                let appearance = beadAppearance(for: seg, mode: colorMode, translucent: translucentFilaments)
                var offset = 0
                while offset < seg.points.count - 1 {
                    if cancelled() { return SCNNode() }
                    let end = min(offset + 4095, seg.points.count - 1)
                    let points = seg.points[offset...end].map(displayPoint)
                    let cursors = trackCursor ? (offset...end).map { seg.cursor(at: $0) } : nil
                    if appearance.opacity == 255 {
                        beads.appendBead(points, width: seg.width, height: seg.height, color: appearance.color, cursors: cursors)
                        if beads.vertexCount >= 32768 { beads.flush(into: root, cursorRenderer: cursorRenderer) }
                    } else {
                        // Bound pending vertex storage across all alpha buckets.
                        let count = points.count * 4
                        if blendingVertices + count > 32768 { flushBlending() }
                        blending[appearance.opacity, default: Batch(material: materials.material(at: appearance.opacity),
                            primitive: .triangles, includeNormals: !lightweight, bakedGloss: lightweight && glossy)]
                            .appendBead(points, width: seg.width, height: seg.height, color: appearance.color, cursors: cursors)
                        blendingVertices += count
                    }
                    offset = end
                }
            }
        }
        if showToolMarker, let p = segments.last?.points.last {
            let marker = SCNNode()
            marker.name = "scrub-toolhead"
            marker.position = displayPoint(p)
            var cross = Batch(material: lines, primitive: .line, includeNormals: false)
            cross.appendMarker(SCNVector3Zero, radius: 3, color: .systemYellow)
            cross.flush(into: marker)
            root.addChildNode(marker)
        }
        beads.flush(into: root, cursorRenderer: cursorRenderer)
        flushBlending()
        travels.flush(into: root, cursorRenderer: cursorRenderer)
        if showCenterOfGravity, let p = centerOfGravity {
            travels.appendMarker(displayPoint(p), radius: 4, color: .systemPink)
            if let current = printedCenter {
                travels.appendMarker(displayPoint(current), radius: 3, color: .systemCyan)
            }
            travels.flush(into: root) // Job annotation, independent of move cursor.
        }
        if let cursorRenderer {
            objc_setAssociatedObject(root, &Self.cursorRendererKey, cursorRenderer, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            let partial = SCNNode(); partial.name = "partial-toolpath"
            root.addChildNode(partial)
        }
        return root
    }

    static func updateCursor(on root: SCNNode, through position: Double?) {
        cursorRenderer(for: root)?.update(root, through: position)
    }

    static func endPoint(in root: SCNNode) -> SCNVector3? {
        cursorRenderer(for: root)?.endPoint
    }

    private static var cursorRendererKey: UInt8 = 0

    private static func cursorRenderer(for root: SCNNode) -> CursorRenderer? {
        objc_getAssociatedObject(root, &cursorRendererKey) as? CursorRenderer
    }

    static func copyCursorRenderer(from source: SCNNode, to destination: SCNNode) {
        objc_setAssociatedObject(destination, &cursorRendererKey, cursorRenderer(for: source), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    private final class BeadMaterials {
        private let solid: SCNMaterial
        private var blending: [UInt8: SCNMaterial] = [:]

        init(solid: SCNMaterial) { self.solid = solid }

        func material(at opacity: UInt8) -> SCNMaterial {
            if opacity == 255 { return solid }
            if let existing = blending[opacity] { return existing }
            let material = solid.copy() as! SCNMaterial
            material.blendMode = .alpha
            material.transparencyMode = .aOne
            material.transparency = CGFloat(opacity) / 255
            material.writesToDepthBuffer = false
            material.readsFromDepthBuffer = true
            blending[opacity] = material
            return material
        }
    }

    /// Cached batches keep their GPU buffers. Each frame changes only primitive
    /// ranges and a single partial edge, sharing the job's existing materials.
    private final class CursorRenderer: NSObject {
        struct Cut { let position: Double; var primitives: Int }
        struct DrawBatch { let element: SCNGeometryElement; let cuts: [Cut] }
        var batches: [DrawBatch] = []
        let geometry: GCodePathGeometry
        let visibleRanges: [ClosedRange<Double>]
        let endPoint: SCNVector3?
        let mode: ColorMode
        let materials: BeadMaterials
        let lines: SCNMaterial
        let lightweight: Bool
        let glossy: Bool
        let translucent: Bool
        private var lastRoot: ObjectIdentifier?
        private var lastPosition: Double?

        init(geometry: GCodePathGeometry, visible: [Segment], mode: ColorMode, materials: BeadMaterials, lines: SCNMaterial, lightweight: Bool, glossy: Bool, translucent: Bool) {
            self.geometry = geometry; self.mode = mode
            self.materials = materials; self.lines = lines; self.lightweight = lightweight
            self.glossy = glossy; self.translucent = translucent
            endPoint = visible.last?.points.last.map { geometry.displayPoint($0) }
            // Retain the original job's COW arrays, not a second filtered path
            // tree. Adjacent visible runs need only one cursor interval.
            var ranges: [ClosedRange<Double>] = []
            for segment in visible where segment.points.count > 1 {
                let start = segment.cursor(at: 0), end = segment.cursor(at: segment.points.count - 1)
                if let previous = ranges.last, start <= previous.upperBound {
                    ranges[ranges.count - 1] = previous.lowerBound...max(previous.upperBound, end)
                } else { ranges.append(start...end) }
            }
            visibleRanges = ranges
        }

        func update(_ root: SCNNode, through position: Double?) {
            if let position, !position.isFinite { return }
            guard lastRoot != ObjectIdentifier(root) || lastPosition != position else { return }
            lastRoot = ObjectIdentifier(root); lastPosition = position
            SCNTransaction.begin(); SCNTransaction.animationDuration = 0
            defer { SCNTransaction.commit() }
            let nodes = root.childNodes.filter { $0.name == "toolpath-batch" }
            for (batch, node) in zip(batches, nodes) {
                var low = 0, high = batch.cuts.count
                if let position {
                    while low < high {
                        let middle = (low + high) / 2
                        if batch.cuts[middle].position <= position { low = middle + 1 } else { high = middle }
                    }
                } else { low = high }
                let count = low > 0 ? batch.cuts[low - 1].primitives : 0
                node.isHidden = count == 0
                if batch.element.primitiveRange.length != count {
                    batch.element.primitiveRange = NSRange(location: 0, length: count)
                }
            }
            guard let partial = root.childNode(withName: "partial-toolpath", recursively: false) else { return }
            partial.geometry = nil
            guard let position else { return }
            var rangeIndex = 0, rangeEnd = visibleRanges.count
            while rangeIndex < rangeEnd {
                let middle = (rangeIndex + rangeEnd) / 2
                if visibleRanges[middle].upperBound < position { rangeIndex = middle + 1 } else { rangeEnd = middle }
            }
            guard rangeIndex < visibleRanges.count, visibleRanges[rangeIndex].contains(position) else { return }
            let visible = visibleRanges[rangeIndex]
            let segments = geometry.segments
            var low = 0, high = segments.count
            while low < high {
                let middle = (low + high) / 2
                if segments[middle].cursor(at: segments[middle].points.count - 1) <= position { low = middle + 1 }
                else { high = middle }
            }
            guard low < segments.count else { return }
            let segment = segments[low]
            guard segment.points.count > 1, !segment.kind.isMarker else { return }
            let edge = segment.edge(at: position)
            let edgeStart = segment.cursor(at: edge), edgeEnd = segment.cursor(at: edge + 1)
            let start = max(edgeStart, visible.lowerBound), end = min(edgeEnd, visible.upperBound)
            guard position > start, position < end else { return }
            let from = geometry.displayPoint(segment.points[edge])
            let to = geometry.displayPoint(segment.points[edge + 1])
            func point(_ cursor: Double) -> SCNVector3 {
                let fraction = Float((cursor - edgeStart) / (edgeEnd - edgeStart))
                return SCNVector3(from.x + (to.x - from.x) * fraction, from.y + (to.y - from.y) * fraction, from.z + (to.z - from.z) * fraction)
            }
            let a = point(start), tip = point(position)
            let bead = segment.kind == .extrude && segment.width > 0.01
            let appearance = geometry.beadAppearance(for: segment, mode: mode, translucent: bead && translucent)
            var batch = Batch(material: bead ? materials.material(at: appearance.opacity) : lines,
                              primitive: bead ? .triangles : .line, includeNormals: bead && !lightweight,
                              bakedGloss: bead && lightweight && glossy)
            if bead { batch.appendBead([a, tip], width: segment.width, height: segment.height, color: appearance.color) }
            else { batch.appendLines([a, tip], color: appearance.color.withAlphaComponent(segment.kind == .extrude ? 1 : 0.65)) }
            let holder = SCNNode()
            batch.flush(into: holder)
            partial.geometry = holder.childNodes.first?.geometry
        }
    }

    private struct Batch {
        let material: SCNMaterial
        let primitive: SCNGeometryPrimitiveType
        let includeNormals: Bool
        var bakedGloss = false
        var positions: [Float] = []
        var normals: [Float] = []
        var colors: [UInt8] = []
        var indices: [UInt16] = []
        var cuts: [CursorRenderer.Cut] = []
        var vertexCount: Int { positions.count / 3 }

        private static let keyLight = simd_normalize(SIMD3<Float>(0.40, -0.48, 0.78))
        private static let glossHalfVector = simd_normalize(keyLight + SIMD3<Float>(0.15, -0.60, 0.78))
        private static let fillLight = simd_normalize(SIMD3<Float>(-0.65, -0.30, 0.70))

        private static func components(_ color: UIColor) -> SIMD4<Float> {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            return SIMD4(Float(r), Float(g), Float(b), Float(a))
        }

        mutating func vertex(_ p: SIMD3<Float>, normal: SIMD3<Float>, color: SIMD4<Float>, shade: Float = 1) {
            positions.append(contentsOf: [p.x, p.y, p.z])
            if includeNormals { normals.append(contentsOf: [normal.x, normal.y, normal.z]) }
            func byte(_ value: Float) -> UInt8 { UInt8((min(max(value, 0), 1) * 255).rounded()) }
            // Compact mode keeps the highlight in the existing color buffer.
            var highlight: Float = 0
            if bakedGloss {
                let facing = max(0, simd_dot(normal, Self.glossHalfVector))
                let squared = facing * facing
                let fourth = squared * squared
                highlight = 0.36 * fourth * fourth
            }
            colors.append(byte(color.x * shade + highlight)); colors.append(byte(color.y * shade + highlight))
            colors.append(byte(color.z * shade + highlight)); colors.append(byte(color.w))
        }

        mutating func appendMarker(_ p: SCNVector3, radius r: Float, color: UIColor) {
            appendLines([SCNVector3(p.x-r,p.y,p.z), SCNVector3(p.x+r,p.y,p.z),
                         SCNVector3(p.x,p.y-r,p.z), SCNVector3(p.x,p.y+r,p.z),
                         SCNVector3(p.x,p.y,p.z-r), SCNVector3(p.x,p.y,p.z+r)], color: color)
        }

        mutating func appendLines(_ points: [SCNVector3], color: UIColor) {
            let rgba = Self.components(color)
            for p in points {
                indices.append(UInt16(vertexCount))
                vertex(SIMD3(p.x, p.y, p.z), normal: SIMD3(0, 0, 1), color: rgba)
            }
        }

        mutating func recordCut(at position: Double) {
            let count = indices.count / (primitive == .line ? 2 : 3)
            if cuts.last?.position == position { cuts[cuts.count - 1].primitives = count }
            else { cuts.append(.init(position: position, primitives: count)) }
        }

        mutating func appendBead(_ points: [SCNVector3], width: Float, height: Float, color: UIColor, cursors: [Double]? = nil) {
            let base = UInt16(vertexCount)
            let halfWidth = max(0.01, width) * 0.5
            let halfHeight = max(0.01, height) * 0.5
            let vertical = SIMD3<Float>(0, 0, 1)
            let rgba = Self.components(color)
            let compact = !includeNormals
            func shade(_ normal: SIMD3<Float>) -> Float {
                guard compact else { return 1 }
                // The compact path has no normal buffer. Store a diffuse term
                // in its existing vertex color so touching layers stay legible.
                return 0.38 + 0.46 * max(0, simd_dot(normal, Self.keyLight))
                    + 0.16 * max(0, simd_dot(normal, Self.fillLight))
            }
            func position(_ index: Int) -> SIMD3<Float> {
                let p = points[index]
                return SIMD3(p.x, p.y, p.z)
            }
            for j in points.indices {
                let p = position(j), prev = position(max(0, j - 1)), next = position(min(points.count - 1, j + 1))
                var direction = next - prev
                if simd_length_squared(direction) < 1e-8 {
                    direction = simd_length_squared(next - p) >= 1e-8 ? next - p : p - prev
                }
                if simd_length_squared(direction) < 1e-8 { direction = SIMD3(1, 0, 0) }
                let unit = simd_normalize(direction)
                let steep = abs(unit.z) > 0.9
                let side = simd_normalize(simd_cross(steep ? SIMD3(1, 0, 0) : vertical, unit))
                let up = steep ? simd_cross(unit, side) : vertical
                let center = p - vertical * halfHeight
                // Match libvgcode's width and height axes: the four bead
                // vertices meet at the top, sides and bottom of the extrusion.
                vertex(center + up * halfHeight, normal: up, color: rgba, shade: shade(up))
                vertex(center + side * halfWidth, normal: side, color: rgba, shade: shade(side))
                vertex(center - up * halfHeight, normal: -up, color: rgba, shade: shade(-up))
                vertex(center - side * halfWidth, normal: -side, color: rgba, shade: shade(-side))
            }
            // Keep primitives in move order so visibility can advance without
            // rebuilding or adding a per-vertex cursor attribute.
            indices.append(contentsOf: [base,base+1,base+2,base,base+2,base+3])
            for j in 0..<(points.count-1) {
                let a = base+UInt16(j*4), b = a+4
                // Outward winding matters now that beads use lit materials.
                indices.append(contentsOf: [a,b,a+1,b,b+1,a+1,
                    a+1,b+1,a+2,b+1,b+2,a+2, a+2,b+2,a+3,b+2,b+3,a+3,
                    a+3,b+3,a,b+3,b,a])
                if let cursors { recordCut(at: cursors[j + 1]) }
            }
            let last = base+UInt16((points.count-1)*4)
            indices.append(contentsOf: [last,last+2,last+1,last,last+3,last+2])
            if let end = cursors?.last { recordCut(at: end) }
        }

        mutating func flush(into root: SCNNode, cursorRenderer: CursorRenderer? = nil) {
            guard !indices.isEmpty else { return }
            func source(_ values: [Float], _ semantic: SCNGeometrySource.Semantic, _ components: Int) -> SCNGeometrySource {
                let data = values.withUnsafeBytes { Data($0) }
                return SCNGeometrySource(data: data, semantic: semantic, vectorCount: vertexCount,
                    usesFloatComponents: true, componentsPerVector: components,
                    bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                    dataStride: components * MemoryLayout<Float>.size)
            }
            let element = SCNGeometryElement(data: indices.withUnsafeBytes { Data($0) },
                primitiveType: primitive, primitiveCount: indices.count / (primitive == .line ? 2 : 3),
                bytesPerIndex: MemoryLayout<UInt16>.size)
            // Color components are normalized bytes; chunks remain below 65,536
            // vertices so 16-bit indices retain every corner without sampling.
            let colorSource: SCNGeometrySource
            if let device = MTLCreateSystemDefaultDevice(),
               let buffer = colors.withUnsafeBytes({ bytes in
                   device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
               }) {
                // The Data initializer describes raw integers and clamps colors
                // above 1 to white. Request normalized GPU input explicitly.
                colorSource = SCNGeometrySource(buffer: buffer, vertexFormat: .uchar4Normalized,
                    semantic: .color, vertexCount: vertexCount, dataOffset: 0, dataStride: 4)
            } else {
                colorSource = source(colors.map { Float($0) / 255 }, .color, 4)
            }
            var sources = [source(positions, .vertex, 3), colorSource]
            if includeNormals { sources.append(source(normals, .normal, 3)) }
            let geometry = SCNGeometry(sources: sources, elements: [element])
            geometry.materials = [material]
            let node = SCNNode(geometry: geometry)
            if let cursorRenderer, !cuts.isEmpty {
                node.name = "toolpath-batch"
                cursorRenderer.batches.append(.init(element: element, cuts: cuts))
            }
            root.addChildNode(node)
            cuts.removeAll(keepingCapacity: true)
            positions.removeAll(keepingCapacity: true)
            normals.removeAll(keepingCapacity: true)
            colors.removeAll(keepingCapacity: true)
            indices.removeAll(keepingCapacity: true)
        }
    }
}
