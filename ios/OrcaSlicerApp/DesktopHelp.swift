import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct DesktopTip: Identifiable, Equatable {
    let id: String
    let title: String
    let body: String
    let documentation: URL?

    static func catalog(from source: String) -> [Self] {
        var tips: [Self] = []
        var ids: Set<String> = []
        var id: String?
        var text: String?
        var link: URL?
        func append() {
            guard let id, !id.isEmpty, let text, !ids.contains(id) else { return }
            let rendered = plainText(text)
            guard let boundary = rendered.firstIndex(of: "\n") else { return }
            let title = String(rendered[..<boundary]).trimmingCharacters(in: .whitespacesAndNewlines)
            let body = String(rendered[rendered.index(after: boundary)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !body.isEmpty else { return }
            tips.append(Self(id: id, title: title, body: body, documentation: link))
            ids.insert(id)
        }

        for line in source.split(whereSeparator: \.isNewline) {
            let row = line.trimmingCharacters(in: .whitespaces)
            guard !row.hasPrefix("#"), !row.hasPrefix(";") else { continue }
            if row.hasPrefix("["), row.hasSuffix("]") {
                append()
                id = row.hasPrefix("[hint:") ? String(row.dropFirst(6).dropLast()) : nil
                text = nil
                link = nil
                continue
            }
            guard id != nil, let separator = row.firstIndex(of: "=") else { continue }
            let key = row[..<separator].trimmingCharacters(in: .whitespaces)
            let value = row[row.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if key == "text" {
                text = value
            } else if key == "documentation_link",
                      let url = URL(string: value), url.scheme == "https",
                      url.host == "www.orcaslicer.com", url.user == nil, url.password == nil,
                      url.path.hasPrefix("/wiki/") {
                link = url
            }
        }
        append()
        return tips
    }

    private static func plainText(_ source: String) -> String {
        var result = ""
        var escaping = false
        for character in source {
            if escaping {
                switch character {
                case "n": result.append("\n")
                case "r": result.append("\r")
                case "t": result.append("\t")
                case "\\", "\"": result.append(character)
                default:
                    result.append("\\")
                    result.append(character)
                }
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                result.append(character)
            }
        }
        if escaping { result.append("\\") }
        for marker in ["<b>", "</b>", "<a>", "</a>"] {
            result = result.replacingOccurrences(of: marker, with: "")
        }
        return result
    }

    static func dailyIndex(count: Int, on date: Date = Date(), calendar: Calendar = .current) -> Int {
        guard count > 0 else { return 0 }
        let epoch = calendar.startOfDay(for: Date(timeIntervalSince1970: 0))
        let day = calendar.dateComponents([.day], from: epoch, to: calendar.startOfDay(for: date)).day ?? 0
        return wrapped(day, count: count)
    }

    static func wrapped(_ index: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let remainder = index % count
        return remainder < 0 ? remainder + count : remainder
    }
}

struct PortBuildSource: Equatable, Sendable {
    let repository: String
    let branch: String
    let revision: String

    init?(repository: String, branch: String, revision: String) {
        let components = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2, components.allSatisfy({
            !$0.isEmpty && $0.utf8.count <= 100 && $0 != "." && $0 != ".."
                && $0.utf8.allSatisfy { Self.alphanumeric($0) || [45, 46, 95].contains($0) }
        }), !branch.isEmpty, branch.utf8.count <= 200, !branch.contains(".."),
              !branch.hasPrefix("/"), !branch.hasSuffix("/"), !branch.contains("//"),
              branch.utf8.allSatisfy({ Self.alphanumeric($0) || [45, 46, 47, 95].contains($0) }),
              Self.validRevision(revision) else { return nil }
        self.repository = repository
        self.branch = branch
        self.revision = revision.lowercased()
    }

    fileprivate static func validRevision(_ text: String) -> Bool {
        text.utf8.count == 40 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }
    }

    private static func alphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    var workflowPage: URL {
        URL(string: "https://github.com/\(repository)/actions/workflows/ios-engine.yml")!
    }
}

enum PortBuildUpdateError: LocalizedError {
    case unavailable, rateLimit, invalidResponse, status(Int)

    var errorDescription: String? {
        switch self {
        case .unavailable: return String(localized: "GitHub build information is unavailable. Try again when online.")
        case .rateLimit: return String(localized: "GitHub is limiting public build checks. Try again later.")
        case .invalidResponse: return String(localized: "GitHub did not return valid iOS build information.")
        case .status(let code): return String(localized: "GitHub returned HTTP \(code) while checking builds.")
        }
    }
}

struct PortBuildUpdate: Equatable, Sendable {
    enum Relation: Equatable, Sendable { case newer, same, installedAhead, diverged, noBuild }
    let relation: Relation
    let candidateRevision: String?
    let details: URL
}

struct PortBuildUpdateClient: Sendable {
    private struct Runs: Decodable {
        struct Run: Decodable {
            let id: UInt64
            let head_branch: String?
            let head_sha: String
            let status: String
            let conclusion: String?
            let event: String
        }
        let workflow_runs: [Run]
    }

    private struct Comparison: Decodable {
        let status: String
        let ahead_by: Int
        let behind_by: Int
    }

    var api = URL(string: "https://api.github.com")!

    func check(_ source: PortBuildSource) async throws -> PortBuildUpdate {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration, delegate: PortBuildNoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let repository = api.appendingPathComponent("repos/\(source.repository)")
        let runsURL = repository.appendingPathComponent("actions/workflows/ios-engine.yml/runs")
        var parts = URLComponents(url: runsURL, resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "branch", value: source.branch),
                            URLQueryItem(name: "event", value: "workflow_dispatch"),
                            URLQueryItem(name: "status", value: "success"), URLQueryItem(name: "per_page", value: "10")]

        let runs: Runs = try await read(parts.url!, session: session)
        guard let candidate = runs.workflow_runs.first(where: {
            $0.status == "completed" && $0.conclusion == "success"
                && $0.event == "workflow_dispatch" && $0.head_branch == source.branch
        }) else { return PortBuildUpdate(relation: .noBuild, candidateRevision: nil, details: source.workflowPage) }
        guard candidate.id > 0, PortBuildSource.validRevision(candidate.head_sha) else { throw PortBuildUpdateError.invalidResponse }
        let revision = candidate.head_sha.lowercased()
        let details = URL(string: "https://github.com/\(source.repository)/actions/runs/\(candidate.id)")!
        if revision == source.revision { return PortBuildUpdate(relation: .same, candidateRevision: revision, details: details) }
        let compareURL = repository.appendingPathComponent("compare/\(source.revision)...\(revision)")
        var compareParts = URLComponents(url: compareURL, resolvingAgainstBaseURL: false)!
        compareParts.queryItems = [URLQueryItem(name: "per_page", value: "1")]
        let comparison: Comparison = try await read(compareParts.url!, session: session)
        let relation: PortBuildUpdate.Relation
        switch comparison.status {
        case "ahead" where comparison.ahead_by > 0 && comparison.behind_by == 0: relation = .newer
        case "behind" where comparison.behind_by > 0 && comparison.ahead_by == 0: relation = .installedAhead
        case "diverged" where comparison.ahead_by > 0 && comparison.behind_by > 0: relation = .diverged
        case "identical" where comparison.ahead_by == 0 && comparison.behind_by == 0: relation = .same
        default: throw PortBuildUpdateError.invalidResponse
        }
        return PortBuildUpdate(relation: relation, candidateRevision: revision, details: details)
    }

    private func read<Value: Decodable>(_ url: URL, session: URLSession) async throws -> Value {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("OrcaSlicer-iOS", forHTTPHeaderField: "User-Agent")
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await session.data(for: request) }
        catch {
            try Task.checkCancellation()
            throw PortBuildUpdateError.unavailable
        }
        guard let http = response as? HTTPURLResponse else { throw PortBuildUpdateError.invalidResponse }
        if http.statusCode == 429 || (http.statusCode == 403 && http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0") {
            throw PortBuildUpdateError.rateLimit
        }
        guard http.statusCode == 200 else { throw PortBuildUpdateError.status(http.statusCode) }
        guard data.count <= 4_194_304, let decoded = try? JSONDecoder().decode(Value.self, from: data) else {
            throw PortBuildUpdateError.invalidResponse
        }
        return decoded
    }
}

