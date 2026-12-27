import Foundation
import Combine
import Security

enum ElegooLinkMode: String, Sendable {
    case sdcp = "ElegooLink"
    case cc2 = "ElegooLink (CC2)"
}

struct PrinterConnection: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    let address: String
    let kind: String
    var cloudPrinterID: String? = nil
    var serialNumber: String? = nil
    var queueSlug: String? = nil
    var obicoPrinterID: String? = nil
    var printerOSAccount: String? = nil
    var simplyPrintConnectionID: UUID? = nil
    var prusaLink: PrusaLinkPreferences? = nil
    var remoteAddress: String? = nil
    var useRemote: Bool? = nil
    var connectionAddress: String {
        guard useRemote == true, let remoteAddress else { return address }
        if kind == ObicoClient.kind, !ObicoClient.allowsRoute(from: address, to: remoteAddress) { return address }
        if kind == PrusaConnectClient.kind, !PrusaConnectClient.allowsRoute(from: address, to: remoteAddress) { return address }
        if kind == PrinterOSClient.kind, !PrinterOSClient.allowsRoute(from: address, to: remoteAddress) { return address }
        if kind == SimplyPrintClient.kind, SimplyPrintClient.validatedEndpoint(remoteAddress) == nil { return address }
        return remoteAddress
    }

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

    private static let bareAddressKinds: Set<String> = [
        DuetClient.kind, RepetierClient.kind, AstroBoxClient.kind, FlashAirClient.kind,
        CrealityPrintClient.kind, ElegooLinkMode.sdcp.rawValue, ElegooLinkMode.cc2.rawValue, UltiMakerClient.kind,
        SerialPrintHostKind.mks.rawValue, SerialPrintHostKind.esp3d.rawValue
    ]

    static func validatedAddress(_ address: String, kind: String) -> URL? {
        if kind == "Flashforge TCP" { return validatedTCPURL(address) }
        if kind == ObicoClient.kind { return ObicoClient.validatedEndpoint(address) }
        if kind == PrusaConnectClient.kind { return PrusaConnectClient.validatedEndpoint(address) }
        if kind == PrinterOSClient.kind { return PrinterOSClient.validatedEndpoint(address) }
        if kind == SimplyPrintClient.kind { return SimplyPrintClient.validatedEndpoint(address) }
        guard bareAddressKinds.contains(kind) else { return validatedURL(address) }
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return validatedURL(text.contains("://") ? text : "http://" + text)
    }

    static func hasCredential(kind: String) -> Bool {
        kind != "Flashforge TCP" && kind != FlashAirClient.kind && SerialPrintHostKind(rawValue: kind) == nil
    }

    static func savedRemoteAddress(_ address: String, validated: URL?, kind: String) -> String? {
        if bareAddressKinds.contains(kind) || kind == ObicoClient.kind || kind == PrinterOSClient.kind || kind == SimplyPrintClient.kind { return validated?.absoluteString }
        return address.isEmpty ? nil : address
    }
}

enum PrusaLinkAuthMode: String, Codable, CaseIterable, Identifiable {
    case apiKey, digest
    var id: String { rawValue }
}

struct PrusaLinkPreferences: Codable, Equatable {
    let mode: PrusaLinkAuthMode
    let storage: String?
}

struct PrusaLinkDigestCredentials: Codable, Equatable, Sendable {
    let username: String
    let password: String
}

enum PrusaLinkAuthentication: Equatable {
    case apiKey(String)
    case digest(PrusaLinkDigestCredentials)

    var mode: PrusaLinkAuthMode {
        if case .digest = self { return .digest }
        return .apiKey
    }

    func keychainValue() throws -> String {
        switch self {
        case .apiKey(let key): return key.trimmingCharacters(in: .whitespacesAndNewlines)
        case .digest(let credential):
            guard !credential.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !credential.password.isEmpty,
                  credential.username.rangeOfCharacter(from: .controlCharacters) == nil,
                  credential.password.rangeOfCharacter(from: .controlCharacters) == nil else { throw PrusaLinkError.credentials }
            return try String(decoding: JSONEncoder().encode(credential), as: UTF8.self)
        }
    }
}

struct PrusaLinkConnectionOptions {
    let authentication: PrusaLinkAuthentication
    let storage: String?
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
              queueSlug: String? = nil, obicoPrinterID: String? = nil, printerOSAccount: String? = nil,
              simplyPrintConnectionID: UUID? = nil, prusaLink: PrusaLinkConnectionOptions? = nil) {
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
            let obicoID = kind == ObicoClient.kind ? obicoPrinterID : nil
            let printerOSID = kind == PrinterOSClient.kind ? printerOSAccount : nil
            let simplyPrintID = kind == SimplyPrintClient.kind ? simplyPrintConnectionID : nil
            let key: String
            switch kind {
            case ObicoClient.kind: key = try ObicoClient.validatedToken(apiKey)
            case UltiMakerClient.kind: key = try UltiMakerClient.encodeCredentials(UltiMakerClient.decodeCredentials(apiKey))
            case PrusaConnectClient.kind: key = try PrusaConnectClient.validatedAPIKey(apiKey)
            case SimplyPrintClient.kind:
                guard simplyPrintID != nil else { throw SimplyPrintError.credentials }
                key = try SimplyPrintCredential.decode(apiKey).keychainValue()
            case PrinterOSClient.kind:
                guard let printerOSID, !printerOSID.isEmpty, printerOSID.utf8.count <= 512,
                      printerOSID.rangeOfCharacter(from: .controlCharacters) == nil else { throw PrinterOSError.invalidSession }
                key = try PrinterOSClient.validatedSession(apiKey)
            default: key = apiKey
            }
            if kind == ObicoClient.kind, !ObicoPrinter.validID(obicoID ?? "") { throw ObicoError.printer }
            let prusaOptions = kind == PrusaLinkClient.kind ? prusaLink : nil
            let existing = printers.firstIndex {
                $0.address == address && $0.kind == kind && $0.queueSlug == queue && $0.obicoPrinterID == obicoID
                    && $0.printerOSAccount?.lowercased() == printerOSID?.lowercased()
                    && $0.simplyPrintConnectionID == simplyPrintID
                    // Prusa Connect keys identify printers at a shared cloud address.
                    && (kind != PrusaConnectClient.kind || $0.name == name)
            }
            let printer = PrinterConnection(id: existing.map { printers[$0].id } ?? UUID(),
                                            name: name, address: address, kind: kind,
                                            cloudPrinterID: existing.flatMap { printers[$0].cloudPrinterID },
                                            serialNumber: serialNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
                                            queueSlug: queue,
                                            obicoPrinterID: obicoID,
                                            printerOSAccount: printerOSID,
                                            simplyPrintConnectionID: simplyPrintID,
                                            prusaLink: prusaOptions.map { PrusaLinkPreferences(mode: $0.authentication.mode, storage: $0.storage) },
                                            remoteAddress: existing.flatMap { printers[$0].remoteAddress },
                                            useRemote: existing.flatMap { printers[$0].useRemote })
            var updated = printers
            if let existing { updated[existing] = printer } else { updated.append(printer) }
            let data = try JSONEncoder().encode(updated)
            if PrinterConnection.hasCredential(kind: kind) {
                let credential = try prusaOptions?.authentication.keychainValue()
                    ?? (kind == DuetClient.kind ? key : key.trimmingCharacters(in: .whitespacesAndNewlines))
                try credentials.write(printer.id, credential)
            }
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
            if printer.kind == ObicoClient.kind, let route,
               !ObicoClient.allowsRoute(from: printer.address, to: route.absoluteString) {
                throw ObicoError.route
            }
            if printer.kind == PrusaConnectClient.kind, let route,
               !PrusaConnectClient.allowsRoute(from: printer.address, to: route.absoluteString) {
                throw PrusaConnectError.route
            }
            if printer.kind == PrinterOSClient.kind, let route,
               !PrinterOSClient.allowsRoute(from: printer.address, to: route.absoluteString) {
                throw PrinterOSError.route
            }
            var updated = printers
            updated[index].remoteAddress = PrinterConnection.savedRemoteAddress(trimmed, validated: route, kind: printer.kind)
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
        guard PrinterConnection.hasCredential(kind: printer.kind) else { return "" }
        return try credentials.read(printer.id)
    }

    func updateSimplyPrintCredential(connectionID: UUID, credential: SimplyPrintCredential?) throws {
        guard let printer = printers.first(where: {
            $0.kind == SimplyPrintClient.kind && $0.simplyPrintConnectionID == connectionID
        }) else { return }
        if let credential {
            try credentials.write(printer.id, credential.keychainValue())
        } else {
            try credentials.remove(printer.id)
        }
    }

    func clearPrinterOSSession(address: String, account: String?, token: String) throws {
        guard !token.isEmpty else { return }
        for printer in printers where printer.kind == PrinterOSClient.kind
            && PrinterOSClient.allowsRoute(from: address, to: printer.address) {
            if let account, printer.printerOSAccount?.lowercased() == account.lowercased() {
                try credentials.remove(printer.id)
            } else if try credentials.read(printer.id) == token {
                try credentials.remove(printer.id)
            }
        }
    }

    func prusaLinkOptions(for printer: PrinterConnection) throws -> PrusaLinkConnectionOptions {
        let stored = try credentials.read(printer.id)
        let authentication: PrusaLinkAuthentication
        if printer.prusaLink?.mode == .digest {
            guard let credential = try? JSONDecoder().decode(PrusaLinkDigestCredentials.self, from: Data(stored.utf8)) else {
                throw ConnectionError.credential
            }
            authentication = .digest(credential)
        } else {
            authentication = .apiKey(stored)
        }
        return PrusaLinkConnectionOptions(authentication: authentication, storage: printer.prusaLink?.storage)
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

    func upload(source: URL, beforeUpload: SlicedPlateUploadBatch.Validation = {}) async throws -> DuetUploadedJob {
        let filename = source.lastPathComponent
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\\"/:*?<>|"))
        guard source.isFileURL, ["gcode", "gco", "g"].contains(source.pathExtension.lowercased()),
              filename.rangeOfCharacter(from: forbidden) == nil,
              let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size > 0 else { throw DuetError.invalidFile }

        return try await withConnection { connection in
            try await beforeUpload()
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

// One stream belongs to one operation. Injection lets host fixtures exercise the
// real acknowledgement parser and upload lifecycle without commanding a printer.
protocol PrinterTCPChannel: AnyObject {
    func write(_ data: Data) async throws
    func read(timeout: TimeInterval) async throws -> Data
    func close()
}

final class PrinterTCPStream: PrinterTCPChannel {
    private let task: URLSessionStreamTask

    init(host: String, port: Int) {
        task = URLSession.shared.streamTask(withHostName: host, port: port)
        task.resume()
    }

    func write(_ data: Data) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                task.write(data, timeout: 10) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        }, onCancel: { self.task.cancel() })
        try Task.checkCancellation()
    }

    func read(timeout: TimeInterval) async throws -> Data {
        try Task.checkCancellation()
        let data: Data = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                task.readData(ofMinLength: 1, maxLength: 65_536, timeout: timeout) { data, _, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: data ?? Data()) }
                }
            }
        }, onCancel: { self.task.cancel() })
        try Task.checkCancellation()
        return data
    }

    func close() { task.cancel() }
}

enum PrinterHostHTTP {
    struct UploadBody {
        let url: URL
        let boundary: String
        let filename: String
    }

    static let session = makeSession()

