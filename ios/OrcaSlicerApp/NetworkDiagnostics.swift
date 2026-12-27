import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Network)
import Network
#endif

struct NetworkDiagnosticTarget: Identifiable, Sendable {
    enum Route: String, Sendable {
        case primary, remote, cloud, publicSite

        var title: String {
            switch self {
            case .primary: return String(localized: "Primary route")
            case .remote: return String(localized: "Remote or VPN route")
            case .cloud: return String(localized: "Orca Cloud")
            case .publicSite: return String(localized: "Public website")
            }
        }

        var isPrinter: Bool { self == .primary || self == .remote }
    }

    enum Transport: Sendable {
        case http(URL)
        case tcp(host: String, port: UInt16)

        var reportName: String {
            switch self {
            case .http(let url): return url.scheme == "https" ? "HTTPS" : "HTTP"
            case .tcp: return "TCP"
            }
        }
    }

    let id = UUID()
    let title: String
    let route: Route
    let transport: Transport

    /// Exercise the endpoint origin without sending a saved path, query, or credential.
    static func origin(_ endpoint: URL) -> URL? {
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let host = parts.host, !host.isEmpty,
              host.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil,
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              parts.user == nil, parts.password == nil else { return nil }
        parts.scheme = scheme
        parts.percentEncodedPath = "/"
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }
}

enum NetworkDiagnosticOutcome: Equatable, Sendable {
    case http(Int), tcpConnected, dns, tls, timeout, unreachable, offline
    case localNetworkDenied, transportSecurity, cancelled, unsupported

    var title: String {
        switch self {
        case .http(let status): return String(localized: "HTTP \(status)")
        case .tcpConnected: return String(localized: "TCP connected")
        case .dns: return String(localized: "Name lookup failed")
        case .tls: return String(localized: "TLS verification failed")
        case .timeout: return String(localized: "Timed out")
        case .unreachable: return String(localized: "Connection failed")
        case .offline: return String(localized: "Network unavailable")
        case .localNetworkDenied: return String(localized: "Local Network access denied")
        case .transportSecurity: return String(localized: "Connection blocked by transport security")
        case .cancelled: return String(localized: "Canceled")
        case .unsupported: return String(localized: "TCP check unavailable")
        }
    }

    var advice: String? {
        switch self {
        case .http(let status) where (300...399).contains(status):
            return String(localized: "The endpoint responded with a redirect. Check the saved service address.")
        case .http(401), .http(403):
            return String(localized: "The endpoint responded. Verify access with Connect in Device.")
        case .http(let status) where (500...599).contains(status):
            return String(localized: "The endpoint responded with a server error. Check the printer or service and retry.")
        case .dns:
            return String(localized: "Check the hostname and the connection to the network that resolves it.")
        case .tls:
            return String(localized: "Check that the address matches the trusted certificate and that the device date and time are correct.")
        case .timeout, .unreachable:
            return String(localized: "Check the printer’s power, address and port. For a remote route, verify the VPN or HTTPS relay.")
        case .offline:
            return String(localized: "Check Wi-Fi or cellular access. For a printer on your LAN, check Local Network access in Settings.")
        case .localNetworkDenied:
            return String(localized: "Allow Local Network access for OrcaSlicer in Settings, then run the test again.")
        case .transportSecurity:
            return String(localized: "Check the configured printer route and use HTTPS if the endpoint supports it.")
        default: return nil
        }
    }

    var reportName: String {
        switch self {
        case .http(let code): return "HTTP \(code)"
        case .tcpConnected: return "connected"
        case .dns: return "name lookup failed"
        case .tls: return "TLS verification failed"
        case .timeout: return "timed out"
        case .unreachable: return "connection failed"
        case .offline: return "network unavailable"
        case .localNetworkDenied: return "local network denied"
        case .transportSecurity: return "transport security blocked"
        case .cancelled: return "canceled"
        case .unsupported: return "transport unavailable"
        }
    }
}

struct NetworkDiagnosticResult: Sendable {
    let outcome: NetworkDiagnosticOutcome
    let elapsedMilliseconds: Int
    var dnsMilliseconds: Int? = nil
    var connectMilliseconds: Int? = nil
    var tlsMilliseconds: Int? = nil

    var reportTimings: String {
        var timings = ["total \(elapsedMilliseconds) ms"]
        if let dnsMilliseconds { timings.append("DNS \(dnsMilliseconds) ms") }
        if let connectMilliseconds { timings.append("connect \(connectMilliseconds) ms") }
        if let tlsMilliseconds { timings.append("TLS \(tlsMilliseconds) ms") }
        return timings.joined(separator: ", ")
    }
}