private final class PortBuildNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

#if os(iOS)
import SwiftUI

enum DesktopHelpMode: Int, Identifiable {
    case tips, updates, configuration, migrateFilaments

    var id: Int { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .tips: return "Tip of the Day"
        case .updates: return "Check for Updates"
        case .configuration: return "Configuration Folder"
        case .migrateFilaments: return "Migrate Filament Presets"
        }
    }
}

struct DesktopHelpPanel: View {
    let mode: DesktopHelpMode
    @ObservedObject var engine: OrcaEngine
    @Environment(\.dismiss) private var dismiss
    @State private var showFolder = false

    var body: some View {
        NavigationStack {
            Group {
                switch mode {
                case .tips: DesktopTipPanel()
                case .updates: PortBuildUpdatePanel()
                case .configuration: configuration
                case .migrateFilaments: FilamentMigrationPanel(engine: engine)
                }
            }
            .navigationTitle(mode.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.disabled(mode == .migrateFilaments && engine.sessionBusy)
                }
            }
        }
    }

    private var configuration: some View {
        Form {
            Section("Files") {
                Text("On My iPhone or iPad → OrcaSlicer → OrcaSlicer")
                Button("Browse configuration folder…") { showFolder = true }
                    .disabled(!FileManager.default.fileExists(atPath: engine.dataDirectoryURL.path))
            }
            Section {
                Text("Use Files to copy the configuration folder for a backup or browse its contents.")
                    .foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $showFolder) {
            NativeDocumentPicker(multipleModels: false, onPick: { _ in }, onDismiss: { showFolder = false },
                                 openingDirectory: engine.dataDirectoryURL)
        }
    }
}

