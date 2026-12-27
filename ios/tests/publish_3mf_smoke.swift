import Foundation

@main
struct Publish3MFSmoke {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() {
        do {
            try check()
            print("PASS: native publish options, selective material payload and mixed filament dependencies")
        } catch {
            FileHandle.standardError.write(Data("Publish 3MF fixture failed: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(description: message) }
    }

    private static func check() throws {
        let sample = #"""
        {
          "settings":[
            {"key":"layer_height","label":"Layer height","group":"Quality","value":"0.22","dirty":true},
            {"key":"machine_start_gcode","label":"Machine start G-code","group":"Printer","value":"; private notes","dirty":true},
            {"key":"line_width","label":"Line width","group":"Quality","value":"0.40","dirty":false}
          ],
          "materials":[
            {"slot":0,"name":"Local PLA","type":"PLA","color":"#123456","settings":[
              {"key":"filament_start_gcode","label":"Start G-code","group":"Filament","value":"; private notes","dirty":true},
              {"key":"nozzle_temperature#0","label":"Nozzle temperature","group":"Filament","value":"215","dirty":true}
            ]},
            {"slot":1,"name":"Other PLA","type":"PLA","color":"#654321","settings":[]},
            {"slot":2,"name":"Mixed PLA","type":"PLA","color":"#888888","settings":[],"components":[1,2]}
          ]
        }
        """#
        let options = try JSONDecoder().decode(Publish3MFOptions.self, from: Data(sample.utf8))
        try expect(options.settings.filter { $0.matches("quality") }.count == 2, "Search should include group names")
        try expect(options.settings.filter { $0.matches("line_width") }.count == 1, "Search should include native keys")
        try expect(options.materials[2].isMix, "Optional mixed filament components must decode")

        var selection = Publish3MFSelection(options: options)
        let initial = selection.request(options: options)
        try expect(initial.keys == ["layer_height"], "Modified custom G-code must begin unchecked")
        try expect(initial.materials.count == 1 && initial.materials[0].keys == ["nozzle_temperature#0"],
                   "Only selected material settings should be encoded, including variant suffixes")
        try expect(!selection.mayContainCustomGCode(options: options), "Partial export has no G-code by default")

        selection.keys.insert("machine_start_gcode")
        try expect(selection.mayContainCustomGCode(options: options), "Explicit custom G-code should trigger review")
        selection.keys.remove("machine_start_gcode")
        selection.materials[0, default: .init()].publishType = true
        selection.materials[1, default: .init()].enabled = true
        selection.materials[1, default: .init()].publishColor = true
        let partial = selection.request(options: options)
        try expect(partial.materials.count == 2, "Type and color can publish without selected keys")
        try expect(partial.materials[0].publishType && !partial.materials[0].publishColor, "Type is independent of color")
        try expect(!partial.materials[1].publishType && partial.materials[1].publishColor, "Color is independent of type")

        selection.materials[2, default: .init()].full = true
        let mixed = selection.request(options: options)
        try expect(selection.requiredComponentSlots(options: options) == [0, 1], "Component numbers are one-based")
        try expect(mixed.materials.count == 3 && mixed.materials.allSatisfy { $0.full && $0.keys.isEmpty },
                   "The mixed slot and both components should publish in full")
        try expect(!mixed.materials[2].publishType && !mixed.materials[2].publishColor, "Mixed slot carries its definition")
        try expect(selection.mayContainCustomGCode(options: options), "Full component presets should trigger privacy review")
        let encoded = try JSONEncoder().encode(mixed)
        let payload = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        let materials = payload?["materials"] as? [[String: Any]]
        try expect(materials?.first?["publish_type"] as? Bool == true &&
                   materials?.first?["publish_color"] as? Bool == true, "Native request requires snake_case field names")
        selection.materials[2, default: .init()].full = false
        try expect(selection.request(options: options).materials.first?.keys == ["nozzle_temperature#0"],
                   "Disabling the mix should restore the component's selective choices")

        selection.materials[0]?.enabled = false
        try expect(selection.request(options: options).materials.map(\.slot) == [1], "Disabled filament must omit saved choices")
        selection.selectAll(true, options: options)
        try expect(selection.request(options: options).materials.count == 3 && selection.keys.count == 3,
                   "All includes settings, physical filaments and the mix")
        selection.selectAll(false, options: options)
        try expect(selection.request(options: options).materials.isEmpty && selection.keys.isEmpty, "None clears dependencies")
        try expect(options.settings.map(\.scope) == [0, 2, 0] && Publish3MFFilter.selected.includes(true) &&
                   !Publish3MFFilter.selected.includes(false) && Publish3MFFilter.unselected.includes(false) &&
                   !Publish3MFFilter.unselected.includes(true), "Desktop tabs and selection filters")
        try expect(Publish3MFSelection.fileStem(" Café.3MF ") == "Café", "Valid Unicode filename should be preserved")
        try expect(Publish3MFSelection.fileStem("") == "Published Plate", "Filename is optional")
        for name in ["../../private", ".", ".3mf", "plate.gcode.3mf", "line\nbreak", "dir\\name", "a:b"] {
            try expect(Publish3MFSelection.fileStem(name) == nil, "Invalid export name accepted: \(name)")
        }
    }
}