enum NetworkDiagnostics {
    static func run(_ target: NetworkDiagnosticTarget, timeout: TimeInterval = 7) async -> NetworkDiagnosticResult {
        guard !Task.isCancelled else { return NetworkDiagnosticResult(outcome: .cancelled, elapsedMilliseconds: 0) }
        let clock = ContinuousClock()
        let start = clock.now
        let outcome: NetworkDiagnosticOutcome
        var phases = DiagnosticHTTPMetrics.Phases()
        switch target.transport {
        case .tcp(let host, let port):
            outcome = await testTCP(host: host, port: port, timeout: timeout)
        case .http(let url):
            let (httpState, timings) = await testHTTP(url, timeout: timeout)
            var state = httpState
            if state == .offline, target.route.isPrinter, let host = url.host {
                if let port = UInt16(exactly: url.port ?? (url.scheme == "https" ? 443 : 80)),
                   await testTCP(host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
                                 port: port, timeout: min(2, timeout)) == .localNetworkDenied {
                    state = .localNetworkDenied
                }
            }
            outcome = state
            phases = timings
        }
        let elapsed = start.duration(to: clock.now).components
        let milliseconds = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        return NetworkDiagnosticResult(outcome: Task.isCancelled ? .cancelled : outcome, elapsedMilliseconds: milliseconds,
                                       dnsMilliseconds: phases.dns, connectMilliseconds: phases.connect, tlsMilliseconds: phases.tls)
    }

    private static func testHTTP(_ url: URL, timeout: TimeInterval) async -> (NetworkDiagnosticOutcome, DiagnosticHTTPMetrics.Phases) {
        guard NetworkDiagnosticTarget.origin(url) != nil, url.query == nil, url.fragment == nil else {
            return (.unreachable, DiagnosticHTTPMetrics.Phases())
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let delegate = DiagnosticHTTPMetrics()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "HEAD"
        do {
            try Task.checkCancellation()
            let (_, response) = try await session.data(for: request)
            return ((response as? HTTPURLResponse).map { .http($0.statusCode) } ?? .unreachable, delegate.phases)
        } catch let error as URLError {
            let outcome: NetworkDiagnosticOutcome
            switch error.code {
            case .cancelled: outcome = .cancelled
            case .cannotFindHost, .dnsLookupFailed: outcome = .dns
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
                 .clientCertificateRequired: outcome = .tls
            case .appTransportSecurityRequiresSecureConnection: outcome = .transportSecurity
            case .timedOut: outcome = .timeout
            case .notConnectedToInternet, .dataNotAllowed: outcome = .offline
            default: outcome = .unreachable
            }
            return (outcome, delegate.phases)
        } catch {
            return (Task.isCancelled ? .cancelled : .unreachable, delegate.phases)
        }
    }

    private static func testTCP(host: String, port: UInt16, timeout: TimeInterval) async -> NetworkDiagnosticOutcome {
        #if canImport(Network)
        guard let port = NWEndpoint.Port(rawValue: port) else { return .unreachable }
        return await DiagnosticTCPConnection(host: host, port: port).run(timeout: timeout)
        #else
        return .unsupported
        #endif
    }

    static func redactedReport(version: String, revision: String, system: String,
                               rows: [(NetworkDiagnosticTarget, NetworkDiagnosticResult)]) -> String {
        func versionText(_ value: String) -> String {
            let safe = value.utf8.prefix(64).filter {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }
            return safe.isEmpty ? "Unknown" : String(decoding: safe, as: UTF8.self)
        }
        var lines = ["OrcaSlicer Network Test", "Version \(versionText(version))", "Build \(versionText(revision))",
                     "iOS \(versionText(system))", ""]
        for (index, row) in rows.enumerated() {
            // Use only enum labels and measurements. Never interpolate a target name, URL or error body.
            let (target, result) = row
            lines.append("Test \(index + 1) [\(target.route.rawValue), \(target.transport.reportName)] \(result.outcome.reportName) (\(result.reportTimings))")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

private final class DiagnosticHTTPMetrics: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    struct Phases { var dns: Int?; var connect: Int?; var tls: Int? }
    private let lock = NSLock()
    private var values = Phases()
    var phases: Phases { lock.withLock { values } }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        #if canImport(Security)
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        #endif
        completionHandler(.rejectProtectionSpace, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let transaction = metrics.transactionMetrics.last else { return }
        func milliseconds(_ start: Date?, _ end: Date?) -> Int? {
            guard let start, let end else { return nil }
            let seconds = end.timeIntervalSince(start)
            return seconds >= 0 && seconds <= 60 ? Int(seconds * 1000) : nil
        }
        lock.withLock {
            values = Phases(dns: milliseconds(transaction.domainLookupStartDate, transaction.domainLookupEndDate),
                            connect: milliseconds(transaction.connectStartDate, transaction.connectEndDate),
                            tls: milliseconds(transaction.secureConnectionStartDate, transaction.secureConnectionEndDate))
        }
    }
}

#if canImport(Network)
private final class DiagnosticTCPConnection: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.orcaslicer.ios.network-diagnostics")
    private let connection: NWConnection
    private var continuation: CheckedContinuation<NetworkDiagnosticOutcome, Never>?
    private var finished: NetworkDiagnosticOutcome?

    init(host: String, port: NWEndpoint.Port) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
    }

    func run(timeout: TimeInterval) async -> NetworkDiagnosticOutcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async {
                    if let done = self.finished { continuation.resume(returning: done); return }
                    self.continuation = continuation
                    self.connection.stateUpdateHandler = { [weak self] in self?.stateChanged($0) }
                    self.connection.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                        guard let self else { return }
                        self.finish(self.networkDenied ? .localNetworkDenied : .timeout)
                    }
                }
            }
        } onCancel: { queue.async { self.finish(.cancelled) } }
    }

    private var networkDenied: Bool {
        guard let path = connection.currentPath, path.status == .unsatisfied else { return false }
        return path.unsatisfiedReason == .localNetworkDenied
    }

    private func stateChanged(_ state: NWConnection.State) {
        if networkDenied { finish(.localNetworkDenied); return }
        switch state {
        case .ready: finish(.tcpConnected)
        case .failed(let error):
            switch error {
            case .dns: finish(.dns)
            case .tls: finish(.tls)
            case .posix(.ETIMEDOUT): finish(.timeout)
            case .posix(.ENETDOWN), .posix(.ENETUNREACH): finish(.offline)
            default: finish(.unreachable)
            }
        case .cancelled: finish(.cancelled)
        default: break
        }
    }

    private func finish(_ outcome: NetworkDiagnosticOutcome) {
        guard finished == nil else { return }
        finished = outcome
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation?.resume(returning: outcome)
        continuation = nil
    }
}
#endif

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import UIKit

