import Foundation

@main
struct PreviewSourceSmoke {
    static func main() async throws {
        var selection = PreviewLayerSelection(count: 240)
        precondition(selection.index(for: " 1 ") == 0 && selection.index(for: "240") == 239)
        for invalid in ["", "-1", "0", "241", "2.5", "1e2", "+12", String(repeating: "9", count: 200)] {
            precondition(selection.index(for: invalid) == nil)
        }
        selection.showOne(true)
        precondition(selection.upper == 119 && selection.lower == 119)
        selection.selectUpper(207)
        selection.selectLower(4)
        precondition(selection.lower == 207 && selection.upper == 207)
        selection.showOne(false)
        precondition(selection.lower == 0 && selection.upper == 239)
        selection.showOne(true)
        precondition(selection.upper == 207 && selection.lower == 207)
        selection.showOne(false)
        selection.selectLower(100)
        selection.selectUpper(44)
        precondition(selection.lower == 44 && selection.upper == 44)
        selection.selectLower(144)
        precondition(selection.lower == 144 && selection.upper == 144)
        print("PASS: one-based layer jumps, span crossing and restoring a locked single layer")
        let imexDecoder = JSONDecoder()
        imexDecoder.keyDecodingStrategy = .convertFromSnakeCase
        let imex = try imexDecoder.decode(PreviewIMEXToolheads.self, from: Data("""
        {"width":8,"depth":6,"z_offset":0.25,"carriages":[
          {"physical_head":0,"mirror_x":false,"mirror_y":false,"x_term":0,"y_term":0,"box_offset_x":0,"box_offset_y":0},
          {"physical_head":2,"mirror_x":false,"mirror_y":true,"x_term":0,"y_term":200,"box_offset_x":0,
           "box_offset_y":-6,"filament_color":"#F0E442"},
          {"physical_head":1,"mirror_x":false,"mirror_y":false,"x_term":100,"y_term":0,"box_offset_x":0,"box_offset_y":0},
          {"physical_head":3,"mirror_x":true,"mirror_y":false,"x_term":200,"y_term":0,"box_offset_x":-8,"box_offset_y":0}
        ]}
        """.utf8))
        precondition(imex.hasParallelCarriages && imex.hasFootprints)
        let primary = SIMD3<Float>(17.5, 31.75, 0.5)
        precondition(imex.carriages[0].position(relativeTo: primary) == primary)
        precondition(imex.carriages[1].position(relativeTo: primary) == SIMD3(17.5, 168.25, 0.5))
        precondition(imex.carriages[2].position(relativeTo: primary) == SIMD3(117.5, 31.75, 0.5))
        precondition(imex.carriages[3].position(relativeTo: primary) == SIMD3(182.5, 31.75, 0.5))
        precondition(imex.carriages[1].filamentColor == "#F0E442" && imex.carriages[2].filamentColor == nil)
        precondition(imex.boxCenterOffset(for: imex.carriages[1]) == SIMD3(4, -3, 4.25))
        precondition(imex.boxCenterOffset(for: imex.carriages[3]) == SIMD3(-4, 3, 4.25))
        print("PASS: IMEX carriage metadata, fractional copy and mirror cursors, footprint alignment")
        let mass = try JSONDecoder().decode([PreviewMassTimeline.Sample].self, from: Data("""
        [{"layer":1,"grams":2,"x":12,"y":10,"z":0.1},
         {"layer":3,"grams":4,"x":12,"y":11,"z":0.2},
         {"layer":4,"grams":5,"x":13,"y":12,"z":0.25},
         {"layer":7,"grams":8.25,"x":15,"y":13,"z":0.4}]
        """.utf8))
        let timeline = PreviewMassTimeline(mass, heights: [0: 0.2, 2: 0.4, 3: 0.4, 6: 0.6])
        precondition(timeline.finished == mass.last && timeline.partial(through: 0.6) == nil)
        precondition(timeline.partial(through: 0.2) == mass.first && timeline.partial(through: 0.19) == nil)
        precondition(timeline.partial(through: 0.39999) == mass[2] && timeline.partial(through: 0.55) == mass[2])
        // The renderer indexes motion layers from zero, while mass history starts at one.
        let support = PreviewMassTimeline([.init(layer: 1, grams: 1, x: 5, y: 0, z: 0.1),
                                           .init(layer: 2, grams: 2, x: 6, y: 1, z: 0.2)],
                                          heights: [0: 0.2, 1: 0.4])
        precondition(support.partial(through: 0.2)?.x == 5 && support.partial(through: 0.4) == nil)
        let adjacent = PreviewMassTimeline(mass, heights: [0: 1, 1: 2, 2: 3, 3: 4, 6: 7])
        precondition(adjacent.partial(through: 1) == mass.first && adjacent.partial(through: 3) == mass[1])
        precondition(PreviewMassTimeline([], heights: [:]).partial(through: 1) == nil)
        print("PASS: finished and through-layer mass samples, repeated heights, skipped and empty layers")
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        // Supply the original simulator cube for an exact desktop comparison.
        // The deterministic excerpt preserves its line IDs on a clean host.
        let reference: URL
        if let path = CommandLine.arguments.dropFirst().first {
            reference = URL(fileURLWithPath: path)
        } else {
            let excerpt = String(repeating: ";\n", count: 9837) + "G1 X.773 Y1.497 E.0305\nG1 X2\nG1 X3\nG1 X4\n"
            try Data(excerpt.utf8).write(to: temp, options: .atomic)
            reference = temp
        }
        let cube = GCodePreviewSource(url: reference)!
        let selected = cube.lines(around: 9838)
        precondition(selected.map(\.id) == Array(9835...9841))
        precondition(selected.first { $0.id == 9838 }?.text == "G1 X.773 Y1.497 E.0305")
        let job = GCodePreviewJobSource(file: cube, moveLineIDs: [9835, 9838, 9840, 0, 999_999],
            lastExtrusionByZ: [20: 9838],
            moveLayerRuns: [.init(firstMove: 0, layerID: 2), .init(firstMove: 2, layerID: 8)],
            layerNumbers: [2: 1, 8: 2])
        precondition(job.location(at: nil, upperZ: 20, upperLayer: 2) == .init(lineID: 9838, layerNumber: 2))
        for position in [0.25, 0.5, 1.0] {
            precondition(job.location(at: position, upperZ: 20, upperLayer: 2) == .init(lineID: 9838, layerNumber: 1))
        }
        precondition(job.location(at: 1.001, upperZ: 20, upperLayer: 2) == .init(lineID: 9840, layerNumber: 2))
        for missing in [-1.0, 3, 4, 5, .infinity, .nan] {
            precondition(job.location(at: missing, upperZ: 20, upperLayer: 2) == nil)
        }
        precondition(job.location(at: nil, upperZ: 21, upperLayer: nil) == nil)
        print("PASS: desktop cube command 9838, selected layer, fractional cursor, layer transition and missing source IDs")
        let expected = (1...520).map { "G1 X\($0) ; rôle" }
        let mixed = expected.enumerated().reduce(into: "") { source, item in
            source += item.element
            if item.offset + 1 < expected.count { source += ["\r\n", "\n", "\r"][item.offset % 3] }
        }
        try Data(mixed.utf8).write(to: temp, options: .atomic)
        let read = GCodePreviewSource(url: temp)!
        precondition(read.lineCount == expected.count)
        for lineID in [1, 128, 129, 255, 260, 519, 520] {
            let context = read.lines(around: UInt32(lineID))
            precondition(context.count == 7)
            for line in context { precondition(expected[line.id - 1] == line.text) }
        }
        precondition(read.lines(around: 0).isEmpty)
        precondition(read.lines(around: 521).isEmpty)
        try Data(("G1 ;" + String(repeating: "x", count: 10000) + "\n").utf8).write(to: temp, options: .atomic)
        let longRow = GCodePreviewSource(url: temp)!
        precondition(longRow.lineCount == 1 && longRow.lines(around: 1).first!.text.count == 513)
        print("PASS: LF, CRLF, CR, nonterminated last line, checkpoints, Unicode and long comments")
        let largeRow = String(repeating: "G1 X10.0 Y20.0 E0.18 F1200 ; comment\n", count: 10_000)
        let largeData = Data(largeRow.utf8)
        try largeData.write(to: temp, options: .atomic)
        let handle = try FileHandle(forWritingTo: temp)
        try handle.seekToEnd()
        for _ in 1..<200 { try handle.write(contentsOf: largeData) }
        try handle.close()
        let large = GCodePreviewSource(url: temp)!
        precondition(large.lineCount == 2_000_000)
        precondition(large.lines(around: 1_999_999).last?.id == 2_000_000)
        print("PASS: source index maps 2,000,000 lines")
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return GCodePreviewSource(url: temp)
        }
        let result = await cancelled.value
        precondition(result == nil)
        let comment = ";" + String(repeating: "b", count: 4_000_000) + "\r\nG1 X29"
        try Data(comment.utf8).write(to: temp, options: .atomic)
        let thumbnail = GCodePreviewSource(url: temp)!
        for _ in 0..<1000 {
            precondition(thumbnail.lines(around: 2).last?.text == "G1 X29")
        }
        print("PASS: source indexing observes cancellation, and the cursor skips oversized comments")
        let metrics = """
        {"total_seconds":1619.9,"prepare_seconds":1.1,"total_filament":{"meters":1.21532,"grams":0},"model_filament":{"meters":1.21532,"grams":0},"cost":0,"roles":[{"name":"Inner wall","seconds":308.4,"filament":{"meters":0.246,"grams":0}}],"moves":[{"id":8,"seconds":80.5,"distance_mm":3370.1,"count":746}],"filaments":[{"id":0,"material_type":"PETG","color":"#102030","model":{"meters":1.21532,"grams":0},"support":{"meters":0,"grams":0},"flushed":{"meters":0,"grams":0},"tower":{"meters":0,"grams":0},"total":{"meters":1.21532,"grams":0}}],"filament_changes":1,"tool_changes":0}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let stats = try decoder.decode(GCodePreviewStatistics.self, from: Data(metrics.utf8))
        precondition(GCodePreviewStatistics.duration(stats.totalSeconds) == "26m59s")
        precondition(GCodePreviewStatistics.duration(stats.prepareSeconds) == "1s")
        precondition(GCodePreviewStatistics.duration(stats.totalSeconds - stats.prepareSeconds) == "26m58s")
        precondition(stats.roles.first?.filament.meters == 0.246 && stats.percent(308.4) == String.localizedStringWithFormat("%.1f", 19.0))
        precondition(stats.moves.first?.count == 746 && stats.moves.first?.distanceMm == 3370.1)
        precondition(stats.totalFilament.meters == 1.21532 && stats.totalFilament.grams == 0)
        precondition(stats.filaments.first?.materialType == "PETG" && stats.filaments.first?.color == "#102030")
        print("PASS: desktop-reference estimates decode and format without invented material mass")
    }
}
