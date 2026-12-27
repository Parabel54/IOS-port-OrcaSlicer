import Foundation

struct PrinterVariantKey: Codable, Hashable, Sendable {
    let vendorID: String
    let modelID: String
    let variant: String
}

struct PrinterSetupCatalog: Sendable {
    struct Record: Decodable, Sendable {
        let vendorID: String
        let vendorName: String
        let modelID: String
        let modelName: String
        let variant: String
        let presetName: String

        var key: PrinterVariantKey { PrinterVariantKey(vendorID: vendorID, modelID: modelID, variant: variant) }
    }

    struct Variant: Identifiable, Sendable {
        let id: PrinterVariantKey
        let presetNames: [String]

        var name: String { id.variant }
    }

    struct Model: Identifiable, Sendable {
        let id: String
        let name: String
        let variants: [Variant]

        func matches(_ search: String) -> Bool {
            name.localizedStandardContains(search) || variants.contains { variant in
                variant.name.localizedStandardContains(search)
                    || variant.presetNames.contains { $0.localizedStandardContains(search) }
            }
        }
    }

    struct Vendor: Identifiable, Sendable {
        let id: String
        let name: String
        let models: [Model]

        var variantKeys: Set<PrinterVariantKey> { Set(models.flatMap { $0.variants.map(\.id) }) }

        func matches(_ search: String) -> Bool {
            search.isEmpty || name.localizedStandardContains(search) || models.contains { $0.matches(search) }
        }
    }

    let vendors: [Vendor]
    private let keysByPreset: [String: PrinterVariantKey]

    init(records: [Record] = []) {
        var keysByPreset: [String: PrinterVariantKey] = [:]
        for record in records where keysByPreset[record.presetName] == nil {
            keysByPreset[record.presetName] = record.key
        }
        self.keysByPreset = keysByPreset
        vendors = Dictionary(grouping: records, by: \.vendorID).compactMap { vendorID, vendorRecords in
            guard let vendorName = vendorRecords.first?.vendorName else { return nil }
            let models = Dictionary(grouping: vendorRecords, by: \.modelID).compactMap { modelID, modelRecords -> Model? in
                guard let modelName = modelRecords.first?.modelName else { return nil }
                let variants = Dictionary(grouping: modelRecords, by: \.key).map { key, records in
                    Variant(id: key, presetNames: Array(Set(records.map(\.presetName))).sorted())
                }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return Model(id: modelID, name: modelName, variants: variants)
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return Vendor(id: vendorID, name: vendorName, models: models)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func isInstalled(preset: String, variants: Set<PrinterVariantKey>?) -> Bool {
        guard let variants else { return true }
        return keysByPreset[preset].map(variants.contains) ?? false
    }

    func installedCount(_ variants: Set<PrinterVariantKey>?) -> Int {
        guard let variants else { return 0 }
        return vendors.reduce(0) { $0 + $1.variantKeys.intersection(variants).count }
    }

    static func pinnedNames(current: String, saved: String?) -> [String] {
        var names = current.isEmpty ? [] : [current]
        if let saved, !saved.isEmpty, saved != current { names.append(saved) }
        return names
    }
}

enum InstalledPrinterVariants {
    static let preferenceKey = "orca.installedPrinterVariants"

    static func read(from defaults: UserDefaults = .standard) -> Set<PrinterVariantKey>? {
        guard let data = defaults.data(forKey: preferenceKey),
              let keys = try? JSONDecoder().decode(Set<PrinterVariantKey>.self, from: data) else { return nil }
        return keys
    }

    static func write(_ keys: Set<PrinterVariantKey>?, to defaults: UserDefaults = .standard) {
        if let keys, let data = try? JSONEncoder().encode(keys) {
            defaults.set(data, forKey: preferenceKey)
        } else {
            defaults.removeObject(forKey: preferenceKey)
        }
    }
}

/// Keep the last matching set together. Legacy names are only candidates
/// for restoration and must still be present in the visible native catalog.
struct PresetSelection: Equatable {
    enum Kind { case printer, process, filament }

    let printer: String
    let process: String
    let filament: String

    static func prefersPersonal(origins: [String: Int]) -> Bool {
        origins.values.contains { $0 == 1 || $0 == 2 }
    }

    private static func key(_ owner: String) -> String {
        "orca.preset-selection.v1." + (owner.isEmpty ? "local" : "account." + owner)
    }

    static func read(owner: String, from defaults: UserDefaults = .standard) -> Self {
        if let values = defaults.dictionary(forKey: key(owner)) as? [String: String] {
            return Self(printer: values["printer"] ?? "", process: values["process"] ?? "",
                        filament: values["filament"] ?? "")
        }
        return Self(printer: defaults.string(forKey: "orca.lastPrinter") ?? "",
                    process: defaults.string(forKey: "orca.lastProcess") ?? "",
                    filament: defaults.string(forKey: "orca.lastFilament") ?? "")
    }

    /// Remember an explicit choice without replacing the other saved names.
    /// An absent or empty name can be a fallback or a detached project selection.
    static func remember(_ name: String?, for kind: Kind, owner: String, to defaults: UserDefaults = .standard) {
        guard let name, !name.isEmpty else { return }
        let saved = read(owner: owner, from: defaults)
        Self(printer: kind == .printer ? name : saved.printer,
             process: kind == .process ? name : saved.process,
             filament: kind == .filament ? name : saved.filament).write(owner: owner, to: defaults)
    }

    func write(owner: String, to defaults: UserDefaults = .standard) {
        defaults.set(["printer": printer, "process": process, "filament": filament], forKey: Self.key(owner))
    }
}

#if os(iOS)
import SwiftUI

struct PrinterSetupWizard: View {
    @ObservedObject var engine: OrcaEngine
    let finish: () -> Void
    let cancel: () -> Void
    @State private var language = OrcaEngine.appLanguage
    @State private var region = OrcaEngine.appRegion
    @State private var preferredVendors = Set(OrcaEngine.preferredVendors)
    @State private var installed: Set<PrinterVariantKey>?

    init(engine: OrcaEngine, finish: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.engine = engine
        self.finish = finish
        self.cancel = cancel
        _installed = State(initialValue: engine.installedPrinterVariants)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Language and region") {
                    Picker("Language", selection: $language) {
                        Text("English").tag("en")
                        Text("中文").tag("zh")
                        Text("Deutsch").tag("de")
                        Text("Français").tag("fr")
                        Text("Español").tag("es")
                        Text("日本語").tag("ja")
                    }
                    Picker("Region", selection: $region) {
                        Text("International").tag("International")
                        Text("North America").tag("North America")
                        Text("Europe").tag("Europe")
                        Text("China").tag("China")
                        Text("Japan").tag("Japan")
                        Text("Other").tag("Other")
                    }
                }
                printerSection
                if !engine.selectedPrinter.isEmpty {
                    Section("Current printer") { Text(engine.selectedPrinter) }
                }
            }
            .navigationTitle("Setup Wizard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if OrcaEngine.wizardCompleted {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
            }
        }
    }

