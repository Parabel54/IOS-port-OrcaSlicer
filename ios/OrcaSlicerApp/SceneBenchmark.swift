import Foundation

struct SceneBenchmarkStatistics {
    let count: Int
    let average: Double
    let median: Double
    let p95: Double
    let p99: Double
    let maximum: Double
    var framesPerSecond: Double { 1_000 / average }

    init?(milliseconds: [Double]) {
        guard let maximum = milliseconds.max(), milliseconds.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        let sorted = milliseconds.sorted()
        let count = sorted.count
        let total = sorted.reduce(0, +)
        guard total.isFinite else { return nil }
        func percentile(_ fraction: Double) -> Double {
            sorted[Int(ceil(Double(count) * fraction)) - 1]
        }
        self.count = count
        average = total / Double(count)
        median = percentile(0.5)
        p95 = percentile(0.95)
        p99 = percentile(0.99)
        self.maximum = maximum
    }
}

#if canImport(SceneKit) && canImport(UIKit)
import Metal
import SceneKit
import SwiftUI
import UIKit
import simd

enum SceneBenchmarkPassName: Equatable {
    case prepare
    case preview

    var title: String {
        switch self {
        case .prepare: String(localized: "Prepare")
        case .preview: String(localized: "Preview")
        }
    }
}

@MainActor
final class SceneBenchmarkSource {
    private weak var viewport: SCNView?
    private weak var preparedToolpaths: SCNNode?
    private var showShell = false
    private var rendering = false

    nonisolated init() {}

    fileprivate func begin() -> Bool {
        guard !rendering else { return false }
        rendering = true
        return true
    }

    fileprivate func end() { rendering = false }

    func attach(_ viewport: SCNView, preparedToolpaths: SCNNode?, showShell: Bool) {
        self.viewport = viewport
        self.preparedToolpaths = preparedToolpaths
        self.showShell = showShell
    }

    func detach(_ viewport: SCNView) {
        guard self.viewport === viewport else { return }
        self.viewport = nil
        preparedToolpaths = nil
    }

    #if targetEnvironment(simulator) && !ORCA_LINKED && ORCA_LAYOUT_SMOKE
    func layoutSmokeContentSize(named name: String) -> CGSize? {
        guard let viewport, viewport.window != nil, viewport.bounds.width >= 100, viewport.bounds.height >= 100,
              let content = viewport.scene?.rootNode.childNode(withName: "content", recursively: false),
              let subject = content.childNode(withName: name, recursively: false), !subject.isHidden,
              subject.childNodes.contains(where: { $0.geometry != nil && !$0.isHidden }) else { return nil }
        return viewport.bounds.size
    }
    #endif

    fileprivate func capture() throws -> (passes: [SceneBenchmarkPass], notices: [String]) {
        guard let viewport, let liveScene = viewport.scene,
              let content = liveScene.rootNode.childNode(withName: "content", recursively: false),
              let bed = content.childNode(withName: "bed", recursively: false) else {
            throw SceneBenchmarkError.noViewport
        }

        let model = content.childNode(withName: "model", recursively: false)
        let toolpaths = content.childNode(withName: "gcode", recursively: false) ?? preparedToolpaths
        let lights = liveScene.rootNode.childNodes.filter { $0.light != nil }
        var passes: [SceneBenchmarkPass] = []
        var notices: [String] = []
        if model == nil {
            notices.append(String(localized: "Prepare is measuring an empty plate."))
        }
        for name in [SceneBenchmarkPassName.prepare, .preview] {
            let subject = name == .prepare ? model : toolpaths
            if name == .preview, subject?.childNodes.contains(where: { !$0.isHidden && $0.name == "toolpath-batch" }) != true {
                notices.append(String(localized: "Preview needs visible toolpaths. Slice the plate or open a G-code file to include it."))
                continue
            }
            var roots = [bed]
            if let subject { roots.append(subject) }
            if name == .preview, showShell, let model { roots.append(model) }
            guard Self.withinBudget(roots) else {
                notices.append(String(localized: "\(name.title) exceeds the benchmark’s scene size limit."))
                continue
            }

            let scene = SCNScene()
            scene.background.contents = viewport.backgroundColor ?? UIColor.black
            // The offscreen scene owns the nodes and camera. Clones retain their
            // existing geometry and materials without copying mesh/index arrays.
            // Do not attach the shared cursor renderer or change primitive ranges.
            for light in lights { scene.rootNode.addChildNode(light.clone()) }
            let root = SCNNode()
            root.transform = content.transform
            scene.rootNode.addChildNode(root)
            var focus = root
            for original in roots {
                let node = original.clone()
                if original === model {
                    node.isHidden = false
                    node.opacity = name == .prepare ? 1 : 0.15
                }
                if original === subject || (subject == nil && original === bed) { focus = node }
                root.addChildNode(node)
            }

            let camera = SCNNode()
            camera.camera = (viewport.pointOfView?.camera?.copy() as? SCNCamera) ?? SCNCamera()
            scene.rootNode.addChildNode(camera)
            passes.append(SceneBenchmarkPass(name: name, scene: scene, camera: camera, focus: focus))
        }
        return (passes, notices)
    }

