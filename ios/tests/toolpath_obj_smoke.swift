import Foundation

private struct Mesh {
    let positions: [SIMD3<Float>]
    let normals: [SIMD3<Float>]
    let faces: [[Int]]
    let materials: [String]
    let libraryReference: String

    init(url: URL) throws {
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [], faces: [[Int]] = []
        var materials: [String] = [], libraryReference = ""
        for line in lines {
            let tokens = line.split(separator: " ")
            switch tokens.first {
            case "v", "vn":
                let values = tokens.dropFirst().compactMap { Float($0) }
                precondition(values.count == 3 && values.allSatisfy(\.isFinite))
                let vector = SIMD3(values[0], values[1], values[2])
                if tokens.first == "v" { positions.append(vector) } else { normals.append(vector) }
            case "f":
                let indices = tokens.dropFirst().map { token in
                    let pair = token.split(separator: "/").compactMap { Int($0) }
                    precondition(pair.count == 2 && pair[0] == pair[1] && pair[0] > 0 &&
                        pair[0] <= positions.count && pair[1] <= normals.count)
                    return pair[0] - 1
                }
                precondition(indices.count == 3 && Set(indices).count == 3)
                faces.append(indices)
            case "usemtl":
                precondition(tokens.count == 2)
                materials.append(String(tokens[1]))
            case "mtllib":
                precondition(tokens.count == 2)
                libraryReference = String(tokens[1])
            default: break
            }
        }
        self.positions = positions
        self.normals = normals
        self.faces = faces
        self.materials = materials
        self.libraryReference = libraryReference
    }

    private func dot(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        a.x*b.x + a.y*b.y + a.z*b.z
    }

    private func cross(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(a.y*b.z - a.z*b.y, a.z*b.x - a.x*b.z, a.x*b.y - a.y*b.x)
    }

    func verifyClosedOutwardMesh() {
        precondition(!faces.isEmpty && positions.count == normals.count)
        precondition(normals.allSatisfy { abs(dot($0, $0) - 1) < 0.0001 })
        var directed: [SIMD2<Int>: Int] = [:]
        for f in faces {
            let a = positions[f[0]], b = positions[f[1]], c = positions[f[2]]
            let normal = cross(b - a, c - a)
            let expected = normals[f[0]] + normals[f[1]] + normals[f[2]]
            precondition(dot(normal, expected) > 0)
            for i in 0..<3 {
                directed[SIMD2(f[i], f[(i + 1) % 3]), default: 0] += 1
            }
        }
        for (edge, count) in directed {
            precondition(count == 1 && directed[SIMD2(edge.y, edge.x)] == 1)
        }
    }
}

@main
struct ToolpathOBJSmoke {
    static func main() throws {
        let files = FileManager.default
        let parent = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: parent) }

        let pair = try ToolpathOBJExport.write(named: "Plate #2", in: parent) { mesh in
            try mesh.append(from: SIMD3(0, 0, 0.2), to: SIMD3(4, 0, 0.2), width: 0.4, height: 0.2,
                rgb: 0xff0000, startCursor: -1, endCursor: 0)
            try mesh.append(from: SIMD3(4, 0, 0.2), to: SIMD3(4, 4, 0.2), width: 0.4, height: 0.2,
                rgb: 0x00ff00, startCursor: 0, endCursor: 1)
            try mesh.append(from: SIMD3(4, 4, 0.2), to: SIMD3(8, 4, 0.2), width: 0.4, height: 0.2,
                rgb: 0xff0000, startCursor: 1, endCursor: 1.5)
            // A move gap at the same coordinate starts a new connected component.
            try mesh.append(from: SIMD3(8, 4, 0.2), to: SIMD3(8, 4, 2.2), width: 0.4, height: 0.2,
                rgb: 0x00ff00, startCursor: 3, endCursor: 4)
        }
        precondition(pair.count == 2 && pair[0].pathExtension == "obj" && pair[1].pathExtension == "mtl")
        let mesh = try Mesh(url: pair[0])
        mesh.verifyClosedOutwardMesh()
        precondition(mesh.positions.count == 32 && mesh.faces.count == 56)
        precondition(mesh.positions.map(\.x).min() == -0.1 && abs(mesh.positions.map(\.z).min() ?? 1) < 0.0001)
        precondition(mesh.positions[21].x == 8) // Fractional cursor flush to the endpoint.
        precondition(mesh.libraryReference == "./" + pair[1].lastPathComponent)
        precondition(mesh.materials == ["material_1", "material_2", "material_1", "material_2"])
        let mtl = try String(contentsOf: pair[1], encoding: .utf8)
        precondition(mtl.split(separator: "\n").filter { $0.hasPrefix("Kd ") } == ["Kd 1.0 0.0 0.0", "Kd 0.0 1.0 0.0"])

        let prior = try files.contentsOfDirectory(atPath: parent.path)
        do {
            _ = try ToolpathOBJExport.write(named: "Empty", in: parent) { mesh in
                try mesh.append(from: .zero, to: .zero, width: 0.4, height: 0.2, rgb: 0,
                    startCursor: 0, endCursor: 1)
            }
            preconditionFailure("A zero-length-only toolpath must fail")
        } catch ToolpathOBJExport.ExportError.noExtrusions {}
        let after = try files.contentsOfDirectory(atPath: parent.path)
        precondition(after == prior)

        let streamed = try ToolpathOBJExport.write(named: "Many moves", in: parent) { mesh in
            for i in 0..<8192 {
                try mesh.append(from: SIMD3(Float(i), 0, 1), to: SIMD3(Float(i + 1), 0, 1),
                    width: 0.4, height: 0.2, rgb: 0x00ff00, startCursor: Double(i), endCursor: Double(i + 1))
            }
        }
        let many = try Mesh(url: streamed[0])
        precondition(many.positions.count == 4 * 8193 + 2 && many.faces.count == 8 * 8192 + 8)
        precondition(many.materials == ["material_1"])
        print("PASS: toolpath OBJ topology, outward normals, material linkage, cursor caps, and buffered writes")
    }
}
