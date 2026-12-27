import Foundation

@main
struct SimplyPrintSmoke {
    @MainActor
    static func main() async throws {
        let fixture = Process()
        let stdout = Pipe()
        fixture.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        fixture.arguments = ["python3", CommandLine.arguments[1]]
        fixture.standardOutput = stdout
        try fixture.run()
        defer { fixture.terminate(); fixture.waitUntilExit() }
        var portLine = Data()
        while let byte = try stdout.fileHandleForReading.read(upToCount: 1), byte != Data([10]), !byte.isEmpty {
            portLine.append(byte)
        }
        let port = Int(String(decoding: portLine, as: UTF8.self))!
        let loopback = URL(string: "http://127.0.0.1:\(port)")!
        let endpoints = SimplyPrintEndpoints(home: loopback.appendingPathComponent("web"), api: loopback.appendingPathComponent("api"))
        let session = PrinterHostHTTP.makeSession()
        defer { session.invalidateAndCancel() }

        let auth = SimplyPrintOAuth.authorizationURL(state: "expected", challenge: "fixture-challenge")
        let authParts = URLComponents(url: auth, resolvingAgainstBaseURL: false)!
        precondition(authParts.host == "simplyprint.io" && authParts.path == "/panel/oauth2/authorize", "registered provider")
        precondition(authParts.queryItems?.contains(URLQueryItem(name: "redirect_uri", value: SimplyPrintOAuth.callbackURL)) == true,
                     "registered loopback callback")
        let code = try SimplyPrintOAuth.code(from: "/callback?code=the%2Btest-code&state=expected", state: "expected")
        for invalid in ["/callback?state=wrong&code=1", "/callback?state=expected&state=expected&code=1",
                        "/callback?state=expected&code=1&error=denied", "/elsewhere?state=expected&code=1"] {
            do {
                _ = try SimplyPrintOAuth.code(from: invalid, state: "expected")
                preconditionFailure("Accepted an invalid OAuth callback")
            } catch SimplyPrintError.callback {}
        }
        let credential = try await SimplyPrintClient.exchange(code: code, verifier: "fixture-verifier", session: session,
                                                               endpoints: endpoints)
        let id = UUID()
        let domain = "OrcaSimplyPrintFixture.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        var keys: [UUID: String] = [:]
        let store = PrinterCredentialStore(read: { keys[$0] ?? "" }, write: { keys[$0] = $1 },
                                           remove: { keys.removeValue(forKey: $0) })
        let connections = PrinterConnections(defaults: defaults, credentials: store)
        let accountValue = try credential.keychainValue()
        connections.save(name: "Fixture", address: SimplyPrintClient.serviceAddress, kind: SimplyPrintClient.kind,
                         apiKey: accountValue, simplyPrintConnectionID: id)
        let printer = connections.printers[0]
        precondition(!connections.setRemoteRoute(for: printer, address: "https://elsewhere.test", enabled: true),
                     "credentials stay scoped to SimplyPrint")
        let saved = defaults.data(forKey: "orca.ios.printer-connections.v1")!
        precondition(!String(decoding: saved, as: UTF8.self).contains(credential.refreshToken), "Keychain isolation")

        let client = SimplyPrintClient(credential: credential, session: session, endpoints: endpoints,
                                       singleUploadLimit: 64, chunkSize: 31, onRefresh: {
            try connections.updateSimplyPrintCredential(connectionID: id, credential: $0)
        })
        try await client.verify()
        let updated = try SimplyPrintCredential.decode(connections.apiKey(for: printer))
        precondition(updated.accessToken == "fresh-access" && updated.refreshToken == "fresh-refresh", "rotated credentials persisted")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("fixture + print.gcode")
        try Data("G28\nG1 X31\n".utf8).write(to: source)
        let upload = try await client.upload(source: source, connectionID: id)
        let handoff = try upload.importURL(source: source, connectionID: id)
        precondition(handoff.absoluteString == loopback.absoluteString + "/web/panel?import=tmp%3Aupload_1&filename=fixture%20%2B%20print.gcode",
                     "the browser handoff carries only upload ID and filename")
        do {
            _ = try upload.importURL(source: source, connectionID: UUID())
            preconditionFailure("Allowed another account's upload")
        } catch SimplyPrintError.staleFile {}
        let oldDate = try FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as! Date
        try Data("G28\nG1 X32\n".utf8).write(to: source, options: [.atomic])
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: source.path)
        do {
            _ = try upload.importURL(source: source, connectionID: id)
            preconditionFailure("Accepted a replaced G-code file")
        } catch SimplyPrintError.staleFile {}

        let large = folder.appendingPathComponent("large.gcode")
        let failed = folder.appendingPathComponent("failed.gcode")
        let payload = Data((String(repeating: ";", count: 91) + "\nG28\n").utf8)
        try payload.write(to: large)
        try payload.write(to: failed)
        let largeUpload = try await client.upload(source: large, connectionID: id)
        let largeHandoff = try largeUpload.importURL(source: large, connectionID: id)
        precondition(largeHandoff.absoluteString.contains("import=tmp%3Aupload_2"), "chunk finalization returns import ID")
        do {
            _ = try await client.upload(source: failed, connectionID: id)
            preconditionFailure("Accepted a failed chunk")
        } catch PrinterFileTransferError.http(500) {}
        let redirected = SimplyPrintClient(credential: updated, session: session,
                                          endpoints: SimplyPrintEndpoints(home: loopback.appendingPathComponent("redirect"),
                                                                          api: endpoints.api))
        do {
            _ = try await redirected.upload(source: source, connectionID: id)
            preconditionFailure("Followed a redirect while uploading credentials and G-code")
        } catch PrinterFileTransferError.http(307) {}
        let (data, _) = try await session.data(from: loopback.appendingPathComponent("state"))
        let events = try JSONDecoder().decode([String].self, from: data)
        precondition(events == ["exchange", "refresh", "verified", "temporary file", "finalized chunks", "deleted partial upload"],
                     "real transport matched the expected API operations")
        print("PASS: SimplyPrint PKCE callback, credential refresh, multipart/chunk upload, cleanup and browser import")
    }
}