    private static func withinBudget(_ nodes: [SCNNode]) -> Bool {
        var count = nodes.count
        var primitives = 0
        let fits = { (node: SCNNode) in
            for element in node.geometry?.elements ?? [] {
                guard element.primitiveCount <= 1_500_000 - primitives else { return false }
                primitives += element.primitiveCount
            }
            return true
        }
        for node in nodes {
            guard fits(node) else { return false }
            var failed = false
            node.enumerateChildNodes { child, stop in
                count += 1
                if count > 4_096 || !fits(child) {
                    failed = true
                    stop.pointee = true
                }
            }
            if failed { return false }
        }
        return true
    }
}

private enum SceneBenchmarkError: LocalizedError {
    case noViewport
    case metalUnavailable
    case frameFailed

    var errorDescription: String? {
        switch self {
        case .noViewport: String(localized: "Open the Prepare or Preview workspace to measure its 3D scene.")
        case .metalUnavailable: String(localized: "The Metal benchmark render target could not be created.")
        case .frameFailed: String(localized: "Metal did not complete a benchmark frame.")
        }
    }
}

@MainActor
private struct SceneBenchmarkPass {
    let name: SceneBenchmarkPassName
    let scene: SCNScene
    let camera: SCNNode
    private let target: SIMD3<Float>
    private let radius: Float

    init(name: SceneBenchmarkPassName, scene: SCNScene, camera: SCNNode, focus: SCNNode) {
        self.name = name
        self.scene = scene
        self.camera = camera
        let bounds = focus.boundingBox
        let lower = SIMD3(bounds.min.x, bounds.min.y, bounds.min.z)
        let upper = SIMD3(bounds.max.x, bounds.max.y, bounds.max.z)
        target = focus.simdConvertPosition((lower + upper) / 2, to: nil)
        radius = max(simd_length(upper - lower) / 2, 1)
        camera.camera?.zNear = max(0.05, Double(radius) * 0.001)
        camera.camera?.zFar = max(100, Double(radius) * 22)
        camera.camera?.fieldOfView = 42
        camera.camera?.projectionDirection = .vertical
    }

    func setCamera(progress: Float) {
        // Desktop's two-turn path with three elevation sweeps and two zooms.
        let azimuth = (-0.75 + 4 * progress) * Float.pi
        let elevation = (30 + 55 * sin(6 * Float.pi * progress)) * Float.pi / 180
        let offset = SIMD3(cos(elevation) * cos(azimuth), sin(elevation), cos(elevation) * sin(azimuth))
        let zoom = 1 + 0.4 * sin(4 * Float.pi * progress)
        SCNTransaction.begin()
        SCNTransaction.disableActions = true
        camera.simdPosition = target + offset * (3.8 * radius / zoom)
        camera.simdLook(at: target, up: SIMD3(0, 1, 0), localFront: SIMD3(0, 0, -1))
        camera.camera?.orthographicScale = Double(1.35 * radius / zoom)
        SCNTransaction.commit()
    }
}

