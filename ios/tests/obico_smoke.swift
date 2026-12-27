import Foundation

@main
struct ObicoSmoke {
    @MainActor
    static func main() async throws {
        try testCredentials()
        try testLogin()
        try await testLoopback()
        print("PASS: Obico callback origin and state, printer credentials, exact multipart upload and start, redirects and failed preflight")
    }

    @MainActor
    private static func testCredentials() throws {
        let domain = "OrcaObicoTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        var credentials: [UUID: String] = [:]
        let store = PrinterCredentialStore(
            read: { credentials[$0] ?? "" },
            write: { credentials[$0] = $1 },
            remove: { credentials[$0] = nil }
        )
        let connections = PrinterConnections(defaults: defaults, credentials: store)
        let address = "obico-fixture.test/server/"
        connections.save(name: "Workshop", address: address, kind: ObicoClient.kind, apiKey: "private-token-1", obicoPrinterID: "42")
        connections.save(name: "Office", address: address, kind: ObicoClient.kind, apiKey: "private-token-2", obicoPrinterID: "73")
        precondition(connections.printers.map(\.obicoPrinterID) == ["42", "73"])
        let workshop = connections.printers[0]
        precondition(workshop.address == "https://obico-fixture.test/server")
        connections.save(name: "Bad printer", address: address, kind: ObicoClient.kind, apiKey: "placeholder", obicoPrinterID: "../42")
        connections.save(name: "Bad token", address: address, kind: ObicoClient.kind, apiKey: "bad\r\nAuthorization: invalid", obicoPrinterID: "99")
        precondition(connections.printers.count == 2)
        precondition(connections.setRemoteRoute(for: workshop, address: "https://obico-fixture.test:443/alternate", enabled: true))
        for invalidRoute in ["https://other.test/server", "https://obico-fixture.test:8443/server", "http://obico-fixture.test/server"] {
            precondition(!connections.setRemoteRoute(for: workshop, address: invalidRoute, enabled: true))
        }
        let restored = PrinterConnections(defaults: defaults, credentials: store)
        precondition(restored.printers == connections.printers)
        precondition(restored.printers[0].connectionAddress == "https://obico-fixture.test:443/alternate")
        let token = try restored.apiKey(for: workshop)
        precondition(token == "private-token-1" && credentials.count == 2)
        let saved = defaults.data(forKey: "orca.ios.printer-connections.v1")!
        precondition(!String(decoding: saved, as: UTF8.self).contains("private-token"))
        restored.remove(workshop)
        precondition(credentials[workshop.id] == nil && restored.printers.count == 1)
    }