    static func makeSession(configuration: URLSessionConfiguration = .ephemeral, digest: PrinterHostDigest? = nil) -> URLSession {
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: PrinterHostNoRedirect(digest: digest), delegateQueue: nil)
    }

    // URL resource values may be cached until the next run-loop turn on Apple
    // platforms. Always stat the path again before confirming an uploaded job.
    struct FileVersion: Sendable, Equatable {
        let size: Int
        let modified: Date
        let fileNumber: UInt64
        let deviceNumber: UInt64

        init(_ source: URL) throws {
            let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\\\"/"))
            guard source.isFileURL, ["gcode", "gco", "g"].contains(source.pathExtension.lowercased()),
                  source.lastPathComponent.rangeOfCharacter(from: forbidden) == nil,
                  let info = try? FileManager.default.attributesOfItem(atPath: source.path),
                  info[.type] as? FileAttributeType == .typeRegular,
                  let length = (info[.size] as? NSNumber)?.intValue, length > 0,
                  let modified = info[.modificationDate] as? Date,
                  let inode = info[.systemFileNumber] as? NSNumber,
                  let device = info[.systemNumber] as? NSNumber else {
                throw PrinterFileTransferError.invalidFile
            }
            size = length
            self.modified = modified
            fileNumber = inode.uint64Value
            deviceNumber = device.uint64Value
        }
    }

    static func gcodeFileSize(_ source: URL) throws -> Int {
        try FileVersion(source).size
    }

    static func prepareUpload(source: URL, fileField: String, fields: [(String, String)],
                              filename: String? = nil, bytes: Range<Int>? = nil, prefix: Data? = nil,
                              directory: URL? = nil) throws -> UploadBody {
        let size = try gcodeFileSize(source)
        let range = bytes ?? 0..<size
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= size else {
            throw PrinterFileTransferError.invalidFile
        }
        let filename = filename ?? source.lastPathComponent
        guard let input = try? FileHandle(forReadingFrom: source) else { throw PrinterFileTransferError.invalidFile }
        defer { try? input.close() }
        if range.lowerBound > 0 { try input.seek(toOffset: UInt64(range.lowerBound)) }

        let boundary = "OrcaGCode\(UUID().uuidString)"
        let file = (directory ?? FileManager.default.temporaryDirectory).appendingPathComponent("orca-upload-\(UUID().uuidString)")
        var finished = false
        defer { if !finished { try? FileManager.default.removeItem(at: file) } }
        let attributes: [FileAttributeKey: Any]? = directory == nil ? nil : [.posixPermissions: 0o600]
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: attributes) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        for (key, value) in fields {
            try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8))
        }
        try output.write(contentsOf: Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(filename)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        if let prefix { try output.write(contentsOf: prefix) }
        var written = 0
        while written < range.count {
            try Task.checkCancellation()
            guard let chunk = try input.read(upToCount: min(1_048_576, range.count - written)), !chunk.isEmpty else {
                throw PrinterFileTransferError.invalidFile
            }
            try output.write(contentsOf: chunk)
            written += chunk.count
        }
        if bytes == nil, let extra = try input.read(upToCount: 1), !extra.isEmpty {
            throw PrinterFileTransferError.invalidFile
        }
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        finished = true
        return UploadBody(url: file, boundary: boundary, filename: filename)
    }

    static func uploadFolder(_ folder: String) throws -> String {
        guard folder.rangeOfCharacter(from: .controlCharacters) == nil, !folder.contains("\\") else {
            throw PrinterFileTransferError.invalidFolder
        }
        let trimmed = folder.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard trimmed.isEmpty || trimmed.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw PrinterFileTransferError.invalidFolder
        }
        return trimmed
    }

    static func performTransfer(_ request: URLRequest, session: URLSession, file: URL? = nil) async throws -> Data {
        let (data, _) = try await transferResponse(request, session: session, file: file)
        if let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let error = reply["error"], !(error is NSNull) { throw PrinterFileTransferError.invalidResponse }
        return data
    }

    static func transferResponse(_ request: URLRequest, session: URLSession, file: URL? = nil) async throws
        -> (data: Data, status: Int) {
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
        return (data, http.statusCode)
    }
}

struct PrinterHostDigest {
    let endpoint: URL
    let credentials: PrusaLinkDigestCredentials

    func credential(for space: URLProtectionSpace, previousFailures: Int) -> URLCredential? {
        guard previousFailures == 0, !space.isProxy(), space.authenticationMethod == NSURLAuthenticationMethodHTTPDigest,
              let host = endpoint.host?.lowercased(), host == space.host.lowercased(),
              let scheme = endpoint.scheme?.lowercased(), scheme == space.protocol?.lowercased(),
              (endpoint.port ?? (scheme == "https" ? 443 : 80)) == space.port else { return nil }
        return URLCredential(user: credentials.username, password: credentials.password, persistence: .none)
    }
}

private final class PrinterHostNoRedirect: NSObject, URLSessionTaskDelegate {
    let digest: PrinterHostDigest?

    init(digest: PrinterHostDigest?) { self.digest = digest }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let credential = digest?.credential(for: challenge.protectionSpace, previousFailures: challenge.previousFailureCount) {
            completionHandler(.useCredential, credential)
        } else {
            // Let the system validate TLS, but do not opt into another password scheme.
            completionHandler(.performDefaultHandling, nil)
        }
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

    func upload(source: URL, queue: String, action: UploadAction,
                beforeUpload: SlicedPlateUploadBatch.Validation = {}) async throws -> String {
        guard Self.validQueueSlug(queue) else { throw RepetierError.queue }
        let upload = try prepareUpload(source: source, action: action)
        defer { try? FileManager.default.removeItem(at: upload.url) }
        let available = try await queues()
        guard available.contains(where: { $0.slug == queue }) else { throw RepetierError.queue }
        // As on desktop, sending a print is a separate operation from storing a model.
        let command = action == .print ? "job" : "model"
        try await beforeUpload()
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

struct ObicoPrinter: Decodable, Identifiable {
    let id: String
    let name: String
    var displayLabel: String { String(localized: "\(name) [\(id)]") }

    private enum CodingKeys: String, CodingKey { case id, name }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if let number = try? fields.decode(Int64.self, forKey: .id) { id = String(number) }
        else { id = try fields.decode(String.self, forKey: .id) }
        name = try fields.decode(String.self, forKey: .name)
        guard Self.validID(id), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw ObicoError.invalidResponse }
    }

    static func validID(_ value: String) -> Bool {
        guard let number = Int64(value), number > 0 else { return false }
        return String(number) == value
    }
}

enum ObicoError: LocalizedError {
    case token, printer, invalidResponse, login, route, loginRequiresHTTPS

    var errorDescription: String? {
        switch self {
        case .token: return String(localized: "Sign in to Obico or enter a valid access token.")
        case .printer: return String(localized: "Connect to Obico and choose an available printer.")
        case .invalidResponse: return String(localized: "The host returned an invalid Obico response.")
        case .login: return String(localized: "Obico sign-in did not complete. Try again or enter an access token.")
        case .route: return String(localized: "The Obico route must use the same scheme, host and port as the saved server.")
        case .loginRequiresHTTPS: return String(localized: "Obico sign-in requires HTTPS. Enter an access token for an HTTP server.")
        }
    }
}

struct ObicoLogin: Identifiable {
    let endpoint: URL
    let authorizationURL: URL
    let callbackURL: URL
    let id: UUID

    init(endpoint: URL) throws {
        guard let endpoint = ObicoClient.validatedEndpoint(endpoint.absoluteString) else { throw ConnectionError.invalidAddress }
        guard endpoint.scheme == "https" else { throw ObicoError.loginRequiresHTTPS }
        let id = UUID()
        let authorization = ObicoClient.url(at: endpoint, path: "o/authorize/")
        var parts = URLComponents(url: authorization, resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            .init(name: "response_type", value: "token"),
            .init(name: "client_id", value: "OrcaSlicer"),
            .init(name: "hide_navbar", value: "true"),
            .init(name: "state", value: id.uuidString)
        ]
        guard let url = parts.url else { throw ConnectionError.invalidAddress }
        self.endpoint = endpoint
        self.authorizationURL = url
        self.callbackURL = ObicoClient.url(at: endpoint, path: "orca_slicer/authorized/")
        self.id = id
    }

    func acceptsOrigin(_ url: URL) -> Bool {
        url.user == nil && url.password == nil && ObicoClient.sameOrigin(endpoint, url)
    }

    func result(for url: URL) -> Result<String, ObicoError>? {
        guard acceptsOrigin(url), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.percentEncodedPath == URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.percentEncodedPath else {
            return nil
        }
        guard parts.query == nil, let fragment = parts.percentEncodedFragment,
              let fields = URLComponents(string: "?" + fragment)?.queryItems else { return .failure(.login) }
        let state = fields.filter { $0.name == "state" }
        let token = fields.filter { $0.name == "access_token" }
        let type = fields.filter { $0.name == "token_type" }
        guard state.count == 1, state[0].value == id.uuidString,
              type.count == 1, type[0].value?.lowercased() == "bearer",
              token.count == 1, let value = token[0].value,
              !fields.contains(where: { $0.name == "error" }),
              let accessToken = try? ObicoClient.validatedToken(value), accessToken == value else { return .failure(.login) }
        return .success(accessToken)
    }
}

struct ObicoClient {
    static let kind = "Obico"
    static let defaultAddress = "https://app.obico.io"

    private struct Version: Decodable { let version: String }

    let endpoint: URL
    private let token: String
    private let session: URLSession

    init(address: String, token: String, session: URLSession? = nil) throws {
        guard let endpoint = Self.validatedEndpoint(address) else { throw ConnectionError.invalidAddress }
        self.endpoint = endpoint
        self.token = try Self.validatedToken(token)
        self.session = session ?? PrinterHostHTTP.session
    }

    static func validatedEndpoint(_ address: String) -> URL? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !text.contains("\\"),
              let url = PrinterConnection.validatedURL(text.contains("://") ? text : "https://" + text),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), let host = parts.host,
              host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)
                .union(CharacterSet(charactersIn: "%@/\\"))) == nil,
              scheme == "https" || host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) != "app.obico.io" else { return nil }
        let safePath = parts.percentEncodedPath.split(separator: "/").allSatisfy { segment in
            guard let decoded = segment.removingPercentEncoding else { return false }
            return decoded != "." && decoded != ".." && !decoded.contains("/") && !decoded.contains("\\")
                && decoded.rangeOfCharacter(from: .controlCharacters) == nil
        }
        guard safePath else { return nil }
        parts.scheme = scheme
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        return parts.url
    }

    static func validatedToken(_ text: String) throws -> String {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~+/"
        let core = token.prefix(while: { $0 != "=" })
        guard !core.isEmpty, token.utf8.count <= 4096,
              core.allSatisfy({ alphabet.contains($0) }), token.dropFirst(core.count).allSatisfy({ $0 == "=" }) else {
            throw ObicoError.token
        }
        return token
    }

    static func allowsRoute(from address: String, to remote: String) -> Bool {
        guard let original = validatedEndpoint(address), let target = validatedEndpoint(remote) else { return false }
        return sameOrigin(original, target)
    }

    static func sameOrigin(_ first: URL, _ second: URL) -> Bool {
        guard let scheme = first.scheme?.lowercased(), scheme == second.scheme?.lowercased(),
              let host = first.host?.lowercased(), host == second.host?.lowercased() else { return false }
        let defaultPort = scheme == "https" ? 443 : 80
        return (first.port ?? defaultPort) == (second.port ?? defaultPort)
    }

    static func url(at endpoint: URL, path: String) -> URL {
        var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        parts.percentEncodedPath += "/" + path
        return parts.url!
    }

    static func controlURL(address: String, printerID: String) -> URL? {
        guard ObicoPrinter.validID(printerID), let endpoint = validatedEndpoint(address) else { return nil }
        return url(at: endpoint, path: "printers/\(printerID)/control/")
    }

    func printers() async throws -> [ObicoPrinter] {
        let info = try await send("api/v1/version/")
        guard let version = try? JSONDecoder().decode(Version.self, from: info), !version.version.isEmpty else {
            throw ObicoError.invalidResponse
        }
        let data = try await send("api/v1/printers/")
        guard let printers = try? JSONDecoder().decode([ObicoPrinter].self, from: data),
              Set(printers.map(\.id)).count == printers.count else { throw ObicoError.invalidResponse }
        return printers
    }

    func upload(source: URL, printerID: String, folder: String = "", start: Bool,
                beforeUpload: SlicedPlateUploadBatch.Validation = {}) async throws -> String {
        guard ObicoPrinter.validID(printerID) else { throw ObicoError.printer }
        let path = try PrinterHostHTTP.uploadFolder(folder)
        let filename = source.lastPathComponent
        let body = try PrinterHostHTTP.prepareUpload(source: source, fileField: "file", fields: [
            ("print", start ? "true" : "false"), ("path", path), ("printer_id", printerID), ("filename", filename)
        ])
        defer { try? FileManager.default.removeItem(at: body.url) }
        let available = try await printers()
        guard available.contains(where: { $0.id == printerID }) else { throw ObicoError.printer }
        try await beforeUpload()
        _ = try await send("api/v1/g_code_files/", upload: body)
        return filename
    }

    private func send(_ path: String, upload: PrinterHostHTTP.UploadBody? = nil) async throws -> Data {
        var request = URLRequest(url: Self.url(at: endpoint, path: path), cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: upload == nil ? 10 : 120)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let upload {
            request.httpMethod = "POST"
            request.setValue("multipart/form-data; boundary=\(upload.boundary)", forHTTPHeaderField: "Content-Type")
        }
        do {
            return try await PrinterHostHTTP.performTransfer(request, session: session, file: upload?.url)
        } catch PrinterFileTransferError.http(let status) where status == 401 || status == 403 {
            throw ObicoError.token
        }
    }
}

enum PrinterFileTransferError: LocalizedError {
    case invalidFile, invalidFolder, invalidResponse, unreachable, http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidFile: return String(localized: "Choose a readable, nonempty G-code file with a valid filename.")
        case .invalidFolder: return String(localized: "Enter a folder path without empty, current, or parent directory components.")
        case .invalidResponse: return String(localized: "The printer returned an invalid file transfer response.")
        case .unreachable: return String(localized: "The printer request did not complete. Check its status before retrying.")
        case .http(let status): return String(localized: "The printer request failed with HTTP status \(status).")
        }
    }
}