@MainActor
private final class SceneBenchmarkRenderer {
    static let width = 640
    static let height = 480
    static let viewport = CGRect(x: 0, y: 0, width: width, height: height)

    private let queue: MTLCommandQueue
    private let target: MTLRenderPassDescriptor
    private let renderer: SCNRenderer

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { throw SceneBenchmarkError.metalUnavailable }
        let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
            width: Self.width, height: Self.height, mipmapped: false)
        colorDescriptor.usage = .renderTarget
        colorDescriptor.storageMode = .private
        let depthDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float,
            width: Self.width, height: Self.height, mipmapped: false)
        depthDescriptor.usage = .renderTarget
        depthDescriptor.storageMode = .private
        guard let color = device.makeTexture(descriptor: colorDescriptor),
              let depth = device.makeTexture(descriptor: depthDescriptor) else { throw SceneBenchmarkError.metalUnavailable }

        self.queue = queue
        target = MTLRenderPassDescriptor()
        target.colorAttachments[0].texture = color
        target.colorAttachments[0].loadAction = .clear
        target.colorAttachments[0].storeAction = .store
        target.depthAttachment.texture = depth
        target.depthAttachment.loadAction = .clear
        target.depthAttachment.storeAction = .dontCare
        renderer = SCNRenderer(device: device, options: nil)
        renderer.autoenablesDefaultLighting = false
    }

    func measure(_ pass: SceneBenchmarkPass, warmup: Int = 8, samples: Int = 48, seconds: Double = 8,
                 progress: (Double) -> Void = { _ in }) async throws -> SceneBenchmarkStatistics? {
        try Task.checkCancellation()
        renderer.scene = pass.scene
        renderer.pointOfView = pass.camera
        defer {
            renderer.pointOfView = nil
            renderer.scene = nil
        }

        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        var durations: [Double] = []
        for frame in 0..<(warmup + samples) {
            try Task.checkCancellation()
            let started = ProcessInfo.processInfo.systemUptime
            guard started < deadline else { break }
            guard let commandBuffer = queue.makeCommandBuffer() else { throw SceneBenchmarkError.frameFailed }
            pass.setCamera(progress: Float(max(0, frame - warmup)) / Float(samples))
            renderer.render(atTime: Double(frame) / 60, viewport: Self.viewport,
                            commandBuffer: commandBuffer, passDescriptor: target)
            let elapsed: Double? = await withCheckedContinuation { continuation in
                commandBuffer.addCompletedHandler { buffer in
                    let milliseconds = 1_000 * (ProcessInfo.processInfo.systemUptime - started)
                    continuation.resume(returning: buffer.status == .completed ? milliseconds : nil)
                }
                commandBuffer.commit()
            }
            try Task.checkCancellation()
            guard let elapsed else { throw SceneBenchmarkError.frameFailed }
            if frame >= warmup { durations.append(elapsed) }
            if durations.count.isMultiple(of: 8) && frame >= warmup {
                progress(Double(durations.count) / Double(samples))
            }
        }
        return SceneBenchmarkStatistics(milliseconds: durations)
    }
    #if targetEnvironment(simulator)
    func smokeTestHasRenderedPixels() -> Bool {
        // Read one row from the measurement target after the render completed.
        let bytesPerRow = Self.width * 4
        guard let commandBuffer = queue.makeCommandBuffer(),
              let texture = target.colorAttachments[0].texture,
              let bytes = queue.device.makeBuffer(length: bytesPerRow, options: .storageModeShared),
              let blit = commandBuffer.makeBlitCommandEncoder() else { return false }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: Self.height / 2, z: 0),
                  sourceSize: MTLSize(width: Self.width, height: 1, depth: 1),
                  to: bytes, destinationOffset: 0,
                  destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return false }
        let row = bytes.contents().bindMemory(to: UInt8.self, capacity: bytesPerRow)
        return stride(from: 2, to: bytesPerRow, by: 4).contains { offset in
            let red = Int(row[offset])
            return red > 140 && red > Int(row[offset - 1]) + 30 && red > Int(row[offset - 2]) + 30
        }
    }

    static func smokeTest() async -> Bool {
        let scene = SCNScene()
        func group(_ name: String, geometry: SCNGeometry? = nil) -> SCNNode {
            let node = SCNNode(geometry: geometry)
            node.name = name
            return node
        }
        let content = group("content")
        let bed = group("bed", geometry: SCNPlane(width: 6, height: 6))
        bed.eulerAngles.x = -.pi / 2
        bed.position.y = -1
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents = UIColor.red
        let shape = SCNBox(width: 2, height: 2, length: 2, chamferRadius: 0)
        shape.firstMaterial = material
        let model = group("model", geometry: shape)
        let toolpaths = group("gcode")
        let toolpath = group("toolpath-batch", geometry: shape)
        toolpaths.addChildNode(toolpath)
        content.addChildNode(bed)
        content.addChildNode(model)
        scene.rootNode.addChildNode(content)
        let camera = group("camera")
        camera.camera = SCNCamera()
        camera.camera?.fieldOfView = 54
        camera.position = SCNVector3(5, 6, 7)
        scene.rootNode.addChildNode(camera)

        let viewport = SCNView()
        viewport.scene = scene
        viewport.pointOfView = camera
        viewport.backgroundColor = UIColor.black
        let source = SceneBenchmarkSource()
        source.attach(viewport, preparedToolpaths: toolpaths, showShell: false)
        guard source.begin(), !source.begin() else { return false }
        defer { source.end() }
        do {
            let capture = try source.capture()
            guard capture.notices.isEmpty, capture.passes.map(\.name) == [.prepare, .preview] else { return false }
            let fixtureDurations = (1...100).map(Double.init)
            guard SceneBenchmarkStatistics(milliseconds: []) == nil,
                  SceneBenchmarkStatistics(milliseconds: [1, .nan]) == nil,
                  let summary = SceneBenchmarkStatistics(milliseconds: fixtureDurations),
                  summary.count == 100, summary.average == 50.5, summary.median == 50,
                  summary.p95 == 95, summary.p99 == 99, summary.maximum == 100 else { return false }
            let renderer = try SceneBenchmarkRenderer()
            for pass in capture.passes {
                let clonedModel = pass.scene.rootNode.childNode(
                    withName: pass.name == .prepare ? "model" : "toolpath-batch", recursively: true)
                guard let clonedModel, clonedModel !== model, clonedModel !== toolpath, clonedModel.geometry === shape,
                      let statistics = try await renderer.measure(pass, warmup: 1, samples: 2),
                      statistics.count == 2, statistics.average.isFinite, statistics.average > 0,
                      renderer.smokeTestHasRenderedPixels(), renderer.renderer.scene == nil else { return false }
            }
            source.detach(viewport)
            return model.parent === content && toolpaths.parent == nil && viewport.scene === scene &&
                viewport.pointOfView === camera && camera.camera?.fieldOfView == 54 &&
                camera.position.x == 5 && camera.position.y == 6 && camera.position.z == 7
        } catch {
            return false
        }
    }
    #endif
}

