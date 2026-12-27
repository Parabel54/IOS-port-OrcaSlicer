import Foundation
import Combine
import Security

struct PrinterConnection: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    let address: String
    let kind: String
    var cloudPrinterID: String? = nil
    var serialNumber: String? = nil
    var queueSlug: String? = nil
    var remoteAddress: String? = nil
    var useRemote: Bool? = nil
    var connectionAddress: String { useRemote == true ? (remoteAddress ?? address) : address }

    static func validatedURL(_ address: String) -> URL? {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return parts.url
    }

    static func validatedTCPURL(_ address: String) -> URL? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              var parts = URLComponents(string: text.contains("://") ? text : "tcp://" + text),
              parts.scheme?.lowercased() == "tcp", let host = parts.host, !host.isEmpty,
              !host.contains(where: { $0.isWhitespace }),
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        parts.scheme = "tcp"
        parts.host = host.lowercased()
        parts.port = parts.port ?? 8899
        parts.path = ""
        return parts.url
    }

    static func validatedAddress(_ address: String, kind: String) -> URL? {
        switch kind {
        case "Flashforge TCP": return validatedTCPURL(address)
        case DuetClient.kind, RepetierClient.kind:
            let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
            return validatedURL(text.contains("://") ? text : "http://" + text)
        default: return validatedURL(address)
        }
    }
}

// Only connection metadata lives in preferences. API keys stay in the device Keychain.
struct PrinterCredentialStore {
    var read: (UUID) throws -> String
    var write: (UUID, String) throws -> Void
    var remove: (UUID) throws -> Void

