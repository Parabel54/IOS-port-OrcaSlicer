// Official OrcaSlicer process option enums (keys match PrintConfig.cpp).
// Used by process sheet pickers so values always serialize correctly.
// Also: searchable full settings browser over DynamicPrintConfig keys.

import Foundation
import SwiftUI
import UIKit


/// One selectable enum option: official serialize key + human label.
struct ProcessEnumChoice: Identifiable, Hashable {
    var id: String { key }
    let key: String
    let label: String
}

/// One row in the full settings browser (from orca_session_option_*).
struct ConfigOptionEntry: Identifiable, Hashable {
    enum Kind: Int, Hashable {
        case bool = 0
        case int = 1
        case float = 2
        case percent = 3
        case string = 4
        case `enum` = 5
        case other = 6
    }

    var id: String { key }
    let key: String
    let scope: Int
    let mode: Int
    let label: String
    let category: String
    let sidetext: String
    let type: Kind
    var value: String
    let enumChoices: [ProcessEnumChoice]
    var supportsObjectOverride = false
    var supportsPartOverride = false

    var displayCategory: String {
        category.isEmpty ? "Other" : category
    }
}

enum ProcessOptionCatalog {
    /// brim_type — s_keys_map_BrimType
    static let brimType: [ProcessEnumChoice] = [
        .init(key: "auto_brim", label: "Auto brim"),
        .init(key: "brim_ears", label: "Brim ears"),
        .init(key: "outer_only", label: "Outer only"),
        .init(key: "inner_only", label: "Inner only"),
        .init(key: "outer_and_inner", label: "Outer + inner"),
        .init(key: "painted", label: "Painted"),
        .init(key: "no_brim", label: "No brim"),
    ]

    /// support_type — s_keys_map_SupportType
    static let supportType: [ProcessEnumChoice] = [
        .init(key: "normal(auto)", label: "Normal (auto)"),
        .init(key: "tree(auto)", label: "Tree (auto)"),
        .init(key: "normal(manual)", label: "Normal (manual)"),
        .init(key: "tree(manual)", label: "Tree (manual)"),
    ]

    /// wall_generator — PerimeterGeneratorType
    static let wallGenerator: [ProcessEnumChoice] = [
        .init(key: "arachne", label: "Arachne"),
        .init(key: "classic", label: "Classic"),
    ]

    /// seam_position — s_keys_map_SeamPosition
    static let seamPosition: [ProcessEnumChoice] = [
        .init(key: "aligned", label: "Aligned"),
        .init(key: "aligned_back", label: "Aligned back"),
        .init(key: "nearest", label: "Nearest"),
        .init(key: "back", label: "Back"),
        .init(key: "random", label: "Random"),
    ]

    /// ironing_type — NOT a bool; key is ironing_type
    static let ironingType: [ProcessEnumChoice] = [
        .init(key: "no ironing", label: "No ironing"),
        .init(key: "top", label: "Top surfaces"),
        .init(key: "topmost", label: "Topmost only"),
        .init(key: "solid", label: "All solid"),
    ]

    /// sparse_infill_pattern (common subset)
    static let infillPattern: [ProcessEnumChoice] = [
        .init(key: "grid", label: "Grid"),
        .init(key: "line", label: "Line"),
        .init(key: "triangles", label: "Triangles"),
        .init(key: "trihexagon", label: "Tri-hexagon"),
        .init(key: "cubic", label: "Cubic"),
        .init(key: "adaptivecubic", label: "Adaptive cubic"),
        .init(key: "quartercubic", label: "Quarter cubic"),
        .init(key: "supportcubic", label: "Support cubic"),
        .init(key: "lightning", label: "Lightning"),
        .init(key: "gyroid", label: "Gyroid"),
        .init(key: "honeycomb", label: "Honeycomb"),
        .init(key: "3dhoneycomb", label: "3D honeycomb"),
        .init(key: "hilbertcurve", label: "Hilbert curve"),
        .init(key: "archimedeanchords", label: "Archimedean chords"),
        .init(key: "octagramspiral", label: "Octagram spiral"),
        .init(key: "crosshatch", label: "Cross hatch"),
    ]

    static func label(for key: String, in choices: [ProcessEnumChoice]) -> String {
        choices.first { $0.key == key }?.label ?? key
    }

    /// Match engine value to a known choice key (handles spacing / case quirks).
    static func match(_ raw: String?, in choices: [ProcessEnumChoice], fallback: String) -> String {
        guard let raw, !raw.isEmpty else { return fallback }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if choices.contains(where: { $0.key == t }) { return t }
        if let hit = choices.first(where: { $0.key.caseInsensitiveCompare(t) == .orderedSame }) {
            return hit.key
        }
        // Sometimes serialized with underscores vs spaces
        let norm = t.replacingOccurrences(of: "_", with: " ")
        if let hit = choices.first(where: { $0.key == norm }) { return hit.key }
        return fallback
    }
}

extension OrcaEngine {
    /// First scalar of a multi-value option (temps, diameters often "210,210").
    func getOptionFirst(_ key: String) -> String? {
        guard let v = getOption(key) else { return nil }
        let first = v.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? v
        return first.isEmpty ? nil : first
    }

    /// Percent options may serialize as "15%" — strip for text fields.
    func getOptionPercent(_ key: String) -> String? {
        guard let v = getOptionFirst(key) else { return nil }
        return v.replacingOccurrences(of: "%", with: "")
    }

    /// Bool option: true for 1/true/yes.
    func getOptionBool(_ key: String) -> Bool {
        guard let v = getOptionFirst(key)?.lowercased() else { return false }
        return v == "1" || v == "true" || v == "yes" || v == "on"
    }

    /// Set a scalar; for multi-value filament keys write a single-element string.
    func setOptionScalar(_ key: String, value: String) {
        setOption(key, value: value)
    }

    /// Set percent option (accepts "15" or "15%").
    func setOptionPercent(_ key: String, value: String) {
        var v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !v.hasSuffix("%") { v += "%" }
        setOption(key, value: v)
    }

    func setOptionBool(_ key: String, value: Bool) {
        setOption(key, value: value ? "1" : "0")
    }
}

// MARK: - Searchable full settings browser

/// Browse / edit every DynamicPrintConfig key via official serialize strings.
private struct PresetSelectionList: View {
    @ObservedObject var engine: OrcaEngine
    let scope: Int
    var filamentSlot: Int? = nil
    var onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var chosenSource: Int?

    // Allow a completed sync to update the initial tab while the list
    // is open. A user's explicit choice always wins.
    private var source: Int {
        chosenSource ?? (PresetSelection.prefersPersonal(origins: engine.presetOrigins[scope] ?? [:]) ? 0 : 1)
    }

    private var names: [String] {
        scope == 2 ? engine.printerNames : scope == 1 ? engine.filamentNames : engine.processNames
    }
    private var selected: String {
        if let filamentSlot { return engine.filamentSlotName(filamentSlot) }
        return scope == 2 ? engine.selectedPrinter : scope == 1 ? engine.selectedFilament : engine.selectedProcess
    }
    private func origin(_ name: String) -> Int { engine.presetOrigins[scope]?[name] ?? 0 }

    private var pinned: [String] {
        scope == 2 ? PrinterSetupCatalog.pinnedNames(current: selected, saved: engine.savedPrinterName) : []
    }

    private func matchesSearch(_ name: String) -> Bool {
        if scope != 2 { return search.isEmpty || name.localizedCaseInsensitiveContains(search) }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || name.localizedStandardContains(query)
    }

    private func matching(_ group: Int) -> [String] {
        let pinnedNames = Set(pinned)
        let installedOnly = scope == 2 && group == 0 && source == 1 && engine.showsInstalledPrinterVariants
        return names.filter { name in
            guard origin(name) == group && !pinnedNames.contains(name) && matchesSearch(name) else { return false }
            if installedOnly {
                return engine.printerSetupCatalog.isInstalled(preset: name, variants: engine.installedPrinterVariants)
            }
            return true
        }
    }

    var body: some View {
        List {
            Picker("Preset source", selection: Binding(get: { source }, set: { chosenSource = $0 })) {
                Text("My presets").tag(0)
                if scope == 2 && engine.showsInstalledPrinterVariants {
                    Text("Installed").tag(1)
                } else {
                    Text("System").tag(1)
                }
                Text("All").tag(2)
            }.pickerStyle(.segmented)
            if scope != 2 {
                Toggle("Compatible with selected printer", isOn: Binding(
                    get: { engine.compatibleOnly }, set: { engine.setCompatibleOnly($0) }))
            }
            let visiblePinned = pinned.filter(matchesSearch)
            if !visiblePinned.isEmpty {
                Section("Current and saved printers") {
                    ForEach(visiblePinned, id: \.self) { name in
                        presetRow(name, enabled: names.contains(name))
                    }
                }
            }
            ForEach([2, 1, 0], id: \.self) { group in
                if source == 2 || (source == 0 && group > 0) || (source == 1 && group == 0) {
                    let rows = matching(group)
                    if !rows.isEmpty {
                        Section(group == 2 ? "Orca Cloud" : group == 1 ? "User presets" : "System presets") {
                            ForEach(rows, id: \.self) { name in presetRow(name) }
                        }
                    }
                }
            }
            if source == 0 && !names.contains(where: { origin($0) > 0 }) {
                if scope == 2 {
                    Text("No personal printer presets. Browse system printers in All.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("No personal presets match this printer. Choose System or turn off compatibility filtering.")
                        .foregroundStyle(.secondary)
                }
            }
            if scope == 2 && source == 1 && engine.showsInstalledPrinterVariants && matching(0).isEmpty {
                Text("Choose printer variants in Setup Wizard or use All to browse the full catalog.")
                    .foregroundStyle(.secondary)
            }
        }
        .searchable(text: $search, prompt: "Search presets")
        .navigationTitle("Select preset")
        .alert("Preset selection failed", isPresented: Binding(get: { selectionFailed }, set: { selectionFailed = $0 })) {
            Button("OK", role: .cancel) {}
        } message: { Text(engine.lastMessage) }
    }

    private func presetRow(_ name: String, enabled: Bool = true) -> some View {
        Button {
            if scope == 2 && name == selected {
                dismiss()
                return
            }
            let ok: Bool
            if let filamentSlot { ok = engine.setFilamentSlot(filamentSlot, name: name) }
            else if scope == 2 { ok = engine.selectPrinter(name) }
            else if scope == 1 { ok = engine.selectFilament(name) }
            else { ok = engine.selectProcess(name) }
            if ok { onChanged(); dismiss() } else { selectionFailed = true }
        } label: {
            HStack {
                Text(name)
                Spacer()
                if name == selected { Image(systemName: "checkmark") }
                else if !enabled { Text("Unavailable").foregroundStyle(.secondary) }
            }
        }
        .disabled(!enabled)
    }

    @State private var selectionFailed = false
}

struct ProcessSettingsBrowser: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var engine: OrcaEngine
    var onChanged: (() -> Void)?
    var onClose: (() -> Void)?
    @AppStorage("orca.settings.scope") private var scope = 0
    @AppStorage("orca.settings.visibility") private var mode = 0
    @State private var objectScope = false
    @State private var target: OrcaEngine.OverrideTarget = .object
    @State private var parts: [String] = []
    @State private var ranges: [OrcaEngine.HeightRange] = []
    @State private var showRange = false
    @State private var confirmDelete = false
    @State private var editingRange = -1
    @State private var lowerText = ""
    @State private var upperText = ""
    @State private var rangeError: String?
    @State private var objectDrafts: [String: String] = [:]
    @State private var saveName = ""
    @State private var savePreset = false

    @State private var entries: [ConfigOptionEntry] = []
    @State private var search = ""
    @State private var categoryFilter = ""
    @State private var draftValues: [String: String] = [:]
    @State private var applyError: String?
    @State private var helpEntry: ConfigOptionEntry?
    @State private var isLoading = true

    private let themeBg = Color(red: 0x2D / 255.0, green: 0x2D / 255.0, blue: 0x31 / 255.0)
    private let themePanel = Color(red: 0x36 / 255.0, green: 0x36 / 255.0, blue: 0x3C / 255.0)
    private let themeAccent = Color(red: 0x00 / 255.0, green: 0x96 / 255.0, blue: 0x88 / 255.0)
    private let themeMuted = Color(red: 0xB3 / 255.0, green: 0xB3 / 255.0, blue: 0xB5 / 255.0)
    private let themeText = Color(red: 0xEF / 255.0, green: 0xEF / 255.0, blue: 0xF0 / 255.0)
    private let themeField = Color(red: 0x2D / 255.0, green: 0x2D / 255.0, blue: 0x31 / 255.0)

    init(engine: OrcaEngine, objects: Bool = false, onClose: (() -> Void)? = nil, onChanged: (() -> Void)? = nil) {
        self.engine = engine
        self.onChanged = onChanged
        self.onClose = onClose
        _objectScope = State(initialValue: objects)
    }

    private var activeScope: Int { objectScope ? 0 : scope }
    private var initialCategory: String {
        objectScope ? DesktopSettings.objectShortcutPage : DesktopSettings.pages[activeScope]?.first ?? ""
    }

    private var scopedEntries: [ConfigOptionEntry] {
        entries.filter { entry in
            guard entry.scope == activeScope && entry.mode <= mode else { return false }
            guard objectScope else { return true }
            guard entry.key != "extruder" else { return false }
            switch target {
            case .object: return entry.supportsObjectOverride
            case .part: return entry.supportsPartOverride
            case .range: return entry.supportsPartOverride || entry.key == "layer_height"
            }
        }.map { entry in
            guard objectScope else { return entry }
            var result = entry
            let index = engine.selectedObjectIndex
            result.value = engine.getObjectOption(index: index, key: entry.key, target: target)
                ?? (target == .object ? nil : engine.getObjectOption(index: index, key: entry.key))
                ?? entry.value
            return result
        }
    }

    private var categories: [String] {
        let scoped = scopedEntries
        let pages = Set(scoped.map { DesktopSettings.location($0).page }).sorted {
            let a = DesktopSettings.pageOrder($0, scope: activeScope), b = DesktopSettings.pageOrder($1, scope: activeScope)
            return a == b ? $0.localizedStandardCompare($1) == .orderedAscending : a < b
        }
        if objectScope && scoped.contains(where: { DesktopSettings.objectShortcut($0) != nil }) {
            return [DesktopSettings.objectShortcutPage] + pages
        }
        return pages
    }

    private func displayedLocation(_ entry: ConfigOptionEntry) -> DesktopSettings.Location {
        if objectScope, categoryFilter == DesktopSettings.objectShortcutPage,
           let shortcut = DesktopSettings.objectShortcut(entry) {
            return shortcut
        }
        return DesktopSettings.location(entry)
    }