#if targetEnvironment(simulator)
@MainActor
func sceneBenchmarkSmokeTest() async -> Bool {
    await SceneBenchmarkRenderer.smokeTest()
}
#endif

@MainActor
struct SceneBenchmarkPanel: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let source: SceneBenchmarkSource
    @State private var runID: UUID?
    @State private var rendering = false
    @State private var passTitle = String(localized: "Preparing benchmark…")
    @State private var progress = 0.0
    @State private var results: [(SceneBenchmarkPassName, SceneBenchmarkStatistics)] = []
    @State private var notices: [String] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Measures a camera orbit of the current plate and visible toolpaths using a 640 × 480 offscreen Metal target.")
                    Text("Frame times include SceneKit and Metal completion. Each view queues up to 48 timed frames over eight seconds. Slicing, layer-slider rebuilds, and display refresh are outside this measurement.")
                        .foregroundStyle(.secondary)
                    if runID != nil {
                        ProgressView(passTitle, value: progress)
                        Button("Cancel", role: .cancel) { runID = nil }
                    } else {
                        Button("Start benchmark") { runID = UUID() }
                            .disabled(rendering)
                            .accessibilityIdentifier("benchmark-start")
                        if !results.isEmpty { ShareLink(item: report) }
                    }
                }
                ForEach(notices.indices, id: \.self) { index in
                    Text(notices[index]).foregroundStyle(.secondary)
                }
                ForEach(results.indices, id: \.self) { index in
                    let (name, statistics) = results[index]
                    Section(name.title) {
                        LabeledContent("Completed frames", value: statistics.count.formatted())
                        LabeledContent("Frames per second", value: statistics.framesPerSecond.formatted(.number.precision(.fractionLength(1))))
                        LabeledContent("Mean frame time", value: time(statistics.average))
                        LabeledContent("Median frame time", value: time(statistics.median))
                        LabeledContent("95th percentile", value: time(statistics.p95))
                        LabeledContent("99th percentile", value: time(statistics.p99))
                        LabeledContent("Slowest frame", value: time(statistics.maximum))
                    }
                }
            }
            .navigationTitle("Benchmark 3D Scene")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        runID = nil
                        dismiss()
                    }
                }
            }
        }
        .task(id: runID) { [runID] in
            if let runID { await run(runID) }
        }
        .onDisappear { runID = nil }
        .onChange(of: scenePhase) { phase in
            if phase != .active { runID = nil }
        }
    }

    private func time(_ value: Double) -> String {
        String.localizedStringWithFormat(String(localized: "%.2f ms"), value)
    }

    private var report: String {
        let heading = String(localized: "OrcaSlicer iOS 3D scene benchmark · 640 × 480 offscreen Metal")
        let summary = results.map { name, stats in
            String.localizedStringWithFormat(
                String(localized: "%@ · %lld frames, %.1f fps · mean %.2f ms, median %.2f ms, p95 %.2f ms, p99 %.2f ms, max %.2f ms"),
                name.title, Int64(stats.count), stats.framesPerSecond, stats.average, stats.median, stats.p95, stats.p99, stats.maximum)
        }
        return ([heading] + summary + notices).joined(separator: "\n")
    }

    private func run(_ id: UUID) async {
        guard id == runID else { return }
        guard source.begin() else {
            notices = [String(localized: "The previous benchmark is finishing a frame.")]
            runID = nil
            return
        }
        rendering = true
        results.removeAll()
        notices.removeAll()
        progress = 0
        passTitle = String(localized: "Preparing benchmark…")
        defer {
            source.end()
            rendering = false
            if id == runID { runID = nil }
        }
        do {
            let capture = try source.capture()
            notices = capture.notices
            guard !capture.passes.isEmpty else { return }
            let renderer = try SceneBenchmarkRenderer()
            for (index, pass) in capture.passes.enumerated() {
                try Task.checkCancellation()
                passTitle = pass.name.title
                let statistics = try await renderer.measure(pass) { partial in
                    if id == runID { progress = (Double(index) + partial) / Double(capture.passes.count) }
                }
                guard id == runID else { return }
                if let statistics {
                    results.append((pass.name, statistics))
                } else {
                    notices.append(String(localized: "\(pass.name.title) did not complete any timed frames within the benchmark budget."))
                }
                progress = Double(index + 1) / Double(capture.passes.count)
            }
        } catch is CancellationError {
            return
        } catch {
            if id == runID { notices.append(error.localizedDescription) }
        }
    }
}
#endif
