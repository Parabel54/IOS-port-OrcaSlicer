#if targetEnvironment(simulator) && !ORCA_LINKED && ORCA_LAYOUT_SMOKE
import Foundation
import SceneKit
import UIKit

@MainActor
enum WorkspaceLayoutSmoke {
    nonisolated static let requested = ProcessInfo.processInfo.arguments.contains("--test-workspace-layout")
    private static var directory: URL { FileManager.default.temporaryDirectory }

    struct Capture: Encodable {
        let source: String
        let systemVersion: String
        let simulatorModel: String
        let screen: String
        let width: Double
        let height: Double
        let contentWidth: Double
        let contentHeight: Double
        let nativeEngine: Bool
        let syntheticToolpaths: Int
        let supportToolpaths: Int
    }

    static func wait(for description: String, until condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 45
        while !condition() {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                throw CocoaError(.fileReadUnknown, userInfo: [
                    NSLocalizedDescriptionKey: "Timed out waiting for \(description)"
                ])
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    static func ready(screen: String, size: CGSize, content: CGSize, engine: OrcaEngine) async throws {
        // Allow UIKit to commit the tab transition and SceneKit to present the
        // updated scene before the host takes a compositor screenshot.
        try await Task.sleep(nanoseconds: 400_000_000)
        let process = ProcessInfo.processInfo
        let source = Bundle.main.object(forInfoDictionaryKey: "OrcaBuildSourceRevision") as? String ?? ""
        let paths = screen == "Preview" ? engine.gcodeGeometry?.segments ?? [] : []
        let result = Capture(source: source, systemVersion: UIDevice.current.systemVersion,
            simulatorModel: process.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "",
            screen: screen, width: Double(size.width), height: Double(size.height),
            contentWidth: Double(content.width), contentHeight: Double(content.height), nativeEngine: engine.isLinked,
            syntheticToolpaths: paths.count, supportToolpaths: paths.filter { $0.feature == "Support" }.count)
        let name = screen.lowercased()
        try JSONEncoder().encode(result).write(to: directory.appendingPathComponent("\(name).ready.json"), options: .atomic)
        try await wait(for: "\(screen) screenshot") {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(name).captured").path)
        }
    }

    static func finish(error: Error? = nil) {
        let name = error == nil ? "layout-complete.txt" : "layout-error.txt"
        let message = error?.localizedDescription ?? "Prepare, Preview and Device were captured"
        try? message.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    static func writeSource(for geometry: GCodePathGeometry) throws -> URL {
        var lines = ["; Synthetic toolpaths for the simulator layout test", "G90", "M83"]
        for segment in geometry.segments {
            guard let start = segment.points.first else { continue }
            lines.append(";TYPE:\(segment.feature)")
            lines.append("G0 X\(start.x) Y\(start.y) Z\(start.z)")
            for (a, b) in zip(segment.points, segment.points.dropFirst()) {
                let length = hypot(b.x - a.x, b.y - a.y)
                let extrusion = length * segment.width * segment.height / 2.405
                lines.append("G1 X\(b.x) Y\(b.y) Z\(b.z) E\(extrusion) F2400")
            }
        }
        let url = directory.appendingPathComponent("synthetic-layout.gcode")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Synthetic overhang used only to exercise the actual Prepare viewport.
    static func mesh() -> MeshGeometry {
        var positions: [Float] = []
        var indices: [UInt32] = []
        func box(_ low: SIMD3<Float>, _ high: SIMD3<Float>) {
            let offset = UInt32(positions.count / 3)
            positions += [
                low.x, low.y, low.z, high.x, low.y, low.z, high.x, high.y, low.z, low.x, high.y, low.z,
                low.x, low.y, high.z, high.x, low.y, high.z, high.x, high.y, high.z, low.x, high.y, high.z
            ]
            let triangles: [UInt32] = [0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7, 0, 1, 5, 0, 5, 4,
                                       1, 2, 6, 1, 6, 5, 2, 3, 7, 2, 7, 6, 3, 0, 4, 3, 4, 7]
            indices += triangles.map { offset + $0 }
        }
        box(SIMD3(102, 95, 0), SIMD3(118, 125, 10))
        box(SIMD3(86, 95, 10), SIMD3(134, 125, 16))
        return MeshGeometry(positions: positions, indices: indices,
            min: SIMD3(86, 95, 0), max: SIMD3(134, 125, 16))
    }

    /// Deterministic wall, infill and support segments drive the normal Preview
    /// controls and toolpath renderer. No slicer output is claimed or needed.
    static func toolpaths() -> GCodePathGeometry {
        var segments: [GCodePathGeometry.Segment] = []
        var nextMove = 0
        for layer in 1...40 {
            let z = Float(layer) * 0.4
            func path(_ xy: [(Float, Float)], _ feature: String, _ width: Float) {
                let points = xy.map { SCNVector3($0.0, $0.1, z) }
                let last = nextMove + points.count - 2
                segments.append(.init(points: points, feature: feature, width: width, feedrate: 2400,
                                      height: 0.4, firstMove: nextMove, lastMove: last))
                nextMove = last + 1
            }
            let left: Float = layer > 25 ? 86 : 102
            let right: Float = layer > 25 ? 134 : 118
            path([(left, 95), (right, 95), (right, 125), (left, 125), (left, 95)], "Outer wall", 0.48)
            for y in stride(from: Float(98), through: 122, by: 3) {
                path([(left + 1, y), (right - 1, y)], "Sparse infill", 0.44)
            }
            if layer <= 25 {
                for x in [Float(88), 91, 94, 97, 100, 120, 123, 126, 129, 132] {
                    path([(x, 97), (x, 123)], "Support", 0.5)
                }
            }
        }
        var geometry = GCodePathGeometry(segments: segments, zMin: 0.4, zMax: 16)
        geometry.prepareColorRanges()
        return geometry
    }
}
#endif