    private var filtered: [ConfigOptionEntry] {
        var list = scopedEntries
        if !categoryFilter.isEmpty {
            list = list.filter { displayedLocation($0).page == categoryFilter }
        }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            list = list.filter {
                $0.key.lowercased().contains(q)
                    || $0.label.lowercased().contains(q)
                    || $0.category.lowercased().contains(q)
                    || displayedLocation($0).page.lowercased().contains(q)
                    || displayedLocation($0).group.lowercased().contains(q)
                    || $0.value.lowercased().contains(q)
            }
        }
        return list
    }

    private var grouped: [(String, [ConfigOptionEntry])] {
        let ordered = filtered.sorted {
            let a = displayedLocation($0), b = displayedLocation($1)
            let pa = DesktopSettings.pageOrder(a.page, scope: activeScope), pb = DesktopSettings.pageOrder(b.page, scope: activeScope)
            if pa != pb { return pa < pb }
            if a.order != b.order { return a.order < b.order }
            return $0.label == $1.label ? $0.key < $1.key : $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
        var groups: [(String, [ConfigOptionEntry])] = []
        for entry in ordered {
            let place = displayedLocation(entry)
            let title = place.group.isEmpty ? place.page : place.page + " · " + place.group
            if let index = groups.firstIndex(where: { $0.0 == title }) { groups[index].1.append(entry) }
            else { groups.append((title, [entry])) }
        }
        return groups
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Settings target", selection: $objectScope) {
                    Text("Global").tag(false)
                    Text("Objects").tag(true)
                }.pickerStyle(.segmented).padding(8)
                if objectScope { objectSettings }
                else {
                Picker("Settings scope", selection: $scope) {
                    Text("Printer").tag(2)
                    Text("Filament").tag(1)
                    Text("Process").tag(0)
                }.pickerStyle(.segmented).padding(8)
                Picker("Setting visibility", selection: $mode) {
                    Text("Basic").tag(0)
                    Text("Advanced").tag(1)
                    Text("Expert").tag(2)
                }.pickerStyle(.segmented).padding(.horizontal, 8)
                presetSelector
                if isLoading {
                    ProgressView("Loading options…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .foregroundStyle(themeMuted)
                } else {
                    categoryPicker
                    if let applyError {
                        Text(applyError)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(red: 0xBB / 255.0, green: 0x2A / 255.0, blue: 0x3A / 255.0))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(themePanel)
                    }
                    List {
                        if scope == 1 { projectFilaments }
                        ForEach(grouped, id: \.0) { cat, rows in
                            Section(cat) {
                                ForEach(rows) { entry in
                                    if entry.key == "post_process" {
                                        NavigationLink("Post-processing plugins") { NativeProcessingPanel(engine: engine) }
                                    } else { optionRow(entry) }
                                }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
                }
            }
            .background(themeBg)
            .searchable(text: $search, prompt: "Search key, label, value")
            .navigationTitle("Print settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if let onClose { Button("Done", action: onClose) }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !objectScope {
                        Button("Save preset…") {
                            switch scope {
                            case 2:
                                let printer = engine.selectedPrinter
                                saveName = engine.presetOrigins[2]?[printer] == 0 ?
                                    String(localized: "\(printer) Copy") : printer
                            case 1: saveName = engine.selectedFilament
                            default: saveName = engine.selectedProcess
                            }
                            savePreset = true
                        }
                        .disabled(engine.sessionBusy || engine.sliceRunning || engine.presetsLoading ||
                                  (scope == 2 && !engine.presetsLoaded))
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button("Reload") { reload() }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .foregroundStyle(themeAccent)
                }
            }
            .preferredColorScheme(.dark)
            .tint(themeAccent)
            .onAppear { categoryFilter = initialCategory; reload() }
            .onChange(of: scope) { _ in categoryFilter = initialCategory }
            .onChange(of: objectScope) { _ in
                categoryFilter = initialCategory
                if objectScope { openObjectSettings() }
            }
            .onChange(of: target) { _ in objectDrafts.removeAll(); applyError = nil }
            .onChange(of: engine.selectedObjectIndex) { _ in refreshTargets() }
            .onChange(of: engine.meshRevision) { _ in if objectScope { refreshTargets() } }
            .sheet(isPresented: $showRange) { rangeEditor }
            .onChange(of: engine.selectedPrinter) { _ in reload() }
            .onChange(of: engine.selectedFilament) { _ in reload() }
            .onChange(of: engine.selectedProcess) { _ in reload() }
            .sheet(item: $helpEntry) { entry in
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            Text(entry.label).font(.title2.weight(.semibold))
                            Text(engine.optionHelp(entry.key) ?? "This setting has no additional description.")
                                .textSelection(.enabled)
                            if objectScope {
                                Text("Changes apply only to the selected object, part or height range.").font(.callout).foregroundStyle(.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding()
                    }
                    .navigationTitle("Setting help").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { helpEntry = nil } } }
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .alert("Save preset as", isPresented: $savePreset) {
                TextField("Preset name", text: $saveName)
                Button("Save") {
                    let ok: Bool
                    switch scope {
                    case 2: ok = engine.saveUserPrinter(name: saveName)
                    case 1: ok = engine.saveUserFilament(name: saveName)
                    default: ok = engine.saveUserProcess(name: saveName)
                    }
                    let message = engine.lastMessage
                    reload()
                    if ok { onChanged?() } else { applyError = message }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func colorValue(_ hex: String) -> Color {
        Color(uiColor: FilamentColor.uiColor(hex))
    }

    private func colorHex(_ color: Color) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", min(255, max(0, Int((r*255).rounded()))), min(255, max(0, Int((g*255).rounded()))), min(255, max(0, Int((b*255).rounded()))))
    }

    private var projectFilaments: some View {
        Section("Project filaments") {
            ForEach(Array(engine.projectFilamentColors.enumerated()), id: \.offset) { index, hex in
                if engine.physicalFilamentIndices.contains(index) {
                ColorPicker("Filament \(index + 1)", selection: Binding(get: { colorValue(hex) }, set: {
                    if !engine.setProjectFilamentColor(index, hex: colorHex($0)) { applyError = engine.lastMessage }
                }), supportsOpacity: false)
                NavigationLink {
                    PresetSelectionList(engine: engine, scope: 1, filamentSlot: index) { reload(); onChanged?() }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Material preset")
                        Text(engine.filamentSlotName(index)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                } else {
                    NavigationLink {
                        MixedFilamentEditor(engine: engine, slot: index)
                    } label: {
                        HStack {
                            Text("Mixed filament \(index + 1)")
                            Spacer()
                            FilamentSwatch(colors: engine.filamentSwatch(index, colors: engine.projectFilamentColors))
                                .frame(width: 24, height: 24)
                        }
                    }
                }
            }
            Button("Add filament") {
                applyError = engine.addProjectFilament() ? nil : engine.lastMessage
            }
                .disabled(engine.projectFilamentColors.count >= engine.maximumProjectFilaments)
            NavigationLink("Add mixed filament…") { MixedFilamentEditor(engine: engine) }
                .disabled(engine.physicalFilamentIndices.count < 2 || engine.projectFilamentColors.count >= engine.maximumPaintFilaments)
            Text("Project limit: \(engine.maximumProjectFilaments) filaments. Painting and mixed-filament limit: \(engine.maximumPaintFilaments). Available printing colors depend on your printer or manual changes.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var categoryPicker: some View {
        if !categories.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    catChip("All", selected: categoryFilter.isEmpty) { categoryFilter = "" }
                    ForEach(categories, id: \.self) { category in
                        catChip(category, selected: categoryFilter == category) { categoryFilter = category }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .background(themePanel)
        }
    }

    private var resetTitle: LocalizedStringKey {
        return target == .object ? "Use global value" : "Use object value"
    }

    private func settingSource(_ key: String, overridden: Bool) -> LocalizedStringKey {
        if overridden {
            switch target {
            case .object: return "Object override"
            case .part: return "Part override"
            case .range: return "Height range"
            }
        }
        if target != .object && engine.getObjectOption(index: engine.selectedObjectIndex, key: key) != nil {
            return "Using object value"
        }
        return "Using global value"
    }

    private func openObjectSettings() {
        if engine.selectedObjectIndex < 0 && engine.objectNames.count == 1 {
            engine.selectObject(at: 0)
        }
        refreshTargets()
    }

    private func refreshTargets() {
        let index = engine.selectedObjectIndex
        target = .object
        parts = engine.modelPartNames(object: index)
        ranges = engine.heightRanges(object: index)
        objectDrafts.removeAll()
        applyError = nil
    }

    @ViewBuilder
    private var targetPicker: some View {
        Picker("Apply to", selection: $target) {
            Text("Whole object").tag(OrcaEngine.OverrideTarget.object)
            ForEach(parts.indices, id: \.self) { i in
                Text("Part \(i + 1) · \(parts[i])").tag(OrcaEngine.OverrideTarget.part(i))
            }
            ForEach(ranges.indices, id: \.self) { i in
                let range = ranges[i]
                Text("Z \(range.low.formatted())–\(range.high.formatted()) mm")
                    .tag(OrcaEngine.OverrideTarget.range(i))
            }
        }
        .accessibilityIdentifier("settings-override-target")
        if case let .range(index) = target, ranges.indices.contains(index) {
            Button("Edit height range…") { startRangeEdit(index) }
            Button("Delete height range", role: .destructive) { confirmDelete = true }
                .confirmationDialog("Delete this range and its settings?", isPresented: $confirmDelete) {
                    Button("Delete height range", role: .destructive) { changeRange(index, bounds: nil) }
                }
        }
        Button("Add height range…") { startRangeEdit(-1) }
    }

    private func startRangeEdit(_ index: Int) {
        editingRange = index
        let last = ranges.last?.high ?? 0
        let bounds = ranges.indices.contains(index) ? ranges[index] : .init(low: last, high: last + 2)
        let style = FloatingPointFormatStyle<Double>.number.grouping(.never).precision(.fractionLength(0...6))
        lowerText = bounds.low.formatted(style)
        upperText = bounds.high.formatted(style)
        rangeError = nil
        showRange = true
    }

    private func parseHeight(_ input: String) -> Double? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let separator = Locale.current.decimalSeparator ?? "."
        let normalized = text.replacingOccurrences(of: separator, with: ".")
        guard normalized.filter({ $0 == "." }).count <= 1, normalized.allSatisfy({ $0.isNumber || $0 == "." }) else { return nil }
        return Double(normalized) ?? (try? Double(text, format: .number, lenient: false))
    }

    private var rangeEditor: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Start Z (mm)") {
                        TextField("Start height", text: $lowerText).keyboardType(.decimalPad)
                    }
                    LabeledContent("End Z (mm)") {
                        TextField("End height", text: $upperText).keyboardType(.decimalPad)
                    }
                } footer: {
                    Text("Measure from the bottom of the object. Ranges may touch but cannot overlap. A custom variable layer profile takes priority over these layer heights.")
                }.multilineTextAlignment(.trailing)
                if let rangeError { Text(rangeError).foregroundStyle(.red) }
            }
            .navigationTitle("Height range")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showRange = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let low = parseHeight(lowerText),
                              let high = parseHeight(upperText),
                              low.isFinite, high.isFinite, low >= 0, high > low else {
                            rangeError = String(localized: "Enter nonnegative heights with the end above the start.")
                            return
                        }
                        changeRange(editingRange, bounds: .init(low: low, high: high))
                    }
                }
            }
            .disabled(engine.sessionBusy)
        }
        .interactiveDismissDisabled(engine.sessionBusy)
        .presentationDetents([.medium, .large])
    }

    private func changeRange(_ index: Int, bounds: OrcaEngine.HeightRange?) {
        let object = engine.selectedObjectIndex
        Task { @MainActor in
            guard await engine.editMesh(.heightRange(object: object, index: index, bounds: bounds)) else {
                if showRange { rangeError = engine.lastMessage } else { applyError = engine.lastMessage }
                return
            }
            showRange = false
            refreshTargets()
            if let bounds, let newIndex = ranges.firstIndex(of: bounds) { target = .range(newIndex) }
            onChanged?()
        }
    }

    private func applyOverride(_ key: String, value: String?) {
        let object = engine.selectedObjectIndex, selected = target
        Task { @MainActor in
            let ok = await engine.editMesh(.overrideValue(object: object, target: selected, key: key, value: value))
            guard object == engine.selectedObjectIndex, selected == target else { return }
            applyError = ok ? nil : engine.lastMessage
            if ok { objectDrafts.removeValue(forKey: key); onChanged?() }
        }
    }

    private var objectSettings: some View {
        VStack(spacing: 0) {
            Picker("Setting visibility", selection: $mode) {
                Text("Basic").tag(0)
                Text("Advanced").tag(1)
                Text("Expert").tag(2)
            }.pickerStyle(.segmented).padding(.horizontal, 8)
            categoryPicker
            List {
                Section("Objects on this plate") {
                    if engine.objectNames.isEmpty { Text("Add a model to change its settings.") }
                    else {
                        Picker("Selected object", selection: Binding(get: { engine.selectedObjectIndex }, set: {
                            engine.selectObject(at: $0)
                        })) {
                            if engine.selectedObjectIndex < 0 { Text("Select an object").tag(-1) }
                            ForEach(Array(engine.objectNames.enumerated()), id: \.offset) { index, name in
                                Text(name).tag(index)
                            }
                        }.accessibilityIdentifier("settings-selected-object")
                    }
                }
                if engine.objectNames.indices.contains(engine.selectedObjectIndex) {
                    Section {
                        targetPicker
                        Picker("Filament", selection: Binding(get: {
                            Int(engine.getObjectOption(index: engine.selectedObjectIndex, key: "extruder", target: target) ?? "0") ?? 0
                        }, set: {
                            apply("extruder", value: String($0))
                        })) {
                            Text(target == .object ? "Use global" : "Use object").tag(0)
                            ForEach(0..<engine.projectFilamentColors.count, id: \.self) { Text("Filament \($0 + 1)").tag($0 + 1) }
                        }
                    } footer: {
                        Text("Parts and height ranges inherit object settings. Save the project as 3MF to keep your changes.")
                    }
                    ForEach(grouped, id: \.0) { title, rows in
                        Section(title) { ForEach(rows) { entry in optionRow(entry) } }
                    }
                    if grouped.isEmpty { Text("No object settings match this search and visibility level.").foregroundStyle(.secondary) }
                }
                if let applyError { Text(applyError).foregroundStyle(.red) }
            }.scrollContentBackground(.hidden)
        }
        .disabled(engine.sessionBusy || engine.sliceRunning || engine.presetsLoading)
    }

    private func draftValue(_ entry: ConfigOptionEntry) -> String {
        (objectScope ? objectDrafts[entry.key] : draftValues[entry.key]) ?? entry.value
    }

    private func setDraft(_ key: String, value: String) {
        if objectScope { objectDrafts[key] = value }
        else { draftValues[key] = value }
    }

    private var presetSelector: some View {
        let selected = scope == 2 ? engine.selectedPrinter : scope == 1 ? engine.selectedFilament : engine.selectedProcess
        return NavigationLink {
            PresetSelectionList(engine: engine, scope: scope) {
                reload()
                onChanged?()
            }
        } label: {
            HStack {
                Image(systemName: "slider.horizontal.3")
                Text(selected.isEmpty ? "Select preset" : selected).lineLimit(2)
                Spacer()
                Image(systemName: "chevron.right")
            }.font(.subheadline).frame(minHeight: 44).padding(.horizontal, 12)
        }.disabled(engine.presetsLoading)
    }

    private func catChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(selected ? themeAccent.opacity(0.25) : themeField)
                .foregroundStyle(selected ? themeAccent : themeMuted)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func optionLabel(_ entry: ConfigOptionEntry) -> some View {
        Text(entry.label).font(.system(size: 14, weight: .semibold))
            .foregroundStyle(themeText).lineLimit(3)
    }

    private func helpButton(_ entry: ConfigOptionEntry) -> some View {
        Button { helpEntry = entry } label: {
            Image(systemName: "questionmark.circle").frame(width: 44, height: 44)
        }.accessibilityLabel("Help for " + entry.label)
    }

    private func optionRow(_ entry: ConfigOptionEntry) -> some View {
        let inline = !dynamicTypeSize.isAccessibilitySize &&
            entry.type != .string && entry.type != .other && entry.value.count <= 24
        return VStack(alignment: .leading, spacing: 4) {
            if inline {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        optionLabel(entry).frame(minWidth: 80, alignment: .leading)
                        Spacer(minLength: 0)
                        optionValue(entry, inline: true).frame(width: 150)
                        helpButton(entry)
                    }
                    stackedOption(entry)
                }
            } else { stackedOption(entry) }
            if objectScope {
                let overridden = engine.getObjectOption(index: engine.selectedObjectIndex, key: entry.key, target: target) != nil
                HStack {
                    Text(settingSource(entry.key, overridden: overridden)).font(.caption).foregroundStyle(themeMuted)
                    Spacer()
                    if overridden {
                        Button(resetTitle) { applyOverride(entry.key, value: nil) }.font(.caption)
                    }
                }
            }
            if mode == 2 {
                Text(entry.key)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(themeMuted)
                    .lineLimit(1)
            }
        }
        // Independent controls must not inherit List's row-wide button action.
        .buttonStyle(.borderless)
        .padding(.vertical, 2)
        .listRowBackground(themePanel)
    }

    private func stackedOption(_ entry: ConfigOptionEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                optionLabel(entry)
                Spacer()
                helpButton(entry)
            }
            optionValue(entry, inline: false)
        }
    }

    @ViewBuilder
    private func optionValue(_ entry: ConfigOptionEntry, inline: Bool) -> some View {
        HStack(spacing: 4) {
            valueControl(entry, inline: inline)
            if !entry.sidetext.isEmpty {
                Text(entry.sidetext).font(.system(size: 11)).foregroundStyle(themeMuted)
            }
        }
    }

    @ViewBuilder
    private func valueControl(_ entry: ConfigOptionEntry, inline: Bool) -> some View {
        if entry.key == "default_filament_colour" {
            ColorPicker("Default color", selection: Binding(get: {
                colorValue(draftValue(entry))
            }, set: { color in
                let hex = colorHex(color)
                apply(entry.key, value: hex)
                _ = engine.setProjectFilamentColor(0, hex: hex)
            }), supportsOpacity: false)
            .labelsHidden().accessibilityLabel(entry.label)
        } else {
            switch entry.type {
            case .bool where entry.value.contains(",") || entry.value.contains(";") || entry.value == "nil":
                // Vector and nullable values must not be collapsed by a single
                // toggle: each entry can belong to a different extruder.
                scalarEditor(entry, inline: inline)
            case .bool:
                Toggle(isOn: Binding(
                    get: {
                        let v = draftValue(entry).lowercased()
                        return v == "1" || v == "true" || v == "yes" || v == "on"
                    },
                    set: { apply(entry.key, value: $0 ? "1" : "0") }
                )) { Text(entry.label) }
                .labelsHidden()
                .accessibilityLabel(Text(entry.label))
                .tint(themeAccent)
            case .enum:
                // Defer native enum materialization until the row is displayed.
                let choices = entry.enumChoices.isEmpty ? engine.enumChoices(for: entry.key) : entry.enumChoices
                if !choices.isEmpty && !entry.value.contains(",") && !entry.value.contains(";") {
                    let matched = ProcessOptionCatalog.match(draftValue(entry), in: choices, fallback: choices[0].key)
                    Picker(entry.label, selection: Binding(
                        get: { matched },
                        set: { apply(entry.key, value: $0) }
                    )) {
                        ForEach(choices) { choice in Text(choice.label).tag(choice.key) }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .accessibilityLabel(Text(entry.label))
                    .tint(themeAccent)
                } else { scalarEditor(entry, inline: inline) }
            default:
                scalarEditor(entry, inline: inline)
            }
        }
    }

    private func scalarEditor(_ entry: ConfigOptionEntry, inline: Bool) -> some View {
        let draft = Binding<String>(
            get: { draftValue(entry) },
            set: { setDraft(entry.key, value: $0) }
        )
        return HStack(spacing: 8) {
            TextField(entry.label, text: draft, axis: .vertical)
                .lineLimit(inline ? 1...1 : 1...8)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(themeText)
                .padding(8)
                .background(themeField)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            Button("Apply") {
                apply(entry.key, value: draftValue(entry))
            }
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(themeAccent)
        }
    }

    private func apply(_ key: String, value: String) {
        if objectScope {
            applyOverride(key, value: value)
            return
        }
        let ok = engine.applyConfigOption(key: key, value: value)
        if ok {
            applyError = nil
            if scope == 0 && engine.userProcessNames.contains(engine.selectedProcess) {
                if !engine.saveUserProcess(name: engine.selectedProcess) { applyError = engine.lastMessage }
            } else if scope == 1 && engine.userFilamentNames.contains(engine.selectedFilament) {
                if !engine.saveUserFilament(name: engine.selectedFilament) { applyError = engine.lastMessage }
            }
            draftValues[key] = value
            if let idx = entries.firstIndex(where: { $0.key == key }) {
                entries[idx].value = value
            }
            onChanged?()
        } else {
            applyError = engine.lastMessage
        }
    }

    private func reload() {
        if objectScope { openObjectSettings() }
        isLoading = true
        applyError = nil
        // Session C ABI is not thread-safe; snapshot on main (hundreds of keys is fine).
        let snap = engine.allConfigOptions()
        var drafts: [String: String] = [:]
        for e in snap { drafts[e.key] = e.value }
        entries = snap
        draftValues = drafts
        isLoading = false
    }
}