private struct FilamentMigrationPanel: View {
    @ObservedObject var engine: OrcaEngine
    @State private var report: OrcaEngine.FilamentMigrationReport?
    @State private var failure: String?
    @State private var working = false
    @State private var confirm = false

    var body: some View {
        Form {
            Section {
                Text("Restore printer compatibility that local filament presets inherited before the OrcaSlicer 2.5 profile changes.")
                Button("Review presets") { run(apply: false) }
                    .disabled(working || engine.sessionBusy)
                if working { ProgressView(engine.sessionBusyMessage) }
                if let failure { Text(failure).foregroundStyle(.secondary) }
            }

            if let report {
                switch report.state {
                case .review:
                    if let presets = report.presets, !presets.isEmpty {
                        ForEach(presets) { preset in
                            Section(preset.name) {
                                LabeledContent("Based on", value: preset.parent)
                                ForEach(preset.printers, id: \.self) { Text($0) }
                            }
                        }
                        Button("Back Up and Migrate…") { confirm = true }.disabled(working || engine.sessionBusy)
                    } else {
                        Text("No local filament presets need migration.")
                    }
                case .stale:
                    Text("The preset catalog changed. Review the current presets before migrating.")
                case .busy:
                    Text("The user presets folder is busy. Review the presets again and retry.")
                    backup(report)
                case .backupFailed:
                    Text("The backup could not be saved. No presets were migrated.")
                case .finished:
                    if let failed = report.failed, !failed.isEmpty {
                        Section("Presets that could not be migrated") {
                            ForEach(failed, id: \.self) { Text($0) }
                        }
                    } else {
                        Text("Filament presets migrated. You can select them again from the filament list.")
                    }
                    backup(report)
                }
            }
        }
        .interactiveDismissDisabled(working)
        .confirmationDialog("Migrate the reviewed filament presets?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Back Up and Migrate") { run(apply: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("OrcaSlicer will save a ZIP backup of the user presets folder before applying the listed changes.")
        }
    }

    @ViewBuilder
    private func backup(_ report: OrcaEngine.FilamentMigrationReport) -> some View {
        if let backup = report.backup {
            Section("Backup in the configuration folder") { Text(backup).textSelection(.enabled) }
        }
    }

    private func run(apply: Bool) {
        working = true
        report = nil
        failure = nil
        Task { @MainActor in
            report = await engine.migrateLegacyFilamentPresets(apply: apply)
            if report == nil { failure = engine.lastMessage }
            working = false
        }
    }
}

private struct DesktopTipPanel: View {
    private static let catalog: [DesktopTip] = {
        guard let url = Bundle.main.url(forResource: "hints", withExtension: "ini"),
              let contents = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return DesktopTip.catalog(from: contents)
    }()
    @State private var index = DesktopTip.dailyIndex(count: DesktopTipPanel.catalog.count)