    static let keychain = PrinterCredentialStore(
        read: { id in
            var query = keychainQuery(id)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return "" }
            try check(status)
            guard let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
                throw ConnectionError.credential
            }
            return key
        },
        write: { id, key in
            if key.isEmpty {
                try delete(id)
                return
            }
            let query = keychainQuery(id)
            let attributes: [String: Any] = [kSecValueData as String: Data(key.utf8)]
            let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                var item = query.merging(attributes) { _, value in value }
                item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                try check(SecItemAdd(item as CFDictionary, nil))
            } else {
                try check(status)
            }
        },
        remove: { try delete($0) }
    )

    private static func keychainQuery(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.orcaslicer.ios.printer-credentials",
         kSecAttrAccount as String: id.uuidString]
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw ConnectionError.credential }
    }

    private static func delete(_ id: UUID) throws {
        let status = SecItemDelete(keychainQuery(id) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
}

enum ConnectionError: LocalizedError {
    case invalidAddress, invalidTCPAddress, invalidName, credential, flashforgeCredentials
    var errorDescription: String? {
        switch self {
        case .invalidAddress: return String(localized: "Enter an HTTP or HTTPS printer URL without a username, password, query, or fragment.")
        case .invalidTCPAddress: return String(localized: "Enter a Flashforge TCP address such as tcp://printer.local:8899, without a path or credentials.")
        case .invalidName: return String(localized: "Enter a name for this printer.")
        case .flashforgeCredentials: return String(localized: "Enter the Flashforge serial number and LAN access code.")
        case .credential: return String(localized: "Could not access printer credentials in Keychain. Unlock your device and try again.")
        }
    }
}

@MainActor
final class PrinterConnections: ObservableObject {
    @Published private(set) var printers: [PrinterConnection] = []
    @Published var message = ""
    private let defaults: UserDefaults
    private let credentials: PrinterCredentialStore
    private let storageKey = "orca.ios.printer-connections.v1"
    private var canSave = true

    init(defaults: UserDefaults = .standard, credentials: PrinterCredentialStore = .keychain) {
        self.defaults = defaults
        self.credentials = credentials
        if let data = defaults.data(forKey: storageKey) {
            do { printers = try JSONDecoder().decode([PrinterConnection].self, from: data) }
            catch {
                canSave = false
                message = String(localized: "Saved printer connections could not be read. They have not been overwritten.")
            }
        }
    }

    func save(name: String, address: String, kind: String, apiKey: String, serialNumber: String? = nil,
              queueSlug: String? = nil) {
        guard canSave else { return }
        do {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if kind == "Flashforge", (serialNumber?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ConnectionError.flashforgeCredentials
            }
            guard !name.isEmpty else { throw ConnectionError.invalidName }
            guard let url = PrinterConnection.validatedAddress(address, kind: kind) else {
                if kind == "Flashforge TCP" { throw ConnectionError.invalidTCPAddress }
                throw ConnectionError.invalidAddress
            }
            let address = url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let queue = kind == RepetierClient.kind ? queueSlug : nil
            if kind == RepetierClient.kind, !RepetierClient.validQueueSlug(queue ?? "") { throw RepetierError.queue }
            let existing = printers.firstIndex { $0.address == address && $0.kind == kind && $0.queueSlug == queue }
            let printer = PrinterConnection(id: existing.map { printers[$0].id } ?? UUID(),
                                            name: name, address: address, kind: kind,
                                            cloudPrinterID: existing.flatMap { printers[$0].cloudPrinterID },
                                            serialNumber: serialNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
                                            queueSlug: queue,
                                            remoteAddress: existing.flatMap { printers[$0].remoteAddress },
                                            useRemote: existing.flatMap { printers[$0].useRemote })
            var updated = printers
            if let existing { updated[existing] = printer } else { updated.append(printer) }
            let data = try JSONEncoder().encode(updated)
            let credential = kind == DuetClient.kind ? apiKey : apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            try credentials.write(printer.id, credential)
            defaults.set(data, forKey: storageKey)
            printers = updated
            message = String(localized: "Printer connection saved.")
        } catch { message = error.localizedDescription }
    }

    @discardableResult
    func setRemoteRoute(for printer: PrinterConnection, address: String, enabled: Bool) -> Bool {
        guard canSave, let index = printers.firstIndex(where: { $0.id == printer.id }) else { return false }
        do {
            let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !enabled || !trimmed.isEmpty else { throw ConnectionError.invalidAddress }
            let route = PrinterConnection.validatedAddress(trimmed, kind: printers[index].kind)
            guard trimmed.isEmpty || route != nil else {
                if printers[index].kind == "Flashforge TCP" { throw ConnectionError.invalidTCPAddress }
                throw ConnectionError.invalidAddress
            }
            var updated = printers
            let usesBareAddress = [DuetClient.kind, RepetierClient.kind].contains(printer.kind)
            updated[index].remoteAddress = usesBareAddress ? route?.absoluteString : (trimmed.isEmpty ? nil : trimmed)
            updated[index].useRemote = enabled
            defaults.set(try JSONEncoder().encode(updated), forKey: storageKey)
            printers = updated
            message = "Printer route saved. Select the printer to use this route."
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func link(_ printer: PrinterConnection, toCloudPrinter cloudID: String?) {
        guard canSave, let index = printers.firstIndex(where: { $0.id == printer.id }) else { return }
        var updated = printers
        // A cloud printer has at most one corresponding local connection.
        if let cloudID {
            for i in updated.indices where updated[i].cloudPrinterID == cloudID {
                updated[i].cloudPrinterID = nil
            }
        }
        updated[index].cloudPrinterID = cloudID
        do {
            defaults.set(try JSONEncoder().encode(updated), forKey: storageKey)
            printers = updated
            message = ""
        } catch { message = error.localizedDescription }
    }

    func apiKey(for printer: PrinterConnection) throws -> String {
        try credentials.read(printer.id)
    }

    func remove(_ printer: PrinterConnection) {
        guard canSave else { return }
        do {
            let updated = printers.filter { $0.id != printer.id }
            let data = try JSONEncoder().encode(updated)
            try credentials.remove(printer.id)
            defaults.set(data, forKey: storageKey)
            printers = updated
            message = ""
        } catch { message = error.localizedDescription }
    }
}

struct DuetStatus {
    let state: String
    let filename: String?
    let progress: Double
}

struct DuetUploadedJob {
    let filename: String
    let source: URL
    let endpoint: URL
    fileprivate let api: DuetClient.API
}

enum DuetError: LocalizedError, Equatable {
    case password, noSession, invalidResponse, unreachable, invalidFile, wrongJob
    case uploadRejected, commandRejected, http(Int)

    var errorDescription: String? {
        switch self {
        case .password: return String(localized: "The Duet password was rejected.")
        case .noSession: return String(localized: "Duet has no free connection slots. Try again shortly.")
        case .invalidResponse: return String(localized: "The printer returned an invalid Duet response.")
        case .unreachable: return String(localized: "Could not reach the Duet printer. Check its address and network connection.")
        case .invalidFile: return String(localized: "Choose a readable, nonempty G-code file with a valid filename.")
        case .wrongJob: return String(localized: "Upload the current G-code to this Duet before starting a print or simulation.")
        case .uploadRejected: return String(localized: "Duet rejected the G-code upload.")
        case .commandRejected: return String(localized: "Duet rejected the job command. Check the printer status in Duet Web Control.")
        case .http(let status): return String(localized: "The Duet request failed with HTTP status \(status).")
        }
    }
}

struct DuetClient {
    static let kind = "Duet"

    enum Launch { case print, simulate }
    fileprivate enum API { case firmware, softwareFramework }

    private struct Connection {
        let api: API
        let sessionKey: String?
    }

    private struct FirmwareLogin: Decodable {
        let err: Int
        let sessionKey: UInt32?
        let isEmulated: Bool?
    }

    private struct FrameworkLogin: Decodable { let sessionKey: String }
    private struct ModelResponse<Value: Decodable>: Decodable { let result: Value }
    private struct UploadReply: Decodable { let err: Int }
    private struct CommandReply: Decodable { let buff: Int }

    private struct Job: Decodable {
        struct File: Decodable { let fileName: String?; let size: Double? }
        let file: File?
        let filePosition: Double?
    }

    private struct MachineModel: Decodable {
        struct State: Decodable { let status: String }
        let state: State
        let job: Job?
    }

    private struct LegacyStatus: Decodable {
        let status: String
        let fractionPrinted: Double?
        let fileName: String?
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    let endpoint: URL
    private let password: String
    private let session: URLSession

    init(address: String, password: String, session: URLSession? = nil) throws {
        guard let endpoint = PrinterConnection.validatedAddress(address, kind: Self.kind) else {
            throw ConnectionError.invalidAddress
        }
        self.endpoint = endpoint
        self.password = password.isEmpty ? "reprap" : password
        self.session = session ?? PrinterHostHTTP.session
    }

    func status() async throws -> DuetStatus {
        try await withConnection { connection in
            switch connection.api {
            case .firmware:
                let state: String
                do {
                    let data = try await send("rr_model", query: ["key": "state.status"], connection: connection)
                    state = try decode(ModelResponse<String>.self, data).result
                } catch let DuetError.http(code) where Self.missingEndpoint(code) {
                    let data = try await send("rr_status", query: ["type": "3"], connection: connection)
                    let legacy = try decode(LegacyStatus.self, data)
                    return DuetStatus(state: Self.legacyState(legacy.status), filename: legacy.fileName,
                                      progress: min(max((legacy.fractionPrinted ?? 0) / 100, 0), 1))
                }
                let data = try await send("rr_model", query: ["key": "job", "flags": "d2"], connection: connection)
                return try makeStatus(state: state, job: decode(ModelResponse<Job?>.self, data).result)
            case .softwareFramework:
                let data: Data
                do { data = try await send("machine/status", connection: connection) }
                catch let DuetError.http(code) where Self.missingEndpoint(code) {
                    data = try await send("machine/model", connection: connection)
                }
                let model = try decode(MachineModel.self, data)
                return try makeStatus(state: model.state.status, job: model.job)
            }
        }
    }

    func upload(source: URL) async throws -> DuetUploadedJob {
        let filename = source.lastPathComponent
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\\"/:*?<>|"))
        guard source.isFileURL, ["gcode", "gco", "g"].contains(source.pathExtension.lowercased()),
              filename.rangeOfCharacter(from: forbidden) == nil,
              let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0 else { throw DuetError.invalidFile }

        return try await withConnection { connection in
            switch connection.api {
            case .firmware:
                let data = try await send("rr_upload", method: "POST", query: ["name": "0:/gcodes/\(filename)", "time": Self.timestamp()],
                                          connection: connection, file: source, fileSize: size)
                guard try decode(UploadReply.self, data).err == 0 else { throw DuetError.uploadRejected }
            case .softwareFramework:
                _ = try await send("machine/file/gcodes/\(filename)", method: "PUT", connection: connection,
                                   file: source, fileSize: size, expected: 201...201)
            }
            return DuetUploadedJob(filename: filename, source: source, endpoint: endpoint, api: connection.api)
        }
    }

    func start(_ job: DuetUploadedJob, action: Launch) async throws {
        guard job.endpoint == endpoint else { throw DuetError.wrongJob }
        try await withConnection { connection in
            guard job.api == connection.api else { throw DuetError.wrongJob }
            let code = "\(action == .print ? "M32 " : "M37 P")\"0:/gcodes/\(job.filename)\""
            switch connection.api {
            case .firmware:
                let data = try await send("rr_gcode", query: ["gcode": code], connection: connection)
                guard try decode(CommandReply.self, data).buff > 0 else { throw DuetError.commandRejected }
            case .softwareFramework:
                let data = try await send("machine/code", method: "POST", connection: connection, body: Data(code.utf8))
                guard let reply = String(data: data, encoding: .utf8) else { throw DuetError.invalidResponse }
                if reply.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("error:") {
                    throw DuetError.commandRejected
                }
            }
        }
    }

    private func connect() async throws -> Connection {
        var query = ["password": password, "time": Self.timestamp(), "sessionKey": "yes"]
        do {
            let data = try await send("rr_connect", query: query)
            let response = try decode(FirmwareLogin.self, data)
            switch response.err {
            case 0:
                let connection = Connection(api: .firmware, sessionKey: response.sessionKey.map { String($0) })
                if response.isEmulated != true { return connection }
                await disconnect(connection)
            case 1: throw DuetError.password
            case 2: throw DuetError.noSession
            default: throw DuetError.invalidResponse
            }
        } catch let DuetError.http(code) where Self.missingEndpoint(code) {
            // DuetSoftwareFramework may expose only its native HTTP API.
        }
        query.removeValue(forKey: "sessionKey")
        let data = try await send("machine/connect", query: query)
        let response = try decode(FrameworkLogin.self, data)
        guard !response.sessionKey.isEmpty, response.sessionKey.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw DuetError.invalidResponse
        }
        return Connection(api: .softwareFramework, sessionKey: response.sessionKey)
    }

    private func disconnect(_ connection: Connection) async {
        let path = connection.api == .firmware ? "rr_disconnect" : "machine/disconnect"
        _ = try? await send(path, connection: connection)
    }

    private func withConnection<Value>(_ operation: (Connection) async throws -> Value) async throws -> Value {
        let connection = try await connect()
        let result: Value
        do { result = try await operation(connection) }
        catch {
            await disconnect(connection)
            throw error
        }
        await disconnect(connection)
        return result
    }

    private func send(_ path: String, method: String = "GET", query: [String: String] = [:],
                      connection: Connection? = nil, file: URL? = nil, fileSize: Int? = nil,
                      body: Data? = nil, expected: ClosedRange<Int> = 200...299) async throws -> Data {
        try Task.checkCancellation()
        var parts = URLComponents(url: endpoint.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty {
            // RRF treats a literal '+' as a space in HTTP query parameters.
            parts?.percentEncodedQueryItems = try query.sorted { $0.key < $1.key }.map { key, value in
                guard let encoded = value.addingPercentEncoding(withAllowedCharacters: Self.unreserved) else {
                    throw DuetError.invalidResponse
                }
                return URLQueryItem(name: key, value: encoded)
            }
        }
        guard let url = parts?.url else { throw ConnectionError.invalidAddress }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: file == nil ? 5 : 120)
        request.httpMethod = method
        request.setValue(connection?.sessionKey, forHTTPHeaderField: "X-Session-Key")
        if let fileSize {
            request.setValue(String(fileSize), forHTTPHeaderField: "Content-Length")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        } else if let body {
            request.httpBody = body
            request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }

        let data: Data
        let response: URLResponse
        do {
            if let file { (data, response) = try await session.upload(for: request, fromFile: file) }
            else { (data, response) = try await session.data(for: request) }
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // URLSession errors can include the full URL with the printer password.
            throw DuetError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw DuetError.invalidResponse }
        if http.statusCode == 401 || http.statusCode == 403 { throw DuetError.password }
        guard expected.contains(http.statusCode) else { throw DuetError.http(http.statusCode) }
        return data
    }

    private func decode<Value: Decodable>(_ type: Value.Type, _ data: Data) throws -> Value {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw DuetError.invalidResponse }
    }

    private func makeStatus(state: String, job: Job?) throws -> DuetStatus {
        guard !state.isEmpty else { throw DuetError.invalidResponse }
        let size = job?.file?.size ?? 0
        let progress = size > 0 ? min(max((job?.filePosition ?? 0) / size, 0), 1) : 0
        return DuetStatus(state: state, filename: job?.file?.fileName, progress: progress)
    }

    private static func missingEndpoint(_ code: Int) -> Bool { [404, 405, 501].contains(code) }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.string(from: Date())
    }

    private static func legacyState(_ state: String) -> String {
        ["I": "idle", "P": "processing", "S": "paused", "D": "pausing", "R": "resuming", "O": "off",
         "H": "halted", "B": "busy", "F": "flashing", "T": "toolChanging", "M": "simulating", "C": "starting"][state] ?? state
    }
}