enum SlicedPlateUploadBatch {
    struct Item: Identifiable {
        let id: Int
        let source: URL
        let printerModel: String
        let gcodeFlavor: String
        private let version: PrinterHostHTTP.FileVersion

        init(id: Int, source: URL, printerModel: String, gcodeFlavor: String) throws {
            self.id = id
            self.source = source
            self.printerModel = printerModel
            self.gcodeFlavor = gcodeFlavor
            version = try PrinterHostHTTP.FileVersion(source)
        }

        var isUnchanged: Bool { (try? PrinterHostHTTP.FileVersion(source)) == version }
        var size: Int { version.size }
    }

    struct Receipt: Equatable {
        let filename: String
        var warning: String? = nil
        var stopsBatch = false
    }

    enum Outcome: Equatable {
        case uploaded(Receipt)
        case failed(String)
        case unconfirmed(String)

        var succeeded: Bool {
            if case .uploaded = self { return true }
            return false
        }

        var permitsRetry: Bool {
            if case .failed = self { return true }
            return false
        }

        var stopsBatch: Bool {
            if case .uploaded(let receipt) = self { return receipt.stopsBatch }
            return false
        }
    }

    typealias Validation = @MainActor () throws -> Void
    private struct StaleReview: Error {}

    static func pending(_ items: [Item], selected: Set<Int>, outcomes: [Int: Outcome]) -> [Item] {
        guard !outcomes.values.contains(where: \.stopsBatch) else { return [] }
        return items.filter { selected.contains($0.id) && (outcomes[$0.id]?.permitsRetry ?? true) }
    }

    // A refusal can be retried. A transport failure, 5xx, timeout, or bad
    // success response can arrive after the server has already stored a file.
    private static func explicitlyRejected(_ error: Error) -> Bool {
        switch error {
        case PrinterFileTransferError.http(let status), PrusaConnectError.http(let status),
             PrusaLinkError.http(let status), DuetError.http(let status), RepetierError.http(let status):
            return [400, 401, 403, 404, 405, 409, 411, 413, 414, 415, 422].contains(status)
        case PrusaConnectError.credentials, PrusaLinkError.credentials, RepetierError.apiKey,
             ObicoError.token, AstroBoxError.apiKey:
            return true
        default:
            return false
        }
    }

    /// Returns false when the reviewed source or destination changed and a new review is required.
    @MainActor
    static func run(_ items: [Item], isCurrent: @escaping () -> Bool,
                    upload: (Item, Validation) async throws -> Receipt,
                    report: (Item, Outcome) -> Void) async -> Bool {
        guard items.allSatisfy(\.isUnchanged) else { return false }
        for item in items {
            var submitted = false
            let beforeUpload: Validation = {
                try Task.checkCancellation()
                guard isCurrent(), item.isUnchanged else { throw StaleReview() }
                submitted = true
            }
            do {
                try Task.checkCancellation()
                guard isCurrent(), item.isUnchanged else { return false }
                let receipt = try await upload(item, beforeUpload)
                report(item, .uploaded(receipt))
                if receipt.stopsBatch { return isCurrent() }
            } catch is StaleReview {
                return false
            } catch {
                if submitted && !explicitlyRejected(error) {
                    report(item, .unconfirmed(error.localizedDescription))
                } else {
                    report(item, .failed(error.localizedDescription))
                }
                if Task.isCancelled || !isCurrent() || !item.isUnchanged { return false }
            }
        }
        return isCurrent()
    }
}

/// A reviewed storage destination and its captured credentials. There is no
/// print or queue action on this interface.
struct SlicedPlateStorageRoute: Equatable {
    enum Target: Equatable {
        case prusaLink(PrusaLinkAuthentication, storage: String)
        case prusaConnect(key: String, folder: String, language: String)
        case duet(password: String)
        case repetier(key: String, queue: String, name: String)
        case obico(token: String, printerID: String, name: String, folder: String)
        case astrobox(key: String, folder: String)
    }

    let endpoint: URL
    let target: Target

    var kind: String {
        switch target {
        case .prusaLink: return PrusaLinkClient.kind
        case .prusaConnect: return PrusaConnectClient.kind
        case .duet: return DuetClient.kind
        case .repetier: return RepetierClient.kind
        case .obico: return ObicoClient.kind
        case .astrobox: return AstroBoxClient.kind
        }
    }

    var location: String {
        switch target {
        case .prusaLink(_, let storage): return storage
        case .prusaConnect(_, let folder, _), .astrobox(_, let folder):
            return folder.isEmpty ? String(localized: "Default folder") : folder
        case .duet: return "0:/gcodes"
        case .repetier(_, _, let name): return name
        case .obico(_, _, let name, let folder):
            return folder.isEmpty ? name : String(localized: "\(name) · \(folder)")
        }
    }

    func upload(source: URL, beforeUpload: SlicedPlateUploadBatch.Validation,
                session: URLSession? = nil) async throws -> SlicedPlateUploadBatch.Receipt {
        let address = endpoint.absoluteString
        let filename: String
        switch target {
        case let .prusaLink(authentication, storage):
            let client = try PrusaLinkClient(address: address, authentication: authentication, session: session)
            filename = try await client.upload(source: source, storage: storage, start: false, beforeUpload: beforeUpload)
        case let .prusaConnect(key, folder, language):
            let client = try PrusaConnectClient(address: address, apiKey: key, language: language,
                                               session: session ?? PrinterHostHTTP.session)
            let receipt = try await client.upload(source: source, folder: folder, action: .store, beforeUpload: beforeUpload)
            return .init(filename: receipt.filename, warning: receipt.warning
                         ? (receipt.message ?? String(localized: "Prusa Connect accepted the upload with a warning."))
                         : nil)
        case let .duet(password):
            let client = try DuetClient(address: address, password: password, session: session)
            filename = try await client.upload(source: source, beforeUpload: beforeUpload).filename
        case let .repetier(key, queue, _):
            let client = try RepetierClient(address: address, apiKey: key, session: session)
            filename = try await client.upload(source: source, queue: queue, action: .store, beforeUpload: beforeUpload)
        case let .obico(token, printerID, _, folder):
            let client = try ObicoClient(address: address, token: token, session: session)
            filename = try await client.upload(source: source, printerID: printerID, folder: folder,
                                               start: false, beforeUpload: beforeUpload)
        case let .astrobox(key, folder):
            let client = try AstroBoxClient(address: address, apiKey: key, session: session)
            filename = try await client.upload(source: source, folder: folder, start: false, beforeUpload: beforeUpload)
        }
        return .init(filename: filename)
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

    func uploadOnly(source: URL, beforeUpload: SlicedPlateUploadBatch.Validation = {}) async throws
        -> SlicedPlateUploadBatch.Receipt {
        let receipt = try await upload(source: source, start: false, beforeUpload: beforeUpload)
        if receipt.remoteStarted {
            return .init(filename: receipt.path ?? source.lastPathComponent,
                warning: String(localized: "Moonraker reported that it started or queued this file. Remaining uploads were stopped."),
                stopsBatch: true)
        }
        guard let path = receipt.path else { throw PrinterFileTransferError.invalidResponse }
        return .init(filename: path)
    }

    func send(source: URL, start: Bool, beforeUpload: SlicedPlateUploadBatch.Validation = {}) async throws -> String {
        if !start { return try await uploadOnly(source: source, beforeUpload: beforeUpload).filename }
        let receipt = try await upload(source: source, start: start, beforeUpload: beforeUpload)
        if receipt.remoteStarted { return receipt.path ?? source.lastPathComponent }
        guard let path = receipt.path else { throw PrinterFileTransferError.invalidResponse }
        if api == .moonraker {
            var startRequest = post("printer/print/start", timeout: 15)
            startRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            startRequest.httpBody = try JSONEncoder().encode(["filename": path])
            _ = try await PrinterHostHTTP.performTransfer(startRequest, session: session)
        }
        return path
    }

    private func upload(source: URL, start: Bool, beforeUpload: SlicedPlateUploadBatch.Validation) async throws
        -> (path: String?, remoteStarted: Bool) {
        let upload = try prepareUpload(source: source, start: start)
        defer { try? FileManager.default.removeItem(at: upload.url) }
        let uploadPath = api == .moonraker ? "server/files/upload" : "api/files/local"
        var request = post(uploadPath, timeout: 120)
        request.setValue("multipart/form-data; boundary=\(upload.boundary)", forHTTPHeaderField: "Content-Type")
        try await beforeUpload()
        let data = try await PrinterHostHTTP.performTransfer(request, session: session, file: upload.url)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        if api == .octoPrint {
            // The global /api/job start endpoint may target someone else's selection.
            let files = json?["files"] as? [String: Any]
            let local = files?["local"] as? [String: Any]
            return ((local?["path"] as? String) ?? (local?["name"] as? String) ?? upload.filename, false)
        }

        // Moonraker's upload handler returns a bare object. Also accept the
        // result envelope supplied by some gateways.
        let envelope = json?["result"] as? [String: Any]
        let remoteStarted = [json, envelope].contains { reply in
            reply?["print_started"] as? Bool == true || reply?["print_queued"] as? Bool == true
        }
        let item = (json?["item"] as? [String: Any]) ?? (envelope?["item"] as? [String: Any])
        guard let item, let path = item["path"] as? String, Self.validRemotePath(path),
              item["root"].map({ $0 as? String == "gcodes" }) ?? true else {
            return (nil, remoteStarted)
        }
        return (path, remoteStarted)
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
}

enum AstroBoxError: LocalizedError {
    case apiKey, wrongServer

    var errorDescription: String? {
        switch self {
        case .apiKey: return String(localized: "Check the AstroBox API key.")
        case .wrongServer: return String(localized: "The host did not identify itself as AstroBox.")
        }
    }
}

struct AstroBoxClient {
    static let kind = "AstroBox"

    private struct Version: Decodable {
        let api: String
        let text: String?
    }

    let endpoint: URL
    private let apiKey: String
    private let session: URLSession

    init(address: String, apiKey: String, session: URLSession? = nil) throws {
        guard let endpoint = PrinterConnection.validatedAddress(address, kind: Self.kind) else {
            throw ConnectionError.invalidAddress
        }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw AstroBoxError.apiKey }
        self.endpoint = endpoint
        self.apiKey = key
        self.session = session ?? PrinterHostHTTP.session
    }

    func connect() async throws {
        let data = try await PrinterHostHTTP.performTransfer(request("api/version", timeout: 5), session: session)
        guard let version = try? JSONDecoder().decode(Version.self, from: data), !version.api.isEmpty else {
            throw PrinterFileTransferError.invalidResponse
        }
        if let text = version.text, !text.hasPrefix("AstroBox") { throw AstroBoxError.wrongServer }
    }

    func prepareUpload(source: URL, folder: String, start: Bool) throws -> PrinterHostHTTP.UploadBody {
        let path = try PrinterHostHTTP.uploadFolder(folder)
        return try PrinterHostHTTP.prepareUpload(source: source, fileField: "file", fields: [("print", start ? "true" : "false"), ("path", path)])
    }

    func upload(source: URL, folder: String = "", start: Bool,
                beforeUpload: SlicedPlateUploadBatch.Validation = {}) async throws -> String {
        let upload = try prepareUpload(source: source, folder: folder, start: start)
        defer { try? FileManager.default.removeItem(at: upload.url) }
        try await connect()
        var request = request("api/files/local", timeout: 120)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(upload.boundary)", forHTTPHeaderField: "Content-Type")
        try await beforeUpload()
        _ = try await PrinterHostHTTP.performTransfer(request, session: session, file: upload.url)
        return upload.filename
    }

    private func request(_ path: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: endpoint.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        if !apiKey.isEmpty { request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key") }
        return request
    }
}

enum FlashAirError: LocalizedError {
    case uploadDisabled, rejected, transferInProgress

    var errorDescription: String? {
        switch self {
        case .uploadDisabled: return String(localized: "Enable uploads on the FlashAir card. Firmware 2.00.02 or newer is required.")
        case .rejected: return String(localized: "The FlashAir card did not confirm the upload operation.")
        case .transferInProgress: return String(localized: "An upload to this FlashAir card is already in progress.")
        }
    }
}

private actor FlashAirTransfers {
    private var active: Set<URL> = []

    func upload(to endpoint: URL, operation: @Sendable () async throws -> String) async throws -> String {
        guard active.insert(endpoint).inserted else { throw FlashAirError.transferInProgress }
        defer { active.remove(endpoint) }
        return try await operation()
    }
}

struct FlashAirClient: Sendable {
    static let kind = "FlashAir"

    // The firmware remembers UPDIR on the card between the request that sets it and the upload.
    private static let transfers = FlashAirTransfers()

    let endpoint: URL
    private let session: URLSession

    init(address: String, session: URLSession? = nil) throws {
        guard let endpoint = PrinterConnection.validatedAddress(address, kind: Self.kind) else {
            throw ConnectionError.invalidAddress
        }
        self.endpoint = endpoint
        self.session = session ?? PrinterHostHTTP.session
    }

    func connect() async throws {
        let request = try request("command.cgi", query: [.init(name: "op", value: "118")])
        let data = try await PrinterHostHTTP.performTransfer(request, session: session)
        guard String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "1" else {
            throw FlashAirError.uploadDisabled
        }
    }

    func upload(source: URL, folder: String = "") async throws -> String {
        let target = endpoint.appendingPathComponent("upload.cgi").standardized
        return try await Self.transfers.upload(to: target) {
            try await transfer(source: source, folder: folder)
        }
    }

    private func transfer(source: URL, folder: String) async throws -> String {
        let path = "/" + (try PrinterHostHTTP.uploadFolder(folder))
        let upload = try PrinterHostHTTP.prepareUpload(source: source, fileField: "file", fields: [])
        defer { try? FileManager.default.removeItem(at: upload.url) }
        try await connect()
        let timestamp = Self.timestamp(Date())
        try await requireSuccess(request("upload.cgi", query: [.init(name: "WRITEPROTECT", value: "ON"), .init(name: "FTIME", value: timestamp)]))
        try await requireSuccess(request("upload.cgi", query: [.init(name: "UPDIR", value: path)]))
        var transfer = try request("upload.cgi", timeout: 120)
        transfer.httpMethod = "POST"
        transfer.setValue("multipart/form-data; boundary=\(upload.boundary)", forHTTPHeaderField: "Content-Type")
        try await requireSuccess(transfer, file: upload.url)
        return upload.filename
    }

    static func timestamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let local = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = min(max(local.year ?? 1980, 1980), 2107) - 1980
        let packedDate = (year << 9) | ((local.month ?? 1) << 5) | (local.day ?? 1)
        let packedTime = ((local.hour ?? 0) << 11) | ((local.minute ?? 0) << 5) | ((local.second ?? 0) / 2)
        return "0x" + String((packedDate << 16) | packedTime, radix: 16)
    }

    private func request(_ path: String, query: [URLQueryItem]? = nil, timeout: TimeInterval = 5) throws -> URLRequest {
        let target = endpoint.appendingPathComponent(path)
        guard var parts = URLComponents(url: target, resolvingAgainstBaseURL: false) else { throw ConnectionError.invalidAddress }
        parts.queryItems = query
        // A literal plus is part of the folder name, including on CGI implementations that decode it as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw ConnectionError.invalidAddress }
        return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    }

    private func requireSuccess(_ request: URLRequest, file: URL? = nil) async throws {
        let data = try await PrinterHostHTTP.performTransfer(request, session: session, file: file)
        let reply = String(decoding: data, as: UTF8.self)
        guard reply.range(of: #"(?:^|>)\s*SUCCESS\s*(?:<|$)"#, options: [.regularExpression, .caseInsensitive]) != nil else {
            throw FlashAirError.rejected
        }
    }
}

enum SerialPrintHostKind: String {
    case mks = "MKS"
    case esp3d = "ESP3D"
}

enum SerialPrintHostError: LocalizedError {
    case wrongJob, invalidReply, rejected, consoleUnavailable