    private static func testLogin() throws {
        let base = ObicoClient.validatedEndpoint("https://obico-fixture.test/proxy%20path///")!
        let login = try ObicoLogin(endpoint: base)
        precondition(login.callbackURL.absoluteString == "https://obico-fixture.test/proxy%20path/orca_slicer/authorized/")
        let authorization = URLComponents(url: login.authorizationURL, resolvingAgainstBaseURL: false)!
        precondition(authorization.percentEncodedPath == "/proxy%20path/o/authorize/")
        precondition(authorization.queryItems == [
            .init(name: "response_type", value: "token"),
            .init(name: "client_id", value: "OrcaSlicer"),
            .init(name: "hide_navbar", value: "true"),
            .init(name: "state", value: login.id.uuidString)
        ])
        let message = "access_token=fixture%2Btoken%2F%3D&token_type=Bearer&state=\(login.id.uuidString)"
        let callback = URL(string: "\(login.callbackURL.absoluteString)#\(message)")!
        guard case .success(let token)? = login.result(for: callback) else { preconditionFailure("Valid sign-in callback was rejected") }
        precondition(token == "fixture+token/=")
        for invalid in [
            "https://other.test/proxy%20path/orca_slicer/authorized/#\(message)",
            "http://obico-fixture.test/proxy%20path/orca_slicer/authorized/#\(message)",
            "https://obico-fixture.test:8443/proxy%20path/orca_slicer/authorized/#\(message)",
            "https://obico-fixture.test/other/orca_slicer/authorized/#\(message)",
            "https://user@obico-fixture.test/proxy%20path/orca_slicer/authorized/#\(message)"
        ] {
            precondition(login.result(for: URL(string: invalid)!) == nil)
        }
        for invalid in [
            "access_token=fixture&token_type=Bearer", "\(message)&state=duplicate",
            message.replacingOccurrences(of: login.id.uuidString, with: UUID().uuidString),
            message.replacingOccurrences(of: "fixture%2Btoken%2F%3D", with: "bad%0D%0Atoken"),
            "error=access_denied&state=\(login.id.uuidString)"
        ] {
            let url = URL(string: "\(login.callbackURL.absoluteString)#\(invalid)")!
            guard case .failure(.login)? = login.result(for: url) else { preconditionFailure("Invalid sign-in callback was accepted") }
        }
        let control = ObicoClient.controlURL(address: base.absoluteString, printerID: "42")
        precondition(control?.absoluteString == "https://obico-fixture.test/proxy%20path/printers/42/control/")
        precondition(ObicoClient.controlURL(address: base.absoluteString, printerID: "42/43") == nil)
        for invalid in ["http://app.obico.io", "https://user:pwd@printer.local", "https://printer.local/?secret=test",
                        "https://printer.local/#fragment", "https://printer.local/%2e%2e", "https://printer.local/a%2fb",
                        "https://printer.local/a%5Cb", "https://printer.local/a%0Db", "https://printer.local:65536"] {
            precondition(ObicoClient.validatedEndpoint(invalid) == nil, invalid)
        }
    }

    private static func testLoopback() async throws {
        precondition(CommandLine.arguments.count == 2)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("job sample.gcode")
        try Data("; Obico fixture\r\nG1 X10 E2\n".utf8).write(to: source)

        let server = Process()
        let output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", CommandLine.arguments[1], source.path]
        server.standardOutput = output
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        try output.fileHandleForWriting.close()
        var portLine = Data()
        while portLine.last != 10 {
            let byte = try output.fileHandleForReading.read(upToCount: 1) ?? Data()
            guard !byte.isEmpty, portLine.count < 8 else { throw ObicoError.invalidResponse }
            portLine.append(byte)
        }
        let port = String(decoding: portLine, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let base = "http://127.0.0.1:\(port)"
        let client = try ObicoClient(address: base + "/obico/", token: "fixture-token")
        let printers = try await client.printers()
        precondition(printers.map(\.id) == ["42", "73"] && printers[0].name == "Workshop")
        let storage = SlicedPlateStorageRoute(endpoint: client.endpoint,
            target: .obico(token: "fixture-token", printerID: "42", name: printers[0].name, folder: "jobs/machine A"))
        let stored = try await storage.upload(source: source, beforeUpload: {}).filename
        let started = try await client.upload(source: source, printerID: "73", start: true)
        precondition(stored == source.lastPathComponent && started == stored)
        do {
            _ = try await client.upload(source: source, printerID: "99", start: true)
            preconditionFailure("Unlisted printer reached upload")
        } catch ObicoError.printer {}
        do {
            let denied = try ObicoClient(address: base + "/denied", token: "fixture-token")
            _ = try await denied.printers()
            preconditionFailure("Rejected credentials were accepted")
        } catch ObicoError.token {}
        do {
            let wrong = try ObicoClient(address: base + "/wrong", token: "fixture-token")
            _ = try await wrong.upload(source: source, printerID: "42", start: true)
            preconditionFailure("Non-Obico server reached upload")
        } catch ObicoError.invalidResponse {}
        do {
            let redirected = try ObicoClient(address: base + "/redirect", token: "fixture-token")
            _ = try await redirected.printers()
            preconditionFailure("Redirect was followed")
        } catch PrinterFileTransferError.http(307) {}
        server.waitUntilExit()
        precondition(server.terminationStatus == 0)
    }
}
