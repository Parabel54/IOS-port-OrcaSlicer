import Foundation

/// Measured positions stay in the engine's Z-up millimetres, independently of camera projection.
struct PlateMeasurement: Equatable {
    typealias Point = SIMD3<Float>
    enum Mode: String, CaseIterable {
        case distance = "Distance"
        case angle = "Three-point angle"
        case faces = "Angle between faces"
    }

    enum Snap: String, CaseIterable {
        case surface = "Surface"
        case vertex = "Vertex"
        case edge = "Mesh edge"
        case midpoint = "Edge midpoint"
    }

    struct Pick: Equatable {
        let point: Point
        var normal: Point?
    }

    private(set) var picks: [Pick] = []
    var mode = Mode.distance { didSet { if oldValue != mode { clear() } } }
    var snap = Snap.surface

    mutating func clear() { picks.removeAll() }

    @discardableResult
    mutating func add(_ pick: Pick) -> Bool {
        guard Self.finite(pick.point) else { return false }
        if mode == .faces {
            guard let normal = pick.normal, Self.finite(normal), Self.dot(normal, normal) > 0 else { return false }
        }
        if picks.count == (mode == .angle ? 3 : 2) { clear() }
        guard mode != .angle || picks.last?.point != pick.point else { return false }
        picks.append(pick)
        return true
    }

    var delta: Point? {
        guard mode == .distance, picks.count == 2 else { return nil }
        return picks[1].point - picks[0].point
    }

    var distance: Float? { delta.map { sqrt(Self.dot($0, $0)) } }

    var angle: Float? {
        let first: Point
        let second: Point
        switch mode {
        case .angle where picks.count == 3:
            first = picks[0].point - picks[1].point
            second = picks[2].point - picks[1].point
        case .faces where picks.count == 2:
            guard let a = picks[0].normal, let b = picks[1].normal else { return nil }
            first = a
            second = b
        default:
            return nil
        }
        guard let u = Self.unit(first), let v = Self.unit(second) else { return nil }
        let cross = Self.cross(u, v)
        // Face orientation and mesh winding do not change the acute angle between planes.
        let projection = Self.dot(u, v)
        return atan2(sqrt(Self.dot(cross, cross)), mode == .faces ? abs(projection) : projection) * 180 / .pi
    }

    /// Use the indexed triangle already picked by SceneKit. Work is bounded
    /// by three edges even on plates with millions of faces.
    static func pick(_ point: Point, face: Int, positions: [Float], indices: [UInt32], snap: Snap,
                     offset: Point = .zero) -> Pick? {
        guard finite(point), face >= 0, face < indices.count / 3 else { return nil }
        var corners: [Point] = []
        for i in 0..<3 {
            let index = Int(indices[3 * face + i])
            guard index < positions.count / 3 else { return nil }
            let start = index * 3
            let corner = Point(positions[start], positions[start + 1], positions[start + 2]) + offset
            guard finite(corner) else { return nil }
            corners.append(corner)
        }
        let normal = unit(cross(corners[1] - corners[0], corners[2] - corners[0]))
        guard snap != .surface else { return Pick(point: point, normal: normal) }
        var nearest = corners[0]
        var minimum = Float.infinity
        for i in 0..<3 {
            let start = corners[i]
            let edge = corners[(i + 1) % 3] - start
            let candidate: Point
            switch snap {
            case .surface: candidate = point
            case .vertex: candidate = start
            case .midpoint: candidate = start + edge * 0.5
            case .edge:
                let squared = dot(edge, edge)
                guard squared > 0 else { continue }
                let t = dot(point - start, edge) / squared
                candidate = start + edge * min(1, max(0, t))
            }
            let offset = point - candidate
            let squared = dot(offset, offset)
            if squared < minimum { minimum = squared; nearest = candidate }
        }
        return Pick(point: nearest, normal: normal)
    }

    private static func finite(_ p: Point) -> Bool { p.x.isFinite && p.y.isFinite && p.z.isFinite }
    private static func dot(_ a: Point, _ b: Point) -> Float { a.x * b.x + a.y * b.y + a.z * b.z }
    private static func cross(_ a: Point, _ b: Point) -> Point {
        Point(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
    }
    private static func unit(_ p: Point) -> Point? {
        let magnitude = sqrt(dot(p, p))
        guard magnitude > 0, magnitude.isFinite else { return nil }
        return p / magnitude
    }
}
