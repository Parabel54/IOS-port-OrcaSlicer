import Foundation

enum CrealityPrintError: LocalizedError {
    case credential, printerInfo, route, folder, wrongJob, fileNotListed, socket

    var errorDescription: String? {
        switch self {
        case .credential: return String(localized: "Enter a Creality Print API key without spaces or control characters.")
        case .printerInfo: return String(localized: "The Creality Print server did not identify its printer model.")
        case .route: return String(localized: "Starting a Creality print requires a direct HTTP printer address with WebSocket port 9999 reachable.")
        case .folder: return String(localized: "This Creality model uploads to the root G-code folder. Clear the upload folder and try again.")
        case .wrongJob: return String(localized: "Upload the current G-code to this Creality printer before starting.")
        case .fileNotListed: return String(localized: "The Creality printer did not list the uploaded file. Check the printer’s file list.")
        case .socket: return String(localized: "The Creality Print WebSocket request failed. Check the printer before trying again.")
        }
    }
}

struct CrealityPrintInfo: Decodable, Sendable {
    let model: String

    // Matches CrealityPrint::model_supports_multi_color on desktop. These models omit the path field.
    var supportsCFS: Bool {
        ["F008", "F012", "F016", "F021", "F022", "K1", "K1 Max", "K1 Max_CFS-C",
         "K1 SE", "K1 SE_CFS-C", "K1C", "K1C_CFS-C", "K1_CFS-C"].contains(model)
    }
}

struct CrealityPrintUploadedJob: Sendable {
    let id = UUID()
    let endpoint: URL
    let source: URL
    let filename: String
    let folder: String
    fileprivate let model: CrealityPrintInfo
    fileprivate let fileVersion: CrealityFileVersion

    var remotePath: String { folder.isEmpty ? filename : "\(folder)/\(filename)" }

    func matches(endpoint: URL?, source: URL?) -> Bool {
        self.endpoint == endpoint && self.source == source
    }
}

private struct CrealityFileVersion: Equatable, Sendable {
    let size: Int
    let modified: Date

    init(_ url: URL) throws {
        size = try PrinterHostHTTP.gcodeFileSize(url)
        guard let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
            throw PrinterFileTransferError.invalidFile
        }
        modified = date
    }
}

protocol CrealityPrintSocket: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close()
}

final class CrealityURLSessionSocket: CrealityPrintSocket, Sendable {
    let task: URLSessionWebSocketTask

    init(url: URL, session: URLSession) {
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 2_097_152
        task.resume()
    }

    func send(_ text: String) async throws { try await task.send(.string(text)) }

    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): return text
        case .data(let data): return String(decoding: data, as: UTF8.self)
        @unknown default: throw CrealityPrintError.socket
        }
    }

    func close() { task.cancel(with: .normalClosure, reason: nil) }
}

struct CrealityPrintClient: Sendable {
    static let kind = "Creality Print"
    let endpoint: URL
    private let apiKey: String
    private let session: URLSession
    private let makeSocket: @Sendable (URL) -> any CrealityPrintSocket