    var errorDescription: String? {
        switch self {
        case .wrongJob: return String(localized: "Upload the current G-code to the selected printer before starting it.")
        case .invalidReply: return String(localized: "The printer did not return a valid acknowledgement.")
        case .rejected: return String(localized: "The printer rejected the upload or command.")
        case .consoleUnavailable: return String(localized: "The MKS TCP console did not respond. Check that the printer is reachable on port 8080.")
        }
    }
}

struct SerialPrintHostUploadedJob: Equatable {
    let id = UUID()
    let filename: String
    let source: URL
    let endpoint: URL
    fileprivate let kind: SerialPrintHostKind

    func matches(kind: SerialPrintHostKind, endpoint: URL?, source: URL?) -> Bool {
        self.kind == kind && self.endpoint == endpoint && self.source == source
    }
}

// MKS uploads over HTTP and sends G-code over its fixed-port TCP console.
// ESP3D uses the web server for both operations.
struct SerialPrintHostClient {
    let endpoint: URL
    private let kind: SerialPrintHostKind
    private let session: URLSession
    private let makeConsole: () -> PrinterTCPChannel
    private let waitForStorage: () async throws -> Void

    init(kind: SerialPrintHostKind, address: String, session: URLSession? = nil,
         makeConsole: (() -> PrinterTCPChannel)? = nil,
         waitForStorage: @escaping () async throws -> Void = { try await Task.sleep(nanoseconds: 1_500_000_000) }) throws {
        guard let endpoint = PrinterConnection.validatedAddress(address, kind: kind.rawValue), let host = endpoint.host else {
            throw ConnectionError.invalidAddress
        }
        self.kind = kind
        self.endpoint = endpoint
        self.session = session ?? PrinterHostHTTP.session
        self.makeConsole = makeConsole ?? { PrinterTCPStream(host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port: 8080) }
        self.waitForStorage = waitForStorage
    }

    func connect() async throws {
        switch kind {
        case .mks: try await sendMKSCommands(["M105"])
        case .esp3d: try await sendESP3DCommand("M105")
        }
    }

    func upload(source: URL) async throws -> SerialPrintHostUploadedJob {
        let filename: String
        switch kind {
        case .mks:
            _ = try PrinterHostHTTP.gcodeFileSize(source)
            filename = source.lastPathComponent
            guard filename.trimmingCharacters(in: .whitespaces) == filename,
                  filename.rangeOfCharacter(from: CharacterSet(charactersIn: ";()*:|<>?")) == nil else {
                throw PrinterFileTransferError.invalidFile
            }
            var request = try request("upload", parameter: ("X-Filename", filename), timeout: 120)
            request.httpMethod = "POST"
            // Match libcurl's Content-Type for the desktop raw POST body.
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let data = try await PrinterHostHTTP.performTransfer(request, session: session, file: source)
            guard let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw SerialPrintHostError.invalidReply
            }
            if let error = reply["err"], String(describing: error) != "0" { throw SerialPrintHostError.rejected }
        case .esp3d:
            filename = Self.shortFilename(source)
            let upload = try PrinterHostHTTP.prepareUpload(source: source, fileField: "file", fields: [], filename: filename)
            defer { try? FileManager.default.removeItem(at: upload.url) }
            var request = try request("upload_serial", timeout: 120)
            request.httpMethod = "POST"
            request.setValue("keep-alive", forHTTPHeaderField: "Connection")
            request.setValue("multipart/form-data; boundary=\(upload.boundary)", forHTTPHeaderField: "Content-Type")
            let data = try await PrinterHostHTTP.performTransfer(request, session: session, file: upload.url)
            try Self.checkESP3DReply(data)
        }
        try Task.checkCancellation()
        return SerialPrintHostUploadedJob(filename: filename, source: source, endpoint: endpoint, kind: kind)
    }

    func start(_ job: SerialPrintHostUploadedJob, source: URL) async throws {
        guard job.matches(kind: kind, endpoint: endpoint, source: source) else { throw SerialPrintHostError.wrongJob }
        // Both desktop adapters give the firmware time to finish the SD transfer.
        try await waitForStorage()
        try Task.checkCancellation()
        let select = "M23 \(job.filename)"
        switch kind {
        case .mks: try await sendMKSCommands([select, "M24"])
        case .esp3d:
            try await sendESP3DCommand(select)
            try await sendESP3DCommand("M24")
        }
    }

    private static func shortFilename(_ source: URL) -> String {
        let safe = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"
        let stem = source.deletingPathExtension().lastPathComponent.prefix(8).map { safe.contains($0) ? $0 : "_" }
        return String(stem) + "." + source.pathExtension.prefix(3)
    }

    private func request(_ path: String, parameter: (String, String)? = nil, timeout: TimeInterval = 5) throws -> URLRequest {
        guard var parts = URLComponents(url: endpoint.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw ConnectionError.invalidAddress
        }
        if let (name, value) = parameter {
            let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            guard let encoded = value.addingPercentEncoding(withAllowedCharacters: unreserved) else {
                throw PrinterFileTransferError.invalidFile
            }
            parts.percentEncodedQueryItems = [URLQueryItem(name: name, value: encoded)]
        }
        guard let url = parts.url else { throw ConnectionError.invalidAddress }
        return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    }

    private func sendESP3DCommand(_ command: String) async throws {
        let request = try request("command", parameter: ("plain", command), timeout: 10)
        let data = try await PrinterHostHTTP.performTransfer(request, session: session)
        try Self.checkESP3DReply(data)
    }

    private static func checkESP3DReply(_ data: Data) throws {
        guard let reply = String(data: data, encoding: .utf8) else { throw SerialPrintHostError.invalidReply }
        if reply.split(whereSeparator: \.isNewline).contains(where: { isRejectedLine(String($0)) }) {
            throw SerialPrintHostError.rejected
        }
    }

    private static func isRejectedLine(_ text: String) -> Bool {
        var line = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if line.hasPrefix("echo:") { line = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces) }
        return line == "error" || ["error:", "error ", "!!", "open failed", "file not found", "no file selected",
                                   "no sd card", "sd init fail", "unknown command", "upload failed"].contains { line.hasPrefix($0) }
    }

    private func sendMKSCommands(_ commands: [String]) async throws {
        try Task.checkCancellation()
        let channel = makeConsole()
        defer { channel.close() }
        var pending = Data()
        do {
            for command in commands {
                try Task.checkCancellation()
                try await channel.write(Data((command + "\n").utf8))
                let deadline = ProcessInfo.processInfo.systemUptime + 10
                var received = pending.count
                while true {
                    if let newline = pending.firstIndex(of: 10) {
                        let line = String(decoding: pending[..<newline], as: UTF8.self)
                        pending.removeSubrange(...newline)
                        if line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "ok" { break }
                        if Self.isRejectedLine(line) { throw SerialPrintHostError.rejected }
                    } else {
                        try Task.checkCancellation()
                        let remaining = deadline - ProcessInfo.processInfo.systemUptime
                        guard remaining > 0, received < 65_536 else { throw SerialPrintHostError.invalidReply }
                        let data = try await channel.read(timeout: remaining)
                        guard !data.isEmpty else { throw SerialPrintHostError.consoleUnavailable }
                        received += data.count
                        guard received <= 65_536 else { throw SerialPrintHostError.invalidReply }
                        pending.append(data)
                    }
                }
            }
            try Task.checkCancellation()
        } catch let error as SerialPrintHostError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw SerialPrintHostError.consoleUnavailable
        }
    }
}

struct PrusaLinkStorage: Identifiable {
    let path: String
    let name: String
    var id: String { path }
}

struct PrusaLinkStatus {
    let state: String
    let progress: Double
    let filename: String?
    let nozzle: Double?
    let nozzleTarget: Double?
    let bed: Double?
    let bedTarget: Double?
}

enum PrusaLinkError: LocalizedError {
    case credentials, invalidResponse, wrongServer, storage, noJob, unreachable, http(Int)

    var errorDescription: String? {
        switch self {
        case .credentials: return String(localized: "Check your PrusaLink credentials.")
        case .invalidResponse: return String(localized: "The printer returned an invalid PrusaLink response.")
        case .wrongServer: return String(localized: "The host did not identify itself as PrusaLink or OctoPrint.")
        case .storage: return String(localized: "Choose an available PrusaLink storage location with free space.")
        case .noJob: return String(localized: "PrusaLink has no active print to cancel.")
        case .unreachable: return String(localized: "The PrusaLink request did not complete. Check the printer before retrying.")
        case .http(let status): return String(localized: "PrusaLink returned HTTP status \(status).")
        }
    }
}

private struct PrusaHostVersion: Decodable {
    struct Capabilities: Decodable {
        let uploadByPUT: Bool?
        enum CodingKeys: String, CodingKey { case uploadByPUT = "upload-by-put" }
    }
    let api: String
    let text: String
    let capabilities: Capabilities?

    var matchesDesktopProtocol: Bool {
        !api.isEmpty && (text.hasPrefix("PrusaLink") || text.hasPrefix("OctoPrint"))
    }
    var usesPUT: Bool { capabilities?.uploadByPUT == true }
}

final class PrusaLinkClient {
    static let kind = "PrusaLink"

    struct Connection {
        let version: String
        let usesPUT: Bool
        let storage: [PrusaLinkStorage]
    }

    private struct StorageResponse: Decodable {
        struct Item: Decodable {
            let path: String
            let name: String?
            let available: Bool?
            let readOnly: Bool?
            let ro: Bool?
            let freeSpace: Int64?

