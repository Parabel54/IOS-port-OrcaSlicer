import Foundation

struct PreviewBeltFrame: Decodable, Sendable {
    private let machineToDesigned: [Double]
    private let layerHeights: [String: Float]

    private enum CodingKeys: String, CodingKey { case machineToDesigned, layerHeights }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let matrix = try values.decode([Double].self, forKey: .machineToDesigned)
        guard matrix.count == 12, matrix.allSatisfy(\.isFinite) else {
            throw DecodingError.dataCorruptedError(forKey: .machineToDesigned, in: values,
                debugDescription: "Expected a finite 3 × 4 belt transform.")
        }
        machineToDesigned = matrix
        layerHeights = try values.decode([String: Float].self, forKey: .layerHeights)
    }

    func designedPosition(_ point: SIMD3<Float>) -> SIMD3<Float> {
        let p = SIMD3<Double>(point)
        func row(_ index: Int) -> Float {
            Float(machineToDesigned[index] * p.x + machineToDesigned[index + 1] * p.y +
                machineToDesigned[index + 2] * p.z + machineToDesigned[index + 3])
        }
        return SIMD3(row(0), row(4), row(8))
    }

    func layerHeight(at selection: Float) -> Float? {
        guard let id = UInt32(exactly: selection) else { return nil }
        return layerHeights[String(id)]
    }
}

/// The native IMEX zone planner supplies one affine motion per active carriage.
struct PreviewIMEXToolheads: Decodable, Equatable, Sendable {
    struct Carriage: Decodable, Equatable, Sendable {
        let physicalHead: Int
        let mirrorX, mirrorY: Bool
        let xTerm, yTerm: Float
        let boxOffsetX, boxOffsetY: Float
        let filamentColor: String?

        func position(relativeTo primary: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3(xTerm + (mirrorX ? -primary.x : primary.x),
                  yTerm + (mirrorY ? -primary.y : primary.y), primary.z)
        }
    }

    let width, depth, zOffset: Float
    let carriages: [Carriage]

    var hasParallelCarriages: Bool { carriages.count > 1 }
    var hasFootprints: Bool { width.isFinite && depth.isFinite && width > 0 && depth > 0 }
    var boxHeight: Float { max(width, depth) }

    func boxCenterOffset(for carriage: Carriage) -> SIMD3<Float> {
        SIMD3(carriage.boxOffsetX + width / 2, carriage.boxOffsetY + depth / 2, zOffset + boxHeight / 2)
    }
}

/// Native mass checkpoints are one-based. One slider stop can span multiple
/// checkpoints, and purge-only moves can leave gaps in the displayed levels.
struct PreviewMassTimeline {
    struct Sample: Decodable, Equatable {
        let layer: UInt32
        let grams: Double
        let x, y, z: Float
    }
    private let levels: [(z: Float, sample: Sample)]
    let finished: Sample?

    init(_ history: [Sample], heights: [UInt32: Float]) {
        var byHeight: [Float: Sample] = [:]
        for sample in history where sample.grams > 0 {
            // GCodeProcessor uses zero-based move.layer_id for both Cartesian and belt jobs.
            guard sample.layer > 0, let z = heights[sample.layer - 1], z.isFinite else { continue }
            if let newer = byHeight[z], newer.layer > sample.layer { continue }
            byHeight[z] = sample
        }
        levels = byHeight.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        finished = history.last(where: { $0.grams > 0 })
    }