    init(address: String, apiKey: String, session: URLSession = PrinterHostHTTP.session,
         socket: (@Sendable (URL) -> any CrealityPrintSocket)? = nil) throws {
        guard let endpoint = PrinterConnection.validatedAddress(address, kind: Self.kind) else {
            throw ConnectionError.invalidAddress
        }
        self.endpoint = endpoint
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw CrealityPrintError.credential }
        self.apiKey = key
        self.session = session
        self.makeSocket = socket ?? { CrealityURLSessionSocket(url: $0, session: session) }
    }

    static func webSocketURL(for endpoint: URL?) -> URL? {
        guard let endpoint, var route = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              route.scheme?.lowercased() == "http", route.path.isEmpty || route.path == "/" else { return nil }
        route.scheme = "ws"
        route.port = 9999
        route.path = "/"
        return route.url
    }

    func connect() async throws -> CrealityPrintInfo {
        let response = try await PrinterHostHTTP.performTransfer(request("info", timeout: 5), session: session)
        guard let info = try? JSONDecoder().decode(CrealityPrintInfo.self, from: response),
              !info.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              info.model.utf8.count <= 128, info.model.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CrealityPrintError.printerInfo
        }
        return info
    }

    func upload(source: URL, folder: String = "") async throws -> CrealityPrintUploadedJob {
        let version = try CrealityFileVersion(source)
        let folder = try PrinterHostHTTP.uploadFolder(folder)
        let info = try await connect()
        guard !info.supportsCFS || folder.isEmpty else { throw CrealityPrintError.folder }
        let filename = source.lastPathComponent.replacingOccurrences(of: " ", with: "_")
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let segment = filename.addingPercentEncoding(withAllowedCharacters: unreserved) else {
            throw PrinterFileTransferError.invalidFile
        }
        let body = try PrinterHostHTTP.prepareUpload(source: source, fileField: "file",
                                                    fields: info.supportsCFS ? [] : [("path", folder)], filename: filename)
        defer { try? FileManager.default.removeItem(at: body.url) }
        var request = try request("upload/" + segment, timeout: 300)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(body.boundary)", forHTTPHeaderField: "Content-Type")
        _ = try await PrinterHostHTTP.performTransfer(request, session: session, file: body.url)
        guard try CrealityFileVersion(source) == version else { throw CrealityPrintError.wrongJob }
        return CrealityPrintUploadedJob(endpoint: endpoint, source: source, filename: filename, folder: folder,
                                        model: info, fileVersion: version)
    }

    func startFromSpool(_ job: CrealityPrintUploadedJob, source: URL,
                        isCurrent: @escaping @MainActor @Sendable () -> Bool = { true }) async throws {
        guard job.matches(endpoint: endpoint, source: source), try CrealityFileVersion(source) == job.fileVersion else {
            throw CrealityPrintError.wrongJob
        }
        guard let url = Self.webSocketURL(for: endpoint) else { throw CrealityPrintError.route }
        let info = try await connect()
        guard info.model == job.model.model else { throw CrealityPrintError.wrongJob }
        let path = try await withSocket(url, timeout: .seconds(5)) { socket in
            try await listedPath(job.remotePath, on: socket)
        }
        guard await isCurrent(), try CrealityFileVersion(source) == job.fileVersion else {
            throw CrealityPrintError.wrongJob
        }
        var parameters: [String: Any] = ["opGcodeFile": "printprt:" + path]
        if info.supportsCFS { parameters["enableSelfTest"] = 0 }
        let command = try Self.command("set", parameters)
        // Some firmware closes the list connection after replying. Send the start on a fresh connection.
        try await withSocket(url, timeout: .seconds(5)) { socket in
            guard await isCurrent() else { throw CrealityPrintError.wrongJob }
            try Task.checkCancellation()
            try await socket.send(command)
            // Allow firmware to process the text frame before sending the close frame.
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private func request(_ path: String, timeout: TimeInterval) throws -> URLRequest {
        guard var address = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw ConnectionError.invalidAddress
        }
        let base = address.percentEncodedPath
        address.percentEncodedPath = (base.hasSuffix("/") ? String(base.dropLast()) : base) + "/" + path
        guard let url = address.url else { throw ConnectionError.invalidAddress }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if !apiKey.isEmpty { request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization") }
        return request
    }

    private func withSocket<Result: Sendable>(_ url: URL, timeout: Duration,
                                              operation: @escaping @Sendable (any CrealityPrintSocket) async throws -> Result)
        async throws -> Result {
        try Task.checkCancellation()
        let socket = makeSocket(url)
        do {
            return try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Result.self) { group in
                    defer { socket.close(); group.cancelAll() }
                    group.addTask { try await operation(socket) }
                    group.addTask {
                        try await Task.sleep(for: timeout)
                        throw CrealityPrintError.socket
                    }
                    guard let result = try await group.next() else { throw CrealityPrintError.socket }
                    return result
                }
            } onCancel: {
                socket.close()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CrealityPrintError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw CrealityPrintError.socket
        }
    }

    private func listedPath(_ remotePath: String, on socket: any CrealityPrintSocket) async throws -> String {
        let request = try Self.command("get", ["reqGcodeFile": 1])
        // Firmware may finish indexing a just-uploaded file after the first reply.
        for attempt in 0..<4 {
            try await socket.send(request)
            while true {
                try Task.checkCancellation()
                let text = try await socket.receive()
                if text.contains("heart_beat") {
                    try await socket.send("ok")
                } else if let paths = Self.listedPaths(text, remotePath: remotePath) {
                    if paths.count == 1, let path = paths.first { return path }
                    if paths.count > 1 { throw CrealityPrintError.fileNotListed }
                    break
                }
            }
            if attempt < 3 { try await Task.sleep(for: .milliseconds(500)) }
        }
        throw CrealityPrintError.fileNotListed
    }

    private static func command(_ method: String, _ params: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["method": method, "params": params])
        return String(decoding: data, as: UTF8.self)
    }

    private static func listedPaths(_ text: String, remotePath: String) -> Set<String>? {
        guard let reply = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            return nil
        }
        let paths: [String]
        if let files = reply["retGcodeFileInfo2"] as? [[String: Any]] {
            paths = files.compactMap { $0["path"] as? String }
        } else if let legacy = reply["retGcodeFileInfo"] as? [String: Any], let list = legacy["fileInfo"] as? String,
                  let filename = remotePath.split(separator: "/").last {
            // The legacy list is folder:name:size:...; names can contain ':' and ';'.
            let field = ":\(filename):"
            var candidates: [String] = []
            var start = list.startIndex
            while let match = list.range(of: field, range: start..<list.endIndex) {
                let before = list[..<match.lowerBound]
                let begin = before.lastIndex(of: ";").map { list.index(after: $0) } ?? list.startIndex
                let folder = before[begin...]
                candidates.append(String(folder) + "/" + filename)
                start = match.upperBound
            }
            paths = candidates
        } else {
            return nil
        }
        let suffix = "/printer_data/gcodes/" + remotePath
        return Set(paths.filter { path in
            path.hasPrefix("/") && path.hasSuffix(suffix) && !path.contains("\\") &&
            path.rangeOfCharacter(from: .controlCharacters) == nil &&
            path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        })
    }
}