enum PrinterHostHTTP {
    struct UploadBody {
        let url: URL
        let boundary: String
        let filename: String
    }

    static let session = makeSession()

    static func makeSession(configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: PrinterHostNoRedirect(), delegateQueue: nil)
    }

    static func prepareUpload(source: URL, fileField: String, fields: [(String, String)]) throws -> UploadBody {
        let filename = source.lastPathComponent
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\\"/"))
        guard source.isFileURL, ["gcode", "gco", "g"].contains(source.pathExtension.lowercased()),
              filename.rangeOfCharacter(from: forbidden) == nil,
              let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0,
              let input = try? FileHandle(forReadingFrom: source) else { throw PrinterFileTransferError.invalidFile }
        defer { try? input.close() }

        let boundary = "OrcaGCode\(UUID().uuidString)"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("orca-upload-\(UUID().uuidString)")
        var finished = false
        defer { if !finished { try? FileManager.default.removeItem(at: file) } }
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        for (key, value) in fields {
            try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8))
        }
        try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(filename)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        var written = 0
        while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: chunk)
            written += chunk.count
        }
        guard written == size else { throw PrinterFileTransferError.invalidFile }
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        finished = true
        return UploadBody(url: file, boundary: boundary, filename: filename)
    }
}

private final class PrinterHostNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct RepetierQueue: Decodable, Identifiable {
    let slug: String
    let name: String?
    let online: Bool?
    let active: Bool?
    let job: String?
    var id: String { slug }
    var displayName: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? slug }
    var displayLabel: String {
        displayName == slug ? slug : String(localized: "\(displayName) (\(slug))")
    }

    private enum CodingKeys: String, CodingKey { case slug, name, online, active, job }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        slug = try fields.decode(String.self, forKey: .slug)
        name = try fields.decodeIfPresent(String.self, forKey: .name)
        let numericOnline = try? fields.decode(Int.self, forKey: .online)
        online = (try? fields.decode(Bool.self, forKey: .online)) ?? numericOnline.map { $0 != 0 }
        active = try fields.decodeIfPresent(Bool.self, forKey: .active)
        job = try fields.decodeIfPresent(String.self, forKey: .job)
    }
}

