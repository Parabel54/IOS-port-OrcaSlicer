import Foundation
import SceneKit

enum ToolpathOBJSelectionSmoke {
    static func run() throws -> Bool {
        func path(_ x: Float, _ y: Float, _ z: Float, move: Int,
                  feature: String = "Outer wall", kind: GCodePathGeometry.MoveKind = .extrude,
                  tool: Int = 0, color: Int = 0) -> GCodePathGeometry.Segment {
            .init(points: [SCNVector3(x, y, z), SCNVector3(x + 4, y, z)],
                feature: feature, width: 0.4, feedrate: 1200, kind: kind,
                metrics: .init(tool: tool, colorID: color, rgba: 0xff0000ff),
                firstMove: move, lastMove: move)
        }
        var partial = path(10, 20, 0.2, move: 6)
        partial.points.append(SCNVector3(18, 20, 0.2))
        partial.lastMove = 7
        let geometry = GCodePathGeometry(segments: [
            path(0, 0, 0.2, move: 0),
            path(30, 30, 0.2, move: 1, feature: "Support"),
            path(40, 40, 0.2, move: 2, tool: 1),
            path(50, 50, 0.2, move: 3, color: 2),
            path(60, 60, 0.2, move: 4, kind: .travel),
            path(70, 70, 0.8, move: 5),
            partial,
            path(80, 80, 0.2, move: 8)
        ])
        let result = try geometry.exportToolpaths(named: "selection", minZ: 0.2, maxZ: 0.2,
            hiddenFeatures: ["Support"], hiddenTools: [1], hiddenFilaments: [2],
            throughMove: .max, cursor: 6.5, colorMode: .filament)
        defer { try? FileManager.default.removeItem(at: result[0].deletingLastPathComponent()) }
        let vertices = try readVertices(result[0])
        let materials = try String(contentsOf: result[1], encoding: .utf8)
        guard vertices.count == 24, vertices.map(\.x).max() == 16, vertices.map(\.y).max() == 20.2,
              materials.split(separator: "\n").filter({ $0.hasPrefix("Kd ") }) == ["Kd 1.0 0.0 0.0"] else { return false }

        var beltPath = path(0, 0, 1.2, move: 0)
        beltPath.beltLayer = 1
        let frame = try JSONDecoder().decode(PreviewBeltFrame.self, from: Data("""
            {"machineToDesigned":[1,0,0,30,0,1,0,0,0,0,1,-1],"layerHeights":{"1":0.2}}
            """.utf8))
        var belt = GCodePathGeometry(segments: [beltPath], zMin: 1, zMax: 1, beltFrame: frame)
        for raw in [false, true] {
            belt.showRawBelt = raw
            let result = try belt.exportToolpaths(named: "belt", minZ: 1, maxZ: 1, hiddenFeatures: [],
                hiddenTools: [], hiddenFilaments: [], throughMove: .max, cursor: nil, colorMode: .feature)
            defer { try? FileManager.default.removeItem(at: result[0].deletingLastPathComponent()) }
            let vertices = try readVertices(result[0])
            guard vertices.count == 10, let maxX = vertices.map(\.x).max(),
                  abs(maxX - (raw ? 4.1 : 34.1)) < 0.0001 else { return false }
            let materials = try String(contentsOf: result[1], encoding: .utf8)
            guard materials.split(separator: "\n").contains(where: { $0.hasPrefix("Kd 1.0 0.49019608 0.21960784") }) else {
                return false
            }
        }
        return true
    }

    private static func readVertices(_ url: URL) throws -> [SIMD3<Float>] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap { line in
            guard line.hasPrefix("v ") else { return nil }
            let parts = line.split(separator: " ").dropFirst().compactMap { Float($0) }
            guard parts.count == 3 else { return nil }
            return SIMD3(parts[0], parts[1], parts[2])
        }
    }
}