enum NetworkHelpMode: String, Identifiable {
    case networkTest, troubleshoot

    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .networkTest: return "Network Test"
        case .troubleshoot: return "Troubleshoot Center"
        }
    }
}

struct NetworkHelpPanel: View {
    let mode: NetworkHelpMode
    @State private var targets: [NetworkDiagnosticTarget]
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Set<UUID> = []
    @State private var results: [UUID: NetworkDiagnosticResult] = [:]
    @State private var running: UUID?
    @State private var task: Task<Void, Never>?
    @State private var exporting = false
    @State private var exportError: String?
    @State private var document = DiagnosticReport(text: "")

    init(mode: NetworkHelpMode, printers: [PrinterConnection]) {
        self.mode = mode
        _targets = State(initialValue: Self.makeTargets(printers))
    }

    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    private let revision = Bundle.main.object(forInfoDictionaryKey: "OrcaBuildRevision") as? String ?? "Unknown"
    private var systemVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    var body: some View {
        NavigationStack {
            Form {
                if mode == .troubleshoot {
                    Section("System information") {
                        LabeledContent("OrcaSlicer", value: version)
                        LabeledContent("Build", value: revision)
                        LabeledContent("iOS", value: systemVersion)
                        Link("Troubleshooting guide", destination: URL(string: "https://www.orcaslicer.com/wiki/troubleshoot_center")!)
                    }
                }
                Section {
                    if targets.contains(where: { $0.route.isPrinter }) {
                        ForEach(targets.filter { $0.route.isPrinter }, content: targetRow)
                    } else {
                        Text("Save a printer in Device to test its routes.")
                    }
                } header: { Text("Saved printer routes") }
                Section("Online services") {
                    ForEach(targets.filter { !$0.route.isPrinter }, content: targetRow)
                }
                Section {
                    if let task {
                        Button("Cancel tests") { task.cancel() }
                    } else {
                        Button("Run selected tests", action: run)
                            .disabled(selection.isEmpty)
                    }
                } footer: {
                    Text("Tests use unauthenticated HTTP HEAD requests and TCP connections to the selected routes.")
                }
                Section {
                    Button("Open OrcaSlicer Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    Button("Export redacted report", action: exportReport)
                        .disabled(results.isEmpty || task != nil)
                    if let exportError { Text(exportError).foregroundStyle(.secondary) }
                } footer: {
                    Text("The redacted report is limited to app and iOS versions, test types, outcomes and timings.")
                }
            }
            .navigationTitle(mode.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onDisappear { task?.cancel() }
        .fileExporter(isPresented: $exporting, document: document, contentType: .plainText,
                      defaultFilename: "OrcaSlicer Network Report") { outcome in
            if case .failure = outcome { exportError = String(localized: "Could not save the network report.") }
        }
    }

    private func targetRow(_ target: NetworkDiagnosticTarget) -> some View {
        Toggle(isOn: Binding(get: { selection.contains(target.id) }, set: { selected in
            if selected { selection.insert(target.id) } else { selection.remove(target.id) }
        })) {
            VStack(alignment: .leading, spacing: 4) {
                Text(target.title)
                Text("\(target.route.title) · \(target.transport.reportName)").font(.caption).foregroundStyle(.secondary)
                switch target.transport {
                case .http(let url):
                    if let host = url.host {
                        Text(url.port.map { "\(host):\($0)" } ?? host).font(.caption.monospaced())
                    }
                case .tcp(let host, let port):
                    Text(verbatim: "\(host):\(port)").font(.caption.monospaced())
                }
                if running == target.id {
                    ProgressView("Testing…").font(.caption)
                } else if let result = results[target.id] {
                    Text("\(result.outcome.title) · \(result.elapsedMilliseconds) ms").font(.caption)
                    if let advice = result.outcome.advice {
                        Text(advice).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .disabled(task != nil)
    }

    private func run() {
        guard task == nil else { return }
        let selected = targets.filter { selection.contains($0.id) }
        for target in selected { results.removeValue(forKey: target.id) }
        task = Task { @MainActor in
            defer { running = nil; task = nil }
            for target in selected {
                guard !Task.isCancelled else { break }
                running = target.id
                results[target.id] = await NetworkDiagnostics.run(target)
            }
        }
    }

    private func exportReport() {
        let rows = targets.compactMap { target in results[target.id].map { (target, $0) } }
        document = DiagnosticReport(text: NetworkDiagnostics.redactedReport(
            version: version, revision: revision, system: systemVersion, rows: rows
        ))
        exportError = nil
        exporting = true
    }

    private static func makeTargets(_ printers: [PrinterConnection]) -> [NetworkDiagnosticTarget] {
        var targets: [NetworkDiagnosticTarget] = []
        for printer in printers {
            let main = PrinterConnection.validatedAddress(printer.address, kind: printer.kind)
            if let main { targets += printerTargets(printer, endpoint: main, route: .primary) }
            if let remote = printer.remoteAddress {
                var selectedRoute = printer
                selectedRoute.useRemote = true
                if selectedRoute.connectionAddress == remote,
                   let endpoint = PrinterConnection.validatedAddress(remote, kind: printer.kind), endpoint != main {
                    targets += printerTargets(printer, endpoint: endpoint, route: .remote)
                }
            }
        }
        targets += [
            NetworkDiagnosticTarget(title: String(localized: "Authentication service"), route: .cloud, transport: .http(OrcaCloudEndpoints.auth)),
            NetworkDiagnosticTarget(title: String(localized: "Orca Cloud API"), route: .cloud, transport: .http(OrcaCloudEndpoints.api)),
            NetworkDiagnosticTarget(title: "GitHub", route: .publicSite, transport: .http(URL(string: "https://github.com")!))
        ]
        return targets
    }

    private static func printerTargets(_ printer: PrinterConnection, endpoint: URL, route: NetworkDiagnosticTarget.Route)
        -> [NetworkDiagnosticTarget] {
        guard let hostname = endpoint.host else { return [] }
        let host = hostname.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if endpoint.scheme == "tcp", let number = endpoint.port, let port = UInt16(exactly: number) {
            return [NetworkDiagnosticTarget(title: printer.name, route: route, transport: .tcp(host: host, port: port))]
        }
        guard let origin = NetworkDiagnosticTarget.origin(endpoint) else { return [] }
        var targets = [NetworkDiagnosticTarget(title: printer.name, route: route, transport: .http(origin))]
        let auxiliaryPort: Int?
        switch printer.kind {
        case SerialPrintHostKind.mks.rawValue: auxiliaryPort = 8080
        case CrealityPrintClient.kind: auxiliaryPort = CrealityPrintClient.webSocketURL(for: endpoint)?.port
        case ElegooLinkMode.sdcp.rawValue: auxiliaryPort = ElegooLinkClient.webSocketURL(for: endpoint)?.port
        default: auxiliaryPort = nil
        }
        if let auxiliaryPort, let port = UInt16(exactly: auxiliaryPort) {
            targets.append(NetworkDiagnosticTarget(title: printer.name, route: route, transport: .tcp(host: host, port: port)))
        }
        return targets
    }
}

private struct DiagnosticReport: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
#endif
