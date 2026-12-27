import Foundation
import Combine

enum DocumentImportKind {
    case automatic
    case toolpath
    case model(append: Bool)
    case modelArchive
    case settings(preset: Int?)
}

struct DocumentImportRequest: Identifiable {
    let id = UUID()
    let kind: DocumentImportKind
    var multipleModels: Bool {
        if case .model = kind { return true }
        return false
    }
}

struct ImportedDocument: Identifiable {
    let id = UUID()
    let url: URL
    let kind: DocumentImportKind
    var additionalModels: [URL] = []

    enum ReplacementScope { case plate, project }

    var replacesProject: Bool {
        if case .model(append: false) = kind { return url.pathExtension.lowercased() == "3mf" }
        return false
    }

    func replacementScope(activeHasModel: Bool, projectHasModels: Bool, canUndoOrRedo: Bool) -> ReplacementScope? {
        guard case .model(append: false) = kind else { return nil }
        if replacesProject { return projectHasModels || canUndoOrRedo ? .project : nil }
        return activeHasModel || canUndoOrRedo ? .plate : nil
    }
}

/// The loader supplies placement and names. Only the app chooses snapshot paths.
/// The active plate is already resident and empty plate slots have no model file.
struct OpenedProjectPlates: Decodable, Sendable {
    struct Plate: Decodable, Sendable {
        let name: String
        let occupied: Bool
    }
    let active: Int
    let plates: [Plate]

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        active = try values.decode(Int.self, forKey: .active)
        plates = try values.decode([Plate].self, forKey: .plates)
        guard plates.indices.contains(active), plates[active].occupied else {
            throw DecodingError.dataCorruptedError(forKey: .active, in: values,
                                                   debugDescription: "Invalid initial plate")
        }
    }
    private enum CodingKeys: CodingKey { case active, plates }

    func snapshot(for index: Int, in directory: URL) -> URL? {
        guard plates.indices.contains(index), active != index, plates[index].occupied else { return nil }
        return directory.appendingPathComponent(String(index)).appendingPathExtension("3mf")
    }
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
    func copy(_ source: URL, maximumBytes: Int? = nil) throws -> URL {
        guard source.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        if owns(source) {
            let base = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
            let resolved = source.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.path.hasPrefix(base),
                  try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            return source
        }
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
                if let maximumBytes {
                    let size = try readable.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    guard let size, size <= maximumBytes else { throw ModelZIPArchive.Failure.limit }
                    let volume = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
                    if let capacity = volume.volumeAvailableCapacity, capacity < size {
                        throw CocoaError(.fileWriteOutOfSpace)
                    }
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

    /// A multi-selection is one ordered batch. Acquire all grants in the
    /// picker callback and finish staging before changing the active plate.
    func receiveSelection(_ urls: [URL], kind: DocumentImportKind) {
        guard let first = urls.first else { return }
        if urls.count == 1 { receive(first, kind: kind); return }
        guard case .model = kind, urls.allSatisfy({
            $0.isFileURL && DocumentImportStore.modelExtensions.contains($0.pathExtension.lowercased()) &&
                !DocumentImportStore.isSlicedArchive($0)
        }) else {
            errorMessage = String(localized: "Choose only model files together. Open sliced files, settings and archives individually.")
            return
        }
        let grants = urls.filter { $0.startAccessingSecurityScopedResource() }
        receiving += 1
        Task {
            defer {
                for url in grants { url.stopAccessingSecurityScopedResource() }
                receiving -= 1
            }
            do {
                let staged = try await Task.detached(priority: .userInitiated) {
                    var newFolders = [URL]()
                    do {
                        return try urls.map { url in
                            if RecentProjectFiles.shared.reachable(url) { return url }
                            let staged = try DocumentImportStore.models.copy(url)
                            if staged != url { newFolders.append(staged.deletingLastPathComponent()) }
                            return staged
                        }
                    } catch {
                        for folder in newFolders { try? FileManager.default.removeItem(at: folder) }
                        throw error
                    }
                }.value
                pending.append(ImportedDocument(url: staged[0], kind: kind, additionalModels: Array(staged.dropFirst())))
            } catch { errorMessage = error.localizedDescription }
        }
    }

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
                let isModelArchive: Bool
                if case .modelArchive = kind {
                    guard extensionName == "zip" else {
                        errorMessage = String(localized: "Choose a ZIP archive containing models.")
                        return
                    }
                    isModelArchive = true
                } else {
                    isModelArchive = false
                }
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
                    if isModelArchive {
                        return try DocumentImportStore.temporary.copy(url, maximumBytes: ModelZIPArchive.maximumArchiveBytes)
                    }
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

final class ModelZIPArchive: Identifiable, Sendable {
    struct Member: Identifiable, Decodable, Sendable {
        let id: Int32
        let path: String
        let size: UInt64
        let crc: UInt32

        var filename: String { String(path.split(separator: "/").last ?? "") }
    }

    enum Failure: LocalizedError {
        case invalid, noModels, limit, noSpace, write, unavailable

        var errorDescription: String? {
            switch self {
            case .invalid: return String(localized: "Cannot read the ZIP archive or the selected model is damaged.")
            case .noModels: return String(localized: "This ZIP archive contains no supported model files.")
            case .limit: return String(localized: "ZIP archives can be up to 2 GiB, and selected models can total up to 1 GiB.")
            case .noSpace: return String(localized: "Free more storage space before importing these models.")
            case .write: return String(localized: "Cannot save the extracted model.")
            case .unavailable: return String(localized: "Model ZIP import requires the native engine.")
            }
        }

        init(status: Int32) {
            switch status {
            case -4: self = .limit
            case -5: self = .noSpace
            case -6, -7: self = .write
            default: self = .invalid
            }
        }
    }

    static let maximumArchiveBytes = 2 * 1024 * 1024 * 1024
    static let maximumSelectionBytes: UInt64 = 1024 * 1024 * 1024
    let id = UUID()
    let source: URL
    let members: [Member]

    private init(source: URL, members: [Member]) {
        self.source = source
        self.members = members
    }

    deinit { Self.discardStagedArchive(source) }

    private static func discardStagedArchive(_ source: URL) {
        let folder = source.deletingLastPathComponent()
        let staging = DocumentImportStore.temporary.directory.standardizedFileURL
        if folder.deletingLastPathComponent().standardizedFileURL.path == staging.path,
           UUID(uuidString: folder.lastPathComponent) != nil {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    static func read(_ url: URL) throws -> ModelZIPArchive {
        do {
            #if ORCA_LINKED
            var status: Int32 = 0
            guard let raw = url.path.withCString({ orca_model_zip_members_json($0, &status) }) else {
                throw Failure(status: status)
            }
            let entries = try JSONDecoder().decode([Member].self, from: Data(String(cString: raw).utf8))
            guard !entries.isEmpty else { throw Failure.noModels }
            return ModelZIPArchive(source: url, members: entries)
            #else
            throw Failure.unavailable
            #endif
        } catch {
            discardStagedArchive(url)
            throw error
        }
    }

    func extract(_ selected: [Member]) throws -> [URL] {
        #if ORCA_LINKED
        guard selected.reduce(UInt64(0), { $0 + $1.size }) <= Self.maximumSelectionBytes else { throw Failure.limit }
        let files = FileManager.default
        var directories: [URL] = []
        do {
            return try selected.map { member in
                // ZIP member paths are labels only. Each file has its own
                // import directory, so identical basenames never collide.
                let directory = DocumentImportStore.models.directory
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                try files.createDirectory(at: directory, withIntermediateDirectories: true)
                directories.append(directory)
                let name = member.filename
                let ext = (name as NSString).pathExtension
                let leaf = name.utf8.count <= 240 ? name : "Model \(member.id + 1).\(ext)"
                let destination = directory.appendingPathComponent(leaf)
                let status = source.path.withCString { archive in
                    destination.path.withCString { output in
                        orca_model_zip_extract(archive, member.id, member.size, member.crc, output)
                    }
                }
                guard status == 0 else { throw Failure(status: status) }
                return destination
            }
        } catch {
            for directory in directories { try? files.removeItem(at: directory) }
            throw error
        }
        #else
        throw Failure.unavailable
        #endif
    }
}
