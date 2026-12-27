import Foundation

/// Streams a solid, Z-up toolpath mesh and its companion material library.
enum ToolpathOBJExport {
    enum ExportError: Error {
        case noExtrusions
    }

    static func write(named name: String, in parent: URL = FileManager.default.temporaryDirectory,
                      _ build: (inout MeshWriter) throws -> Void) throws -> [URL] {
        // Keep the names interchangeable across OBJ readers that tokenize mtllib.
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let sanitized = String(name.prefix(96).map { allowed.contains($0) ? $0 : "_" })
        let stem = sanitized.isEmpty ? "Toolpaths" : sanitized
        let directory = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let obj = directory.appendingPathComponent(stem).appendingPathExtension("obj")
            let mtl = directory.appendingPathComponent(stem).appendingPathExtension("mtl")
            let geometry = try TextFile(obj)
            let materials = try TextFile(mtl)
            try geometry.append("# G-Code Toolpaths\n\nmtllib ./\(mtl.lastPathComponent)\n")
            try materials.append("# G-Code Toolpaths Materials\n")
            var mesh = MeshWriter(geometry: geometry, materials: materials)
            try build(&mesh)
            try mesh.endPath()
            guard mesh.hasGeometry else { throw ExportError.noExtrusions }
            try geometry.close()
            try materials.close()
            return [obj, mtl]
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
    }

    fileprivate final class TextFile {
        let handle: FileHandle
        var data = Data()

        init(_ url: URL) throws {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            handle = try FileHandle(forWritingTo: url)
            data.reserveCapacity(128 * 1024)
        }

        deinit { try? handle.close() }

        func append(_ line: String) throws {
            data.append(contentsOf: line.utf8)
            if data.count >= 128 * 1024 { try flush() }
        }

        func flush() throws {
            try handle.write(contentsOf: data)
            data.removeAll(keepingCapacity: true)
        }

        func close() throws {
            try flush()
            try handle.close()
        }
    }

    struct MeshWriter {
        private struct Frame {
            let forward, right, up: SIMD3<Float>
        }

        private struct Edge {
            let end: SIMD3<Float>
            let frame: Frame
            let width, height: Float
            let color: UInt32
            let cursor: Double
        }

        private let geometry: TextFile
        private let materials: TextFile
        private var colorIDs: [UInt32: Int] = [:]
        private var activeMaterial: Int?
        private var vertexCount = 0
        private var pending: Edge?
        private var previousRing = SIMD4<Int>.zero
        var hasGeometry: Bool { vertexCount > 0 }

        fileprivate init(geometry: ToolpathOBJExport.TextFile, materials: ToolpathOBJExport.TextFile) {
            self.geometry = geometry
            self.materials = materials
        }

        mutating func append(from start: SIMD3<Float>, to end: SIMD3<Float>, width: Float, height: Float,
                             rgb: UInt32, startCursor: Double, endCursor: Double) throws {
            guard width.isFinite, width > 0.01, height.isFinite,
                  start.x.isFinite, start.y.isFinite, start.z.isFinite else { return }
            let direction = end - start
            let length = Self.dot(direction, direction)
            guard length.isFinite, length > 1e-12 else { return }
            let forward = direction / sqrt(length)
            let vertical = SIMD3<Float>(0, 0, 1)
            let right = Self.normalized(Self.cross(forward, abs(forward.z) > 0.999 ? SIMD3(1, 0, 0) : vertical))
            let frame = Frame(forward: forward, right: right, up: Self.cross(right, forward))
            let height = max(0.01, height)
            if let incoming = pending {
                let gap = incoming.end - start
                if abs(incoming.cursor - startCursor) < 1e-6 && Self.dot(gap, gap) < 1e-8 &&
                    Self.dot(incoming.frame.forward, forward) > -0.999 &&
                    Self.dot(incoming.frame.right, right) > -0.999 {
                    try join(incoming, to: frame)
                } else {
                    try endPath()
                }
            }
            if pending == nil {
                let center = start - vertical * (height * 0.5)
                let ring = try crossSection(center, right: right, up: frame.up, width: width, height: height)
                let rounding = startCursor == startCursor.rounded() ? 0.25 * width : 0
                let tip = try vertex(center - forward * rounding, normal: -forward)
                try material(rgb)
                try cap(ring, tip: tip, atStart: true)
                previousRing = ring
            }
            pending = Edge(end: end, frame: frame, width: width, height: height, color: rgb, cursor: endCursor)
        }