    var body: some View {
        if Self.catalog.isEmpty {
            Text("The bundled tip catalog is unavailable.").padding()
        } else {
            let tip = Self.catalog[index]
            List {
                Section {
                    Text(tip.title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text(tip.body)
                    if let note = mobileNote(for: tip.id) { Text(note).foregroundStyle(.secondary) }
                    if let documentation = tip.documentation { Link("Read in the OrcaSlicer Wiki", destination: documentation) }
                }
                HStack {
                    Button("Previous") { move(by: -1) }.buttonStyle(.bordered)
                    Spacer()
                    Text("\(index + 1) of \(Self.catalog.count)").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("Next") { move(by: 1) }.buttonStyle(.bordered)
                }
            }
        }
    }

    private func move(by offset: Int) {
        index = DesktopTip.wrapped(index + offset, count: Self.catalog.count)
    }

    private func mobileNote(for tip: String) -> LocalizedStringKey? {
        switch tip {
        case "G-code window": return "On iOS, open Preview controls and expand G-code source."
        case "Switch workspaces": return "On iOS, tap Prepare or Preview in the workspace tabs."
        case "How to use keyboard shortcuts": return "Open Keyboard shortcuts from the workspace menu to see iOS controls."
        case "Lay on Face": return "In Prepare, choose Lay on face. Tap a copy to see its stable faces, then tap a highlighted face to place it on the bed."
        case "Fix Model": return "On iOS, open Objects and tools and use Repair."
        case "Simplify Model": return "On iOS, open Objects and tools and use Simplify."
        case "Slicing Parameter Table": return "On iOS, select an object and open Object settings to edit its overrides."
        default: return nil
        }
    }
}

private struct PortBuildUpdatePanel: View {
    private struct InstalledBuild {
        let version: String
        let displayRevision: String
        let source: PortBuildSource?

        init(bundle: Bundle = .main) {
            version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
            displayRevision = bundle.object(forInfoDictionaryKey: "OrcaBuildRevision") as? String ?? "—"
            source = PortBuildSource(repository: bundle.object(forInfoDictionaryKey: "OrcaBuildRepository") as? String ?? "",
                                     branch: bundle.object(forInfoDictionaryKey: "OrcaBuildBranch") as? String ?? "",
                                     revision: bundle.object(forInfoDictionaryKey: "OrcaBuildSourceRevision") as? String ?? "")
        }
    }

    private let installed = InstalledBuild()
    @State private var result: PortBuildUpdate?
    @State private var failure: String?
    @State private var request: Task<Void, Never>?

    var body: some View {
        Form {
            Section("Installed iOS build") {
                LabeledContent("Version", value: installed.version)
                LabeledContent("Revision", value: installed.displayRevision)
                if let source = installed.source { LabeledContent("Branch", value: source.branch) }
            }

            if let source = installed.source {
                Section {
                    Button("Check now") { check(source) }.disabled(request != nil)
                    if request != nil { ProgressView("Checking GitHub…") }
                    if let failure { Text(failure).foregroundStyle(.secondary) }
                    if let result {
                        Text(status(for: result.relation))
                        if let revision = result.candidateRevision {
                            LabeledContent("Latest successful revision", value: String(revision.prefix(12)))
                        }
                        Link(result.relation == .noBuild ? "View iOS build workflow" : "View iOS build on GitHub",
                             destination: result.details)
                    }
                } footer: {
                    Text("Check the latest successful iOS build on this branch using public GitHub metadata. Build artifacts are unsigned.")
                }
            } else {
                Section {
                    Text("This build has no public iOS build channel recorded.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onDisappear {
            request?.cancel()
            request = nil
        }
    }

    private func check(_ source: PortBuildSource) {
        result = nil
        failure = nil
        request = Task { @MainActor in
            do {
                let checked = try await PortBuildUpdateClient().check(source)
                try Task.checkCancellation()
                result = checked
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            request = nil
        }
    }

    private func status(for relation: PortBuildUpdate.Relation) -> LocalizedStringKey {
        switch relation {
        case .newer: return "A newer revision completed the iOS CI build."
        case .same: return "This revision matches the latest successful iOS CI build."
        case .installedAhead: return "Your revision is ahead of the latest successful iOS CI build."
        case .diverged: return "The installed revision and latest iOS CI build have different histories."
        case .noBuild: return "No successful iOS CI builds were found for this branch."
        }
    }
}
#endif
