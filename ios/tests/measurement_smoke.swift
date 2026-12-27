import Foundation

@main
struct MeasurementSmoke {
    static func main() {
        let points: [Float] = [10, 20, 5, 30, 20, 5, 10, 40, 5, 10, 20, 25]
        let indices: [UInt32] = [0, 1, 2, 0, 2, 3, 2, 1, 0, 0, 1, 1]
        typealias P = PlateMeasurement.Point
        func tap(_ mode: PlateMeasurement.Snap, _ face: Int = 0) -> PlateMeasurement.Pick? {
            PlateMeasurement.pick(P(16, 21, 5), face: face, positions: points, indices: indices, snap: mode)
        }
        precondition(tap(.vertex)?.point == P(10, 20, 5))
        precondition(tap(.edge)?.point == P(16, 20, 5))
        precondition(tap(.midpoint)?.point == P(20, 20, 5))
        precondition(tap(.surface)?.point == P(16, 21, 5))
        let offset = P(80, -60, 2)
        for snap in PlateMeasurement.Snap.allCases {
            let moved = PlateMeasurement.pick(P(16, 21, 5) + offset, face: 0,
                positions: points, indices: indices, snap: snap, offset: offset)
            precondition(moved?.point == tap(snap)!.point + offset && moved?.normal == tap(snap)?.normal)
        }
        precondition(tap(.vertex, -1) == nil && tap(.edge, Int.max) == nil)
        precondition(PlateMeasurement.pick(.zero, face: 0, positions: points, indices: [0, 1, 999], snap: .edge) == nil)
        var ruler = PlateMeasurement()
        ruler.add(.init(point: P(1, 1, 2)))
        ruler.add(.init(point: P(4, 5, 14)))
        precondition(ruler.distance == 13 && ruler.delta == P(3, 4, 12))
        ruler.add(.init(point: .zero))
        precondition(ruler.picks.count == 1 && ruler.delta == nil)
        ruler.mode = .angle
        ruler.add(.init(point: P(1, 0, 0)))
        ruler.add(.init(point: .zero))
        precondition(!ruler.add(.init(point: .zero)))
        ruler.add(.init(point: P(-1, 0, 1)))
        precondition(abs(ruler.angle! - 135) < 0.001)
        ruler.mode = .faces
        precondition(!ruler.add(tap(.surface, 3)!))
        ruler.add(tap(.surface)!)
        ruler.add(tap(.surface, 1)!)
        precondition(abs(ruler.angle! - 90) < 0.001)
        ruler.add(tap(.surface)!)
        ruler.add(tap(.surface, 2)!)
        precondition(ruler.angle == 0)
        ruler.clear()
        precondition(ruler.picks.isEmpty && ruler.angle == nil)
        print("PASS: 3D distance and deltas, angle, plane normals, indexed surface/edge/vertex/midpoint snapping")
    }
}
