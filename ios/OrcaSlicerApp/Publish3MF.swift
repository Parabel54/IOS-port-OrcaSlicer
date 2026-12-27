import Foundation

struct Publish3MFOptions: Decodable, Sendable {
    struct Setting: Decodable, Identifiable, Sendable {
        let key: String
        let label: String
        let group: String
        let value: String
        let dirty: Bool

        var id: String { key }
        var isCustomGCode: Bool { key.localizedCaseInsensitiveContains("gcode") || key == "post_process" }

        func matches(_ query: String) -> Bool {
            query.isEmpty || [key, label, group, value].contains { $0.localizedStandardContains(query) }
        }
    }

    struct Material: Decodable, Identifiable, Sendable {
        let slot: Int
        let name: String
        let type: String
        let color: String
        let settings: [Setting]
        let components: [Int]?

        var id: Int { slot }
        var isMix: Bool { components?.isEmpty == false }
    }

    let settings: [Setting]
    let materials: [Material]
    let includesPlateCode: Bool?
}

struct Publish3MFSelection {
    struct Material: Sendable {
        var keys: Set<String> = []
        var full = false
        var publishType = false
        var publishColor = false
    }

    struct Request: Encodable, Sendable {
        struct Material: Encodable, Sendable {
            let slot: Int
            let keys: [String]
            let full: Bool
            let publishType: Bool
            let publishColor: Bool

            enum CodingKeys: String, CodingKey {
                case slot, keys, full
                case publishType = "publish_type"
                case publishColor = "publish_color"
            }
        }

        let keys: [String]
        let materials: [Material]
    }

    var keys: Set<String>
    var materials: [Int: Material]

    init(options: Publish3MFOptions) {
        keys = Self.modifiedKeys(options.settings)
        materials = [:]
        for material in options.materials where !material.isMix {
            materials[material.slot] = Material(keys: Self.modifiedKeys(material.settings))
        }
    }

    private static func modifiedKeys(_ settings: [Publish3MFOptions.Setting]) -> Set<String> {
        Set(settings.filter { $0.dirty && !$0.isCustomGCode }.map(\.key))
    }

    func requiredComponentSlots(options: Publish3MFOptions) -> Set<Int> {
        let numbers = options.materials.filter { $0.isMix && materials[$0.slot]?.full == true }
            .flatMap { $0.components ?? [] }
        return Set(numbers.filter { $0 > 0 }.map { $0 - 1 })
    }

    func request(options: Publish3MFOptions) -> Request {
        let required = requiredComponentSlots(options: options)
        let selected = options.materials.compactMap { option -> Request.Material? in
            let choice = materials[option.slot] ?? Material()
            let full = choice.full || required.contains(option.slot)
            let keys = full || option.isMix ? [] : choice.keys.sorted()
            let publishType = !option.isMix && !option.type.isEmpty && (full || choice.publishType)
            let publishColor = !option.isMix && !option.color.isEmpty && (full || choice.publishColor)
            guard full || !keys.isEmpty || publishType || publishColor else { return nil }
            return Request.Material(slot: option.slot, keys: keys, full: full, publishType: publishType, publishColor: publishColor)
        }
        return Request(keys: keys.sorted(), materials: selected.sorted { $0.slot < $1.slot })
    }

    func mayContainCustomGCode(options: Publish3MFOptions) -> Bool {
        let requested = request(options: options)
        if requested.materials.contains(where: \.full) { return true }
        if options.settings.contains(where: { $0.isCustomGCode && keys.contains($0.key) }) { return true }
        return options.materials.contains { option in
            guard let selected = materials[option.slot] else { return false }
            return option.settings.contains { $0.isCustomGCode && selected.keys.contains($0.key) }
        }
    }

    static func fileStem(_ input: String) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = name.lowercased().hasSuffix(".3mf") ? String(name.dropLast(4)) : name
        if name.isEmpty { return "Published Plate" }
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\"))
        guard !stem.hasPrefix("."), !stem.isEmpty, stem.utf8.count <= 180,
              !stem.lowercased().hasSuffix(".gcode"),
              stem.rangeOfCharacter(from: invalid) == nil else { return nil }
        return stem
    }
}

#if os(iOS)
import SwiftUI