        mutating func endPath() throws {
            guard let edge = pending else { return }
            let center = edge.end - SIMD3(0, 0, edge.height * 0.5)
            let ring = try crossSection(center, right: edge.frame.right, up: edge.frame.up,
                                        width: edge.width, height: edge.height)
            let rounding = edge.cursor == edge.cursor.rounded() ? 0.25 * edge.width : 0
            let tip = try vertex(center + edge.frame.forward * rounding, normal: edge.frame.forward)
            try material(edge.color)
            try connect(previousRing, ring)
            try cap(ring, tip: tip, atStart: false)
            pending = nil
        }

        private mutating func join(_ edge: Edge, to next: Frame) throws {
            let frame = edge.frame
            let center = edge.end - SIMD3(0, 0, edge.height * 0.5)
            let turn = Self.dot(frame.up, Self.cross(frame.forward, next.forward))
            try material(edge.color)
            if abs(turn) < 1e-5 {
                let ring = try crossSection(center, right: frame.right, up: frame.up,
                                            width: edge.width, height: edge.height)
                try connect(previousRing, ring)
                previousRing = ring
                return
            }
            // Share the top, bottom and inside of each elbow, and bevel the
            // outside with four faces, as in the desktop toolpath exporter.
            let side: Float = turn > 0 ? 1 : -1
            let average = Self.normalized(frame.right + next.right)
            let outside = turn > 0 ? 0 : 2
            let inside = (outside + 2) % 4
            var ring = SIMD4<Int>.zero
            ring[1] = try radialVertex(center, frame.up, edge.height * 0.5)
            ring[3] = try radialVertex(center, -frame.up, edge.height * 0.5)
            ring[inside] = try radialVertex(center, -average * side, edge.width * 0.5)
            ring[outside] = try radialVertex(center, frame.right * side, edge.width * 0.5)
            let incomingOutside = ring[outside]
            try connect(previousRing, ring)
            ring[outside] = try radialVertex(center, next.right * side, edge.width * 0.5)
            let bevel = try radialVertex(center, average * side, edge.width * 0.5)
            let first = turn > 0 ? ring[outside] : incomingOutside
            let last = turn > 0 ? incomingOutside : ring[outside]
            try face(bevel, first, ring[1])
            try face(bevel, ring[1], last)
            try face(bevel, last, ring[3])
            try face(bevel, ring[3], first)
            previousRing = ring
        }

        private mutating func crossSection(_ center: SIMD3<Float>, right: SIMD3<Float>,
                                           up: SIMD3<Float>, width: Float, height: Float) throws -> SIMD4<Int> {
            let r = try radialVertex(center, right, width * 0.5)
            let t = try radialVertex(center, up, height * 0.5)
            let l = try radialVertex(center, -right, width * 0.5)
            let b = try radialVertex(center, -up, height * 0.5)
            return SIMD4(r, t, l, b)
        }

        private mutating func radialVertex(_ center: SIMD3<Float>, _ normal: SIMD3<Float>, _ radius: Float) throws -> Int {
            try vertex(center + normal * radius, normal: normal)
        }

        private mutating func vertex(_ p: SIMD3<Float>, normal n: SIMD3<Float>) throws -> Int {
            try geometry.append("v \(p.x) \(p.y) \(p.z)\nvn \(n.x) \(n.y) \(n.z)\n")
            vertexCount += 1
            return vertexCount
        }

        private mutating func material(_ rgb: UInt32) throws {
            let id: Int
            if let existing = colorIDs[rgb] {
                id = existing
            } else {
                id = colorIDs.count + 1
                colorIDs[rgb] = id
                let r = Float((rgb >> 16) & 255) / 255
                let g = Float((rgb >> 8) & 255) / 255
                let b = Float(rgb & 255) / 255
                try materials.append("\nnewmtl material_\(id)\nKa 1 1 1\nKd \(r) \(g) \(b)\nKs 0 0 0\n")
            }
            if activeMaterial != id {
                try geometry.append("\nusemtl material_\(id)\n")
                activeMaterial = id
            }
        }