enum RepetierError: LocalizedError {
    case apiKey, wrongServer, queue, invalidResponse, rejected, unreachable, http(Int)

    var errorDescription: String? {
        switch self {
        case .apiKey: return String(localized: "Check your Repetier Server API key.")
        case .wrongServer: return String(localized: "The host did not identify itself as Repetier Server.")
        case .queue: return String(localized: "Connect to Repetier Server and choose an available printer queue.")
        case .invalidResponse: return String(localized: "The host returned an invalid Repetier Server response.")
        case .rejected: return String(localized: "Repetier Server rejected the request. Check the API key and printer queue.")
        case .unreachable: return String(localized: "Could not reach Repetier Server. Check its address and network connection.")
        case .http(let status): return String(localized: "Repetier Server returned HTTP status \(status).")
        }
    }
}

struct RepetierClient {
    static let kind = "Repetier Server"
    enum UploadAction { case store, print }

    private struct ServerInfo: Decodable {
        let software: String?
        let name: String?
        let version: String?
    }

    private struct QueueResponse: Decodable { let data: [RepetierQueue] }

    let endpoint: URL
    private let apiKey: String
    private let session: URLSession

    init(address: String, apiKey: String, session: URLSession? = nil) throws {
        guard let endpoint = PrinterConnection.validatedAddress(address, kind: Self.kind) else {
            throw ConnectionError.invalidAddress
        }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw RepetierError.apiKey }
        self.endpoint = endpoint
        self.apiKey = key
        self.session = session ?? PrinterHostHTTP.session
    }

    static func validQueueSlug(_ slug: String) -> Bool {
        !slug.isEmpty && slug.utf8.allSatisfy { byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
        }
    }

    func queues() async throws -> [RepetierQueue] {
        try await checkServer()
        let data = try await send("printer/list")
        let queues = try decode(QueueResponse.self, data).data.filter { Self.validQueueSlug($0.slug) }
        guard Set(queues.map(\.slug)).count == queues.count else { throw RepetierError.invalidResponse }
        return queues
    }

    func upload(source: URL, queue: String, action: UploadAction) async throws -> String {
        guard Self.validQueueSlug(queue) else { throw RepetierError.queue }
        let upload = try prepareUpload(source: source, action: action)
        defer { try? FileManager.default.removeItem(at: upload.url) }
        let available = try await queues()
        guard available.contains(where: { $0.slug == queue }) else { throw RepetierError.queue }
        // As on desktop, sending a print is a separate operation from storing a model.
        let command = action == .print ? "job" : "model"
        _ = try await send("printer/\(command)/\(queue)", upload: upload)
        return upload.filename
    }

    func prepareUpload(source: URL, action: UploadAction) throws -> PrinterHostHTTP.UploadBody {
        var fields = [("a", "upload")]
        if action == .print { fields += [("name", source.lastPathComponent), ("autostart", "true")] }
        return try PrinterHostHTTP.prepareUpload(source: source, fileField: "filename", fields: fields)
    }

    private func checkServer() async throws {
        let data = try await send("printer/info")
        let info = try decode(ServerInfo.self, data)
        // New servers may be rebranded. Older servers use the name to identify themselves.
        let matches = info.software.map { $0 == "Repetier-Server" }
            ?? info.name.map { $0.hasPrefix("Repetier") } ?? (info.version != nil)
        guard matches else { throw RepetierError.wrongServer }
    }

    private func send(_ path: String, upload: PrinterHostHTTP.UploadBody? = nil) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: endpoint.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: upload == nil ? 5 : 120)
        if !apiKey.isEmpty { request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key") }
        if let upload {
            request.httpMethod = "POST"
            request.setValue("multipart/form-data; boundary=\(upload.boundary)", forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            if let upload { (data, response) = try await session.upload(for: request, fromFile: upload.url) }
            else { (data, response) = try await session.data(for: request) }
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RepetierError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw RepetierError.invalidResponse }
        if http.statusCode == 401 || http.statusCode == 403 { throw RepetierError.apiKey }
        guard (200...299).contains(http.statusCode) else { throw RepetierError.http(http.statusCode) }
        if let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           reply["ok"] as? Bool == false || reply["error"].map({ !($0 is NSNull) }) == true {
            throw RepetierError.rejected
        }
        return data
    }

    private func decode<Value: Decodable>(_ type: Value.Type, _ data: Data) throws -> Value {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw RepetierError.invalidResponse }
    }
}