            private enum CodingKeys: String, CodingKey {
                case path, name, available, ro
                case readOnly = "read_only"
                case freeSpace = "free_space"
            }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                path = try fields.decode(String.self, forKey: .path)
                name = try fields.decodeIfPresent(String.self, forKey: .name)
                available = try fields.decodeIfPresent(Bool.self, forKey: .available)
                readOnly = try fields.decodeIfPresent(Bool.self, forKey: .readOnly)
                ro = try fields.decodeIfPresent(Bool.self, forKey: .ro)
                if let text = try? fields.decode(String.self, forKey: .freeSpace) {
                    guard let size = Int64(text) else { throw PrusaLinkError.invalidResponse }
                    freeSpace = size
                } else {
                    freeSpace = try fields.decodeIfPresent(Int64.self, forKey: .freeSpace)
                }
            }
        }
        let storageList: [Item]
        enum CodingKeys: String, CodingKey { case storageList = "storage_list" }
    }

    let endpoint: URL
    private let apiKey: String?
    private let session: URLSession
    private let ownsSession: Bool

    init(address: String, authentication: PrusaLinkAuthentication, session: URLSession? = nil) throws {
        guard let endpoint = PrinterConnection.validatedURL(address) else { throw ConnectionError.invalidAddress }
        self.endpoint = endpoint
        switch authentication {
        case .apiKey:
            let key = try authentication.keychainValue()
            guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw PrusaLinkError.credentials }
            apiKey = key.isEmpty ? nil : key
            self.session = session ?? PrinterHostHTTP.session
            ownsSession = false
        case .digest(let credentials):
            _ = try authentication.keychainValue()
            apiKey = nil
            self.session = session ?? PrinterHostHTTP.makeSession(digest: PrinterHostDigest(endpoint: endpoint, credentials: credentials))
            ownsSession = session == nil
        }
    }

    deinit { if ownsSession { session.finishTasksAndInvalidate() } }

    func connect() async throws -> Connection {
        let version = try decode(PrusaHostVersion.self, await send(request("api/version")).data)
        guard version.matchesDesktopProtocol else {
            throw PrusaLinkError.wrongServer
        }
        let storage: [PrusaLinkStorage]
        do {
            let items = try decode(StorageResponse.self, await send(request("api/v1/storage")).data).storageList
            storage = items.compactMap { item in
                guard let path = Self.storagePath(item.path), item.available != false,
                      (item.readOnly ?? item.ro) != true, item.freeSpace.map({ $0 > 0 }) ?? true else { return nil }
                return PrusaLinkStorage(path: path, name: item.name ?? path)
            }
        } catch let PrusaLinkError.http(code) where Self.missingEndpoint(code) {
            storage = [PrusaLinkStorage(path: "/local", name: String(localized: "Local storage"))]
        }
        guard Set(storage.map(\.path)).count == storage.count else { throw PrusaLinkError.invalidResponse }
        return Connection(version: version.text, usesPUT: version.usesPUT, storage: storage)
    }

    func upload(source: URL, storage requestedStorage: String?, start: Bool,
                beforeUpload: SlicedPlateUploadBatch.Validation = {}) async throws -> String {
        let size = try PrinterHostHTTP.gcodeFileSize(source)
        let connection = try await connect()
        let storage = Self.preferredStorage(requestedStorage, from: connection.storage)
        guard let storage else { throw PrusaLinkError.storage }
        let filename = source.lastPathComponent
        if connection.usesPUT {
            var upload = request("api/v1/files\(storage.path)/\(filename)", method: "PUT", timeout: 120)
            upload.setValue("text/x.gcode", forHTTPHeaderField: "Content-Type")
            upload.setValue(String(size), forHTTPHeaderField: "Content-Length")
            upload.setValue("?1", forHTTPHeaderField: "Overwrite")
            // Older firmware treats the mere presence of Print-After-Upload as true.
            if start { upload.setValue("?1", forHTTPHeaderField: "Print-After-Upload") }
            try await beforeUpload()
            _ = try await send(upload, file: source)
        } else {
            let body = try PrinterHostHTTP.prepareUpload(source: source, fileField: "file",
                                                         fields: [("path", ""), ("print", start ? "true" : "false")])
            defer { try? FileManager.default.removeItem(at: body.url) }
            var upload = request("api/files\(storage.path)", method: "POST", timeout: 120)
            upload.setValue("multipart/form-data; boundary=\(body.boundary)", forHTTPHeaderField: "Content-Type")
            try await beforeUpload()
            _ = try await send(upload, file: body.url)
        }
        return filename
    }

    static func preferredStorage(_ requested: String?, from choices: [PrusaLinkStorage]) -> PrusaLinkStorage? {
        if let requested { return choices.first { $0.path == requested } }
        if choices.count == 1 { return choices.first }
        return choices.first { $0.path == "/local" }
    }

    func status() async throws -> PrusaLinkStatus {
        let response: Data
        do { response = try await send(request("api/v1/status")).data }
        catch let PrusaLinkError.http(code) where Self.missingEndpoint(code) { return try await legacyStatus() }
        let payload = try json(response)
        guard let printer = payload["printer"] as? [String: Any], let state = printer["state"] as? String else {
            throw PrusaLinkError.invalidResponse
        }
        let job = payload["job"] as? [String: Any]
        let file = job?["file"] as? [String: Any]
        return PrusaLinkStatus(state: state, progress: Self.progress(job?["progress"]), filename: file?["name"] as? String,
                               nozzle: printer["temp_nozzle"] as? Double, nozzleTarget: printer["target_nozzle"] as? Double,
                               bed: printer["temp_bed"] as? Double, bedTarget: printer["target_bed"] as? Double)
    }

    func cancel() async throws {
        let current: (data: Data, status: Int)
        do { current = try await send(request("api/v1/job")) }
        catch let PrusaLinkError.http(code) where Self.missingEndpoint(code) {
            var cancel = request("api/job", method: "POST")
            cancel.setValue("application/json", forHTTPHeaderField: "Content-Type")
            cancel.httpBody = try JSONEncoder().encode(["command": "cancel"])
            _ = try await send(cancel)
            return
        }
        guard current.status != 204 else { throw PrusaLinkError.noJob }
        guard let id = try json(current.data)["id"] as? Int, id >= 0 else { throw PrusaLinkError.invalidResponse }
        _ = try await send(request("api/v1/job/\(id)", method: "DELETE"))
    }

    private func legacyStatus() async throws -> PrusaLinkStatus {
        let response = try json(await send(request("api/job")).data)
        guard let state = response["state"] as? String else { throw PrusaLinkError.invalidResponse }
        let progress = response["progress"] as? [String: Any]
        let job = response["job"] as? [String: Any]
        let file = job?["file"] as? [String: Any]
        let printer = try? json(await send(request("api/printer")).data)
        let temperatures = printer?["temperature"] as? [String: Any]
        let tool = temperatures?["tool0"] as? [String: Any]
        let bed = temperatures?["bed"] as? [String: Any]
        return PrusaLinkStatus(state: state, progress: Self.progress(progress?["completion"]), filename: file?["name"] as? String,
                               nozzle: tool?["actual"] as? Double, nozzleTarget: tool?["target"] as? Double,
                               bed: bed?["actual"] as? Double, bedTarget: bed?["target"] as? Double)
    }

    static func storagePath(_ path: String) -> String? {
        let names = path.split(separator: "/")
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard !names.isEmpty, names.allSatisfy({ name in
            name != "." && name != ".." && name.unicodeScalars.allSatisfy { allowed.contains($0) }
        }) else { return nil }
        return "/" + names.joined(separator: "/")
    }

    private static func missingEndpoint(_ status: Int) -> Bool { [404, 405, 501].contains(status) }

    private static func progress(_ value: Any?) -> Double { min(max((value as? Double ?? 0) / 100, 0), 1) }

    private func request(_ path: String, method: String = "GET", timeout: TimeInterval = 8) -> URLRequest {
        var request = URLRequest(url: endpoint.appendingPathComponent(path), cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        return request
    }

    private func send(_ request: URLRequest, file: URL? = nil) async throws -> (data: Data, status: Int) {
        try Task.checkCancellation()
        let data: Data
        let response: URLResponse
        do {
            if let file { (data, response) = try await session.upload(for: request, fromFile: file) }
            else { (data, response) = try await session.data(for: request) }
        } catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch let error as URLError where [.userAuthenticationRequired, .userCancelledAuthentication].contains(error.code) {
            throw PrusaLinkError.credentials
        }
        catch is CancellationError { throw CancellationError() }
        catch { throw PrusaLinkError.unreachable }
        guard let http = response as? HTTPURLResponse else { throw PrusaLinkError.invalidResponse }
        if http.statusCode == 401 || http.statusCode == 403 { throw PrusaLinkError.credentials }
        guard (200...299).contains(http.statusCode) else { throw PrusaLinkError.http(http.statusCode) }
        if let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let error = reply["error"], !(error is NSNull) { throw PrusaLinkError.invalidResponse }
        return (data, http.statusCode)
    }

    private func json(_ data: Data) throws -> [String: Any] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw PrusaLinkError.invalidResponse }
        return object
    }

    private func decode<Value: Decodable>(_ type: Value.Type, _ data: Data) throws -> Value {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw PrusaLinkError.invalidResponse }
    }
}

enum PrusaConnectError: LocalizedError {
    case credentials, endpoint, route, wrongServer, invalidResponse, unreachable, http(Int)

    var errorDescription: String? {
        switch self {
        case .credentials: return String(localized: "Check the printer’s Prusa Connect API key.")
        case .endpoint: return String(localized: "Enter an HTTPS Prusa Connect address.")
        case .route: return String(localized: "Use the same server for a saved Prusa Connect API key.")
        case .wrongServer: return String(localized: "This host did not identify itself as a compatible Prusa Connect server.")
        case .invalidResponse: return String(localized: "Prusa Connect returned an invalid response.")
        case .unreachable: return String(localized: "The Prusa Connect request did not complete. Check the web interface before retrying.")
        case .http(let status): return String(localized: "Prusa Connect returned HTTP status \(status).")
        }
    }
}

final class PrusaConnectClient {
    static let kind = "Prusa Connect"
    static let defaultAddress = "https://connect.prusa3d.com"

    enum Action { case store, queue, print }
    struct Upload {
        let filename: String
        let warning: Bool
        let message: String?
    }

    let endpoint: URL
    private let apiKey: String
    private let language: String
    private let session: URLSession

    init(address: String, apiKey: String, language: String = Locale.preferredLanguages.first ?? "en",
         session: URLSession = PrinterHostHTTP.session) throws {
        guard let endpoint = Self.validatedEndpoint(address) else { throw PrusaConnectError.endpoint }
        self.endpoint = endpoint
        self.apiKey = try Self.validatedAPIKey(apiKey)
        let prefix = String(language.prefix(2)).lowercased()
        self.language = prefix.utf8.count == 2 && prefix.utf8.allSatisfy { (97...122).contains($0) } ? prefix : "en"
        self.session = session
    }

    static func validatedEndpoint(_ address: String) -> URL? {
        guard let url = PrinterConnection.validatedURL(address),
              let host = url.host?.lowercased(), let scheme = url.scheme?.lowercased() else { return nil }
        let loopback = ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
        return scheme == "https" || (scheme == "http" && loopback) ? url : nil
    }

    static func allowsRoute(from address: String, to remote: String) -> Bool {
        guard let a = validatedEndpoint(address), let b = validatedEndpoint(remote),
              let scheme = a.scheme?.lowercased(), scheme == b.scheme?.lowercased(),
              a.host?.lowercased() == b.host?.lowercased() else { return false }
        let defaultPort = scheme == "https" ? 443 : 80
        return (a.port ?? defaultPort) == (b.port ?? defaultPort)
    }