    /// Desktop shows a second marker at partial heights and a single marker
    /// at the last layer. Visibility filters do not remove physical mass.
    func partial(through z: Float) -> Sample? {
        guard let last = levels.last, z < last.z - 0.001 else { return nil }
        var low = 0, high = levels.count
        while low < high {
            let mid = (low + high) / 2
            if levels[mid].z <= z + 0.001 { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? levels[low - 1].sample : nil
    }
}

struct GCodePreviewStatistics: Decodable {
    struct Amount: Decodable {
        let meters: Double
        let grams: Double

        var lengthText: String { String.localizedStringWithFormat("%.2f m", meters) }
        var weightText: String { String.localizedStringWithFormat("%.2f g", grams) }
    }

    struct Role: Decodable, Identifiable {
        var id: String { name }
        let name: String
        let seconds: Double
        let filament: Amount
    }

    struct Motion: Decodable, Identifiable {
        let id: Int
        let seconds: Double
        let distanceMm: Double
        let count: Int

        var distanceText: String {
            if distanceMm >= 1000 { return String.localizedStringWithFormat("%.2f m", distanceMm / 1000) }
            return String.localizedStringWithFormat("%.0f mm", distanceMm)
        }
    }

    struct Filament: Decodable, Identifiable {
        let id: Int
        let materialType: String?
        let color: String?
        let model: Amount
        let support: Amount
        let flushed: Amount
        let tower: Amount
        let total: Amount
    }

    let totalSeconds: Double
    let prepareSeconds: Double
    let totalFilament: Amount
    let modelFilament: Amount
    let cost: Double
    let roles: [Role]
    let moves: [Motion]
    let filaments: [Filament]
    let filamentChanges: Int
    let toolChanges: Int

    func percent(_ seconds: Double) -> String {
        guard totalSeconds > 0, seconds > 0 else { return "0" }
        let percent = seconds / totalSeconds * 100
        return percent <= 0.1 ? "<0.1" : String.localizedStringWithFormat("%.1f", percent)
    }

    static func duration(_ seconds: Double) -> String {
        guard let whole = Int(exactly: seconds.rounded(.down)), whole >= 0 else { return "—" }
        if seconds > 0 && whole == 0 { return "<1s" }
        if whole >= 3600 {
            let minutes = whole / 60 + (whole % 60 >= 30 ? 1 : 0)
            if minutes >= 1440 { return "\(minutes / 1440)d\(minutes / 60 % 24)h\(minutes % 60)m" }
            return "\(minutes / 60)h\(minutes % 60)m"
        }
        if whole >= 60 { return "\(whole / 60)m\(whole % 60)s" }
        return "\(whole)s"
    }
}

/// Holds a file mapping plus one byte offset per 128 source lines. Scrubbing
/// reads a small window without decoding or retaining a String for every line.
struct GCodePreviewSource: Sendable {
    struct Line: Identifiable {
        let id: Int
        let text: String
    }

    let id = UUID()
    private let data: Data
    private let offsets: [Int]
    // Keep offsets for unusually long records, e.g. embedded thumbnails. A
    // cursor update must not rescan megabytes of comments on the main thread.
    private let longLineEnds: [Int: Int]
    let lineCount: Int
    private static let stride = 128

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped), !data.isEmpty else { return nil }
        self.data = data
        let index = data.withUnsafeBytes { bytes -> ([Int], Int, [Int: Int])? in
            var extra: [Int: Int] = [:]
            var offsets = [0]
            var count = 0
            var start = 0
            while start < bytes.count {
                if count.isMultiple(of: Self.stride), Task.isCancelled { return nil }
                let end = Self.lineEnd(in: bytes, from: start)
                if end - start > 512 {
                    guard !Task.isCancelled else { return nil }
                    extra[start] = end
                }
                start = Self.nextLine(in: bytes, after: end)
                count += 1
                if count.isMultiple(of: Self.stride) && start < bytes.count { offsets.append(start) }
            }
            return (offsets, count, extra)
        }
        guard let index, !Task.isCancelled else { return nil }
        (offsets, lineCount, longLineEnds) = index
    }

