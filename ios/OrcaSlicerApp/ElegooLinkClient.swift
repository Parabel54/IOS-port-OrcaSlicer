import Foundation
import CoreFoundation
import CryptoKit

enum ElegooLinkError: LocalizedError {
    case credentials, response, fileChanged, filename, route, disconnected, rejected(Int)

    var errorDescription: String? {
        switch self {
        case .credentials: return String(localized: "Check the ElegooLink access code.")
        case .response: return String(localized: "Could not verify the Elegoo printer’s response.")
        case .fileChanged: return String(localized: "Upload the current G-code to this printer before starting.")
        case .filename: return String(localized: "Use a filename with printable ASCII characters for Centauri Carbon 2 uploads.")
        case .route: return String(localized: "Starting this Elegoo print requires a direct HTTP printer address with WebSocket port 3030 reachable.")
        case .disconnected: return String(localized: "The printer did not confirm the start. Check the printer before retrying.")
        case .rejected(let code): return String(localized: "The Elegoo printer rejected the start request (code \(code)).")
        }
    }
}

struct ElegooLinkStartOptions: Equatable, Sendable {
    var calibrate = false
    var recordTimelapse = false
    var pcBuildPlate = false
}

struct ElegooLinkUploadedJob: Sendable {
    let id = UUID()
    let endpoint: URL
    let source: URL
    let filename: String
    let mode: ElegooLinkMode
    fileprivate let version: ElegooFileVersion

    func matches(endpoint: URL?, source: URL?, mode: ElegooLinkMode?) -> Bool {
        self.endpoint == endpoint && self.source == source && self.mode == mode
    }
}

private struct ElegooFileVersion: Equatable, Sendable {
    let size: Int
    let modified: Date

    init(_ source: URL) throws {
        size = try PrinterHostHTTP.gcodeFileSize(source)
        guard let modified = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
            throw PrinterFileTransferError.invalidFile
        }
        self.modified = modified
    }
}

struct ElegooLinkClient: Sendable {
    let endpoint: URL
    let mode: ElegooLinkMode
    private let apiKey: String
    private let session: URLSession
    private let socketURL: @Sendable (URL) -> URL
    private static let chunkSize = 1_048_576

