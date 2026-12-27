import Foundation

struct Publish3MFOptions: Decodable, Sendable {
    struct Setting: Decodable, Identifiable, Sendable {
        let key: String
        let label: String
        let group: String
        let value: String
        let dirty: Bool

        var id: String { key }
        var scope: Int { group == "Printer" || group.hasPrefix("Printer · ") ? 2 : 0 }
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

enum Publish3MFFilter: Hashable {
    case all, selected, unselected
    func includes(_ checked: Bool) -> Bool {
        self == .all || (self == .selected) == checked
    }
}

struct Publish3MFSelection {
    struct Material: Sendable {
        var keys: Set<String> = []
        var enabled = false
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
            let selected = Self.modifiedKeys(material.settings)
            materials[material.slot] = Material(keys: selected, enabled: !selected.isEmpty)
        }
    }

    mutating func selectAll(_ include: Bool, options: Publish3MFOptions) {
        keys = include ? Set(options.settings.map(\.key)) : []
        for item in options.materials {
            materials[item.slot] = Material(keys: include ? Set(item.settings.map(\.key)) : [],
                enabled: include, full: include && item.isMix,
                publishType: include && !item.type.isEmpty, publishColor: include && !item.color.isEmpty)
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
            guard option.isMix || choice.enabled || required.contains(option.slot) else { return nil }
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
            guard let selected = materials[option.slot], selected.enabled else { return false }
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
    @State private var scope = 2
    @State private var filter: Publish3MFFilter = .all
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
                    settingsSelector(options)
                    settingsContents(options, selection)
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
                                         onDismiss: { showFiles = false }, exportingFiles: [exportURL])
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

    private func settingsSelector(_ options: Publish3MFOptions) -> some View {
        Section {
            Picker("Settings", selection: $scope) {
                Text("Printer").tag(2)
                Text("Filament").tag(1)
                Text("Process").tag(0)
            }
            .pickerStyle(.segmented)
            HStack {
                Button("All") { self.selection?.selectAll(true, options: options) }
                Button("None") { self.selection?.selectAll(false, options: options) }
                Spacer()
                Picker("Filter", selection: $filter) {
                    Text("All settings").tag(Publish3MFFilter.all)
                    Text("Selected").tag(Publish3MFFilter.selected)
                    Text("Unselected").tag(Publish3MFFilter.unselected)
                }.labelsHidden()
            }
            .buttonStyle(.borderless)
            .disabled(writing)
        }
    }

    private func matching(_ rows: [Publish3MFOptions.Setting], in selection: Publish3MFSelection,
                          slot: Int? = nil, required: Bool = false) -> [Publish3MFOptions.Setting] {
        let material = slot.flatMap { selection.materials[$0] }
        return rows.filter { setting in
            let selected = slot == nil ? selection.keys.contains(setting.key) :
                required || (material?.enabled == true && (material?.full == true || material?.keys.contains(setting.key) == true))
            return filter.includes(selected) && (setting.matches(search) || location(setting).group.localizedStandardContains(search))
        }
    }

    private func location(_ setting: Publish3MFOptions.Setting) -> DesktopSettings.Location {
        let base = setting.key.split(separator: "#", maxSplits: 1).first.map(String.init) ?? setting.key
        return DesktopSettings.locations["\(scope):\(base)"] ??
            DesktopSettings.Location(page: "", group: setting.group, order: 10000)
    }

    @ViewBuilder
    private func settingsContents(_ options: Publish3MFOptions, _ selection: Publish3MFSelection) -> some View {
        if scope == 1 {
            let required = selection.requiredComponentSlots(options: options)
            ForEach(options.materials) { material in
                let included = required.contains(material.slot)
                let settings = matching(material.settings, in: selection, slot: material.slot, required: included)
                if search.isEmpty || !settings.isEmpty || materialMatches(material) {
                    materialSection(material, matching: settings, required: included)
                }
            }
        } else {
            let rows = matching(options.settings.filter { $0.scope == scope }, in: selection)
            if rows.isEmpty {
                Text("No matching settings.").foregroundStyle(.secondary)
            } else {
                Section { settingGroups(rows) }
            }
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
                Toggle("Enable filament", isOn: materialFlag(material.slot, \.enabled, required: required)).disabled(required)
            }
            if !material.isMix && (required || selection?.materials[material.slot]?.enabled == true) {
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

    private func groupTitle(_ row: Publish3MFOptions.Setting) -> String {
        let position = location(row)
        return position.page.isEmpty || position.page == position.group ? position.group :
            position.page + " · " + position.group
    }

    private func orderedGroupNames(_ ordered: [Publish3MFOptions.Setting]) -> [String] {
        var seen = Set<String>()
        return ordered.map(groupTitle).filter { seen.insert($0).inserted }
    }

    @ViewBuilder
    private func settingGroups(_ settings: [Publish3MFOptions.Setting], slot: Int? = nil) -> some View {
        let ordered = settings.sorted { location($0).order < location($1).order }
        let groups = Dictionary(grouping: ordered, by: groupTitle)
        ForEach(orderedGroupNames(ordered), id: \.self) { name in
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