    func lines(around lineID: UInt32) -> [Line] {
        let center = Int(lineID)
        guard center > 0, center <= lineCount else { return [] }
        let first = max(1, min(center - 3, lineCount - 6))
        let last = min(first + 6, lineCount)
        let block = (first - 1) / Self.stride
        return data.withUnsafeBytes { bytes in
            var start = offsets[block]
            var lines: [Line] = []
            lines.reserveCapacity(last - first + 1)
            for number in (block * Self.stride + 1)...last {
                let end = longLineEnds[start] ?? Self.lineEnd(in: bytes, from: start)
                if number >= first {
                    let displayEnd = start + min(512, end - start)
                    let text = String(decoding: bytes[start..<displayEnd], as: UTF8.self)
                    lines.append(Line(id: number, text: displayEnd < end ? text + "…" : text))
                }
                start = Self.nextLine(in: bytes, after: end)
            }
            return lines
        }
    }

    private static func lineEnd(in bytes: UnsafeRawBufferPointer, from start: Int) -> Int {
        var end = start
        while end < bytes.count && bytes[end] != 10 && bytes[end] != 13 {
            end += 1
            if end.isMultiple(of: 65_536), Task.isCancelled { break }
        }
        return end
    }

    private static func nextLine(in bytes: UnsafeRawBufferPointer, after end: Int) -> Int {
        guard end < bytes.count else { return end }
        return bytes[end] == 13 && end + 1 < bytes.count && bytes[end + 1] == 10 ? end + 2 : end + 1
    }
}

struct GCodePreviewJobSource {
    struct LayerRun {
        let firstMove: Int
        let layerID: UInt32
    }

    struct Location: Equatable {
        let lineID: UInt32
        let layerNumber: Int?
    }

    let file: GCodePreviewSource
    let moveLineIDs: [UInt32]
    let lastExtrusionByZ: [Float: UInt32]
    let moveLayerRuns: [LayerRun]
    let layerNumbers: [UInt32: Int]

    func location(at cursor: Double?, upperZ: Float, upperLayer: Int?) -> Location? {
        let line: UInt32
        let layer: Int?
        if let cursor {
            // A fractional move is executing the command that ends at ceil(cursor).
            guard cursor > -1, let index = Int(exactly: cursor.rounded(.up)),
                  moveLineIDs.indices.contains(index) else { return nil }
            line = moveLineIDs[index]
            var lo = 0, hi = moveLayerRuns.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if moveLayerRuns[mid].firstMove <= index { lo = mid + 1 }
                else { hi = mid }
            }
            layer = lo > 0 ? layerNumbers[moveLayerRuns[lo - 1].layerID] : nil
        } else {
            guard let lastExtrusion = lastExtrusionByZ[upperZ] else { return nil }
            line = lastExtrusion
            layer = upperLayer
        }
        guard line > 0, Int(line) <= file.lineCount else { return nil }
        return Location(lineID: line, layerNumber: layer)
    }
}

/// The desktop slider restores the previous isolated layer when toggled back
/// on from the full range. UI labels are one-based, model indices are zero-based.
struct PreviewLayerSelection: Equatable {
    let count: Int
    private(set) var lower = 0
    private(set) var upper: Int
    private(set) var isolated = false
    private var lastIsolated: Int?

    init(count: Int = 0) {
        self.count = max(0, count)
        upper = max(0, count - 1)
    }

    func index(for text: String) -> Int? {
        let digits = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let n = Int(digits), n > 0, n <= count else { return nil }
        return n - 1
    }

    mutating func selectUpper(_ index: Int) {
        guard index >= 0 && index < count else { return }
        upper = index
        lower = isolated ? index : min(lower, index)
    }

    mutating func selectLower(_ index: Int) {
        guard !isolated && index >= 0 && index < count else { return }
        lower = index
        upper = max(upper, lower)
    }

    mutating func showOne(_ enabled: Bool) {
        guard count > 0 else { return }
        if enabled {
            guard !isolated else { return }
            isolated = true
            selectUpper(upper == count - 1 ? lastIsolated ?? ((count - 1) / 2) : upper)
        } else {
            if isolated { lastIsolated = upper }
            isolated = false
            lower = 0
            upper = count - 1
        }
    }
}