// Uses the same component/percentage and linear-gradient fields as desktop's
// MixedFilamentDialog; color blending and sublayer scheduling remain native C++.
private struct MixedGradientCurveEditor: View {
    let engine: OrcaEngine
    @Binding var curve: String
    let first: Int
    let second: Int
    let start: Double
    let end: Double
    @Environment(\.dismiss) private var dismiss
    @State private var points: [OrcaEngine.GradientAnchor] = []
    @State private var originalPoints: [OrcaEngine.GradientAnchor] = []
    @State private var samples: [Double] = []
    @State private var selected = 0
    @State private var component = 0
    @State private var dragOrigin: OrcaEngine.GradientAnchor?
    @State private var loaded = false
    @State private var error: String?

    var body: some View {
        Form {
            Section("Blend along height") {
                Picker("Edit color", selection: $component) {
                    Text("Filament \(first + 1)").tag(0)
                    Text("Filament \(second + 1)").tag(1)
                }.pickerStyle(.segmented)
                chart.frame(height: 220)
                HStack { Text("Bottom"); Spacer(); Text("Top") }.font(.caption)
                Text("Drag a point to change the blend. The other filament fills the remaining share.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Add point") { addPoint() }.disabled(points.count < 2)
            }
            if points.indices.contains(selected) { pointControls }
            Section {
                Button("Reverse blend") {
                    for index in points.indices {
                        let bounds = engine.mixedGradientBounds
                        points[index].y = min(bounds.upperBound, max(bounds.lowerBound, 1 - points[index].y))
                        points[index].incoming = points[index].incoming.map { -$0 }
                        points[index].outgoing = points[index].outgoing.map { -$0 }
                    }
                    refreshSamples()
                }
                Button("Reset to linear") {
                    let bounds = engine.mixedGradientBounds
                    points = [.init(x: 0, y: min(bounds.upperBound, max(bounds.lowerBound, start))),
                              .init(x: 1, y: min(bounds.upperBound, max(bounds.lowerBound, end)))]
                    selected = 0; refreshSamples()
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("Blend curve")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Use curve") {
                    // Merely opening an imported curve must not reserialize it.
                    if points != originalPoints || curve.isEmpty {
                        guard let encoded = engine.gradientCurveString(points) else {
                            error = "Choose distinct points and finite slopes."; return
                        }
                        if curve.isEmpty || encoded != engine.gradientCurveString(originalPoints) { curve = encoded }
                    }
                    dismiss()
                }.disabled(points.count < 2)
            }
        }
        .onAppear {
            guard !loaded else { return }; loaded = true
            guard let value = engine.gradientCurve(curve) else {
                error = "Cannot read this blend curve."; return
            }
            points = value.points; originalPoints = points; samples = value.samples
        }
    }

    private var selectedShare: Double { component == 0 ? points[selected].y : 1 - points[selected].y }

    private var pointControls: some View {
        Section("Point \(selected + 1) of \(points.count)") {
            Stepper("Select point", value: $selected, in: 0...(points.count - 1))
            Text("Height: \(points[selected].x.formatted(.percent.precision(.fractionLength(0...2))))")
            if selected > 0 && selected < points.count - 1 {
                let lower = points[selected - 1].x + 0.0001
                let upper = points[selected + 1].x - 0.0001
                if lower < upper {
                    Slider(value: Binding(get: { points[selected].x }, set: {
                        movePoint(selected, x: $0, share: selectedShare)
                    }), in: lower...upper)
                }
            }
            Text("Filament \(component == 0 ? first + 1 : second + 1): \(selectedShare.formatted(.percent.precision(.fractionLength(0...2))))")
            Slider(value: Binding(get: { selectedShare }, set: {
                movePoint(selected, x: points[selected].x, share: $0)
            }), in: engine.mixedGradientBounds)
            DisclosureGroup("Curve tangents") {
                Toggle("Automatic smoothing", isOn: Binding(
                    get: { points[selected].incoming == nil && points[selected].outgoing == nil },
                    set: { automatic in
                        points[selected].incoming = automatic ? nil : 0
                        points[selected].outgoing = automatic ? nil : 0
                        refreshSamples()
                    }))
                if points[selected].incoming != nil || points[selected].outgoing != nil {
                    LabeledContent("Incoming slope") {
                        TextField("Slope", value: tangent(incoming: true), format: .number)
                            .keyboardType(.numbersAndPunctuation).multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Outgoing slope") {
                        TextField("Slope", value: tangent(incoming: false), format: .number)
                            .keyboardType(.numbersAndPunctuation).multilineTextAlignment(.trailing)
                    }
                }
                Text("Automatic smoothing uses Orca's native curve. Moving a point restores its automatic tangents.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if selected > 0 && selected < points.count - 1 {
                Button("Remove point", role: .destructive) {
                    points.remove(at: selected); selected = min(selected, points.count - 1); refreshSamples()
                }
            }
        }
    }

    private var chart: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - 44)
            let height = max(1, geometry.size.height - 44)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08))
                ForEach(0..<2, id: \.self) { index in
                    Path { path in
                        for (offset, share) in samples.enumerated() {
                            let y = index == 0 ? share : 1 - share
                            let point = CGPoint(x: 22 + Double(offset) / Double(max(1, samples.count - 1)) * width,
                                                y: 22 + (1 - y) * height)
                            if offset == 0 { path.move(to: point) } else { path.addLine(to: point) }
                        }
                    }.stroke(color(index), style: StrokeStyle(lineWidth: index == component ? 3 : 1,
                                                             dash: index == component ? [] : [4, 3]))
                }
                ForEach(points.indices, id: \.self) { index in
                    let share = component == 0 ? points[index].y : 1 - points[index].y
                    Circle().fill(color(component))
                        .frame(width: index == selected ? 14 : 10, height: index == selected ? 14 : 10)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                        .position(x: 22 + points[index].x * width, y: 22 + (1 - share) * height)
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("blend-curve"))
                            .onChanged { value in
                                selected = index
                                if dragOrigin == nil { dragOrigin = points[index] }
                                guard let origin = dragOrigin,
                                      abs(value.translation.width) + abs(value.translation.height) > 1 else { return }
                                let originalShare = component == 0 ? origin.y : 1 - origin.y
                                movePoint(index, x: origin.x + value.translation.width / width,
                                          share: originalShare - value.translation.height / height)
                            }.onEnded { _ in dragOrigin = nil })
                        .accessibilityLabel("Blend point \(index + 1)")
                        .accessibilityAddTraits(index == selected ? .isSelected : [])
                        .accessibilityAction { selected = index }
                }
            }.coordinateSpace(name: "blend-curve")
        }
    }

    private func color(_ component: Int) -> Color {
        let slot = component == 0 ? first : second
        guard engine.projectFilamentColors.indices.contains(slot) else { return .accentColor }
        return Color(uiColor: FilamentColor.uiColor(engine.projectFilamentColors[slot]))
    }

    private func tangent(incoming: Bool) -> Binding<Double> {
        Binding(get: {
            let value = incoming ? points[selected].incoming : points[selected].outgoing
            return (component == 0 ? 1 : -1) * (value ?? 0)
        }, set: { value in
            let stored = (component == 0 ? 1 : -1) * value
            if incoming { points[selected].incoming = stored } else { points[selected].outgoing = stored }
            refreshSamples()
        })
    }

    private func movePoint(_ index: Int, x: Double, share: Double) {
        var point = points[index]
        if index > 0 && index < points.count - 1 {
            let lower = points[index - 1].x + 0.0001, upper = points[index + 1].x - 0.0001
            if lower <= upper { point.x = min(upper, max(lower, x)) }
        }
        let stored = component == 0 ? share : 1 - share
        point.y = min(engine.mixedGradientBounds.upperBound, max(engine.mixedGradientBounds.lowerBound, stored))
        guard point.x != points[index].x || point.y != points[index].y else { return }
        point.incoming = nil; point.outgoing = nil
        points[index] = point; refreshSamples()
    }

    private func addPoint() {
        guard let left = points.indices.dropLast().max(by: {
            points[$0 + 1].x - points[$0].x < points[$1 + 1].x - points[$1].x
        }), points[left + 1].x - points[left].x >= 0.0002,
        let encoded = engine.gradientCurveString(points) else { return }
        let x = (points[left].x + points[left + 1].x) / 2
        guard let y = engine.gradientCurveSample(encoded, at: x) else { return }
        points.insert(.init(x: x, y: y), at: left + 1); selected = left + 1; refreshSamples()
    }

    private func refreshSamples() {
        guard let encoded = engine.gradientCurveString(points), let value = engine.gradientCurve(encoded) else {
            error = "Choose distinct points and finite slopes."; return
        }
        error = nil; samples = value.samples
    }
}

struct FilamentSwatch: View {
    let colors: [String]

    var body: some View {
        let palette = colors.map { Color(uiColor: FilamentColor.uiColor($0)) }
        ZStack {
            if palette.count > 1 {
                LinearGradient(colors: palette, startPoint: .bottom, endPoint: .top)
            } else {
                palette.first ?? Color.secondary.opacity(0.2)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.15)) }
        .accessibilityHidden(true)
    }
}

struct MixedFilamentEditor: View {
    @ObservedObject var engine: OrcaEngine
    var slot: Int? = nil
    var onAdded: ((Int) -> Void)? = nil
    @State private var original: OrcaEngine.MixedFilamentInfo?
    @State private var initialRatios: [Int] = []
    @State private var loaded = false
    @Environment(\.dismiss) private var dismiss
    @State private var count = 2
    @State private var first = 0
    @State private var second = 1
    @State private var third = 2
    @State private var firstRatio = 50.0
    @State private var secondRatio = 25.0
    @State private var gradient = false
    @State private var gradientStart = 0.9
    @State private var gradientEnd = 0.1
    @State private var useCurve = false
    @State private var curve = ""
    @State private var perPart = false
    @State private var error: String?
    @State private var liveSwatch: [String] = []

    init(engine: OrcaEngine, slot: Int? = nil, onAdded: ((Int) -> Void)? = nil) {
        self.engine = engine
        self.slot = slot
        self.onAdded = onAdded
    }

    private struct SwatchInput: Equatable, Sendable {
        let colors: [String]
        let weights: [Int]
        let range: String?
        let curve: String
    }

    private var components: [Int] { count == 2 ? [first, second] : [first, second, third] }
    private var proportions: [Int] {
        count == 2 ? [Int(firstRatio), 100 - Int(firstRatio)] :
            [Int(firstRatio), Int(secondRatio), 100 - Int(firstRatio) - Int(secondRatio)]
    }

    private var swatchInput: SwatchInput? {
        let colors = engine.projectFilamentColors
        guard Set(components).count == count, components.allSatisfy({ colors.indices.contains($0) }) else { return nil }
        let weights: [Int]
        if let original, proportions == initialRatios {
            weights = original.ratios.map { max(1, Int(($0 * 1_000_000).rounded())) }
        } else {
            weights = proportions
        }
        let range = count == 2 && gradient
            ? String(format: "%.12g,%.12g", locale: Locale(identifier: "en_US_POSIX"), gradientStart, gradientEnd) : nil
        return SwatchInput(colors: components.map { colors[$0] }, weights: weights, range: range, curve: useCurve ? curve : "")
    }