    static func validatedAPIKey(_ text: String) throws -> String {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw PrusaConnectError.credentials }
        return key
    }

    func connect() async throws -> String { try await version().text }

    func upload(source: URL, folder: String, action: Action,
                beforeUpload: SlicedPlateUploadBatch.Validation = {}) async throws -> Upload {
        // Preparing an upload never mutates the active slice. Recheck its file
        // identity after the asynchronous capability probe.
        let fileVersion = try PrinterHostHTTP.FileVersion(source)
        let folder = try PrinterHostHTTP.uploadFolder(folder)
        let server = try await version()
        guard try PrinterHostHTTP.FileVersion(source) == fileVersion else { throw PrinterFileTransferError.invalidFile }

        let reply: (data: Data, status: Int)
        if server.usesPUT && action != .queue {
            let path = folder.split(separator: "/").map(String.init) + [source.lastPathComponent]
            let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            let escaped = path.compactMap { $0.addingPercentEncoding(withAllowedCharacters: unreserved) }
            guard escaped.count == path.count,
                  var parts = URLComponents(url: endpoint.appendingPathComponent("api/v1/files/local"), resolvingAgainstBaseURL: false) else {
                throw PrinterFileTransferError.invalidFolder
            }
            parts.percentEncodedPath += "/" + escaped.joined(separator: "/")
            guard let url = parts.url else { throw PrinterFileTransferError.invalidFolder }
            var put = request(url, method: "PUT", timeout: 120)
            put.setValue("text/x.gcode", forHTTPHeaderField: "Content-Type")
            put.setValue(String(fileVersion.size), forHTTPHeaderField: "Content-Length")
            put.setValue("?1", forHTTPHeaderField: "Overwrite")
            if action == .print { put.setValue("?1", forHTTPHeaderField: "Print-After-Upload") }
            try await beforeUpload()
            reply = try await transfer(put, file: source)
        } else {
            // Queue is part of the Connect multipart protocol. PUT has a
            // print-now header but no queue operation.
            var fields = [("path", folder)]
            if action == .print { fields.append(("to_print", "True")) }
            if action == .queue { fields.append(("to_queue", "True")) }
            let body = try PrinterHostHTTP.prepareUpload(source: source, fileField: "file", fields: fields)
            defer { try? FileManager.default.removeItem(at: body.url) }
            var post = request(endpoint.appendingPathComponent("api/files/local"), method: "POST", timeout: 120)
            post.setValue("multipart/form-data; boundary=\(body.boundary)", forHTTPHeaderField: "Content-Type")
            try await beforeUpload()
            reply = try await transfer(post, file: body.url)
        }
        return Upload(filename: source.lastPathComponent, warning: reply.status == 202, message: displayMessage(reply.data))
    }

    private func version() async throws -> PrusaHostVersion {
        let response = try await transfer(request(endpoint.appendingPathComponent("api/version"), method: "GET", timeout: 8))
        guard let version = try? JSONDecoder().decode(PrusaHostVersion.self, from: response.data) else {
            throw PrusaConnectError.invalidResponse
        }
        guard version.matchesDesktopProtocol else { throw PrusaConnectError.wrongServer }
        return version
    }

    private func request(_ url: URL, method: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        request.setValue(language, forHTTPHeaderField: "Accept-Language")
        return request
    }

    private func transfer(_ request: URLRequest, file: URL? = nil) async throws -> (data: Data, status: Int) {
        do { return try await PrinterHostHTTP.transferResponse(request, session: session, file: file) }
        catch PrinterFileTransferError.http(let code) where code == 401 || code == 403 { throw PrusaConnectError.credentials }
        catch PrinterFileTransferError.http(let code) { throw PrusaConnectError.http(code) }
        catch PrinterFileTransferError.invalidResponse { throw PrusaConnectError.invalidResponse }
        catch PrinterFileTransferError.unreachable { throw PrusaConnectError.unreachable }
    }

    private func displayMessage(_ data: Data) -> String? {
        guard !data.isEmpty, data.count <= 4096, let text = String(data: data, encoding: .utf8) else { return nil }
        let message: String
        if let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            message = body["message"] as? String ?? body["error"] as? String ?? ""
        } else {
            message = text
        }
        let redacted = message.replacingOccurrences(of: apiKey, with: "••••")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return redacted.isEmpty ? nil : String(redacted.prefix(512))
    }
}

enum PrinterOSError: LocalizedError {
    case invalidSession, failedLogin, loginTimedOut, response, rejected, destination, route, staleJob

    var errorDescription: String? {
        switch self {
        case .invalidSession: return String(localized: "Sign in to 3DPrinterOS again to continue.")
        case .failedLogin: return String(localized: "3DPrinterOS could not authorize this sign-in.")
        case .loginTimedOut: return String(localized: "The 3DPrinterOS sign-in expired. Start a new sign-in.")
        case .response: return String(localized: "Could not read the 3DPrinterOS server response.")
        case .rejected: return String(localized: "3DPrinterOS declined the request.")
        case .destination: return String(localized: "Choose an available printer type and upload destination.")
        case .route: return String(localized: "Use the same HTTPS service address as the saved 3DPrinterOS account.")
        case .staleJob: return String(localized: "Upload the current G-code to this 3DPrinterOS account before opening Quick Print.")
        }
    }
}

struct PrinterOSLogin: Identifiable, Sendable {
    let id = UUID()
    let endpoint: URL
    let browserURL: URL
    fileprivate let token: String
}

struct PrinterOSSession: Sendable {
    let token: String
    let email: String
}

struct PrinterOSCatalog: Sendable {
    struct Item: Identifiable, Sendable {
        let id: String
        let name: String
    }

    let projects: [Item]
    let printerTypes: [Item]
}

enum PrinterOSDestination: Hashable, Sendable {
    case singleFile
    case project(String)
    case newProject(String)

    static func validProjectName(_ text: String) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name.utf8.count <= 255 && name.rangeOfCharacter(from: .controlCharacters) == nil ? name : nil
    }
}

struct PrinterOSUploadedJob: Sendable {
    let id = UUID()
    let filename: String
    let fileID: String
    let printerTypeAssigned: Bool
    let endpoint: URL
    let source: URL
    fileprivate let authenticatedSession: String
    fileprivate let sourceVersion: PrinterHostHTTP.FileVersion

    func matches(endpoint: URL?, source: URL?) -> Bool { self.endpoint == endpoint && self.source == source }

    var canOpenQuickPrint: Bool { printerTypeAssigned }
}

struct PrinterOSClient: Sendable {
    static let kind = "3DPrinterOS"
    static let defaultAddress = "https://cloud.3dprinteros.com"
    let endpoint: URL
    private let sessionToken: String?
    private let session: URLSession

    init(address: String, sessionToken: String? = nil, session: URLSession = PrinterHostHTTP.session,
         allowLoopbackHTTP: Bool = false) throws {
        guard let endpoint = Self.validatedEndpoint(address, allowLoopbackHTTP: allowLoopbackHTTP) else {
            throw PrinterOSError.route
        }
        self.endpoint = endpoint
        self.sessionToken = try sessionToken.map(Self.validatedSession)
        self.session = session
    }

    static func validatedEndpoint(_ address: String, allowLoopbackHTTP: Bool = false) -> URL? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard !text.contains("\\"), text.rangeOfCharacter(from: invalid) == nil,
              let url = PrinterConnection.validatedURL(text.contains("://") ? text : "https://" + text),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(),
              host.rangeOfCharacter(from: invalid.union(CharacterSet(charactersIn: "%@/\\"))) == nil,
              scheme == "https" || (allowLoopbackHTTP && scheme == "http" && host == "127.0.0.1") else { return nil }
        guard parts.percentEncodedPath.split(separator: "/").allSatisfy({ segment in
            guard let decoded = segment.removingPercentEncoding else { return false }
            return decoded != "." && decoded != ".." && !decoded.contains("/") && !decoded.contains("\\")
                && decoded.rangeOfCharacter(from: .controlCharacters) == nil
        }) else { return nil }
        parts.scheme = scheme
        parts.host = host
        if scheme == "https", parts.port == 443 { parts.port = nil }
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        return parts.url
    }

    static func allowsRoute(from address: String, to remote: String) -> Bool {
        guard let original = validatedEndpoint(address) else { return false }
        return original == validatedEndpoint(remote)
    }

    static func validatedSession(_ text: String) throws -> String {
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.utf8.count <= 4096, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw PrinterOSError.invalidSession
        }
        return token
    }

    func beginLogin() async throws -> PrinterOSLogin {
        let reply = try await form("generate_login_token", fields: [("app_type", "plugin"), ("app_name", "OrcaSlicer")])
        guard let token = reply as? String, let valid = try? Self.validatedSession(token), valid == token,
              valid != ".", valid != ".." else { throw PrinterOSError.failedLogin }
        let browserURL = url("noauth/apiglobal_login_with_token/" + Self.encode(token))
        return PrinterOSLogin(endpoint: endpoint, browserURL: browserURL, token: token)
    }

    func completeLogin(_ login: PrinterOSLogin) async throws -> PrinterOSSession {
        guard login.endpoint == endpoint else { throw PrinterOSError.failedLogin }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(180))
        while clock.now < deadline {
            try Task.checkCancellation()
            let remaining = clock.now.duration(to: deadline).components.seconds
            let reply = try await form("login_with_token", fields: [("token", login.token)],
                                       timeout: min(60, max(1, TimeInterval(remaining))))
            if let account = reply as? [String: Any], let token = account["session"] as? String {
                guard let email = account["email"] as? String, Self.validLabel(email) else { throw PrinterOSError.response }
                return PrinterOSSession(token: try Self.validatedSession(token), email: email)
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw PrinterOSError.loginTimedOut
    }

    func checkSession() async throws {
        guard let sessionToken else { throw PrinterOSError.invalidSession }
        do { _ = try await form("check_session", fields: [("session", sessionToken)]) }
        catch PrinterOSError.rejected { throw PrinterOSError.invalidSession }
    }

    func catalog(printerModel: String) async throws -> PrinterOSCatalog {
        guard let sessionToken else { throw PrinterOSError.invalidSession }
        try await checkSession()
        let projects = try Self.items(await form("get_projects", fields: [("session", sessionToken)]), label: "name")
        var fields = [("session", sessionToken)]
        if !printerModel.isEmpty { fields += [("description", printerModel), ("software_version", "OrcaSlicer")] }
        let matching = try Self.items(await form("get_printer_types", fields: fields), label: "description")
        let types = matching.isEmpty && !printerModel.isEmpty
            ? try Self.items(await form("get_printer_types", fields: [("session", sessionToken)]), label: "description")
            : matching
        return PrinterOSCatalog(projects: projects, printerTypes: types)
    }

    func upload(source: URL, to destination: PrinterOSDestination, printerType: String,
                printerModel: String) async throws -> PrinterOSUploadedJob {
        guard let sessionToken else { throw PrinterOSError.invalidSession }
        let version = try PrinterHostHTTP.FileVersion(source)
        let catalog = try await catalog(printerModel: printerModel)
        guard catalog.printerTypes.contains(where: { $0.id == printerType }) else { throw PrinterOSError.destination }
        var fields = [("session", sessionToken), ("upload_type_id", "7"), ("upload_soft_name", "OrcaSlicer"), ("zip", "false")]
        switch destination {
        case .singleFile: break
        case .project(let id):
            guard catalog.projects.contains(where: { $0.id == id }) else { throw PrinterOSError.destination }
            fields.append(("project_id", id))
        case .newProject(let text):
            guard let name = PrinterOSDestination.validProjectName(text) else { throw PrinterOSError.destination }
            fields += [("project_name", name), ("project_color", "grey")]
        }
        let multipart = try PrinterHostHTTP.prepareUpload(source: source, fileField: "file", fields: fields)
        defer { try? FileManager.default.removeItem(at: multipart.url) }
        guard try PrinterHostHTTP.FileVersion(source) == version else { throw PrinterOSError.staleJob }
        var request = request("upload", timeout: 180)
        request.setValue("multipart/form-data; boundary=\(multipart.boundary)", forHTTPHeaderField: "Content-Type")
        let data = try await PrinterHostHTTP.performTransfer(request, session: session, file: multipart.url)
        guard let reply = try Self.success(data) as? [String: Any],
              let fileID = Self.identifier(reply["file_id"]) else { throw PrinterOSError.response }

        var assigned = false
        do {
            _ = try await form("file_update", fields: [
                ("session", sessionToken), ("updates[\(fileID)][ptype]", printerType),
                ("updates[\(fileID)][gtype]", "OrcaSlicer"), ("updates[\(fileID)][zip]", "false")
            ])
            assigned = true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The upload exists even if its separate metadata update failed.
            try Task.checkCancellation()
        }
        guard try PrinterHostHTTP.FileVersion(source) == version else {
            throw PrinterOSError.staleJob
        }
        return PrinterOSUploadedJob(filename: multipart.filename, fileID: fileID, printerTypeAssigned: assigned,
                                    endpoint: endpoint, source: source, authenticatedSession: sessionToken,
                                    sourceVersion: version)
    }

    func quickPrintURL(for job: PrinterOSUploadedJob, source: URL) throws -> URL {
        guard job.canOpenQuickPrint, job.authenticatedSession == sessionToken,
              job.matches(endpoint: endpoint, source: source),
              try PrinterHostHTTP.FileVersion(source) == job.sourceVersion else { throw PrinterOSError.staleJob }
        var parts = URLComponents(url: url("quickprint"), resolvingAgainstBaseURL: false)
        parts?.queryItems = [URLQueryItem(name: "file_id", value: job.fileID)]
        guard let url = parts?.url else { throw PrinterOSError.response }
        return url
    }

    private func url(_ path: String) -> URL {
        var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        parts.percentEncodedPath += "/" + path
        return parts.url!
    }

    private func request(_ path: String, timeout: TimeInterval = 15) -> URLRequest {
        var request = URLRequest(url: url("apiglobal/" + path), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func form(_ path: String, fields: [(String, String)], timeout: TimeInterval = 15) async throws -> Any? {
        var request = request(path, timeout: timeout)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(fields.map { "\(Self.encode($0.0))=\(Self.encode($0.1))" }.joined(separator: "&").utf8)
        return try Self.success(await PrinterHostHTTP.performTransfer(request, session: session))
    }

    private static func success(_ data: Data) throws -> Any? {
        guard let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let result = reply["result"] as? Bool else { throw PrinterOSError.response }
        guard result else { throw PrinterOSError.rejected }
        return reply["message"]
    }

    private static func encode(_ text: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: unreserved)!
    }

    private static func items(_ reply: Any?, label: String) throws -> [PrinterOSCatalog.Item] {
        let rows: [[String: Any]]
        if let array = reply as? [[String: Any]] {
            rows = array
        } else if let indexed = reply as? [String: [String: Any]] {
            rows = indexed.keys.sorted().compactMap { indexed[$0] }
        } else {
            throw PrinterOSError.response
        }
        let items = try rows.map { row -> PrinterOSCatalog.Item in
            guard let id = identifier(row["id"]), let name = row[label] as? String, validLabel(name) else {
                throw PrinterOSError.response
            }
            return PrinterOSCatalog.Item(id: id, name: name)
        }
        guard Set(items.map(\.id)).count == items.count else { throw PrinterOSError.response }
        return items
    }

    private static func identifier(_ value: Any?) -> String? {
        let id = value as? String ?? (value as? Int).map(String.init) ?? ""
        let allowed = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._"
        return !id.isEmpty && id.utf8.count <= 128 && id.allSatisfy({ allowed.contains($0) }) ? id : nil
    }

    private static func validLabel(_ label: String) -> Bool {
        !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && label.utf8.count <= 512
            && label.rangeOfCharacter(from: .controlCharacters) == nil
    }

}

enum SimplyPrintError: LocalizedError {
    case credentials, callback, response, upload, staleFile

    var errorDescription: String? {
        switch self {
        case .credentials: return String(localized: "Link your SimplyPrint account again.")
        case .callback: return String(localized: "The SimplyPrint sign-in callback could not be verified.")
        case .response: return String(localized: "Could not read the SimplyPrint response.")
        case .upload: return String(localized: "SimplyPrint could not finish the temporary upload.")
        case .staleFile: return String(localized: "Upload the current G-code before importing it in SimplyPrint.")
        }
    }
}

struct SimplyPrintCredential: Codable, Equatable, Sendable {
    let accessToken: String
    let refreshToken: String

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
    }

    var isValid: Bool {
        [accessToken, refreshToken].allSatisfy { token in
            !token.isEmpty && token.utf8.count <= 8192 && token.utf8.allSatisfy { (33...126).contains($0) }
        }
    }

    static func decode(_ text: String) throws -> Self {
        try decode(Data(text.utf8))
    }

    static func decode(_ data: Data) throws -> Self {
        guard let value = try? JSONDecoder().decode(Self.self, from: data), value.isValid else {
            throw SimplyPrintError.credentials
        }
        return value
    }

    func keychainValue() throws -> String {
        guard isValid else { throw SimplyPrintError.credentials }
        return String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}

struct SimplyPrintEndpoints: Sendable {
    static let production = Self(home: URL(string: "https://simplyprint.io")!, api: URL(string: "https://api.simplyprint.io")!)
    let home: URL
    let api: URL

    static func url(_ origin: URL, _ path: String, query: [URLQueryItem] = []) -> URL {
        var parts = URLComponents(url: origin.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            parts.percentEncodedQueryItems = query.map {
                URLQueryItem(name: $0.name, value: $0.value?.addingPercentEncoding(withAllowedCharacters: unreserved))
            }
        }
        return parts.url!
    }
}

enum SimplyPrintOAuth {
    static let callbackPort: UInt16 = 21328
    static let callbackURL = "http://localhost:21328/callback"
    static let clientID = "simplyprintorcaslicer"
    static let scopes = "user.read files.temp_upload"

    static func authorizationURL(state: String, challenge: String) -> URL {
        SimplyPrintEndpoints.url(SimplyPrintEndpoints.production.home, "panel/oauth2/authorize", query: [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: callbackURL),
            URLQueryItem(name: "scope", value: scopes),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ])
    }

    static func code(from target: String, state: String) throws -> String {
        guard target.hasPrefix("/"), !target.hasPrefix("//"),
              let parts = URLComponents(string: "http://localhost:\(callbackPort)" + target),
              parts.percentEncodedPath == "/callback", parts.fragment == nil else { throw SimplyPrintError.callback }
        let fields = parts.queryItems ?? []
        let states = fields.filter { $0.name == "state" }
        let codes = fields.filter { $0.name == "code" }
        guard !state.isEmpty, states.count == 1, states[0].value == state,
              codes.count == 1, let code = codes[0].value, !code.isEmpty,
              code.utf8.count <= 8192, code.utf8.allSatisfy({ (33...126).contains($0) }),
              !fields.contains(where: { ["error", "error_code"].contains($0.name) }) else { throw SimplyPrintError.callback }
        return code
    }
}

