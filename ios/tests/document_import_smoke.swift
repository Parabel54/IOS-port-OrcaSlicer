import Foundation

@main
struct DocumentImportSmoke {
    @MainActor
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let store = DocumentImportStore(directory: root.appendingPathComponent("imports"))
        let source = root.appendingPathComponent("model.3mf")
        let bytes = Data("3MF fixture".utf8)
        try bytes.write(to: source)
        let first = try store.copy(source)
        precondition(first != source)
        let original = try Data(contentsOf: source)
        let imported = try Data(contentsOf: first)
        precondition(original == bytes && imported == bytes)
        let same = try store.copy(first)
        precondition(same == first) // Reopening staged files must not delete the source.
        let project = ImportedDocument(url: source, kind: .model(append: false))
        let mesh = ImportedDocument(url: root.appendingPathComponent("gear.stl"), kind: .model(append: false))
        let append = ImportedDocument(url: source, kind: .model(append: true))
        let toolpath = ImportedDocument(url: source, kind: .toolpath)
        precondition(project.replacementScope(activeHasModel: false, projectHasModels: true, canUndoOrRedo: false) == .project)
        precondition(mesh.replacementScope(activeHasModel: false, projectHasModels: true, canUndoOrRedo: false) == nil)
        precondition(mesh.replacementScope(activeHasModel: false, projectHasModels: false, canUndoOrRedo: true) == .plate)
        for nonReplacing in [append, toolpath] {
            precondition(nonReplacing.replacementScope(activeHasModel: true, projectHasModels: true, canUndoOrRedo: true) == nil)
        }
        let metadata = """
            {"active":1,"plates":[{"name":"","occupied":false},{"name":"First","occupied":true},
                                  {"name":"../Third","occupied":true}]}
            """
        let layout = try JSONDecoder().decode(OpenedProjectPlates.self, from: Data(metadata.utf8))
        precondition(layout.snapshot(for: 0, in: root) == nil && layout.snapshot(for: 1, in: root) == nil)
        precondition(layout.snapshot(for: 2, in: root) == root.appendingPathComponent("2.3mf"))
        precondition(layout.snapshot(for: 3, in: root) == nil)
        let empty = metadata.replacingOccurrences(of: "active\":1", with: "active\":0")
        precondition((try? JSONDecoder().decode(OpenedProjectPlates.self, from: Data(empty.utf8))) == nil)
        print("PASS: replacement scope, blank slots, resident plate, snapshot paths and invalid manifests")
        let otherFolder = root.appendingPathComponent("other")
        try fm.createDirectory(at: otherFolder, withIntermediateDirectories: true)
        let other = otherFolder.appendingPathComponent("model.3mf")
        try Data("different file".utf8).write(to: other)
        let second = try store.copy(other)
        precondition(second != first && second.lastPathComponent == first.lastPathComponent)
        let stillOriginal = try Data(contentsOf: first)
        precondition(stillOriginal == bytes)
        let history = RecentProjectFiles(root: root.appendingPathComponent("OrcaSlicer"))
        let importKey = "Imports/\(UUID().uuidString)/part.3mf"
        let savedKey = "Projects/\(UUID().uuidString)/Cube - Plate 1.3mf"
        let toolpathKey = "Imports/\(UUID().uuidString)/part.GCODE"
        let keys = [importKey, savedKey, toolpathKey]
        let importedFile = history.resolve(importKey)!
        for key in keys {
            let url = history.resolve(key)!
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            precondition(history.key(for: url) == key && history.reachable(url))
        }
        let old = "/previous/container/Documents/OrcaSlicer/" + importKey
        precondition(history.entries([old, savedKey, importKey, "untrusted", toolpathKey]) == keys)
        let overflow = (0..<21).map { "Imports/\(UUID().uuidString)/item-\($0).stl" }
        precondition(history.entries(overflow) == Array(overflow.prefix(12)))
        precondition(history.resolve("Imports/../test.3mf") == nil)
        precondition(history.resolve("Imports/\(UUID().uuidString)/other/x.3mf") == nil)
        precondition(history.resolve("Projects/\(UUID().uuidString)/settings.json") == nil)
        precondition(history.key(for: source) == nil)
        try fm.removeItem(at: importedFile)
        precondition(!history.reachable(importedFile))
        try fm.createSymbolicLink(at: importedFile, withDestinationURL: source)
        precondition(!history.reachable(importedFile))
        print("PASS: recent models, projects and toolpaths, container relocation, path checks, 12-item cap, duplicates and missing files")
        do { _ = try store.copy(root.appendingPathComponent("missing.stl")); preconditionFailure("Missing file accepted") }
        catch {}
        do { _ = try store.copy(URL(string: "https://example.invalid/model.stl")!); preconditionFailure("Remote URL accepted as a file") }
        catch {}
        let settings = root.appendingPathComponent("settings.json")
        try Data(#"{"name":"Whole session","printer_settings_id":"Printer","filament_settings_id":["PLA"],"print_settings_id":"Process"}"#.utf8).write(to: settings)
        let overlay = try DocumentImportStore.isPresetCatalog(settings)
        precondition(!overlay)
        try Data(#"{"name":"PLA","type":"filament","filament_settings_id":["PLA"]}"#.utf8).write(to: settings)
        let filament = try DocumentImportStore.isPresetCatalog(settings)
        precondition(filament)
        let inbox = DocumentInbox()
        inbox.receiveSelection([source, other], kind: .model(append: true))
        for _ in 0..<2000 where inbox.receiving > 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        guard let batch = inbox.takeNext(), batch.additionalModels.count == 1, inbox.pending.isEmpty,
              case .model(true) = batch.kind, try Data(contentsOf: batch.url) == bytes,
              try Data(contentsOf: batch.additionalModels[0]) == Data("different file".utf8) else {
            preconditionFailure("Multiple Files selection lost order, content or append mode")
        }
        for url in [batch.url] + batch.additionalModels { try fm.removeItem(at: url.deletingLastPathComponent()) }
        inbox.receiveSelection([source, root.appendingPathComponent("missing.stl")], kind: .model(append: false))
        for _ in 0..<2000 where inbox.receiving > 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        precondition(inbox.pending.isEmpty && !inbox.errorMessage.isEmpty)
        inbox.errorMessage = ""
        inbox.receiveSelection([source, root.appendingPathComponent("job.gcode.3mf")], kind: .model(append: false))
        precondition(inbox.pending.isEmpty && !inbox.errorMessage.isEmpty && inbox.receiving == 0)
        inbox.errorMessage = ""
        print("PASS: ordered multi-model selection, failed staging and mixed toolpath rejection")
        for ext in DocumentImportStore.modelExtensions.sorted() {
            let source = root.appendingPathComponent("model." + ext.uppercased())
            try bytes.write(to: source)
            for append in [false, true] {
                inbox.receive(source, kind: append ? .model(append: true) : .automatic)
                for _ in 0..<2000 where inbox.receiving > 0 { try await Task.sleep(nanoseconds: 1_000_000) }
                guard let imported = inbox.takeNext(), case .model(let actual) = imported.kind,
                      actual == append, imported.url.lastPathComponent == source.lastPathComponent else {
                    preconditionFailure("Incorrect model routing for \(ext)")
                }
                try fm.removeItem(at: imported.url.deletingLastPathComponent())
            }
        }
        print("PASS: direct and append model routing for \(DocumentImportStore.modelExtensions.count) file extensions")
        for ext in ["orca_printer", "orca_filament", "orca_bundle", "zip", "json"] {
            let source = root.appendingPathComponent("presets." + ext)
            try bytes.write(to: source)
            inbox.receive(source, kind: .model(append: false))
            for _ in 0..<2000 where inbox.receiving > 0 { try await Task.sleep(nanoseconds: 1_000_000) }
            guard let imported = inbox.takeNext(), case .settings = imported.kind else {
                preconditionFailure("Preset bundle was sent to model reader")
            }
            try fm.removeItem(at: imported.url.deletingLastPathComponent())
        }
        for ext in ["gcode", "gco", "g", "gcode.3mf", "GCODE.3MF"] {
            let source = root.appendingPathComponent("toolpaths." + ext)
            try bytes.write(to: source)
            inbox.receive(source, kind: .model(append: true))
            for _ in 0..<2000 where inbox.receiving > 0 { try await Task.sleep(nanoseconds: 1_000_000) }
            guard let imported = inbox.takeNext(), case .toolpath = imported.kind else {
                preconditionFailure("G-code was sent to the model reader")
            }
            let staged = try Data(contentsOf: imported.url)
            precondition(staged == bytes)
            try fm.removeItem(at: imported.url.deletingLastPathComponent())
        }
        print("PASS: G-code aliases and sliced 3MF archives route to the read-only preview from Open/Add")
        let archive = root.appendingPathComponent("models.ZIP")
        try bytes.write(to: archive)
        inbox.receive(archive, kind: .modelArchive)
        for _ in 0..<2000 where inbox.receiving > 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        guard let queued = inbox.takeNext(), case .modelArchive = queued.kind,
              DocumentImportStore.temporary.owns(queued.url) else {
            preconditionFailure("Explicit model ZIP did not route to temporary archive staging")
        }
        try fm.removeItem(at: queued.url.deletingLastPathComponent())
        inbox.receive(source, kind: .modelArchive)
        for _ in 0..<2000 where inbox.receiving > 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        precondition(inbox.pending.isEmpty && !inbox.errorMessage.isEmpty)
        do {
            _ = try store.copy(archive, maximumBytes: bytes.count - 1)
            preconditionFailure("Oversized archive copy accepted")
        } catch ModelZIPArchive.Failure.limit {}
        print("PASS: explicit model ZIP routing and staging limits preserve the preset and 3MF routes")
        print("PASS: JSON and Orca/ZIP bundles route to settings even from Open model")
        print("PASS: coordinated document imports, source preservation, same-name isolation, reopen and failure handling")
    }
}