    var body: some View {
        Form {
            Section {
                Text("Mix two or three filaments using Orca's sublayer color mixing. Components must use the same material type.")
                Picker("Components", selection: $count) {
                    Text("Two colors").tag(2)
                    if engine.physicalFilamentIndices.count >= 3 { Text("Three colors").tag(3) }
                }
                Group {
                    component("First filament", selection: $first)
                    component("Second filament", selection: $second)
                    if count == 3 { component("Third filament", selection: $third) }
                }
                if slot != nil { Text("Painting assignments stay attached to this mix.").font(.caption).foregroundStyle(.secondary) }
            }
            Section("Mix proportions") {
                if !liveSwatch.isEmpty {
                    LabeledContent("Mixed color") { FilamentSwatch(colors: liveSwatch).frame(width: 72, height: 40) }
                }
                if slot != nil { Text("Unchanged imported proportions keep their original precision.").font(.caption).foregroundStyle(.secondary) }
                Text("First: \(Int(firstRatio))%")
                Slider(value: $firstRatio, in: 1...Double(count == 2 ? 99 : 98), step: 1)
                if count == 3 {
                    Text("Second: \(Int(secondRatio))%")
                    Slider(value: $secondRatio, in: 1...max(1, 99-firstRatio), step: 1)
                    Text("Third: \(100-Int(firstRatio)-Int(secondRatio))%")
                } else { Text("Second: \(100-Int(firstRatio))%") }
            }
            if count == 2 { gradientControls }
            else { Text("Height gradients are available for two-color mixes.").font(.caption).foregroundStyle(.secondary) }
            if let error { Text(error).foregroundStyle(.red) }
            Button(slot == nil ? "Add mixed filament" : "Save changes") {
                let ratios = proportions
                let ok: Bool
                if let slot, let original {
                    let componentsChanged = components.map { $0 + 1 } != original.components
                    let effectiveGradient = count == 2 && gradient
                    let ends = original.range.split(separator: ",").compactMap { Double($0) }
                    let rangeChanged = gradientStart != (ends.count == 2 ? ends[0] : engine.mixedGradientBounds.upperBound) ||
                        gradientEnd != (ends.count == 2 ? ends[1] : engine.mixedGradientBounds.lowerBound)
                    let curve = useCurve ? self.curve : ""
                    let gradientChanged = effectiveGradient != original.gradient || rangeChanged || curve != original.curve ||
                        effectiveGradient && perPart != original.perPart
                    let range = !rangeChanged ? original.range :
                        String(format: "%.12g,%.12g", locale: Locale(identifier: "en_US_POSIX"), gradientStart, gradientEnd)
                    let edit = OrcaEngine.MixedGradientEdit(enabled: effectiveGradient, range: range, curve: curve, perPart: perPart)
                    if !componentsChanged && ratios == initialRatios && !gradientChanged { dismiss(); return }
                    ok = engine.updateMixedFilament(slot, components: componentsChanged ? components : nil,
                        ratios: ratios == initialRatios ? [] : ratios,
                        gradientMode: -1, perPart: perPart, gradientEdit: gradientChanged ? edit : nil)
                } else {
                    let edit = OrcaEngine.MixedGradientEdit(enabled: count == 2 && gradient,
                        range: String(format: "%.12g,%.12g", locale: Locale(identifier: "en_US_POSIX"), gradientStart, gradientEnd),
                        curve: count == 2 && useCurve ? curve : "", perPart: perPart)
                    ok = engine.addMixedFilament(components: components, ratios: ratios,
                        gradient: count == 2 && gradient, reverse: false, perPart: perPart, gradientEdit: edit)
                }
                if ok {
                    if slot == nil { onAdded?(engine.projectFilamentColors.count - 1) }
                    dismiss()
                } else { error = engine.lastMessage }
            }.disabled(slot == nil ? engine.projectFilamentColors.count >= engine.maximumPaintFilaments : original == nil)
        }
        .navigationTitle("Mixed filament")
        .task(id: swatchInput) {
            guard let input = swatchInput else { liveSwatch = []; return }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            let colors = await Task.detached(priority: .userInitiated) {
                OrcaEngine.previewMixedFilamentSwatch(colors: input.colors, weights: input.weights,
                    range: input.range, curve: input.curve)
            }.value
            if !Task.isCancelled { liveSwatch = colors }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let slot {
                guard let info = engine.mixedFilamentInfo(slot) else { error = engine.lastMessage; return }
                guard (2...3).contains(info.components.count), info.components.count == info.ratios.count else {
                    error = "This mix uses unsupported component data."; return
                }
                original = info
                count = info.components.count
                first = info.components[0] - 1; second = info.components[1] - 1
                third = info.components.count == 3 ? info.components[2] - 1 : 0
                firstRatio = max(1, min(Double(count == 2 ? 99 : 98), (info.ratios[0] * 100).rounded()))
                secondRatio = max(1, min(99 - firstRatio, (info.ratios[1] * 100).rounded()))
                initialRatios = count == 2 ? [Int(firstRatio), 100 - Int(firstRatio)] :
                    [Int(firstRatio), Int(secondRatio), 100 - Int(firstRatio) - Int(secondRatio)]
                let ends = info.range.split(separator: ",").compactMap { Double($0) }
                gradientStart = ends.count == 2 ? ends[0] : engine.mixedGradientBounds.upperBound
                gradientEnd = ends.count == 2 ? ends[1] : engine.mixedGradientBounds.lowerBound
                gradient = info.gradient; perPart = info.perPart
                curve = info.curve; useCurve = !info.curve.isEmpty
                return
            }
            gradientStart = engine.mixedGradientBounds.upperBound
            gradientEnd = engine.mixedGradientBounds.lowerBound
            let physical = engine.physicalFilamentIndices
            first = physical.first ?? 0
            second = physical.dropFirst().first ?? 1
            third = physical.dropFirst(2).first ?? 2
        }
        .onChange(of: firstRatio) { _ in
            if count == 3 { secondRatio = max(1, min(secondRatio, 99-firstRatio)) }
        }
        .onChange(of: count) { value in
            if value == 3 {
                if let original, slot != nil, original.components.count == 3,
                   [first, second, third].map({ $0 + 1 }) == original.components,
                   initialRatios.count == 3, Int(firstRatio) == initialRatios[0],
                   Int(secondRatio) == initialRatios[1] { return }
                firstRatio = min(firstRatio, 98)
                secondRatio = max(1, min(secondRatio, 99-firstRatio))
                third = engine.physicalFilamentIndices.first(where: { $0 != first && $0 != second }) ?? third
            }
        }
    }

