import Foundation
import Combine

enum DocumentImportKind {
    case automatic
    case toolpath
    case model(append: Bool)
    case settings(preset: Int?)
}

struct DocumentImportRequest: Identifiable {
    let id = UUID()
    let kind: DocumentImportKind
    var isSettings: Bool {
        if case .settings = kind { return true }
        return false
    }
}

struct ImportedDocument: Identifiable {
    let id = UUID()
    let url: URL
    let kind: DocumentImportKind
}

struct DocumentImportStore {
    let directory: URL
    // Files may report a dynamic UTI. Keep the final check on the staged file
    // extension, matching the readers in Model::read_from_file and read_from_step.
    static let modelExtensions: Set<String> = [
        "stl", "obj", "3mf", "amf", "step", "stp", "svg", "drc",
        "glb", "gltf", "fbx", "usd", "usda", "usdc", "usdz", "abc", "ply"
    ]
    static let settingsExtensions: Set<String> = ["json", "orca_printer", "orca_filament", "orca_bundle", "zip"]
    static let toolpathExtensions: Set<String> = ["gcode", "gco", "g"]
    static func isSlicedArchive(_ url: URL) -> Bool {
        url.lastPathComponent.lowercased().hasSuffix(".gcode.3mf")
    }
    static let models = DocumentImportStore(directory: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("OrcaSlicer/Imports", isDirectory: true))
    static let temporary = DocumentImportStore(directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("OrcaSlicer/ImportStaging", isDirectory: true))

    static func isPresetCatalog(_ url: URL) throws -> Bool {
        if ["orca_printer", "orca_filament", "orca_bundle", "zip"].contains(url.pathExtension.lowercased()) { return true }
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        if object?["type"] != nil { return true }
        let identities = ["printer_settings_id", "filament_settings_id", "print_settings_id"]
        return identities.filter { object?[$0] != nil }.count == 1
    }

    func owns(_ url: URL) -> Bool {
        url.isFileURL && url.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/")
    }

    /// File-provider URLs may be placeholders or security-scoped. Coordinate the
    /// actual read while access is held, and never overwrite the source by name.
    func copy(_ source: URL) throws -> URL {
        guard source.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        if owns(source), FileManager.default.fileExists(atPath: source.path) { return source }
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var copied = false
        defer { if !copied { try? FileManager.default.removeItem(at: folder) } }
        let destination = folder.appendingPathComponent(source.lastPathComponent)
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            result = Result {
                guard try readable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                try FileManager.default.copyItem(at: readable, to: destination)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        try result.get()
        copied = true
        return destination
    }
}

@MainActor
final class DocumentInbox: ObservableObject {
    @Published private(set) var pending: [ImportedDocument] = []
    @Published var errorMessage = ""
    @Published private(set) var receiving = 0

    func receive(_ url: URL, kind: DocumentImportKind = .automatic) {
        // Hold provider access before dismissing the picker; staging continues
        // asynchronously after its delegate has returned.
        let accessed = url.startAccessingSecurityScopedResource()
        receiving += 1
        Task {
            defer {
                receiving -= 1
                if accessed { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let extensionName = url.pathExtension.lowercased()
                let isSettings = DocumentImportStore.settingsExtensions.contains(extensionName)
                let isToolpath = DocumentImportStore.toolpathExtensions.contains(extensionName) || DocumentImportStore.isSlicedArchive(url)
                guard DocumentImportStore.modelExtensions.contains(extensionName) || isSettings ||
                        DocumentImportStore.toolpathExtensions.contains(extensionName) else {
                    errorMessage = String(localized: "Choose a model, G-code, JSON settings file, or Orca preset bundle.")
                    return
                }
                if case .settings = kind, !isSettings {
                    errorMessage = String(localized: "Choose JSON settings or an Orca preset bundle.")
                    return
                }
                let resolved: DocumentImportKind
                switch kind {
                case .automatic where isToolpath: resolved = .toolpath
                case .model where isToolpath: resolved = .toolpath
                case .automatic: resolved = isSettings ? .settings(preset: nil) : .model(append: false)
                case .model where isSettings: resolved = .settings(preset: nil)
                default: resolved = kind
                }
                let local = try await Task.detached(priority: .userInitiated) {
                    if RecentProjectFiles.shared.reachable(url) { return url }
                    return try DocumentImportStore.models.copy(url)
                }.value
                pending.append(ImportedDocument(url: local, kind: resolved))
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func takeNext() -> ImportedDocument? {
        pending.isEmpty ? nil : pending.removeFirst()
    }
}

/// Index app-owned files relative to Documents. The sandbox prefix can change
/// after an update or when LiveContainer relocates the guest app.
struct RecentProjectFiles {
    let root: URL
    static let shared = RecentProjectFiles(root: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("OrcaSlicer", isDirectory: true))

    func key(for url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let path = url.standardizedFileURL.path
        let prefix = root.standardizedFileURL.path + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let key = String(path.dropFirst(prefix.count))
        return resolve(key) == nil ? nil : key
    }

    func resolve(_ key: String) -> URL? {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "Imports" || parts[0] == "Projects",
              UUID(uuidString: String(parts[1])) != nil,
              !parts[2].isEmpty, parts[2] != ".", parts[2] != "..", !key.utf8.contains(0) else { return nil }
        let url = root.appendingPathComponent(key)
        let ext = url.pathExtension.lowercased()
        guard DocumentImportStore.modelExtensions.contains(ext) ||
                DocumentImportStore.toolpathExtensions.contains(ext) else { return nil }
        return url
    }

    func entries(_ saved: [String]) -> [String] {
        var result: [String] = []
        for path in saved {
            let key: String
            if path.hasPrefix("/") {
                guard let base = path.range(of: "/OrcaSlicer/", options: .backwards) else { continue }
                key = String(path[base.upperBound...])
            } else { key = path }
            guard resolve(key) != nil, !result.contains(key) else { continue }
            result.append(key)
            if result.count == 12 { break }
        }
        return result
    }

    func reachable(_ url: URL) -> Bool {
        guard let key = key(for: url), let item = resolve(key) else { return false }
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        return item.resolvingSymlinksInPath().standardizedFileURL.path == base.appendingPathComponent(key).path &&
            (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
}