struct Publish3MFPanel: View {
    @ObservedObject var engine: OrcaEngine
    @Environment(\.dismiss) private var dismiss
    @State private var options: Publish3MFOptions?
    @State private var selection: Publish3MFSelection?
    @State private var query = ""
    @State private var fileName = ""
    @State private var loading = true
    @State private var writing = false
    @State private var confirmCustomGCode = false
    @State private var inspectedSetting: Publish3MFOptions.Setting?
    @State private var showFiles = false
    @State private var exportURL: URL?
    @State private var error: String?
    @State private var saved = false

    var body: some View {
        NavigationStack {
            Form {
                if loading {
                    ProgressView("Reading publishable settings…")
                } else if let options, let selection {
                    exportDetails
                    let settings = options.settings.filter { $0.matches(search) }
                    if !settings.isEmpty {
                        Section("Process and printer settings") { settingGroups(settings) }
                    }
                    let required = selection.requiredComponentSlots(options: options)
                    ForEach(options.materials) { material in
                        let settings = material.settings.filter { $0.matches(search) }
                        if search.isEmpty || !settings.isEmpty || material.name.localizedStandardContains(search)
                            || material.type.localizedStandardContains(search) {
                            materialSection(material, matching: settings, required: required.contains(material.slot))
                        }
                    }
                    if !search.isEmpty && settings.isEmpty && !options.materials.contains(where: materialMatches) {
                        Text("No matching settings.").foregroundStyle(.secondary)
                    }
                }
                if let error { Text(error).foregroundStyle(.secondary) }
            }
            .navigationTitle("Publish 3MF")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Find publishable settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.disabled(writing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Export…", action: requestExport)
                        .disabled(loading || writing || options == nil || Publish3MFSelection.fileStem(fileName) == nil)
                }
            }
            .confirmationDialog("Include custom G-code?", isPresented: $confirmCustomGCode, titleVisibility: .visible) {
                Button("Continue to Files", action: export)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Layer actions, custom G-code, scripts and full filaments can contain private information. Review these settings before sharing the exported file.")
            }
            .sheet(item: $inspectedSetting) { setting in
                NavigationStack {
                    ScrollView {
                        Text(setting.value)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .navigationTitle(setting.label)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { inspectedSetting = nil }
                        }
                    }
                }
            }
            .sheet(isPresented: $showFiles, onDismiss: clearExport) {
                if let exportURL {
                    NativeDocumentPicker(multipleModels: false, onPick: { urls in saved = !urls.isEmpty },
                                         onDismiss: { showFiles = false }, exportingFile: exportURL)
                }
            }
            .interactiveDismissDisabled(writing)
        }
        .task {
            guard options == nil else { return }
            loading = true
            defer { loading = false }
            if let available = await engine.published3MFOptions() {
                options = available
                selection = Publish3MFSelection(options: available)
            } else if !Task.isCancelled {
                error = engine.lastMessage
            }
        }
    }

    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var exportDetails: some View {
        Section {
            TextField("File name", text: $fileName, prompt: Text("Published Plate"))
                .accessibilityIdentifier("publish-3mf-file-name")
            Text("Export the current plate and the selected settings to Files.")
                .foregroundStyle(.secondary)
            Text("Orca always includes material identity and plate details. Layer actions, scripts and custom G-code can contain private information.")
                .foregroundStyle(.secondary)
            if Publish3MFSelection.fileStem(fileName) == nil {
                Text("Choose a shorter 3MF name without path separators or a .gcode ending.")
                    .foregroundStyle(.secondary)
            }
            if writing { ProgressView("Exporting published 3MF…") }
            if saved { Label("Saved to Files", systemImage: "checkmark") }
        }
    }

    private func materialMatches(_ material: Publish3MFOptions.Material) -> Bool {
        material.settings.contains { $0.matches(search) }
            || material.name.localizedStandardContains(search) || material.type.localizedStandardContains(search)
    }

    private func materialSection(_ material: Publish3MFOptions.Material, matching settings: [Publish3MFOptions.Setting],
                                 required: Bool) -> some View {
        let full = selection?.materials[material.slot]?.full == true
        return Section {
            if !material.name.isEmpty { Text(material.name) }
            if material.isMix {
                Toggle("Enable mix", isOn: materialFlag(material.slot, \.full)).disabled(required)
                if let components = material.components {
                    Text("Includes full presets for filament slots \(components.map { String($0) }.joined(separator: ", ")), including their custom G-code.")
                        .foregroundStyle(.secondary)
                }
            } else {
                Toggle("Include full filament preset", isOn: materialFlag(material.slot, \.full, required: required))
                    .disabled(required)
                if required {
                    Text("Included in full because an enabled mix uses this filament.").foregroundStyle(.secondary)
                }
                if !material.type.isEmpty {
                    Toggle("Include type · \(material.type)", isOn: materialFlag(material.slot, \.publishType, required: full || required))
                        .disabled(full || required)
                }
                if !material.color.isEmpty {
                    Toggle("Include color · \(material.color)", isOn: materialFlag(material.slot, \.publishColor, required: full || required))
                        .disabled(full || required)
                }
                if !full && !required { settingGroups(settings, slot: material.slot) }
            }
        } header: { Text("Filament \(material.slot + 1)") }
    }

    @ViewBuilder
    private func settingGroups(_ settings: [Publish3MFOptions.Setting], slot: Int? = nil) -> some View {
        let groups = Dictionary(grouping: settings, by: \.group)
        ForEach(groups.keys.sorted(), id: \.self) { name in
            if let rows = groups[name] {
                if search.isEmpty {
                    DisclosureGroup(name) { settingRows(rows, slot: slot) }
                } else {
                    Text(name).font(.subheadline).foregroundStyle(.secondary)
                    settingRows(rows, slot: slot)
                }
            }
        }
    }

    private func settingRows(_ rows: [Publish3MFOptions.Setting], slot: Int?) -> some View {
        let keys = Set(rows.map(\.key))
        let allSelected = selectedKeys(slot).isSuperset(of: keys)
        return Group {
            Button(search.isEmpty
                   ? (allSelected ? "Deselect group" : "Select group")
                   : (allSelected ? "Deselect matches" : "Select matches")) {
                changeKeys(keys, slot: slot, include: !allSelected)
            }
            .buttonStyle(.borderless)
            ForEach(rows) { row in
                Toggle(isOn: Binding(get: { selectedKeys(slot).contains(row.key) },
                                     set: { changeKeys([row.key], slot: slot, include: $0) })) {
                    VStack(alignment: .leading) {
                        Text(row.label.isEmpty ? row.key : row.label)
                            .fontWeight(row.dirty ? .semibold : .regular)
                        if !row.value.isEmpty {
                            Text(row.value).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        }
                    }
                }
                if row.isCustomGCode && !row.value.isEmpty {
                    Button("Read custom G-code") { inspectedSetting = row }.buttonStyle(.borderless)
                }
            }
        }
    }

    private func selectedKeys(_ slot: Int?) -> Set<String> {
        if let slot { return selection?.materials[slot]?.keys ?? [] }
        return selection?.keys ?? []
    }

    private func changeKeys(_ keys: Set<String>, slot: Int?, include: Bool) {
        let selected = selectedKeys(slot)
        let updated = include ? selected.union(keys) : selected.subtracting(keys)
        if let slot {
            selection?.materials[slot, default: .init()].keys = updated
        } else {
            selection?.keys = updated
        }
    }

    private func materialFlag(_ slot: Int, _ flag: WritableKeyPath<Publish3MFSelection.Material, Bool>,
                              required: Bool = false) -> Binding<Bool> {
        Binding(get: { required || selection?.materials[slot]?[keyPath: flag] == true },
                set: { selection?.materials[slot, default: .init()][keyPath: flag] = $0 })
    }

    private func requestExport() {
        guard let options, let selection else { return }
        let request = selection.request(options: options)
        guard !request.keys.isEmpty || !request.materials.isEmpty else {
            error = String(localized: "Choose a setting or a filament to include before exporting.")
            return
        }
        if selection.mayContainCustomGCode(options: options) || options.includesPlateCode == true {
            confirmCustomGCode = true
        } else {
            export()
        }
    }

    private func export() {
        guard let options, let selection, Publish3MFSelection.fileStem(fileName) != nil, !writing else { return }
        let name = fileName
        writing = true
        saved = false
        error = nil
        let request = selection.request(options: options)
        Task { @MainActor in
            defer { writing = false }
            if let url = await engine.exportPublished3MF(name: name, request: request) {
                exportURL = url
                showFiles = true
            } else {
                error = engine.lastMessage
            }
        }
    }

    private func clearExport() {
        if let exportURL {
            try? FileManager.default.removeItem(at: exportURL.deletingLastPathComponent())
        }
        exportURL = nil
    }
}
#endif