    private var gradientControls: some View {
        Section("Gradient") {
            Toggle("Blend along height", isOn: $gradient)
            Toggle("Custom curve", isOn: $useCurve)
                .onChange(of: useCurve) { enabled in
                    if enabled && curve.isEmpty {
                        let bounds = engine.mixedGradientBounds
                        curve = engine.gradientCurveString([
                            .init(x: 0, y: min(bounds.upperBound, max(bounds.lowerBound, gradientStart))),
                            .init(x: 1, y: min(bounds.upperBound, max(bounds.lowerBound, gradientEnd)))]) ?? ""
                        if curve.isEmpty { useCurve = false; error = "Cannot create the blend curve." }
                    }
                }
            if useCurve {
                NavigationLink {
                    MixedGradientCurveEditor(engine: engine, curve: $curve, first: first, second: second,
                        start: gradientStart, end: gradientEnd)
                } label: { Label("Edit blend curve", systemImage: "point.topleft.down.to.point.bottomright.curvepath") }
                Text("The curve controls the blend. Turning blending off keeps this curve for later.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if gradient {
                Text("Filament \(first + 1) at bottom: \(gradientStart.formatted(.percent.precision(.fractionLength(0...2))))")
                Slider(value: $gradientStart, in: engine.mixedGradientBounds, step: 0.01)
                Text("Filament \(first + 1) at top: \(gradientEnd.formatted(.percent.precision(.fractionLength(0...2))))")
                Slider(value: $gradientEnd, in: engine.mixedGradientBounds, step: 0.01)
                Button("Reverse direction") {
                    let previous = gradientStart; gradientStart = gradientEnd; gradientEnd = previous
                }
                if !engine.mixedGradientBounds.contains(gradientStart) || !engine.mixedGradientBounds.contains(gradientEnd) {
                    Text("Imported endpoints outside the slider range stay exact until edited.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if gradient { Toggle("Restart for each part", isOn: $perPart) }
        }
    }

    private func component(_ label: String, selection: Binding<Int>) -> some View {
        Picker(label, selection: selection) {
            ForEach(engine.physicalFilamentIndices.filter { index in
                index == selection.wrappedValue || !(count == 2 ? [first, second] : [first, second, third]).contains(index)
            }, id: \.self) { index in
                Text("Filament \(index + 1) · \(engine.filamentSlotName(index))").tag(index)
            }
        }
    }
}

// Generated from desktop settings tabs; regenerate with scripts/generate_ios_settings.py.
enum DesktopSettings {
    struct Location { let page: String; let group: String; let order: Int }
    static func location(_ entry: ConfigOptionEntry) -> Location {
        locations["\(entry.scope):\(entry.key)"] ?? Location(page: entry.displayCategory, group: "Additional settings", order: 10000)
    }
    static func pageOrder(_ page: String, scope: Int) -> Int {
        pages[scope]?.firstIndex(of: page) ?? 10000
    }
    static func objectShortcut(_ entry: ConfigOptionEntry) -> Location? {
        locations["3:\(entry.key)"]
    }
    static let objectShortcutPage = "Frequent"
    static let pages: [Int: [String]] = [
        0: ["Quality", "Strength", "Speed", "Support", "Multimaterial", "Others"],
        1: ["Filament", "Cooling", "Setting Overrides", "Advanced", "Multimaterial", "Dependencies", "Notes"],
        2: ["Basic information", "Machine G-code", "Multimaterial", "Extruder", "Motion ability", "Notes"],
    ]
    static let locations: [String: Location] = [
        "0:layer_height": Location(page: "Quality", group: "Layer height", order: 0),
        "0:initial_layer_print_height": Location(page: "Quality", group: "Layer height", order: 1),
        "0:enable_mixed_color_sublayer": Location(page: "Quality", group: "Layer height", order: 2),
        "0:line_width": Location(page: "Quality", group: "Line width", order: 3),
        "0:initial_layer_line_width": Location(page: "Quality", group: "Line width", order: 4),
        "0:outer_wall_line_width": Location(page: "Quality", group: "Line width", order: 5),
        "0:inner_wall_line_width": Location(page: "Quality", group: "Line width", order: 6),
        "0:top_surface_line_width": Location(page: "Quality", group: "Line width", order: 7),
        "0:sparse_infill_line_width": Location(page: "Quality", group: "Line width", order: 8),
        "0:internal_solid_infill_line_width": Location(page: "Quality", group: "Line width", order: 9),
        "0:support_line_width": Location(page: "Quality", group: "Line width", order: 10),
        "0:bridge_line_width": Location(page: "Quality", group: "Line width", order: 11),
        "0:seam_position": Location(page: "Quality", group: "Seam", order: 12),
        "0:staggered_inner_seams": Location(page: "Quality", group: "Seam", order: 13),
        "0:seam_gap": Location(page: "Quality", group: "Seam", order: 14),
        "0:seam_slope_type": Location(page: "Quality", group: "Seam", order: 15),
        "0:seam_slope_conditional": Location(page: "Quality", group: "Seam", order: 16),
        "0:scarf_angle_threshold": Location(page: "Quality", group: "Seam", order: 17),
        "0:scarf_overhang_threshold": Location(page: "Quality", group: "Seam", order: 18),
        "0:scarf_joint_speed": Location(page: "Quality", group: "Seam", order: 19),
        "0:seam_slope_start_height": Location(page: "Quality", group: "Seam", order: 20),
        "0:seam_slope_entire_loop": Location(page: "Quality", group: "Seam", order: 21),
        "0:seam_slope_min_length": Location(page: "Quality", group: "Seam", order: 22),
        "0:seam_slope_steps": Location(page: "Quality", group: "Seam", order: 23),
        "0:scarf_joint_flow_ratio": Location(page: "Quality", group: "Seam", order: 24),
        "0:seam_slope_inner_walls": Location(page: "Quality", group: "Seam", order: 25),
        "0:role_based_wipe_speed": Location(page: "Quality", group: "Seam", order: 26),
        "0:wipe_speed": Location(page: "Quality", group: "Seam", order: 27),
        "0:wipe_on_loops": Location(page: "Quality", group: "Seam", order: 28),
        "0:wipe_inward": Location(page: "Quality", group: "Seam", order: 29),
        "0:wipe_inward_distance": Location(page: "Quality", group: "Seam", order: 30),
        "0:wipe_before_external_loop": Location(page: "Quality", group: "Seam", order: 31),
        "0:slice_closing_radius": Location(page: "Quality", group: "Precision", order: 32),
        "0:resolution": Location(page: "Quality", group: "Precision", order: 33),
        "0:enable_arc_fitting": Location(page: "Quality", group: "Precision", order: 34),
        "0:xy_hole_compensation": Location(page: "Quality", group: "Precision", order: 35),
        "0:xy_contour_compensation": Location(page: "Quality", group: "Precision", order: 36),
        "0:elefant_foot_compensation": Location(page: "Quality", group: "Precision", order: 37),
        "0:elefant_foot_layers_density": Location(page: "Quality", group: "Precision", order: 38),
        "0:elefant_foot_compensation_layers": Location(page: "Quality", group: "Precision", order: 39),
        "0:precise_outer_wall": Location(page: "Quality", group: "Precision", order: 40),
        "0:precise_z_height": Location(page: "Quality", group: "Precision", order: 41),
        "0:hole_to_polyhole": Location(page: "Quality", group: "Precision", order: 42),
        "0:hole_to_polyhole_threshold": Location(page: "Quality", group: "Precision", order: 43),
        "0:hole_to_polyhole_twisted": Location(page: "Quality", group: "Precision", order: 44),
        "0:hole_to_polyhole_max_edges": Location(page: "Quality", group: "Precision", order: 45),
        "0:ironing_type": Location(page: "Quality", group: "Ironing", order: 46),
        "0:ironing_pattern": Location(page: "Quality", group: "Ironing", order: 47),
        "0:ironing_flow": Location(page: "Quality", group: "Ironing", order: 48),
        "0:ironing_spacing": Location(page: "Quality", group: "Ironing", order: 49),
        "0:ironing_inset": Location(page: "Quality", group: "Ironing", order: 50),
        "0:ironing_angle": Location(page: "Quality", group: "Ironing", order: 51),
        "0:ironing_angle_fixed": Location(page: "Quality", group: "Ironing", order: 52),
        "0:zaa_enabled": Location(page: "Quality", group: "Z contouring", order: 53),
        "0:zaa_minimize_perimeter_height": Location(page: "Quality", group: "Z contouring", order: 54),
        "0:zaa_min_z": Location(page: "Quality", group: "Z contouring", order: 55),
        "0:zaa_dont_alternate_fill_direction": Location(page: "Quality", group: "Z contouring", order: 56),
        "0:wall_generator": Location(page: "Quality", group: "Wall generator", order: 57),
        "0:wall_transition_angle": Location(page: "Quality", group: "Wall generator", order: 58),
        "0:wall_transition_filter_deviation": Location(page: "Quality", group: "Wall generator", order: 59),
        "0:wall_transition_length": Location(page: "Quality", group: "Wall generator", order: 60),
        "0:wall_distribution_count": Location(page: "Quality", group: "Wall generator", order: 61),
        "0:initial_layer_min_bead_width": Location(page: "Quality", group: "Wall generator", order: 62),
        "0:min_bead_width": Location(page: "Quality", group: "Wall generator", order: 63),
        "0:min_feature_size": Location(page: "Quality", group: "Wall generator", order: 64),
        "0:min_length_factor": Location(page: "Quality", group: "Wall generator", order: 65),
        "0:wall_maximum_resolution": Location(page: "Quality", group: "Wall generator", order: 66),
        "0:wall_maximum_deviation": Location(page: "Quality", group: "Wall generator", order: 67),
        "0:wall_sequence": Location(page: "Quality", group: "Walls and surfaces", order: 68),
        "0:is_infill_first": Location(page: "Quality", group: "Walls and surfaces", order: 69),
        "0:wall_direction": Location(page: "Quality", group: "Walls and surfaces", order: 70),
        "0:print_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 71),
        "0:top_solid_infill_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 72),
        "0:bottom_solid_infill_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 73),
        "0:set_other_flow_ratios": Location(page: "Quality", group: "Walls and surfaces", order: 74),
        "0:first_layer_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 75),
        "0:outer_wall_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 76),
        "0:inner_wall_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 77),
        "0:overhang_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 78),
        "0:sparse_infill_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 79),
        "0:internal_solid_infill_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 80),
        "0:gap_fill_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 81),
        "0:support_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 82),
        "0:support_interface_flow_ratio": Location(page: "Quality", group: "Walls and surfaces", order: 83),
        "0:only_one_wall_first_layer": Location(page: "Quality", group: "Walls and surfaces", order: 84),
        "0:only_one_wall_top": Location(page: "Quality", group: "Walls and surfaces", order: 85),
        "0:min_width_top_surface": Location(page: "Quality", group: "Walls and surfaces", order: 86),
        "0:reduce_crossing_wall": Location(page: "Quality", group: "Walls and surfaces", order: 87),
        "0:max_travel_detour_distance": Location(page: "Quality", group: "Walls and surfaces", order: 88),
        "0:small_area_infill_flow_compensation": Location(page: "Quality", group: "Walls and surfaces", order: 89),
        "0:small_area_infill_flow_compensation_model": Location(page: "Quality", group: "Walls and surfaces", order: 90),
        "0:bridge_flow": Location(page: "Quality", group: "Bridging", order: 91),
        "0:internal_bridge_flow": Location(page: "Quality", group: "Bridging", order: 92),
        "0:bridge_density": Location(page: "Quality", group: "Bridging", order: 93),
        "0:internal_bridge_density": Location(page: "Quality", group: "Bridging", order: 94),
        "0:thick_bridges": Location(page: "Quality", group: "Bridging", order: 95),
        "0:thick_internal_bridges": Location(page: "Quality", group: "Bridging", order: 96),
        "0:enable_extra_bridge_layer": Location(page: "Quality", group: "Bridging", order: 97),
        "0:dont_filter_internal_bridges": Location(page: "Quality", group: "Bridging", order: 98),
        "0:counterbore_hole_bridging": Location(page: "Quality", group: "Bridging", order: 99),
        "0:detect_overhang_wall": Location(page: "Quality", group: "Overhangs", order: 100),
        "0:unsupported_wall_last": Location(page: "Quality", group: "Overhangs", order: 101),
        "0:make_overhang_printable": Location(page: "Quality", group: "Overhangs", order: 102),
        "0:make_overhang_printable_angle": Location(page: "Quality", group: "Overhangs", order: 103),
        "0:make_overhang_printable_hole_size": Location(page: "Quality", group: "Overhangs", order: 104),
        "0:extra_perimeters_on_overhangs": Location(page: "Quality", group: "Overhangs", order: 105),
        "0:overhang_reverse": Location(page: "Quality", group: "Overhangs", order: 106),
        "0:overhang_reverse_internal_only": Location(page: "Quality", group: "Overhangs", order: 107),
        "0:overhang_reverse_threshold": Location(page: "Quality", group: "Overhangs", order: 108),
        "0:wall_loops": Location(page: "Strength", group: "Walls", order: 109),
        "0:alternate_extra_wall": Location(page: "Strength", group: "Walls", order: 110),
        "0:detect_thin_wall": Location(page: "Strength", group: "Walls", order: 111),
        "0:top_shell_layers": Location(page: "Strength", group: "Top/bottom shells", order: 112),
        "0:top_shell_thickness": Location(page: "Strength", group: "Top/bottom shells", order: 113),
        "0:top_color_penetration_layers": Location(page: "Strength", group: "Top/bottom shells", order: 114),
        "0:top_surface_density": Location(page: "Strength", group: "Top/bottom shells", order: 115),
        "0:top_surface_pattern": Location(page: "Strength", group: "Top/bottom shells", order: 116),
        "0:top_surface_fill_order": Location(page: "Strength", group: "Top/bottom shells", order: 117),
        "0:top_layer_direction": Location(page: "Strength", group: "Top/bottom shells", order: 118),
        "0:top_surface_expansion": Location(page: "Strength", group: "Top/bottom shells", order: 119),
        "0:top_surface_expansion_margin": Location(page: "Strength", group: "Top/bottom shells", order: 120),
        "0:top_surface_expansion_direction": Location(page: "Strength", group: "Top/bottom shells", order: 121),
        "0:bottom_shell_layers": Location(page: "Strength", group: "Top/bottom shells", order: 122),
        "0:bottom_shell_thickness": Location(page: "Strength", group: "Top/bottom shells", order: 123),
        "0:bottom_color_penetration_layers": Location(page: "Strength", group: "Top/bottom shells", order: 124),
        "0:bottom_surface_density": Location(page: "Strength", group: "Top/bottom shells", order: 125),
        "0:bottom_surface_pattern": Location(page: "Strength", group: "Top/bottom shells", order: 126),
        "0:bottom_surface_fill_order": Location(page: "Strength", group: "Top/bottom shells", order: 127),
        "0:bottom_layer_direction": Location(page: "Strength", group: "Top/bottom shells", order: 128),
        "0:center_of_surface_pattern": Location(page: "Strength", group: "Top/bottom shells", order: 129),
        "0:top_bottom_infill_wall_overlap": Location(page: "Strength", group: "Top/bottom shells", order: 130),
        "0:sparse_infill_density": Location(page: "Strength", group: "Infill", order: 131),
        "0:fill_multiline": Location(page: "Strength", group: "Infill", order: 132),
        "0:sparse_infill_pattern": Location(page: "Strength", group: "Infill", order: 133),
        "0:adaptive_infill_mode": Location(page: "Strength", group: "Infill", order: 134),
        "0:adaptive_infill_interior_density": Location(page: "Strength", group: "Infill", order: 135),
        "0:adaptive_infill_gradient": Location(page: "Strength", group: "Infill", order: 136),
        "0:gyroid_optimized": Location(page: "Strength", group: "Infill", order: 137),
        "0:sparse_infill_smooth_factor": Location(page: "Strength", group: "Infill", order: 138),
        "0:infill_direction": Location(page: "Strength", group: "Infill", order: 139),
        "0:sparse_infill_rotate_template": Location(page: "Strength", group: "Infill", order: 140),
        "0:skin_infill_density": Location(page: "Strength", group: "Infill", order: 141),
        "0:skeleton_infill_density": Location(page: "Strength", group: "Infill", order: 142),
        "0:infill_lock_depth": Location(page: "Strength", group: "Infill", order: 143),
        "0:skin_infill_depth": Location(page: "Strength", group: "Infill", order: 144),
        "0:skin_infill_line_width": Location(page: "Strength", group: "Infill", order: 145),
        "0:skeleton_infill_line_width": Location(page: "Strength", group: "Infill", order: 146),
        "0:symmetric_infill_y_axis": Location(page: "Strength", group: "Infill", order: 147),
        "0:infill_complete_top": Location(page: "Strength", group: "Infill", order: 148),
        "0:infill_shift_step": Location(page: "Strength", group: "Infill", order: 149),
        "0:lateral_lattice_angle_1": Location(page: "Strength", group: "Infill", order: 150),
        "0:lateral_lattice_angle_2": Location(page: "Strength", group: "Infill", order: 151),
        "0:infill_overhang_angle": Location(page: "Strength", group: "Infill", order: 152),
        "0:lightning_overhang_angle": Location(page: "Strength", group: "Infill", order: 153),
        "0:lightning_prune_angle": Location(page: "Strength", group: "Infill", order: 154),
        "0:lightning_straightening_angle": Location(page: "Strength", group: "Infill", order: 155),
        "0:infill_anchor_max": Location(page: "Strength", group: "Infill", order: 156),
        "0:infill_anchor": Location(page: "Strength", group: "Infill", order: 157),
        "0:internal_solid_infill_pattern": Location(page: "Strength", group: "Infill", order: 158),
        "0:solid_infill_direction": Location(page: "Strength", group: "Infill", order: 159),
        "0:solid_infill_rotate_template": Location(page: "Strength", group: "Infill", order: 160),
        "0:gap_fill_target": Location(page: "Strength", group: "Infill", order: 161),
        "0:filter_out_gap_fill": Location(page: "Strength", group: "Infill", order: 162),
        "0:separated_infills": Location(page: "Strength", group: "Infill", order: 163),
        "0:infill_wall_overlap": Location(page: "Strength", group: "Infill", order: 164),
        "0:align_infill_direction_to_model": Location(page: "Strength", group: "Advanced", order: 165),
        "0:extra_solid_infills": Location(page: "Strength", group: "Advanced", order: 166),
        "0:bridge_angle": Location(page: "Strength", group: "Advanced", order: 167),
        "0:internal_bridge_angle": Location(page: "Strength", group: "Advanced", order: 168),
        "0:relative_bridge_angle": Location(page: "Strength", group: "Advanced", order: 169),
        "0:minimum_sparse_infill_area": Location(page: "Strength", group: "Advanced", order: 170),
        "0:infill_combination": Location(page: "Strength", group: "Advanced", order: 171),
        "0:infill_combination_max_layer_height": Location(page: "Strength", group: "Advanced", order: 172),
        "0:detect_narrow_internal_solid_infill": Location(page: "Strength", group: "Advanced", order: 173),
        "0:ensure_vertical_shell_thickness": Location(page: "Strength", group: "Advanced", order: 174),
        "0:initial_layer_speed": Location(page: "Speed", group: "First layer speed", order: 175),
        "0:initial_layer_infill_speed": Location(page: "Speed", group: "First layer speed", order: 176),
        "0:initial_layer_travel_speed": Location(page: "Speed", group: "First layer speed", order: 177),
        "0:slow_down_layers": Location(page: "Speed", group: "First layer speed", order: 178),
        "0:outer_wall_speed": Location(page: "Speed", group: "Other layers speed", order: 179),
        "0:inner_wall_speed": Location(page: "Speed", group: "Other layers speed", order: 180),
        "0:small_perimeter_speed": Location(page: "Speed", group: "Other layers speed", order: 181),
        "0:small_perimeter_threshold": Location(page: "Speed", group: "Other layers speed", order: 182),
        "0:sparse_infill_speed": Location(page: "Speed", group: "Other layers speed", order: 183),
        "0:internal_solid_infill_speed": Location(page: "Speed", group: "Other layers speed", order: 184),
        "0:top_surface_speed": Location(page: "Speed", group: "Other layers speed", order: 185),
        "0:gap_infill_speed": Location(page: "Speed", group: "Other layers speed", order: 186),
        "0:ironing_speed": Location(page: "Speed", group: "Other layers speed", order: 187),
        "0:support_speed": Location(page: "Speed", group: "Other layers speed", order: 188),
        "0:support_interface_speed": Location(page: "Speed", group: "Other layers speed", order: 189),
        "0:small_support_perimeter_speed": Location(page: "Speed", group: "Other layers speed", order: 190),
        "0:small_support_perimeter_threshold": Location(page: "Speed", group: "Other layers speed", order: 191),
        "0:enable_overhang_speed": Location(page: "Speed", group: "Overhang speed", order: 192),
        "0:slowdown_for_curled_perimeters": Location(page: "Speed", group: "Overhang speed", order: 193),
        "0:overhang_1_4_speed": Location(page: "Speed", group: "Overhang speed", order: 194),
        "0:overhang_2_4_speed": Location(page: "Speed", group: "Overhang speed", order: 195),
        "0:overhang_3_4_speed": Location(page: "Speed", group: "Overhang speed", order: 196),
        "0:overhang_4_4_speed": Location(page: "Speed", group: "Overhang speed", order: 197),
        "0:bridge_speed": Location(page: "Speed", group: "Overhang speed", order: 198),
        "0:internal_bridge_speed": Location(page: "Speed", group: "Overhang speed", order: 199),
        "0:travel_speed": Location(page: "Speed", group: "Travel speed", order: 200),
        "0:default_acceleration": Location(page: "Speed", group: "Acceleration", order: 201),
        "0:outer_wall_acceleration": Location(page: "Speed", group: "Acceleration", order: 202),
        "0:inner_wall_acceleration": Location(page: "Speed", group: "Acceleration", order: 203),
        "0:bridge_acceleration": Location(page: "Speed", group: "Acceleration", order: 204),
        "0:sparse_infill_acceleration": Location(page: "Speed", group: "Acceleration", order: 205),
        "0:internal_solid_infill_acceleration": Location(page: "Speed", group: "Acceleration", order: 206),
        "0:initial_layer_acceleration": Location(page: "Speed", group: "Acceleration", order: 207),
        "0:initial_layer_travel_acceleration": Location(page: "Speed", group: "Acceleration", order: 208),
        "0:top_surface_acceleration": Location(page: "Speed", group: "Acceleration", order: 209),
        "0:travel_acceleration": Location(page: "Speed", group: "Acceleration", order: 210),
        "0:accel_to_decel_enable": Location(page: "Speed", group: "Acceleration", order: 211),
        "0:accel_to_decel_factor": Location(page: "Speed", group: "Acceleration", order: 212),
        "0:default_junction_deviation": Location(page: "Speed", group: "Junction Deviation", order: 213),
        "0:default_jerk": Location(page: "Speed", group: "Jerk(XY)", order: 214),
        "0:outer_wall_jerk": Location(page: "Speed", group: "Jerk(XY)", order: 215),
        "0:inner_wall_jerk": Location(page: "Speed", group: "Jerk(XY)", order: 216),
        "0:infill_jerk": Location(page: "Speed", group: "Jerk(XY)", order: 217),
        "0:top_surface_jerk": Location(page: "Speed", group: "Jerk(XY)", order: 218),
        "0:initial_layer_jerk": Location(page: "Speed", group: "Jerk(XY)", order: 219),
        "0:initial_layer_travel_jerk": Location(page: "Speed", group: "Jerk(XY)", order: 220),
        "0:travel_jerk": Location(page: "Speed", group: "Jerk(XY)", order: 221),
        "0:max_volumetric_extrusion_rate_slope": Location(page: "Speed", group: "Advanced", order: 222),
        "0:max_volumetric_extrusion_rate_slope_segment_length": Location(page: "Speed", group: "Advanced", order: 223),
        "0:extrusion_rate_smoothing_external_perimeter_only": Location(page: "Speed", group: "Advanced", order: 224),
        "0:enable_support": Location(page: "Support", group: "Support", order: 225),
        "0:support_type": Location(page: "Support", group: "Support", order: 226),
        "0:support_style": Location(page: "Support", group: "Support", order: 227),
        "0:support_threshold_angle": Location(page: "Support", group: "Support", order: 228),
        "0:support_threshold_overlap": Location(page: "Support", group: "Support", order: 229),
        "0:raft_first_layer_density": Location(page: "Support", group: "Support", order: 230),
        "0:raft_first_layer_expansion": Location(page: "Support", group: "Support", order: 231),
        "0:support_on_build_plate_only": Location(page: "Support", group: "Support", order: 232),
        "0:support_critical_regions_only": Location(page: "Support", group: "Support", order: 233),
        "0:support_remove_small_overhang": Location(page: "Support", group: "Support", order: 234),
        "0:raft_layers": Location(page: "Support", group: "Raft", order: 235),
        "0:raft_contact_distance": Location(page: "Support", group: "Raft", order: 236),
        "0:raft_expansion": Location(page: "Support", group: "Raft", order: 237),
        "0:support_filament": Location(page: "Support", group: "Filament for Supports", order: 238),
        "0:support_interface_filament": Location(page: "Support", group: "Filament for Supports", order: 239),
        "0:support_interface_not_for_body": Location(page: "Support", group: "Filament for Supports", order: 240),
        "0:support_ironing": Location(page: "Support", group: "Support ironing", order: 241),
        "0:support_ironing_pattern": Location(page: "Support", group: "Support ironing", order: 242),
        "0:support_ironing_flow": Location(page: "Support", group: "Support ironing", order: 243),
        "0:support_ironing_spacing": Location(page: "Support", group: "Support ironing", order: 244),
        "0:support_top_z_distance": Location(page: "Support", group: "Advanced", order: 245),
        "0:support_bottom_z_distance": Location(page: "Support", group: "Advanced", order: 246),
        "0:tree_support_wall_count": Location(page: "Support", group: "Advanced", order: 247),
        "0:support_base_pattern": Location(page: "Support", group: "Advanced", order: 248),
        "0:support_base_pattern_spacing": Location(page: "Support", group: "Advanced", order: 249),
        "0:support_angle": Location(page: "Support", group: "Advanced", order: 250),
        "0:support_interface_top_layers": Location(page: "Support", group: "Advanced", order: 251),
        "0:support_interface_bottom_layers": Location(page: "Support", group: "Advanced", order: 252),
        "0:support_interface_pattern": Location(page: "Support", group: "Advanced", order: 253),
        "0:support_interface_spacing": Location(page: "Support", group: "Advanced", order: 254),
        "0:support_bottom_interface_spacing": Location(page: "Support", group: "Advanced", order: 255),
        "0:support_expansion": Location(page: "Support", group: "Advanced", order: 256),
        "0:support_object_xy_distance": Location(page: "Support", group: "Advanced", order: 257),
        "0:support_object_first_layer_gap": Location(page: "Support", group: "Advanced", order: 258),
        "0:bridge_no_support": Location(page: "Support", group: "Advanced", order: 259),
        "0:max_bridge_length": Location(page: "Support", group: "Advanced", order: 260),
        "0:independent_support_layer_height": Location(page: "Support", group: "Advanced", order: 261),
        "0:tree_support_tip_diameter": Location(page: "Support", group: "Tree supports", order: 262),
        "0:tree_support_branch_distance": Location(page: "Support", group: "Tree supports", order: 263),
        "0:tree_support_branch_distance_organic": Location(page: "Support", group: "Tree supports", order: 264),
        "0:tree_support_top_rate": Location(page: "Support", group: "Tree supports", order: 265),
        "0:tree_support_branch_diameter": Location(page: "Support", group: "Tree supports", order: 266),
        "0:tree_support_branch_diameter_organic": Location(page: "Support", group: "Tree supports", order: 267),
        "0:tree_support_branch_diameter_angle": Location(page: "Support", group: "Tree supports", order: 268),
        "0:tree_support_branch_angle": Location(page: "Support", group: "Tree supports", order: 269),
        "0:tree_support_branch_angle_organic": Location(page: "Support", group: "Tree supports", order: 270),
        "0:tree_support_angle_slow": Location(page: "Support", group: "Tree supports", order: 271),
        "0:tree_support_auto_brim": Location(page: "Support", group: "Tree supports", order: 272),
        "0:tree_support_brim_width": Location(page: "Support", group: "Tree supports", order: 273),
        "0:enable_prime_tower": Location(page: "Multimaterial", group: "Prime tower", order: 274),
        "0:prime_tower_skip_points": Location(page: "Multimaterial", group: "Prime tower", order: 275),
        "0:enable_tower_interface_features": Location(page: "Multimaterial", group: "Prime tower", order: 276),
        "0:enable_tower_interface_cooldown_during_tower": Location(page: "Multimaterial", group: "Prime tower", order: 277),
        "0:prime_tower_enable_framework": Location(page: "Multimaterial", group: "Prime tower", order: 278),
        "0:prime_tower_width": Location(page: "Multimaterial", group: "Prime tower", order: 279),
        "0:belt_purge_tower_width": Location(page: "Multimaterial", group: "Prime tower", order: 280),
        "0:prime_volume": Location(page: "Multimaterial", group: "Prime tower", order: 281),
        "0:prime_tower_brim_width": Location(page: "Multimaterial", group: "Prime tower", order: 282),
        "0:prime_tower_infill_gap": Location(page: "Multimaterial", group: "Prime tower", order: 283),
        "0:wipe_tower_rotation_angle": Location(page: "Multimaterial", group: "Prime tower", order: 284),
        "0:wipe_tower_bridging": Location(page: "Multimaterial", group: "Prime tower", order: 285),
        "0:wipe_tower_extra_spacing": Location(page: "Multimaterial", group: "Prime tower", order: 286),
        "0:wipe_tower_extra_flow": Location(page: "Multimaterial", group: "Prime tower", order: 287),
        "0:wipe_tower_max_purge_speed": Location(page: "Multimaterial", group: "Prime tower", order: 288),
        "0:wipe_tower_wall_type": Location(page: "Multimaterial", group: "Prime tower", order: 289),
        "0:wipe_tower_cone_angle": Location(page: "Multimaterial", group: "Prime tower", order: 290),
        "0:wipe_tower_extra_rib_length": Location(page: "Multimaterial", group: "Prime tower", order: 291),
        "0:wipe_tower_rib_width": Location(page: "Multimaterial", group: "Prime tower", order: 292),
        "0:wipe_tower_fillet_wall": Location(page: "Multimaterial", group: "Prime tower", order: 293),
        "0:wipe_tower_no_sparse_layers": Location(page: "Multimaterial", group: "Prime tower", order: 294),
        "0:wipe_tower_sparse_layers_combination": Location(page: "Multimaterial", group: "Prime tower", order: 295),
        "0:single_extruder_multi_material_priming": Location(page: "Multimaterial", group: "Prime tower", order: 296),
        "0:outer_wall_filament_id": Location(page: "Multimaterial", group: "Filament for Features", order: 297),
        "0:inner_wall_filament_id": Location(page: "Multimaterial", group: "Filament for Features", order: 298),
        "0:sparse_infill_filament_id": Location(page: "Multimaterial", group: "Filament for Features", order: 299),
        "0:internal_solid_filament_id": Location(page: "Multimaterial", group: "Filament for Features", order: 300),
        "0:top_surface_filament_id": Location(page: "Multimaterial", group: "Filament for Features", order: 301),
        "0:bottom_surface_filament_id": Location(page: "Multimaterial", group: "Filament for Features", order: 302),
        "0:wipe_tower_filament": Location(page: "Multimaterial", group: "Filament for Features", order: 303),
        "0:ooze_prevention": Location(page: "Multimaterial", group: "Ooze prevention", order: 304),
        "0:standby_temperature_delta": Location(page: "Multimaterial", group: "Ooze prevention", order: 305),
        "0:preheat_time": Location(page: "Multimaterial", group: "Ooze prevention", order: 306),
        "0:preheat_steps": Location(page: "Multimaterial", group: "Ooze prevention", order: 307),
        "0:flush_into_infill": Location(page: "Multimaterial", group: "Flush options", order: 308),
        "0:flush_into_objects": Location(page: "Multimaterial", group: "Flush options", order: 309),
        "0:flush_into_support": Location(page: "Multimaterial", group: "Flush options", order: 310),
        "0:interlocking_beam": Location(page: "Multimaterial", group: "Advanced", order: 311),
        "0:toolchange_ordering": Location(page: "Multimaterial", group: "Advanced", order: 312),
        "0:toolchange_cyclic_order": Location(page: "Multimaterial", group: "Advanced", order: 313),
        "0:toolchange_cyclic_first_layer": Location(page: "Multimaterial", group: "Advanced", order: 314),
        "0:interface_shells": Location(page: "Multimaterial", group: "Advanced", order: 315),
        "0:mmu_segmented_region_max_width": Location(page: "Multimaterial", group: "Advanced", order: 316),
        "0:mmu_segmented_region_interlocking_depth": Location(page: "Multimaterial", group: "Advanced", order: 317),
        "0:interlocking_beam_width": Location(page: "Multimaterial", group: "Advanced", order: 318),
        "0:interlocking_orientation": Location(page: "Multimaterial", group: "Advanced", order: 319),
        "0:interlocking_beam_layer_count": Location(page: "Multimaterial", group: "Advanced", order: 320),
        "0:interlocking_depth": Location(page: "Multimaterial", group: "Advanced", order: 321),
        "0:interlocking_boundary_avoidance": Location(page: "Multimaterial", group: "Advanced", order: 322),
        "0:skirt_loops": Location(page: "Others", group: "Skirt", order: 323),
        "0:skirt_type": Location(page: "Others", group: "Skirt", order: 324),
        "0:min_skirt_length": Location(page: "Others", group: "Skirt", order: 325),
        "0:skirt_distance": Location(page: "Others", group: "Skirt", order: 326),
        "0:skirt_start_angle": Location(page: "Others", group: "Skirt", order: 327),
        "0:skirt_speed": Location(page: "Others", group: "Skirt", order: 328),
        "0:skirt_height": Location(page: "Others", group: "Skirt", order: 329),
        "0:draft_shield": Location(page: "Others", group: "Skirt", order: 330),
        "0:single_loop_draft_shield": Location(page: "Others", group: "Skirt", order: 331),
        "0:brim_type": Location(page: "Others", group: "Brim", order: 332),
        "0:brim_width": Location(page: "Others", group: "Brim", order: 333),
        "0:leading_brim_length": Location(page: "Others", group: "Brim", order: 334),
        "0:extra_brim_width": Location(page: "Others", group: "Brim", order: 335),
        "0:brim_object_gap": Location(page: "Others", group: "Brim", order: 336),
        "0:brim_flow_ratio": Location(page: "Others", group: "Brim", order: 337),
        "0:brim_use_efc_outline": Location(page: "Others", group: "Brim", order: 338),
        "0:combine_brims": Location(page: "Others", group: "Brim", order: 339),
        "0:brim_ears_max_angle": Location(page: "Others", group: "Brim", order: 340),
        "0:brim_ears_detection_length": Location(page: "Others", group: "Brim", order: 341),
        "0:brim_ears_outer_only": Location(page: "Others", group: "Brim", order: 342),
        "0:slicing_mode": Location(page: "Others", group: "Special mode", order: 343),
        "0:print_sequence": Location(page: "Others", group: "Special mode", order: 344),
        "0:print_order": Location(page: "Others", group: "Special mode", order: 345),
        "0:spiral_mode": Location(page: "Others", group: "Special mode", order: 346),
        "0:spiral_mode_smooth": Location(page: "Others", group: "Special mode", order: 347),
        "0:spiral_mode_max_xy_smoothing": Location(page: "Others", group: "Special mode", order: 348),
        "0:spiral_starting_flow_ratio": Location(page: "Others", group: "Special mode", order: 349),
        "0:spiral_finishing_flow_ratio": Location(page: "Others", group: "Special mode", order: 350),
        "0:timelapse_type": Location(page: "Others", group: "Special mode", order: 351),
        "0:enable_wrapping_detection": Location(page: "Others", group: "Special mode", order: 352),
        "0:fuzzy_skin": Location(page: "Others", group: "Fuzzy skin", order: 353),
        "0:fuzzy_skin_mode": Location(page: "Others", group: "Fuzzy skin", order: 354),
        "0:fuzzy_skin_noise_type": Location(page: "Others", group: "Fuzzy skin", order: 355),
        "0:fuzzy_skin_point_distance": Location(page: "Others", group: "Fuzzy skin", order: 356),
        "0:fuzzy_skin_thickness": Location(page: "Others", group: "Fuzzy skin", order: 357),
        "0:fuzzy_skin_scale": Location(page: "Others", group: "Fuzzy skin", order: 358),
        "0:fuzzy_skin_octaves": Location(page: "Others", group: "Fuzzy skin", order: 359),
        "0:fuzzy_skin_persistence": Location(page: "Others", group: "Fuzzy skin", order: 360),
        "0:fuzzy_skin_ripples_per_layer": Location(page: "Others", group: "Fuzzy skin", order: 361),
        "0:fuzzy_skin_ripple_offset": Location(page: "Others", group: "Fuzzy skin", order: 362),
        "0:fuzzy_skin_layers_between_ripple_offset": Location(page: "Others", group: "Fuzzy skin", order: 363),
        "0:fuzzy_skin_first_layer": Location(page: "Others", group: "Fuzzy skin", order: 364),
        "0:reduce_infill_retraction": Location(page: "Others", group: "G-code output", order: 365),
        "0:gcode_add_line_number": Location(page: "Others", group: "G-code output", order: 366),
        "0:gcode_comments": Location(page: "Others", group: "G-code output", order: 367),
        "0:high_precision_gcode": Location(page: "Others", group: "G-code output", order: 368),
        "0:gcode_label_objects": Location(page: "Others", group: "G-code output", order: 369),
        "0:exclude_object": Location(page: "Others", group: "G-code output", order: 370),
        "0:exclude_object_tolerance": Location(page: "Others", group: "G-code output", order: 371),
        "0:filename_format": Location(page: "Others", group: "G-code output", order: 372),
        "0:process_change_extrusion_role_gcode": Location(page: "Others", group: "Change extrusion role G-code", order: 373),
        "0:post_process": Location(page: "Others", group: "Post-processing Scripts", order: 374),
        "0:slicing_pipeline_plugin": Location(page: "Others", group: "Slicing Pipeline Plugin", order: 375),
        "0:print_plugin_config_overrides": Location(page: "Others", group: "Plugin Configuration", order: 376),
        "0:notes": Location(page: "Others", group: "Notes", order: 377),
        "1:filament_type": Location(page: "Filament", group: "Basic information", order: 378),
        "1:filament_vendor": Location(page: "Filament", group: "Basic information", order: 379),
        "1:filament_soluble": Location(page: "Filament", group: "Basic information", order: 380),
        "1:filament_is_support": Location(page: "Filament", group: "Basic information", order: 381),
        "1:filament_change_length": Location(page: "Filament", group: "Basic information", order: 382),
        "1:default_filament_colour": Location(page: "Filament", group: "Basic information", order: 383),
        "1:filament_diameter": Location(page: "Filament", group: "Basic information", order: 384),
        "1:filament_adhesiveness_category": Location(page: "Filament", group: "Basic information", order: 385),
        "1:filament_density": Location(page: "Filament", group: "Basic information", order: 386),
        "1:filament_shrink": Location(page: "Filament", group: "Basic information", order: 387),
        "1:filament_shrinkage_compensation_z": Location(page: "Filament", group: "Basic information", order: 388),
        "1:filament_cost": Location(page: "Filament", group: "Basic information", order: 389),
        "1:temperature_vitrification": Location(page: "Filament", group: "Basic information", order: 390),
        "1:idle_temperature": Location(page: "Filament", group: "Basic information", order: 391),
        "1:nozzle_temperature_range_low": Location(page: "Filament", group: "Basic information", order: 392),
        "1:nozzle_temperature_range_high": Location(page: "Filament", group: "Basic information", order: 393),
        "1:pellet_flow_coefficient": Location(page: "Filament", group: "Flow ratio and Pressure Advance", order: 394),
        "1:filament_flow_ratio": Location(page: "Filament", group: "Flow ratio and Pressure Advance", order: 395),
        "1:enable_pressure_advance": Location(page: "Filament", group: "Flow ratio and Pressure Advance", order: 396),
        "1:pressure_advance": Location(page: "Filament", group: "Flow ratio and Pressure Advance", order: 397),
        "1:adaptive_pressure_advance": Location(page: "Filament", group: "Flow ratio and Pressure Advance", order: 398),
        "1:adaptive_pressure_advance_overhangs": Location(page: "Filament", group: "Flow ratio and Pressure Advance", order: 399),
        "1:adaptive_pressure_advance_bridges": Location(page: "Filament", group: "Flow ratio and Pressure Advance", order: 400),
        "1:adaptive_pressure_advance_model": Location(page: "Filament", group: "Flow ratio and Pressure Advance", order: 401),
        "1:activate_chamber_temp_control": Location(page: "Filament", group: "Print chamber temperature", order: 402),
        "1:chamber_temperature": Location(page: "Filament", group: "Print chamber temperature", order: 403),
        "1:chamber_minimal_temperature": Location(page: "Filament", group: "Print chamber temperature", order: 404),
        "1:nozzle_temperature_initial_layer": Location(page: "Filament", group: "Print temperature", order: 405),
        "1:nozzle_temperature": Location(page: "Filament", group: "Print temperature", order: 406),
        "1:supertack_plate_temp_initial_layer": Location(page: "Filament", group: "Bed temperature", order: 407),
        "1:supertack_plate_temp": Location(page: "Filament", group: "Bed temperature", order: 408),
        "1:cool_plate_temp_initial_layer": Location(page: "Filament", group: "Bed temperature", order: 409),
        "1:cool_plate_temp": Location(page: "Filament", group: "Bed temperature", order: 410),
        "1:textured_cool_plate_temp_initial_layer": Location(page: "Filament", group: "Bed temperature", order: 411),
        "1:textured_cool_plate_temp": Location(page: "Filament", group: "Bed temperature", order: 412),
        "1:eng_plate_temp_initial_layer": Location(page: "Filament", group: "Bed temperature", order: 413),
        "1:eng_plate_temp": Location(page: "Filament", group: "Bed temperature", order: 414),
        "1:hot_plate_temp_initial_layer": Location(page: "Filament", group: "Bed temperature", order: 415),
        "1:hot_plate_temp": Location(page: "Filament", group: "Bed temperature", order: 416),
        "1:textured_plate_temp_initial_layer": Location(page: "Filament", group: "Bed temperature", order: 417),
        "1:textured_plate_temp": Location(page: "Filament", group: "Bed temperature", order: 418),
        "1:filament_adaptive_volumetric_speed": Location(page: "Filament", group: "Volumetric speed limitation", order: 419),
        "1:filament_max_volumetric_speed": Location(page: "Filament", group: "Volumetric speed limitation", order: 420),
        "1:close_fan_the_first_x_layers": Location(page: "Cooling", group: "Cooling for specific layer", order: 421),
        "1:initial_layer_fan_speed": Location(page: "Cooling", group: "Cooling for specific layer", order: 422),
        "1:full_fan_speed_layer": Location(page: "Cooling", group: "Cooling for specific layer", order: 423),
        "1:fan_min_speed": Location(page: "Cooling", group: "Part cooling fan", order: 424),
        "1:fan_cooling_layer_time": Location(page: "Cooling", group: "Part cooling fan", order: 425),
        "1:fan_max_speed": Location(page: "Cooling", group: "Part cooling fan", order: 426),
        "1:slow_down_layer_time": Location(page: "Cooling", group: "Part cooling fan", order: 427),
        "1:reduce_fan_stop_start_freq": Location(page: "Cooling", group: "Part cooling fan", order: 428),
        "1:slow_down_for_layer_cooling": Location(page: "Cooling", group: "Part cooling fan", order: 429),
        "1:dont_slow_down_outer_wall": Location(page: "Cooling", group: "Part cooling fan", order: 430),
        "1:slow_down_min_speed": Location(page: "Cooling", group: "Part cooling fan", order: 431),
        "1:enable_overhang_bridge_fan": Location(page: "Cooling", group: "Part cooling fan", order: 432),
        "1:overhang_fan_threshold": Location(page: "Cooling", group: "Part cooling fan", order: 433),
        "1:overhang_fan_speed": Location(page: "Cooling", group: "Part cooling fan", order: 434),
        "1:internal_bridge_fan_speed": Location(page: "Cooling", group: "Part cooling fan", order: 435),
        "1:support_material_interface_fan_speed": Location(page: "Cooling", group: "Part cooling fan", order: 436),
        "1:ironing_fan_speed": Location(page: "Cooling", group: "Part cooling fan", order: 437),
        "1:additional_cooling_fan_speed": Location(page: "Cooling", group: "Auxiliary part cooling fan", order: 438),
        "1:activate_air_filtration": Location(page: "Cooling", group: "Exhaust fan", order: 439),
        "1:activate_air_filtration_during_print": Location(page: "Cooling", group: "Exhaust fan", order: 440),
        "1:during_print_exhaust_fan_speed": Location(page: "Cooling", group: "Exhaust fan", order: 441),
        "1:activate_air_filtration_on_completion": Location(page: "Cooling", group: "Exhaust fan", order: 442),
        "1:complete_print_exhaust_fan_speed": Location(page: "Cooling", group: "Exhaust fan", order: 443),
        "1:filament_retraction_length": Location(page: "Setting Overrides", group: "Retraction", order: 444),
        "1:filament_z_hop": Location(page: "Setting Overrides", group: "Retraction", order: 445),
        "1:filament_z_hop_types": Location(page: "Setting Overrides", group: "Retraction", order: 446),
        "1:filament_retract_lift_above": Location(page: "Setting Overrides", group: "Retraction", order: 447),
        "1:filament_retract_lift_below": Location(page: "Setting Overrides", group: "Retraction", order: 448),
        "1:filament_retract_lift_enforce": Location(page: "Setting Overrides", group: "Retraction", order: 449),
        "1:filament_retraction_speed": Location(page: "Setting Overrides", group: "Retraction", order: 450),
        "1:filament_deretraction_speed": Location(page: "Setting Overrides", group: "Retraction", order: 451),
        "1:filament_retract_restart_extra": Location(page: "Setting Overrides", group: "Retraction", order: 452),
        "1:filament_retraction_minimum_travel": Location(page: "Setting Overrides", group: "Retraction", order: 453),
        "1:filament_retract_when_changing_layer": Location(page: "Setting Overrides", group: "Retraction", order: 454),
        "1:filament_wipe": Location(page: "Setting Overrides", group: "Retraction", order: 455),
        "1:filament_wipe_distance": Location(page: "Setting Overrides", group: "Retraction", order: 456),
        "1:filament_retract_before_wipe": Location(page: "Setting Overrides", group: "Retraction", order: 457),
        "1:filament_retract_after_wipe": Location(page: "Setting Overrides", group: "Retraction", order: 458),
        "1:filament_long_retractions_when_cut": Location(page: "Setting Overrides", group: "Retraction", order: 459),
        "1:filament_retraction_distances_when_cut": Location(page: "Setting Overrides", group: "Retraction", order: 460),
        "1:filament_retract_length_toolchange": Location(page: "Setting Overrides", group: "Retraction when switching material", order: 461),
        "1:filament_retract_restart_extra_toolchange": Location(page: "Setting Overrides", group: "Retraction when switching material", order: 462),
        "1:filament_ironing_flow": Location(page: "Setting Overrides", group: "Ironing", order: 463),
        "1:filament_ironing_spacing": Location(page: "Setting Overrides", group: "Ironing", order: 464),
        "1:filament_ironing_inset": Location(page: "Setting Overrides", group: "Ironing", order: 465),
        "1:filament_ironing_speed": Location(page: "Setting Overrides", group: "Ironing", order: 466),
        "1:filament_start_gcode": Location(page: "Advanced", group: "Filament start G-code", order: 467),
        "1:filament_change_extrusion_role_gcode": Location(page: "Advanced", group: "Change extrusion role G-code", order: 468),
        "1:filament_end_gcode": Location(page: "Advanced", group: "Filament end G-code", order: 469),
        "1:filament_plugin_config_overrides": Location(page: "Advanced", group: "Plugin Configuration", order: 470),
        "1:filament_minimal_purge_on_wipe_tower": Location(page: "Multimaterial", group: "Wipe tower parameters", order: 471),
        "1:filament_tower_interface_pre_extrusion_dist": Location(page: "Multimaterial", group: "Wipe tower parameters", order: 472),
        "1:filament_tower_interface_pre_extrusion_length": Location(page: "Multimaterial", group: "Wipe tower parameters", order: 473),
        "1:filament_tower_ironing_area": Location(page: "Multimaterial", group: "Wipe tower parameters", order: 474),
        "1:filament_tower_interface_purge_volume": Location(page: "Multimaterial", group: "Wipe tower parameters", order: 475),
        "1:filament_tower_interface_print_temp": Location(page: "Multimaterial", group: "Wipe tower parameters", order: 476),
        "1:filament_prime_volume": Location(page: "Multimaterial", group: "Prime volume", order: 477),
        "1:filament_prime_volume_nc": Location(page: "Multimaterial", group: "Prime volume", order: 478),
        "1:long_retractions_when_ec": Location(page: "Multimaterial", group: "Multi Filament", order: 479),
        "1:retraction_distances_when_ec": Location(page: "Multimaterial", group: "Multi Filament", order: 480),
        "1:filament_loading_speed_start": Location(page: "Multimaterial", group: "Tool change parameters with single extruder MM printers", order: 481),
        "1:filament_loading_speed": Location(page: "Multimaterial", group: "Tool change parameters with single extruder MM printers", order: 482),
        "1:filament_unloading_speed_start": Location(page: "Multimaterial", group: "Tool change parameters with single extruder MM printers", order: 483),
        "1:filament_unloading_speed": Location(page: "Multimaterial", group: "Tool change parameters with single extruder MM printers", order: 484),
        "1:filament_toolchange_delay": Location(page: "Multimaterial", group: "Tool change parameters with single extruder MM printers", order: 485),
        "1:filament_cooling_moves": Location(page: "Multimaterial", group: "Tool change parameters with single extruder MM printers", order: 486),
        "1:filament_cooling_initial_speed": Location(page: "Multimaterial", group: "Tool change parameters with single extruder MM printers", order: 487),
        "1:filament_cooling_final_speed": Location(page: "Multimaterial", group: "Tool change parameters with single extruder MM printers", order: 488),
        "1:filament_stamping_loading_speed": Location(page: "Multimaterial", group: "Tool change parameters with single extruder MM printers", order: 489),
        "1:filament_stamping_distance": Location(page: "Multimaterial", group: "Tool change parameters with single extruder MM printers", order: 490),
        "1:filament_ramming_parameters": Location(page: "Multimaterial", group: "Tool change parameters with single extruder MM printers", order: 491),
        "1:filament_multitool_ramming": Location(page: "Multimaterial", group: "Tool change parameters with multi extruder MM printers", order: 492),
        "1:filament_multitool_ramming_volume": Location(page: "Multimaterial", group: "Tool change parameters with multi extruder MM printers", order: 493),
        "1:filament_multitool_ramming_flow": Location(page: "Multimaterial", group: "Tool change parameters with multi extruder MM printers", order: 494),
        "1:compatible_printers": Location(page: "Dependencies", group: "Compatible printers", order: 495),
        "1:compatible_printers_condition": Location(page: "Dependencies", group: "Compatible printers", order: 496),
        "1:compatible_prints": Location(page: "Dependencies", group: "Compatible process profiles", order: 497),
        "1:compatible_prints_condition": Location(page: "Dependencies", group: "Compatible process profiles", order: 498),
        "1:filament_notes": Location(page: "Notes", group: "Notes", order: 499),
        "2:printable_area": Location(page: "Basic information", group: "Printable space", order: 500),
        "2:parallel_printheads_count": Location(page: "Basic information", group: "Printable space", order: 501),
        "2:bed_exclude_area": Location(page: "Basic information", group: "Printable space", order: 502),
        "2:bed_exclude_volumes": Location(page: "Basic information", group: "Printable space", order: 503),
        "2:bed_exclude_volume_mode": Location(page: "Basic information", group: "Printable space", order: 504),
        "2:printable_height": Location(page: "Basic information", group: "Printable space", order: 505),
        "2:support_multi_bed_types": Location(page: "Basic information", group: "Printable space", order: 506),
        "2:best_object_pos": Location(page: "Basic information", group: "Printable space", order: 507),
        "2:z_offset": Location(page: "Basic information", group: "Printable space", order: 508),
        "2:preferred_orientation": Location(page: "Basic information", group: "Printable space", order: 509),
        "2:printer_structure": Location(page: "Basic information", group: "Advanced", order: 510),
        "2:gcode_flavor": Location(page: "Basic information", group: "Advanced", order: 511),
        "2:gcode_skip_config_block": Location(page: "Basic information", group: "Advanced", order: 512),
        "2:pellet_modded_printer": Location(page: "Basic information", group: "Advanced", order: 513),
        "2:bbl_use_printhost": Location(page: "Basic information", group: "Advanced", order: 514),
        "2:printer_agent": Location(page: "Basic information", group: "Advanced", order: 515),
        "2:use_3mf": Location(page: "Basic information", group: "Advanced", order: 516),
        "2:scan_first_layer": Location(page: "Basic information", group: "Advanced", order: 517),
        "2:enable_power_loss_recovery": Location(page: "Basic information", group: "Advanced", order: 518),
        "2:disable_m73": Location(page: "Basic information", group: "Advanced", order: 519),
        "2:thumbnails": Location(page: "Basic information", group: "Advanced", order: 520),
        "2:use_relative_e_distances": Location(page: "Basic information", group: "Advanced", order: 521),
        "2:use_firmware_retraction": Location(page: "Basic information", group: "Advanced", order: 522),
        "2:time_cost": Location(page: "Basic information", group: "Advanced", order: 523),
        "2:build_plate_tilt_x": Location(page: "Basic information", group: "Advanced", order: 524),
        "2:build_plate_tilt_y": Location(page: "Basic information", group: "Advanced", order: 525),
        "2:belt_printer": Location(page: "Basic information", group: "Belt printer", order: 526),
        "2:belt_printer_infinite_y": Location(page: "Basic information", group: "Belt printer", order: 527),
        "2:belt_slice_rotation_angle": Location(page: "Basic information", group: "Belt printer", order: 528),
        "2:belt_slice_rotation": Location(page: "Basic information", group: "Belt printer", order: 529),
        "2:belt_support_floor_offset": Location(page: "Basic information", group: "Belt printer", order: 530),
        "2:gcode_remap_x": Location(page: "Basic information", group: "Machine frame transforms", order: 531),
        "2:gcode_remap_y": Location(page: "Basic information", group: "Machine frame transforms", order: 532),
        "2:gcode_remap_z": Location(page: "Basic information", group: "Machine frame transforms", order: 533),
        "2:belt_frame_tilt_decouple": Location(page: "Basic information", group: "Machine frame transforms", order: 534),
        "2:belt_frame_tilt_angle": Location(page: "Basic information", group: "Machine frame transforms", order: 535),
        "2:printer_plugin_config_overrides": Location(page: "Basic information", group: "Plugin Configuration", order: 536),
        "2:fan_speedup_time": Location(page: "Basic information", group: "Cooling Fan", order: 537),
        "2:fan_speedup_overhangs": Location(page: "Basic information", group: "Cooling Fan", order: 538),
        "2:fan_kickstart": Location(page: "Basic information", group: "Cooling Fan", order: 539),
        "2:part_cooling_fan_min_pwm": Location(page: "Basic information", group: "Cooling Fan", order: 540),
        "2:extruder_clearance_radius": Location(page: "Basic information", group: "Extruder Clearance", order: 541),
        "2:extruder_clearance_dist_to_rod": Location(page: "Basic information", group: "Extruder Clearance", order: 542),
        "2:extruder_clearance_height_to_rod": Location(page: "Basic information", group: "Extruder Clearance", order: 543),
        "2:extruder_clearance_height_to_lid": Location(page: "Basic information", group: "Extruder Clearance", order: 544),
        "2:bed_mesh_min": Location(page: "Basic information", group: "Adaptive bed mesh", order: 545),
        "2:bed_mesh_max": Location(page: "Basic information", group: "Adaptive bed mesh", order: 546),
        "2:bed_mesh_probe_distance": Location(page: "Basic information", group: "Adaptive bed mesh", order: 547),
        "2:adaptive_bed_mesh_margin": Location(page: "Basic information", group: "Adaptive bed mesh", order: 548),
        "2:nozzle_hrc": Location(page: "Basic information", group: "Accessory", order: 549),
        "2:auxiliary_fan": Location(page: "Basic information", group: "Accessory", order: 550),
        "2:fan_direction": Location(page: "Basic information", group: "Accessory", order: 551),
        "2:support_chamber_temp_control": Location(page: "Basic information", group: "Accessory", order: 552),
        "2:support_air_filtration": Location(page: "Basic information", group: "Accessory", order: 553),
        "2:cooling_filter_enabled": Location(page: "Basic information", group: "Accessory", order: 554),
        "2:file_start_gcode": Location(page: "Machine G-code", group: "File header G-code", order: 555),
        "2:machine_start_gcode": Location(page: "Machine G-code", group: "Machine start G-code", order: 556),
        "2:machine_end_gcode": Location(page: "Machine G-code", group: "Machine end G-code", order: 557),
        "2:printing_by_object_gcode": Location(page: "Machine G-code", group: "Printing by object G-code", order: 558),
        "2:before_layer_change_gcode": Location(page: "Machine G-code", group: "Before layer change G-code", order: 559),
        "2:layer_change_gcode": Location(page: "Machine G-code", group: "Layer change G-code", order: 560),
        "2:time_lapse_gcode": Location(page: "Machine G-code", group: "Timelapse G-code", order: 561),
        "2:wrapping_detection_gcode": Location(page: "Machine G-code", group: "Clumping Detection G-code", order: 562),
        "2:change_filament_gcode": Location(page: "Machine G-code", group: "Change filament G-code", order: 563),
        "2:change_extrusion_role_gcode": Location(page: "Machine G-code", group: "Change extrusion role G-code", order: 564),
        "2:machine_pause_gcode": Location(page: "Machine G-code", group: "Pause G-code", order: 565),
        "2:template_custom_gcode": Location(page: "Machine G-code", group: "Template Custom G-code", order: 566),
        "2:printer_notes": Location(page: "Notes", group: "Notes", order: 567),
        "2:emit_machine_limits_to_gcode": Location(page: "Motion ability", group: "Advanced", order: 568),
        "2:resonance_avoidance": Location(page: "Motion ability", group: "Resonance Compensation", order: 569),
        "2:min_resonance_avoidance_speed": Location(page: "Motion ability", group: "Resonance Compensation", order: 570),
        "2:max_resonance_avoidance_speed": Location(page: "Motion ability", group: "Resonance Compensation", order: 571),
        "2:input_shaping_emit": Location(page: "Motion ability", group: "Resonance Compensation", order: 572),
        "2:input_shaping_type": Location(page: "Motion ability", group: "Resonance Compensation", order: 573),
        "2:input_shaping_freq_x": Location(page: "Motion ability", group: "Resonance Compensation", order: 574),
        "2:input_shaping_freq_y": Location(page: "Motion ability", group: "Resonance Compensation", order: 575),
        "2:input_shaping_damp_x": Location(page: "Motion ability", group: "Resonance Compensation", order: 576),
        "2:input_shaping_damp_y": Location(page: "Motion ability", group: "Resonance Compensation", order: 577),
        "2:machine_max_speed_x": Location(page: "Motion ability", group: "Speed limitation", order: 578),
        "2:machine_max_speed_y": Location(page: "Motion ability", group: "Speed limitation", order: 579),
        "2:machine_max_speed_z": Location(page: "Motion ability", group: "Speed limitation", order: 580),
        "2:machine_max_speed_e": Location(page: "Motion ability", group: "Speed limitation", order: 581),
        "2:machine_max_acceleration_x": Location(page: "Motion ability", group: "Acceleration limitation", order: 582),
        "2:machine_max_acceleration_y": Location(page: "Motion ability", group: "Acceleration limitation", order: 583),
        "2:machine_max_acceleration_z": Location(page: "Motion ability", group: "Acceleration limitation", order: 584),
        "2:machine_max_acceleration_e": Location(page: "Motion ability", group: "Acceleration limitation", order: 585),
        "2:machine_max_acceleration_extruding": Location(page: "Motion ability", group: "Acceleration limitation", order: 586),
        "2:machine_max_acceleration_retracting": Location(page: "Motion ability", group: "Acceleration limitation", order: 587),
        "2:machine_max_acceleration_travel": Location(page: "Motion ability", group: "Acceleration limitation", order: 588),
        "2:machine_max_junction_deviation": Location(page: "Motion ability", group: "Jerk limitation", order: 589),
        "2:machine_max_jerk_x": Location(page: "Motion ability", group: "Jerk limitation", order: 590),
        "2:machine_max_jerk_y": Location(page: "Motion ability", group: "Jerk limitation", order: 591),
        "2:machine_max_jerk_z": Location(page: "Motion ability", group: "Jerk limitation", order: 592),
        "2:machine_max_jerk_e": Location(page: "Motion ability", group: "Jerk limitation", order: 593),
        "2:single_extruder_multi_material": Location(page: "Multimaterial", group: "Single extruder multi-material setup", order: 594),
        "2:manual_filament_change": Location(page: "Multimaterial", group: "Single extruder multi-material setup", order: 595),
        "2:bed_temperature_formula": Location(page: "Multimaterial", group: "Single extruder multi-material setup", order: 596),
        "2:wipe_tower_type": Location(page: "Multimaterial", group: "Wipe tower", order: 597),
        "2:purge_in_prime_tower": Location(page: "Multimaterial", group: "Wipe tower", order: 598),
        "2:enable_filament_ramming": Location(page: "Multimaterial", group: "Wipe tower", order: 599),
        "2:tool_change_on_wipe_tower": Location(page: "Multimaterial", group: "Wipe tower", order: 600),
        "2:wait_for_temp_on_wipe_tower": Location(page: "Multimaterial", group: "Wipe tower", order: 601),
        "2:enable_belt_purge_tower": Location(page: "Multimaterial", group: "Belt purge tower", order: 602),
        "2:cooling_tube_retraction": Location(page: "Multimaterial", group: "Single extruder multi-material parameters", order: 603),
        "2:cooling_tube_length": Location(page: "Multimaterial", group: "Single extruder multi-material parameters", order: 604),
        "2:parking_pos_retraction": Location(page: "Multimaterial", group: "Single extruder multi-material parameters", order: 605),
        "2:extra_loading_move": Location(page: "Multimaterial", group: "Single extruder multi-material parameters", order: 606),
        "2:high_current_on_filament_swap": Location(page: "Multimaterial", group: "Single extruder multi-material parameters", order: 607),
        "2:machine_load_filament_time": Location(page: "Multimaterial", group: "Advanced", order: 608),
        "2:machine_unload_filament_time": Location(page: "Multimaterial", group: "Advanced", order: 609),
        "2:machine_tool_change_time": Location(page: "Multimaterial", group: "Advanced", order: 610),
        "2:is_imex": Location(page: "Multimaterial", group: "IDEX/IQEX Configuration", order: 611),
        "2:imex_firmware_managed_zones": Location(page: "Multimaterial", group: "IDEX/IQEX Configuration", order: 612),
        "2:imex_gantry_count": Location(page: "Multimaterial", group: "IDEX/IQEX Configuration", order: 613),
        "2:imex_tools_per_gantry": Location(page: "Multimaterial", group: "IDEX/IQEX Configuration", order: 614),
        "2:imex_tool_layout": Location(page: "Multimaterial", group: "IDEX/IQEX Configuration", order: 615),
        "2:imex_nozzle_clearance_x": Location(page: "Multimaterial", group: "IDEX/IQEX Configuration", order: 616),
        "2:imex_nozzle_clearance_y": Location(page: "Multimaterial", group: "IDEX/IQEX Configuration", order: 617),
        "2:imex_carriage_margin": Location(page: "Multimaterial", group: "IDEX/IQEX Configuration", order: 618),
        "2:imex_viz_theme": Location(page: "Multimaterial", group: "IDEX/IQEX Configuration", order: 619),
        "2:nozzle_diameter": Location(page: "Extruder", group: "Basic information", order: 620),
        "2:nozzle_type": Location(page: "Extruder", group: "Basic information", order: 621),
        "2:nozzle_volume": Location(page: "Extruder", group: "Basic information", order: 622),
        "2:extruder_printable_height": Location(page: "Extruder", group: "Basic information", order: 623),
        "2:extruder_printable_area": Location(page: "Extruder", group: "Basic information", order: 624),
        "2:extruder_bed_exclude_volumes": Location(page: "Extruder", group: "Basic information", order: 625),
        "2:min_layer_height": Location(page: "Extruder", group: "Layer height limits", order: 626),
        "2:max_layer_height": Location(page: "Extruder", group: "Layer height limits", order: 627),
        "2:extruder_offset": Location(page: "Extruder", group: "Position", order: 628),
        "2:retraction_length": Location(page: "Extruder", group: "Retraction", order: 629),
        "2:retract_restart_extra": Location(page: "Extruder", group: "Retraction", order: 630),
        "2:retraction_speed": Location(page: "Extruder", group: "Retraction", order: 631),
        "2:deretraction_speed": Location(page: "Extruder", group: "Retraction", order: 632),
        "2:retraction_minimum_travel": Location(page: "Extruder", group: "Retraction", order: 633),
        "2:retract_when_changing_layer": Location(page: "Extruder", group: "Retraction", order: 634),
        "2:wipe": Location(page: "Extruder", group: "Retraction", order: 635),
        "2:wipe_distance": Location(page: "Extruder", group: "Retraction", order: 636),
        "2:retract_before_wipe": Location(page: "Extruder", group: "Retraction", order: 637),
        "2:retract_after_wipe": Location(page: "Extruder", group: "Retraction", order: 638),
        "2:retract_lift_enforce": Location(page: "Extruder", group: "Z-Hop", order: 639),
        "2:z_hop_types": Location(page: "Extruder", group: "Z-Hop", order: 640),
        "2:z_hop": Location(page: "Extruder", group: "Z-Hop", order: 641),
        "2:travel_slope": Location(page: "Extruder", group: "Z-Hop", order: 642),
        "2:retract_lift_above": Location(page: "Extruder", group: "Z-Hop", order: 643),
        "2:retract_lift_below": Location(page: "Extruder", group: "Z-Hop", order: 644),
        "2:retract_length_toolchange": Location(page: "Extruder", group: "Retraction when switching material", order: 645),
        "2:retract_restart_extra_toolchange": Location(page: "Extruder", group: "Retraction when switching material", order: 646),
        "2:long_retractions_when_cut": Location(page: "Extruder", group: "Retraction when switching material", order: 647),
        "2:retraction_distances_when_cut": Location(page: "Extruder", group: "Retraction when switching material", order: 648),
        "3:layer_height": Location(page: "Frequent", group: "", order: 649),
        "3:sparse_infill_density": Location(page: "Frequent", group: "", order: 650),
        "3:wall_loops": Location(page: "Frequent", group: "", order: 651),
        "3:enable_support": Location(page: "Frequent", group: "", order: 652),
    ]
}

/// Native hook configuration writes the same post_process field desktop Orca uses.
struct NativeProcessingPanel: View {
    @ObservedObject var engine: OrcaEngine
    @State private var commands = ""
    @State private var message = ""
    private func applyScripts() {
        let lines = commands.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard engine.applyConfigOption(key: "post_process", value: NativePostProcessing.serializeCommands(lines)) else {
            message = engine.lastMessage
            return
        }
        if engine.userProcessNames.contains(engine.selectedProcess) {
            _ = engine.saveUserProcess(name: engine.selectedProcess)
            message = engine.lastMessage
        } else {
            message = String(localized: "Applied to this session. Save a user process preset to keep the change.")
        }
    }

    var body: some View {
        Form {
            Section("G-code post-processing") {
                Text("Hooks run after slicing, before sharing or sending G-code.")
                TextField("Scripts (one command per line)", text: $commands, axis: .vertical)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Apply") { applyScripts() }
                Button("Use Zmod preprocessing") {
                    commands = "zmod-preprocess.py"
                    applyScripts()
                }
                Button("Disable scripts") {
                    commands = ""
                    applyScripts()
                }
                if !message.isEmpty { Text(message).font(.caption) }
            }.disabled(engine.sessionBusy || engine.presetsLoading || engine.sliceRunning)
            Section("Zmod · native implementation") {
                Text("Adds MD5 and filament metadata. Object outlines use the upstream 0.2 mm simplification default. Existing Python and compiled Zmod command paths resolve to this implementation.")
                Text("Supported arguments: --no-simplify-objects, --simplify-objects <mm>.")
                Link("Zmod source and documentation", destination: URL(string: "https://github.com/ghzserg/zmod_preprocess")!)
            }
            #if ORCA_BUNDLED_PLUGINS
            BundledPluginControls(engine: engine, selection: nil)
                .disabled(engine.sessionBusy || engine.presetsLoading || engine.sliceRunning)
            #endif
            Section("Desktop plugin compatibility") {
                Text("Cloud packages, arbitrary scripts and desktop libraries cannot run here. Unsupported script commands stop export with an error.")
            }
        }.navigationTitle("Post-processing plugins")
            .onAppear { commands = engine.postProcessingScripts().joined(separator: "\n") }
    }
}

#if ORCA_BUNDLED_PLUGINS
/// Process and the plugin manager share settings, defaults and slice invalidation.
struct BundledPluginControls: View {
    @ObservedObject var engine: OrcaEngine
    let selection: BundledPlugin?
    @AppStorage(NativePostProcessing.insetEnabledKey) private var insetEnabled = false
    @AppStorage(NativePostProcessing.insetDistanceKey) private var insetMM = 1.0
    @AppStorage(NativePostProcessing.fuzzyEnabledKey) private var fuzzyEnabled = false
    @AppStorage(NativePostProcessing.fuzzyThicknessKey) private var fuzzyThickness = 0.3
    @AppStorage(NativePostProcessing.fuzzyDistanceKey) private var fuzzyDistance = 0.8
    @AppStorage(NativePostProcessing.fuzzyHolesKey) private var fuzzyHoles = true
    @AppStorage(NativePostProcessing.fuzzySkipFirstKey) private var fuzzySkipFirst = true
    @AppStorage(NativePostProcessing.twistifyEnabledKey) private var twistifyEnabled = false
    @AppStorage(NativePostProcessing.twistifyTwistKey) private var twistifyTwist = 1.0
    @AppStorage(NativePostProcessing.twistifyTaperKey) private var twistifyTaper = 0.0
    @AppStorage(NativePostProcessing.twistifyWobbleKey) private var twistifyWobble = 0.0
    @AppStorage(NativePostProcessing.twistifyPeriodKey) private var twistifyPeriod = 20.0
    @AppStorage(NativePostProcessing.twistifyScaleKey) private var twistifyScale = 0.05
    @AppStorage(NativePostProcessing.stampEnabledKey) private var stampEnabled = false
    @AppStorage(NativePostProcessing.stampTextKey) private var stampText = ""

    var body: some View {
        if selection == nil || selection == .inset {
            Section("Inset Every Slice") {
                Toggle("Inset Every Slice", isOn: $insetEnabled)
                    .accessibilityIdentifier("plugin-inset")
                    .onChange(of: insetEnabled) { _ in engine.layerPluginChanged() }
                if insetEnabled {
                    Stepper(value: $insetMM, in: 0.01...10.0, step: 0.01) {
                        Text("Inset \(insetMM, specifier: "%.2f") mm")
                    }
                    .onChange(of: insetMM) { _ in engine.layerPluginChanged() }
                }
                Text("Shrinks the sliced contours of every part before walls and infill. Thin features can disappear. This applies to all plates and presets on this device. Check Preview before printing.")
            }
        }
        if selection == nil || selection == .fuzzy {
            Section("Fuzzy Slices") {
                Toggle("Fuzzy Slices", isOn: $fuzzyEnabled)
                    .accessibilityIdentifier("plugin-fuzzy-slices")
                    .onChange(of: fuzzyEnabled) { _ in engine.layerPluginChanged() }
                if fuzzyEnabled {
                    Stepper(value: $fuzzyThickness, in: 0.01...1.0, step: 0.01) {
                        Text("Thickness \(fuzzyThickness, specifier: "%.2f") mm")
                    }
                    .onChange(of: fuzzyThickness) { _ in engine.layerPluginChanged() }
                    Stepper(value: $fuzzyDistance, in: 0.1...10.0, step: 0.1) {
                        Text("Point distance \(fuzzyDistance, specifier: "%.1f") mm")
                    }
                    .onChange(of: fuzzyDistance) { _ in engine.layerPluginChanged() }
                    Toggle("Fuzz hole contours", isOn: $fuzzyHoles)
                        .onChange(of: fuzzyHoles) { _ in engine.layerPluginChanged() }
                    Toggle("Skip first layer", isOn: $fuzzySkipFirst)
                        .onChange(of: fuzzySkipFirst) { _ in engine.layerPluginChanged() }
                }
                Text("Jitters the slice contours before walls and infill on all plates. Review Preview before printing.")
            }
        }
        if selection == nil || selection == .twistify {
            Section("Twistify") {
                Toggle("Twistify", isOn: $twistifyEnabled)
                    .accessibilityIdentifier("plugin-twistify")
                    .onChange(of: twistifyEnabled) { _ in engine.layerPluginChanged() }
                if twistifyEnabled {
                    twistifyField("Twist (°/mm)", value: $twistifyTwist, range: -20...20, digits: 1)
                    twistifyField("Taper (/mm)", value: $twistifyTaper, range: -0.05...0.05, digits: 3)
                    twistifyField("Wobble amplitude (mm)", value: $twistifyWobble, range: 0...10, digits: 1)
                    twistifyField("Wobble period (mm)", value: $twistifyPeriod, range: 1...120, digits: 1)
                    twistifyField("Minimum scale", value: $twistifyScale, range: 0.01...1, digits: 2)
                }
                Text("Twists, tapers and shifts layers around each object’s center. The first object layer keeps its footprint. Review every plate in Preview before printing.")
            }
        }
        if selection == nil || selection == .stamp {
            Section("G-code Stamp") {
                Toggle("G-code Stamp", isOn: $stampEnabled)
                    .accessibilityIdentifier("plugin-gcode-stamp")
                    .onChange(of: stampEnabled) { _ in engine.layerPluginChanged() }
                if stampEnabled {
                    TextField("Comment (optional)", text: $stampText)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .onChange(of: stampText) { _ in engine.layerPluginChanged() }
                }
                Text("Orca’s Python example adds a comment after the first line. It runs after process scripts on each new slice. This setting applies across presets on this device.")
            }
        }
    }

    private func twistifyField(_ title: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>,
                               digits: Int) -> some View {
        LabeledContent(title) {
            TextField(title, value: value, format: .number.precision(.fractionLength(0...digits)))
                .keyboardType(.numbersAndPunctuation)
                .multilineTextAlignment(.trailing)
                .onChange(of: value.wrappedValue) { input in
                    if input.isFinite {
                        value.wrappedValue = min(range.upperBound, max(range.lowerBound, input))
                    }
                    engine.layerPluginChanged()
                }
        }
    }

}
#endif