struct SimplyPrintUpload: Sendable {
    let id = UUID()
    let connectionID: UUID
    let source: URL
    let filename: String
    fileprivate let tempID: String
    fileprivate let endpoints: SimplyPrintEndpoints
    fileprivate let version: PrinterHostHTTP.FileVersion

    func importURL(source: URL, connectionID: UUID) throws -> URL {
        guard self.source == source, self.connectionID == connectionID,
              try PrinterHostHTTP.FileVersion(source) == version else { throw SimplyPrintError.staleFile }
        return SimplyPrintEndpoints.url(endpoints.home, "panel", query: [
            URLQueryItem(name: "import", value: "tmp:" + tempID), URLQueryItem(name: "filename", value: filename)
        ])
    }
}

actor SimplyPrintClient {
    static let kind = "SimplyPrint"
    static let serviceAddress = "https://simplyprint.io"
    private let session: URLSession
    private let endpoints: SimplyPrintEndpoints
    private var credential: SimplyPrintCredential
    private let onRefresh: @MainActor @Sendable (SimplyPrintCredential) throws -> Void
    private var refreshTask: Task<SimplyPrintCredential, Error>?
    private let singleUploadLimit: Int
    private let chunkSize: Int

    init(credential: SimplyPrintCredential, session: URLSession = PrinterHostHTTP.session,
         endpoints: SimplyPrintEndpoints = .production, singleUploadLimit: Int = 100_000_000,
         chunkSize: Int = 99_000_000,
         onRefresh: @escaping @MainActor @Sendable (SimplyPrintCredential) throws -> Void = { _ in }) {
        self.credential = credential
        self.session = session
        self.endpoints = endpoints
        self.onRefresh = onRefresh
        self.singleUploadLimit = singleUploadLimit
        self.chunkSize = chunkSize
    }

    static func validatedEndpoint(_ address: String) -> URL? {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard [serviceAddress, serviceAddress + "/", "simplyprint.io"].contains(value) else { return nil }
        return SimplyPrintEndpoints.production.home
    }

    static func exchange(code: String, verifier: String, session: URLSession = PrinterHostHTTP.session,
                         endpoints: SimplyPrintEndpoints = .production) async throws -> SimplyPrintCredential {
        try await tokenRequest(session: session, endpoints: endpoints, fields: [
            ("client_id", SimplyPrintOAuth.clientID), ("redirect_uri", SimplyPrintOAuth.callbackURL),
            ("grant_type", "authorization_code"), ("code", code), ("code_verifier", verifier),
            ("scope", SimplyPrintOAuth.scopes)
        ])
    }

    func verify() async throws {
        var request = URLRequest(url: SimplyPrintEndpoints.url(endpoints.api, "oauth2/TokenInfo"), timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        _ = try await send(request)
    }

    func upload(source: URL, connectionID: UUID) async throws -> SimplyPrintUpload {
        let version = try PrinterHostHTTP.FileVersion(source)
        guard singleUploadLimit > 0, chunkSize > 0, chunkSize <= singleUploadLimit else { throw SimplyPrintError.upload }
        let filename = source.lastPathComponent
        let tempID: String
        if version.size <= singleUploadLimit {
            let body = try PrinterHostHTTP.prepareUpload(source: source, fileField: "file", fields: [])
            defer { try? FileManager.default.removeItem(at: body.url) }
            guard try PrinterHostHTTP.FileVersion(source) == version else { throw SimplyPrintError.staleFile }
            tempID = try await finishUpload(body: body)
        } else {
            tempID = try await uploadChunks(source, filename: filename, version: version)
        }
        guard try PrinterHostHTTP.FileVersion(source) == version else { throw SimplyPrintError.staleFile }
        return SimplyPrintUpload(connectionID: connectionID, source: source, filename: filename,
                                 tempID: tempID, endpoints: endpoints, version: version)
    }

    private struct ChunkReceipt: Decodable, Sendable {
        let id: UInt64
        let delete_token: String
    }
    private struct TemporaryReceipt: Decodable { let uuid: String }

    private func uploadChunks(_ source: URL, filename: String, version: PrinterHostHTTP.FileVersion) async throws -> String {
        let count = (version.size - 1) / chunkSize + 1
        var receipt: ChunkReceipt?
        do {
            for index in 0..<count {
                try Task.checkCancellation()
                let offset = index * chunkSize
                let length = min(chunkSize, version.size - offset)
                var query = [URLQueryItem(name: "i", value: String(index)), URLQueryItem(name: "temp", value: "true")]
                if let receipt {
                    query.append(URLQueryItem(name: "id", value: String(receipt.id)))
                } else {
                    query += [URLQueryItem(name: "filename", value: filename), URLQueryItem(name: "chunks", value: String(count)),
                              URLQueryItem(name: "totalsize", value: String(version.size))]
                }
                let body = try PrinterHostHTTP.prepareUpload(source: source, fileField: "file", fields: [],
                                                             bytes: offset..<(offset + length))
                defer { try? FileManager.default.removeItem(at: body.url) }
                guard try PrinterHostHTTP.FileVersion(source) == version else { throw SimplyPrintError.staleFile }
                let url = SimplyPrintEndpoints.url(endpoints.api, "0/files/ChunkReceive", query: query)
                let request = Self.uploadRequest(url, boundary: body.boundary)
                let response = try await send(request, file: body.url)
                if receipt == nil {
                    guard let first = try? JSONDecoder().decode(ChunkReceipt.self, from: response), first.id > 0,
                          !first.delete_token.isEmpty, first.delete_token.utf8.count <= 8192,
                          first.delete_token.rangeOfCharacter(from: .controlCharacters) == nil else {
                        throw SimplyPrintError.response
                    }
                    receipt = first
                }
            }
            guard let receipt, try PrinterHostHTTP.FileVersion(source) == version else { throw SimplyPrintError.staleFile }
            return try await finishUpload(chunkID: receipt.id)
        } catch {
            if let receipt {
                // Only delete the partial temporary upload identified by this server-issued receipt.
                await Task.detached { await self.deleteChunks(receipt) }.value
            }
            throw error
        }
    }

    private func deleteChunks(_ receipt: ChunkReceipt) async {
        let url = SimplyPrintEndpoints.url(endpoints.api, "0/files/ChunkReceive", query: [
            URLQueryItem(name: "id", value: String(receipt.id)), URLQueryItem(name: "temp", value: "true"),
            URLQueryItem(name: "delete", value: receipt.delete_token)
        ])
        _ = try? await send(URLRequest(url: url, timeoutInterval: 10))
    }

    private func finishUpload(body: PrinterHostHTTP.UploadBody) async throws -> String {
        let url = SimplyPrintEndpoints.url(endpoints.home, "api/files/TempUpload")
        return try Self.tempIdentifier(await send(Self.uploadRequest(url, boundary: body.boundary), file: body.url))
    }

    private func finishUpload(chunkID: UInt64) async throws -> String {
        let url = SimplyPrintEndpoints.url(endpoints.home, "api/files/TempUpload")
        return try Self.tempIdentifier(await send(Self.formRequest(url, fields: [("chunkId", String(chunkID))])))
    }

    private static func tempIdentifier(_ data: Data) throws -> String {
        guard let item = try? JSONDecoder().decode(TemporaryReceipt.self, from: data), !item.uuid.isEmpty,
              item.uuid.utf8.count <= 128,
              item.uuid.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                  || $0 == 45 || $0 == 95 }) else { throw SimplyPrintError.upload }
        return item.uuid
    }

    private func send(_ request: URLRequest, file: URL? = nil) async throws -> Data {
        guard credential.isValid else { throw SimplyPrintError.credentials }
        let token = credential.accessToken
        do {
            return try await PrinterHostHTTP.performTransfer(Self.authorized(request, token: token), session: session, file: file)
        } catch PrinterFileTransferError.http(401) {
            let fresh = try await refreshed(after: token)
            return try await PrinterHostHTTP.performTransfer(Self.authorized(request, token: fresh.accessToken), session: session, file: file)
        }
    }

    private func refreshed(after token: String) async throws -> SimplyPrintCredential {
        if credential.accessToken != token { return credential }
        if let refreshTask { return try await refreshTask.value }
        let fields = [("grant_type", "refresh_token"), ("client_id", SimplyPrintOAuth.clientID),
                      ("refresh_token", credential.refreshToken)]
        let task = Task {
            let fresh = try await Self.tokenRequest(session: session, endpoints: endpoints, fields: fields)
            try await onRefresh(fresh)
            return fresh
        }
        refreshTask = task
        defer { refreshTask = nil }
        let fresh = try await task.value
        credential = fresh
        return fresh
    }

    private static func authorized(_ request: URLRequest, token: String) -> URLRequest {
        var result = request
        result.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        result.setValue("SimplyPrint Orca Plugin", forHTTPHeaderField: "User-Agent")
        return result
    }

    private static func tokenRequest(session: URLSession, endpoints: SimplyPrintEndpoints,
                                     fields: [(String, String)]) async throws -> SimplyPrintCredential {
        let url = SimplyPrintEndpoints.url(endpoints.api, "oauth2/Token")
        let request = formRequest(url, fields: fields)
        let response = try await PrinterHostHTTP.performTransfer(request, session: session)
        return try SimplyPrintCredential.decode(response)
    }

    private static func uploadRequest(_ url: URL, boundary: String, timeout: TimeInterval = 180) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        return request
    }

    private static func formRequest(_ url: URL, fields: [(String, String)]) -> URLRequest {
        let boundary = "OrcaSimplyPrint" + UUID().uuidString
        var request = uploadRequest(url, boundary: boundary, timeout: 15)
        var body = ""
        for (key, value) in fields {
            body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n"
        }
        body += "--\(boundary)--\r\n"
        request.httpBody = Data(body.utf8)
        return request
    }
}

