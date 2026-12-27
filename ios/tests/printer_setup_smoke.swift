import Foundation

@main
struct PrinterSetupSmoke {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() {
        do {
            try check()
            print("PASS: installed printer variants, independent preferences and current/saved printer visibility")
        } catch {
            FileHandle.standardError.write(Data("Setup Wizard fixture failed: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(description: message) }
    }

    private static func check() throws {
        let fixture = #"""
        [
          {"vendorID":"A","vendorName":"Vendor A","modelID":"Basic","modelName":"Model A","variant":"0.4","presetName":"A 0.4 nozzle"},
          {"vendorID":"A","vendorName":"Vendor A","modelID":"Basic","modelName":"Model A","variant":"0.4","presetName":"A 0.4 alternate"},
          {"vendorID":"A","vendorName":"Vendor A","modelID":"Basic","modelName":"Model A","variant":"0.6","presetName":"A 0.6 nozzle"},
          {"vendorID":"B","vendorName":"Vendor B","modelID":"Basic","modelName":"Model B","variant":"0.4","presetName":"B 0.4 nozzle"}
        ]
        """#
        let records = try JSONDecoder().decode([PrinterSetupCatalog.Record].self, from: Data(fixture.utf8))
        let catalog = PrinterSetupCatalog(records: records)
        let selected: Set = [records[0].key]
        try expect(catalog.vendors.count == 2 && catalog.vendors[0].models.first?.variants.count == 2,
                   "A preset alias must not create a separate installation or cross vendor boundaries")
        try expect(catalog.vendors[0].matches("0.6") && !catalog.vendors[1].matches("0.6"),
                   "Vendor search should include model and variant names")
        try expect(catalog.isInstalled(preset: "A 0.4 nozzle", variants: selected), "Selected native variant missing")
        try expect(catalog.isInstalled(preset: "A 0.4 alternate", variants: selected), "Exact variant's second preset missing")
        try expect(!catalog.isInstalled(preset: "A 0.6 nozzle", variants: selected), "Adjacent variant unexpectedly installed")
        try expect(!catalog.isInstalled(preset: "B 0.4 nozzle", variants: selected), "A second vendor has the same model and variant IDs")
        try expect(catalog.isInstalled(preset: "B 0.4 nozzle", variants: nil), "An unconfigured install should show every variant")
        try expect(!catalog.isInstalled(preset: "A 0.4 nozzle", variants: []), "Explicitly empty and unconfigured are distinct")
        try expect(PrinterSetupCatalog.pinnedNames(current: "A 0.6 nozzle", saved: "Cloud Printer") == ["A 0.6 nozzle", "Cloud Printer"],
                   "Current and saved printers should remain independently addressable")
        try expect(PrinterSetupCatalog.pinnedNames(current: "One", saved: "One") == ["One"], "Pinned names must be unique")

        let suite = "orca-printer-setup-tests-\(UUID())"
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "Test preferences unavailable") }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["Vendor B"], forKey: "orca.preferredVendors")
        defaults.set("Cloud Printer", forKey: "orca.lastPrinter")
        defaults.set("Existing Process", forKey: "orca.lastProcess")
        defaults.set("Existing Material", forKey: "orca.lastFilament")
        try expect(InstalledPrinterVariants.read(from: defaults) == nil, "Vendor preferences must not implicitly install variants")
        InstalledPrinterVariants.write(selected, to: defaults)
        try expect(InstalledPrinterVariants.read(from: defaults) == selected, "Saved variant failed to round-trip")
        try expect(defaults.stringArray(forKey: "orca.preferredVendors") == ["Vendor B"], "Installed variants replaced vendor preferences")
        try expect(defaults.string(forKey: "orca.lastPrinter") == "Cloud Printer" &&
                   defaults.string(forKey: "orca.lastProcess") == "Existing Process" &&
                   defaults.string(forKey: "orca.lastFilament") == "Existing Material", "Installation touched active presets")
        InstalledPrinterVariants.write([], to: defaults)
        try expect(InstalledPrinterVariants.read(from: defaults) == [], "Empty install preference failed to round-trip")
        InstalledPrinterVariants.write(nil, to: defaults)
        try expect(InstalledPrinterVariants.read(from: defaults) == nil, "Show-all preference could not be restored")
    }
}