    private var printerSection: some View {
        Section {
            if engine.presetsLoading || (engine.automaticProfileLoading && !engine.startupFinished) {
                ProgressView("Loading printer profiles…")
            } else if engine.printerSetupCatalog.vendors.isEmpty {
                Text("The system printer catalog is unavailable.").foregroundStyle(.secondary)
            } else {
                NavigationLink {
                    PrinterSetupVendors(vendors: engine.printerSetupCatalog.vendors,
                                        installed: $installed, preferredVendors: $preferredVendors)
                } label: {
                    if installed != nil {
                        LabeledContent("Choose printer variants", value: engine.printerSetupCatalog.installedCount(installed).formatted())
                    } else {
                        LabeledContent("Choose printer variants", value: "All variants")
                    }
                }
                .accessibilityIdentifier("choose-printer-variants")
                if installed != nil {
                    Button("Show all system printers") { installed = nil }
                }
            }
        } header: {
            Text("Printer variants")
        } footer: {
            Text("Installed variants appear in the printer picker. Your current printer and personal presets stay available.")
        }
    }

    private func save() {
        OrcaEngine.appLanguage = language
        OrcaEngine.appRegion = region
        OrcaEngine.preferredVendors = preferredVendors.sorted()
        engine.saveInstalledPrinterVariants(installed)
        OrcaEngine.wizardCompleted = true
        finish()
    }
}

private struct PrinterSetupVendors: View {
    let vendors: [PrinterSetupCatalog.Vendor]
    @Binding var installed: Set<PrinterVariantKey>?
    @Binding var preferredVendors: Set<String>
    @State private var search = ""

    private var filtered: [PrinterSetupCatalog.Vendor] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = vendors.filter { $0.matches(query) }
        let preferred = matching.filter { preferredVendors.contains($0.name) }
        return preferred + matching.filter { !preferredVendors.contains($0.name) }
    }

    var body: some View {
        List {
            ForEach(filtered) { vendor in
                NavigationLink {
                    PrinterSetupVendor(vendor: vendor, installed: $installed, preferredVendors: $preferredVendors)
                } label: {
                    let count = vendor.variantKeys.intersection(installed ?? []).count
                    LabeledContent(vendor.name, value: count.formatted())
                }
            }
            if filtered.isEmpty { Text("No matching printer vendors.").foregroundStyle(.secondary) }
        }
        .navigationTitle("Printer vendors")
        .searchable(text: $search, prompt: "Find a vendor or model")
    }
}

private struct PrinterSetupVendor: View {
    let vendor: PrinterSetupCatalog.Vendor
    @Binding var installed: Set<PrinterVariantKey>?
    @Binding var preferredVendors: Set<String>
    @State private var search = ""

    private var models: [PrinterSetupCatalog.Model] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? vendor.models : vendor.models.filter { $0.matches(query) }
    }

    var body: some View {
        List {
            Section {
                Toggle("Preferred vendor", isOn: Binding(get: { preferredVendors.contains(vendor.name) }, set: { value in
                    if value { preferredVendors.insert(vendor.name) } else { preferredVendors.remove(vendor.name) }
                }))
                Button("Install all variants") { update(vendor.variantKeys, include: true) }
                    .disabled(installed?.isSuperset(of: vendor.variantKeys) == true)
                Button("Remove all from installed list") { update(vendor.variantKeys, include: false) }
                    .disabled(installed?.isDisjoint(with: vendor.variantKeys) != false)
            }
            ForEach(models) { model in
                Section(model.name) {
                    ForEach(model.variants) { variant in
                        Toggle(isOn: Binding(get: { installed?.contains(variant.id) == true },
                                             set: { update([variant.id], include: $0) })) {
                            VStack(alignment: .leading) {
                                Text("Variant \(variant.name)")
                                Text(variant.presetNames.joined(separator: ", "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if models.isEmpty { Text("No matching printer models.").foregroundStyle(.secondary) }
        }
        .navigationTitle(vendor.name)
        .searchable(text: $search, prompt: "Find a model or variant")
    }

    private func update(_ keys: Set<PrinterVariantKey>, include: Bool) {
        let current = installed ?? []
        installed = include ? current.union(keys) : current.subtracting(keys)
    }
}
#endif