enum UltiMakerError: LocalizedError {
    case credentials, waitingForApproval, denied, unsupportedPrinter, invalidReply, notIdle
    case incompatibleGCode, changedFile, uncertainPrint

    var errorDescription: String? {
        switch self {
        case .credentials: String(localized: "Pair with the UltiMaker before connecting.")
        case .waitingForApproval: String(localized: "Approve OrcaSlicer on the printer’s screen, then check approval again.")
        case .denied: String(localized: "The printer did not authorize these credentials. Pair again and approve on the printer.")
        case .unsupportedPrinter: String(localized: "This host did not identify as an UltiMaker 3, 3 Extended, or S5.")
        case .invalidReply: String(localized: "The UltiMaker did not return the expected response.")
        case .notIdle: String(localized: "The UltiMaker must be idle before receiving a print job.")
        case .incompatibleGCode: String(localized: "Slice for the connected UltiMaker with a complete Griffin header and print-time estimate.")
        case .changedFile: String(localized: "The current G-code changed. Review the file again before sending.")
        case .uncertainPrint: String(localized: "The printer did not confirm the job. Check the printer before sending again.")
        }
    }
}

enum UltiMakerVariant: String, Equatable, Sendable {
    case um3 = "Ultimaker 3"
    case extended = "Ultimaker 3 Extended"
    case s5 = "Ultimaker S5"

    init?(printerName: String) {
        let name = printerName.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if name == "ultimaker 3 extended" { self = .extended }
        else if name == "ultimaker 3" { self = .um3 }
        else if name == "ultimaker s5" { self = .s5 }
        else { return nil }
    }
}

struct UltiMakerPrintPlan: Equatable, Sendable {
    let source: URL
    let endpoint: URL
    let version: PrinterHostHTTP.FileVersion
    let estimatedSeconds: Int?

    init(source: URL, endpoint: URL, estimatedSeconds: Int?) throws {
        self.source = source
        self.endpoint = endpoint
        version = try PrinterHostHTTP.FileVersion(source)
        self.estimatedSeconds = estimatedSeconds
    }
}

final class UltiMakerClient {
    static let kind = "UltiMaker"
    let endpoint: URL
    private let credentials: PrusaLinkDigestCredentials?
    private let authorizationSession: URLSession
    private let session: URLSession
    private let ownsSession: Bool

    init(address: String, credentials: PrusaLinkDigestCredentials? = nil, session: URLSession? = nil) throws {
        guard let endpoint = PrinterConnection.validatedAddress(address, kind: Self.kind) else { throw ConnectionError.invalidAddress }
        if let credentials { _ = try Self.encodeCredentials(credentials) }
        self.endpoint = endpoint
        self.credentials = credentials
        authorizationSession = session ?? PrinterHostHTTP.session
        ownsSession = session == nil && credentials != nil
        self.session = session ?? credentials.map {
            PrinterHostHTTP.makeSession(digest: PrinterHostDigest(endpoint: endpoint, credentials: $0))
        } ?? PrinterHostHTTP.session
    }

    deinit {
        if ownsSession { session.invalidateAndCancel() }
    }

    private struct PairingReply: Decodable { let id: String; let key: String }
    private struct MessageReply: Decodable { let message: String }

    static func encodeCredentials(_ credentials: PrusaLinkDigestCredentials) throws -> String {
        let id = credentials.username.utf8
        let secret = credentials.password
        guard (1...128).contains(id.count), id.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }), (1...1024).contains(secret.utf8.count), secret.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw UltiMakerError.credentials
        }
        return try PrusaLinkAuthentication.digest(credentials).keychainValue()
    }

    static func decodeCredentials(_ value: String) throws -> PrusaLinkDigestCredentials {
        guard value.utf8.count <= 4096,
              let decoded = try? JSONDecoder().decode(PrusaLinkDigestCredentials.self, from: Data(value.utf8)) else {
            throw UltiMakerError.credentials
        }
        _ = try encodeCredentials(decoded)
        return decoded
    }

    func requestPairing() async throws -> PrusaLinkDigestCredentials {
        // Firmware takes form fields and asks the user at the physical printer.
        let boundary = "OrcaPair\(UUID().uuidString)"
        let fields = ["application", "user", "OrcaSlicer"]
        let body = fields.map {
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"\($0)\"\r\n\r\nOrcaSlicer\r\n"
        }.joined() + "--\(boundary)--\r\n"
        var request = request("auth", "request")
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        let data = try await PrinterHostHTTP.performTransfer(request, session: authorizationSession)
        guard data.count <= 8192, let reply = try? JSONDecoder().decode(PairingReply.self, from: data) else {
            throw UltiMakerError.invalidReply
        }
        let credential = PrusaLinkDigestCredentials(username: reply.id, password: reply.key)
        _ = try Self.encodeCredentials(credential)
        return credential
    }

    func verify() async throws -> UltiMakerVariant {
        guard let credentials else { throw UltiMakerError.credentials }
        let approval = try await message(request("auth", "check", credentials.username))
        switch approval {
        case "unknown", "waiting": throw UltiMakerError.waitingForApproval
        case "authorized": break
        case "unauthorized": throw UltiMakerError.denied
        default: throw UltiMakerError.invalidReply
        }
        guard try await message(request("auth", "verify")) == "ok" else { throw UltiMakerError.denied }
        let variant = try await message(request("system", "variant"))
        guard let supported = UltiMakerVariant(printerName: variant) else { throw UltiMakerError.unsupportedPrinter }
        return supported
    }

    func printerStatus() async throws -> String {
        guard credentials != nil else { throw UltiMakerError.credentials }
        let status = try await message(request("printer", "status"))
        guard ["idle", "printing", "paused", "preparing", "maintenance", "booting", "error"].contains(status) else {
            throw UltiMakerError.invalidReply
        }
        return status
    }

    func sendAndPrint(_ plan: UltiMakerPrintPlan) async throws -> String {
        guard plan.endpoint == endpoint, try PrinterHostHTTP.FileVersion(plan.source) == plan.version else {
            throw UltiMakerError.changedFile
        }
        let variant = try await verify()
        let griffin = try Self.prepareGriffin(plan, variant: variant)
        guard try await printerStatus() == "idle" else { throw UltiMakerError.notIdle }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("orca-ultimaker-\(UUID().uuidString)",
                                                                                      isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        let body = try PrinterHostHTTP.prepareUpload(source: plan.source, fileField: "file",
            fields: [("jobname", plan.source.lastPathComponent)], bytes: griffin.rest,
            prefix: griffin.header, directory: temporary)
        guard try PrinterHostHTTP.FileVersion(plan.source) == plan.version else { throw UltiMakerError.changedFile }

        var request = request("print_job")
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("multipart/form-data; boundary=\(body.boundary)", forHTTPHeaderField: "Content-Type")
        do {
            let reply = try await PrinterHostHTTP.performTransfer(request, session: session, file: body.url)
            if let object = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
               let value = object["err"], !(value is NSNull), String(describing: value) != "0" {
                throw UltiMakerError.invalidReply
            }
        } catch is CancellationError {
            throw UltiMakerError.uncertainPrint
        } catch PrinterFileTransferError.unreachable {
            throw UltiMakerError.uncertainPrint
        }
        return body.filename
    }

    private func request(_ path: String...) -> URLRequest {
        let base = endpoint.path.hasSuffix("/api/v1") || endpoint.path.hasSuffix("/api/v1/")
            ? endpoint : endpoint.appendingPathComponent("api").appendingPathComponent("v1")
        return URLRequest(url: path.reduce(base) { $0.appendingPathComponent($1) }, timeoutInterval: 8)
    }

    private func message(_ request: URLRequest) async throws -> String {
        let data = try await PrinterHostHTTP.performTransfer(request, session: session)
        guard data.count <= 8192 else { throw UltiMakerError.invalidReply }
        let decoder = JSONDecoder()
        if let text = try? decoder.decode(String.self, from: data) { return text }
        if let reply = try? decoder.decode(MessageReply.self, from: data) { return reply.message }
        throw UltiMakerError.invalidReply
    }

    static func prepareGriffin(_ plan: UltiMakerPrintPlan, variant: UltiMakerVariant) throws -> (header: Data, rest: Range<Int>) {
        let source = try FileHandle(forReadingFrom: plan.source)
        defer { try? source.close() }
        guard let prefix = try source.read(upToCount: 128 * 1024),
              let opening = prefix.range(of: Data(";START_OF_HEADER".utf8)),
              opening.lowerBound == 0 || prefix[opening.lowerBound - 1] == 10,
              let closing = prefix.range(of: Data(";END_OF_HEADER".utf8), in: opening.upperBound..<prefix.count),
              prefix[closing.lowerBound - 1] == 10 else { throw UltiMakerError.incompatibleGCode }
        var end = closing.upperBound
        if end < prefix.count && prefix[end] == 13 { end += 1 }
        guard end < prefix.count, prefix[end] == 10, end + 1 < plan.version.size,
              let header = String(data: prefix[opening.lowerBound..<closing.upperBound], encoding: .utf8) else {
            throw UltiMakerError.incompatibleGCode
        }
        let lines = header.split(whereSeparator: \.isNewline)
        let targetKey = ";TARGET_MACHINE.NAME:"
        let target = lines.first { $0.hasPrefix(targetKey) }
        guard lines.first == ";START_OF_HEADER", lines.last == ";END_OF_HEADER", lines.contains(";FLAVOR:Griffin"),
              let target, UltiMakerVariant(printerName: String(target.dropFirst(targetKey.count))) == variant,
              lines.filter({ $0.hasPrefix(";PRINT.TIME:") }).count == 1 else { throw UltiMakerError.incompatibleGCode }

        let tailSize = min(plan.version.size, 1024 * 1024)
        try source.seek(toOffset: UInt64(plan.version.size - tailSize))
        let tail = String(decoding: try source.read(upToCount: tailSize) ?? Data(), as: UTF8.self)
        let printTime = lines.first { $0.hasPrefix(";PRINT.TIME:") }.flatMap { Int($0.dropFirst(";PRINT.TIME:".count)) }
        let generatedByOrca = lines.contains { $0 == ";GENERATOR.NAME:OrcaSlicer" }
        guard let seconds = duration(in: tail) ?? plan.estimatedSeconds ?? (generatedByOrca ? nil : printTime),
              seconds > 0, seconds <= 31_536_000 else { throw UltiMakerError.incompatibleGCode }

        let converted = lines.map { line in
            if line.hasPrefix(";PRINT.TIME:") { return ";PRINT.TIME:\(seconds)" }
            if line.hasPrefix("; generated by OrcaSlicer") { return line.replacingOccurrences(of: ":", with: "-") }
            return String(line)
        }
        // Griffin header readers expect one colon per metadata line.
        guard converted.allSatisfy({ $0.utf8.filter { $0 == 58 }.count <= 1 }) else {
            throw UltiMakerError.incompatibleGCode
        }
        return (Data((converted.joined(separator: "\n") + "\n").utf8), (end + 1)..<plan.version.size)
    }

    private static func duration(in text: String) -> Int? {
        let key = "; estimated printing time (normal mode) ="
        guard let estimate = text.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(key) }) else { return nil }
        var seconds = 0
        for part in estimate.dropFirst(key.count).split(whereSeparator: \.isWhitespace) {
            guard let unit = part.last, let value = Int(part.dropLast()), (0...31_536_000).contains(value),
                  let factor = ["d": 86400, "h": 3600, "m": 60, "s": 1][String(unit)],
                  value <= (31_536_000 - seconds) / factor else { return nil }
            seconds += value * factor
        }
        return seconds > 0 ? seconds : nil
    }
}