        private func connect(_ a: SIMD4<Int>, _ b: SIMD4<Int>) throws {
            for i in 0..<4 {
                let j = (i + 1) % 4
                try face(a[i], b[i], b[j])
                try face(a[i], b[j], a[j])
            }
        }

        private func cap(_ ring: SIMD4<Int>, tip: Int, atStart: Bool) throws {
            for i in 0..<4 {
                let j = (i + 1) % 4
                try face(tip, ring[atStart ? i : j], ring[atStart ? j : i])
            }
        }

        private func face(_ a: Int, _ b: Int, _ c: Int) throws {
            try geometry.append("f \(a)//\(a) \(b)//\(b) \(c)//\(c)\n")
        }

        private static func dot(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
            a.x*b.x + a.y*b.y + a.z*b.z
        }

        private static func cross(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3(a.y*b.z - a.z*b.y, a.z*b.x - a.x*b.z, a.x*b.y - a.y*b.x)
        }

        private static func normalized(_ vector: SIMD3<Float>) -> SIMD3<Float> {
            vector / sqrt(dot(vector, vector))
        }
    }
}

#if canImport(UIKit)
import UIKit

extension GCodePathGeometry {
    func firstSolidExtrusionPosition(cancelled: () -> Bool) -> Double? {
        for segment in segments where segment.kind == .extrude && segment.width > 0.01 {
            if cancelled() { return nil }
            if let i = segment.points.indices.dropLast().first(where: {
                let a = segment.points[$0], b = segment.points[$0 + 1]
                let dx = b.x - a.x, dy = b.y - a.y, dz = b.z - a.z
                return dx*dx + dy*dy + dz*dz > 1e-12
            }) { return segment.cursor(at: i) }
        }
        return nil
    }

    func exportToolpaths(named name: String, minZ: Float, maxZ: Float,
                         hiddenFeatures: Set<String>, hiddenTools: Set<Int>, hiddenFilaments: Set<Int>,
                         throughMove: Int, cursor: Double?, colorMode: ColorMode) throws -> [URL] {
        let limit = cursor ?? .infinity
        return try ToolpathOBJExport.write(named: name) { mesh in
            try visitFilteredSegments(minZ: minZ, maxZ: maxZ, hiddenFeatures: hiddenFeatures,
                enabledMoves: [.extrude], hiddenTools: hiddenTools, hiddenFilaments: hiddenFilaments,
                throughMove: throughMove, cancelled: { Task.isCancelled }) { segment in
                guard segment.cursor(at: 0) < limit else { return false }
                guard segment.points.count > 1, segment.width > 0.01 else { return true }
                // Use the same material as the layer-filtered preview, even when
                // the cursor exposes only part of this segment.
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                _ = color(for: segment, mode: colorMode).getRed(&r, green: &g, blue: &b, alpha: &a)
                func byte(_ component: CGFloat) -> UInt32 {
                    UInt32((min(1, max(0, component)) * 255).rounded())
                }
                let rgb = (byte(r) << 16) | (byte(g) << 8) | byte(b)
                for i in 0..<(segment.points.count - 1) {
                    if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                    let startCursor = segment.cursor(at: i), endCursor = segment.cursor(at: i + 1)
                    guard startCursor < limit else { return false }
                    let from = displayPoint(segment.points[i]), to = displayPoint(segment.points[i + 1])
                    let start = SIMD3(from.x, from.y, from.z)
                    let end = SIMD3(to.x, to.y, to.z)
                    let clipped = min(endCursor, limit)
                    let tip = clipped < endCursor ? start + (end - start) * Float((clipped - startCursor) / (endCursor - startCursor)) : end
                    try mesh.append(from: start, to: tip, width: segment.width, height: segment.height,
                        rgb: rgb, startCursor: startCursor, endCursor: clipped)
                }
                return true
            }
            try Task.checkCancellation()
        }
    }
}
#endif