enum PrinterFileTransferError: LocalizedError {
    case invalidFile, invalidResponse, unreachable, http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidFile: return String(localized: "Choose a readable, nonempty G-code file with a valid filename.")
        case .invalidResponse: return String(localized: "The printer returned an invalid file transfer response.")
        case .unreachable: return String(localized: "The printer request did not complete. Check its status before retrying.")
        case .http(let status): return String(localized: "The printer request failed with HTTP status \(status).")
        }
    }
}

struct PrinterFileTransfer {
    enum API { case moonraker, octoPrint }

    private let api: API
    private let endpoint: URL
    private let apiKey: String
    private let session: URLSession

    init(api: API, endpoint: URL, apiKey: String, session: URLSession? = nil) {
        self.api = api
        self.endpoint = endpoint
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session ?? PrinterHostHTTP.session
    }

    func prepareUpload(source: URL, start: Bool) throws -> PrinterHostHTTP.UploadBody {
        let fields = api == .moonraker ? [("root", "gcodes"), ("print", "false")] : [("print", start ? "true" : "false")]
        return try PrinterHostHTTP.prepareUpload(source: source, fileField: "file", fields: fields)
    }

    func send(source: URL, start: Bool) async throws -> String {
        let upload = try prepareUpload(source: source, start: start)
        defer { try? FileManager.default.removeItem(at: upload.url) }
        let uploadPath = api == .moonraker ? "server/files/upload" : "api/files/local"
        var request = post(uploadPath, timeout: 120)
        request.setValue("multipart/form-data; boundary=\(upload.boundary)", forHTTPHeaderField: "Content-Type")
        let data = try await perform(request, file: upload.url)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        if api == .octoPrint {
            // OctoPrint and PrusaLink can start the exact file in the upload request.
            // The global /api/job start endpoint may refer to someone else's selection.
            let files = json?["files"] as? [String: Any]
            let local = files?["local"] as? [String: Any]
            return (local?["path"] as? String) ?? (local?["name"] as? String) ?? upload.filename
        }

        guard let result = json?["result"] as? [String: Any], let item = result["item"] as? [String: Any],
              let path = item["path"] as? String, Self.validRemotePath(path),
              item["root"].map({ $0 as? String == "gcodes" }) ?? true else {
            throw PrinterFileTransferError.invalidResponse
        }
        if start {
            var startRequest = post("printer/print/start", timeout: 15)
            startRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            startRequest.httpBody = try JSONEncoder().encode(["filename": path])
            _ = try await perform(startRequest)
        }
        return path
    }

    private static func validRemotePath(_ path: String) -> Bool {
        !path.isEmpty && path.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\"))) == nil
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private func post(_ path: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: endpoint.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        if !apiKey.isEmpty { request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key") }
        return request
    }

    private func perform(_ request: URLRequest, file: URL? = nil) async throws -> Data {
        try Task.checkCancellation()
        let data: Data
        let response: URLResponse
        do {
            if let file { (data, response) = try await session.upload(for: request, fromFile: file) }
            else { (data, response) = try await session.data(for: request) }
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw PrinterFileTransferError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw PrinterFileTransferError.invalidResponse }
        guard (200...299).contains(http.statusCode) else { throw PrinterFileTransferError.http(http.statusCode) }
        if let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let error = reply["error"], !(error is NSNull) { throw PrinterFileTransferError.invalidResponse }
        return data
    }
}