    init(address: String, mode: ElegooLinkMode, apiKey: String,
         session: URLSession = PrinterHostHTTP.session, socketURL: @escaping @Sendable (URL) -> URL = { $0 }) throws {
        guard let endpoint = PrinterConnection.validatedAddress(address, kind: mode.rawValue) else {
            throw ConnectionError.invalidAddress
        }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ElegooLinkError.credentials }
        self.endpoint = endpoint
        self.mode = mode
        self.apiKey = mode == .cc2 && key.isEmpty ? "123456" : key
        self.session = session
        self.socketURL = socketURL
    }

    static func webSocketURL(for endpoint: URL?) -> URL? {
        guard let endpoint, var route = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              route.scheme?.lowercased() == "http", route.path.isEmpty || route.path == "/" else { return nil }
        route.scheme = "ws"
        route.port = 3030
        route.path = "/websocket"
        return route.url
    }

    @discardableResult
    func connect() async throws -> String? {
        let data = try await transfer(request(mode == .cc2 ? "system/info" : "", timeout: 8, includeTokenInQuery: mode == .cc2))
        if mode == .cc2 {
            let reply = try Self.response(data)
            guard Self.integer(reply["error_code"]) == 0,
                  let info = reply["system_info"] as? [String: Any], let serial = info["sn"] as? String,
                  !serial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  serial.utf8.count <= 128, serial.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw ElegooLinkError.response
            }
            return serial
        }
        guard String(decoding: data, as: UTF8.self).range(of: "ELEGOO", options: .caseInsensitive) != nil else {
            throw ElegooLinkError.response
        }
        return nil
    }

    func upload(source: URL) async throws -> ElegooLinkUploadedJob {
        let version = try ElegooFileVersion(source)
        let filename = source.lastPathComponent
        if mode == .cc2, !filename.utf8.allSatisfy({ (32...126).contains($0) }) {
            throw ElegooLinkError.filename
        }
        // The firmware requires an MD5 value over the whole file before the first chunk.
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var digest = Insecure.MD5()
        var bytesRead = 0
        while let data = try input.read(upToCount: Self.chunkSize), !data.isEmpty {
            try Task.checkCancellation()
            digest.update(data: data)
            bytesRead += data.count
        }
        guard bytesRead == version.size, try ElegooFileVersion(source) == version else { throw ElegooLinkError.fileChanged }
        let checksum = digest.finalize().map { String(format: mode == .cc2 ? "%02x" : "%02X", $0) }.joined()
        try input.seek(toOffset: 0)

        try await connect()
        let uploadID = UUID().uuidString.lowercased()
        var transmitted = Insecure.MD5()
        var offset = 0
        while offset < version.size {
            try Task.checkCancellation()
            let length = min(Self.chunkSize, version.size - offset)
            guard let chunk = try input.read(upToCount: length), chunk.count == length else {
                throw ElegooLinkError.fileChanged
            }
            transmitted.update(data: chunk)
            var upload = try request(mode == .cc2 ? "upload" : "uploadFile/upload", timeout: 180)
            if mode == .cc2 {
                upload.httpMethod = "PUT"
                upload.httpBody = chunk
                upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                upload.setValue("bytes \(offset)-\(offset + length - 1)/\(version.size)", forHTTPHeaderField: "Content-Range")
                upload.setValue(filename, forHTTPHeaderField: "X-File-Name")
                upload.setValue(checksum, forHTTPHeaderField: "X-File-MD5")
            } else {
                let boundary = "OrcaElegoo" + UUID().uuidString
                upload.httpMethod = "POST"
                upload.httpBody = Self.multipart(chunk, boundary: boundary, filename: filename, fields: [
                    ("Check", "1"), ("S-File-MD5", checksum), ("Offset", String(offset)),
                    ("Uuid", uploadID), ("TotalSize", String(version.size))
                ])
                upload.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            }
            let reply = try Self.response(await transfer(upload))
            let accepted = mode == .cc2 ? Self.integer(reply["error_code"]) == 0 : reply["code"] as? String == "000000"
            guard accepted else { throw ElegooLinkError.response }
            offset += length
        }
        let uploadedChecksum = transmitted.finalize().map { String(format: mode == .cc2 ? "%02x" : "%02X", $0) }.joined()
        guard try ElegooFileVersion(source) == version, checksum == uploadedChecksum else { throw ElegooLinkError.fileChanged }
        return ElegooLinkUploadedJob(endpoint: endpoint, source: source, filename: filename, mode: mode, version: version)
    }

    func start(_ job: ElegooLinkUploadedJob, source: URL, options: ElegooLinkStartOptions,
               isCurrent: @escaping @MainActor @Sendable () -> Bool = { true }) async throws {
        guard mode == .sdcp, let url = Self.webSocketURL(for: endpoint) else { throw ElegooLinkError.route }
        guard job.matches(endpoint: endpoint, source: source, mode: mode),
              try ElegooFileVersion(source) == job.version, await isCurrent() else { throw ElegooLinkError.fileChanged }
        try await connect()
        let socket = CrealityURLSessionSocket(url: socketURL(url), session: session)
        defer { socket.close() }
        try await Self.bounded(socket, seconds: 60) {
            var requestStatus = true
            while true {
                try Task.checkCancellation()
                if requestStatus { try await socket.send(Self.command(0, id: UUID().uuidString.lowercased(), parameters: [:])) }
                requestStatus = false
                let text = try await socket.receive()
                guard let frame = try? Self.response(Data(text.utf8)),
                      let status = frame["Status"] as? [String: Any],
                      let values = status["CurrentStatus"] as? [Any] else { continue }
                let states = values.compactMap(Self.integer)
                guard states.count == values.count else { continue }
                // State 8 means the printer is still verifying the uploaded file.
                if !states.contains(8) { return }
                try await Task.sleep(for: .seconds(1))
                requestStatus = true
            }
        }
        try await Self.bounded(socket, seconds: 30) {
            guard await isCurrent(), try ElegooFileVersion(source) == job.version else { throw ElegooLinkError.fileChanged }
            let requestID = UUID().uuidString.lowercased()
            try Task.checkCancellation()
            try await socket.send(Self.command(128, id: requestID, parameters: [
                "Filename": "/local/" + job.filename, "StartLayer": 0,
                "Calibration_switch": options.calibrate ? 1 : 0, "PrintPlatformType": options.pcBuildPlate ? 1 : 0,
                "Tlp_Switch": options.recordTimelapse ? 1 : 0
            ]))
            while true {
                try Task.checkCancellation()
                let text = try await socket.receive()
                guard let frame = try? Self.response(Data(text.utf8)), let reply = frame["Data"] as? [String: Any],
                      Self.integer(reply["Cmd"]) == 128,
                      let replyID = reply["RequestID"] as? String, Self.canonicalID(replyID) == Self.canonicalID(requestID) else {
                    continue
                }
                guard let data = reply["Data"] as? [String: Any], let ack = Self.integer(data["Ack"]) else {
                    throw ElegooLinkError.response
                }
                guard ack == 0 else { throw ElegooLinkError.rejected(ack) }
                return
            }
        }
    }

    private func request(_ path: String, timeout: TimeInterval, includeTokenInQuery: Bool = false) throws -> URLRequest {
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { throw ConnectionError.invalidAddress }
        let base = parts.percentEncodedPath
        parts.percentEncodedPath = (base.hasSuffix("/") ? String(base.dropLast()) : base) + "/" + path
        if includeTokenInQuery {
            let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            guard let token = apiKey.addingPercentEncoding(withAllowedCharacters: unreserved) else {
                throw ElegooLinkError.credentials
            }
            parts.percentEncodedQueryItems = [URLQueryItem(name: "X-Token", value: token)]
        }
        guard let url = parts.url else { throw ConnectionError.invalidAddress }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if mode == .cc2 { request.setValue("application/json", forHTTPHeaderField: "Accept") }
        if !apiKey.isEmpty { request.setValue(apiKey, forHTTPHeaderField: mode == .cc2 ? "X-Token" : "X-Api-Key") }
        return request
    }

    private func transfer(_ request: URLRequest) async throws -> Data {
        do { return try await PrinterHostHTTP.performTransfer(request, session: session) }
        catch PrinterFileTransferError.http(401) { throw ElegooLinkError.credentials }
        catch PrinterFileTransferError.http(403) { throw ElegooLinkError.credentials }
    }

    private static func response(_ data: Data) throws -> [String: Any] {
        guard let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ElegooLinkError.response
        }
        return reply
    }

    private static func integer(_ field: Any?) -> Int? {
        if let number = field as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        return field as? Int ?? (field as? String).flatMap(Int.init)
    }

    private static func multipart(_ data: Data, boundary: String, filename: String, fields: [(String, String)]) -> Data {
        var body = Data()
        for (key, value) in fields {
            body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8)
        }
        body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"File\"; filename=\"\(filename)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
        body.append(data)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        return body
    }

    private static func command(_ cmd: Int, id: String, parameters: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["Id": "", "Data": [
            "Cmd": cmd, "Data": parameters, "RequestID": id, "MainboardID": "",
            "TimeStamp": Int64(Date().timeIntervalSince1970 * 1000), "From": 1
        ]])
        return String(decoding: data, as: UTF8.self)
    }

    private static func canonicalID(_ value: String) -> String {
        value.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func bounded(_ socket: CrealityURLSessionSocket, seconds: Int,
                                operation: @escaping @Sendable () async throws -> Void) async throws {
        do {
            try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    defer { group.cancelAll() }
                    group.addTask { try await operation() }
                    group.addTask {
                        try await Task.sleep(for: .seconds(seconds))
                        socket.close()
                        throw ElegooLinkError.disconnected
                    }
                    try await group.next()
                }
            } onCancel: { socket.close() }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ElegooLinkError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw ElegooLinkError.disconnected
        }
    }
}
