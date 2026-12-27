import Foundation

@main
struct PrinterOSSmoke {
    @MainActor
    static func main() async throws {
        let fixture = Process()
        let output = Pipe()
        fixture.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        fixture.arguments = ["python3", CommandLine.arguments[1]]
        fixture.standardOutput = output
        try fixture.run()
        defer { fixture.terminate(); fixture.waitUntilExit() }

        var portLine = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), byte != Data([10]), !byte.isEmpty {
            portLine.append(byte)
        }
        let port = Int(String(decoding: portLine, as: UTF8.self))!
        let loopback = "http://127.0.0.1:\(port)"
        let address = loopback + "/staging"
        let session = PrinterHostHTTP.makeSession()
        defer { session.invalidateAndCancel() }
        precondition(PrinterOSClient.validatedEndpoint(address) == nil, "production endpoints require HTTPS")
        let loginClient = try PrinterOSClient(address: address, session: session, allowLoopbackHTTP: true)
        let login = try await loginClient.beginLogin()
        precondition(login.browserURL.absoluteString ==
                     address + "/noauth/apiglobal_login_with_token/fixture%2Bapproval%23token",
                     "browser approval token is encoded as one path segment")
        let account = try await loginClient.completeLogin(login)
        precondition(account.email == "account@example.test", "account email")
        try testCredentialScope(account)
        let client = try PrinterOSClient(address: address, sessionToken: account.token, session: session, allowLoopbackHTTP: true)
        let model = "Model + one"
        let catalog = try await client.catalog(printerModel: model)
        precondition(catalog.projects.map(\.id) == ["3"] && catalog.printerTypes.map(\.id) == ["type-a"], "catalog IDs")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("cloud fixture.gcode")
        try Data("G28\nG1 X15\n".utf8).write(to: source)
        let job = try await client.upload(source: source, to: .project("3"), printerType: "type-a", printerModel: model)
        let quickPrint = try client.quickPrintURL(for: job, source: source)
        precondition(quickPrint.absoluteString == address + "/quickprint?file_id=70", "browser handoff contains file ID only")
        let newProject = try await client.upload(source: source, to: .newProject("New + project"), printerType: "type-a", printerModel: model)
        precondition(newProject.canOpenQuickPrint, "the upload gets its printer type")
        let untyped = try await client.upload(source: source, to: .singleFile, printerType: "type-a", printerModel: model)
        precondition(!untyped.canOpenQuickPrint, "failed type update blocks handoff")
        do {
            _ = try client.quickPrintURL(for: untyped, source: source)
            preconditionFailure("Opened Quick Print for an untyped file")
        } catch PrinterOSError.staleJob {}
        let other = try PrinterOSClient(address: address, sessionToken: "second-session", session: session, allowLoopbackHTTP: true)
        do {
            _ = try other.quickPrintURL(for: job, source: source)
            preconditionFailure("Used another account's upload")
        } catch PrinterOSError.staleJob {}
        do {
            try await other.checkSession()
            preconditionFailure("Accepted a server-rejected session")
        } catch PrinterOSError.invalidSession {}
        let redirect = try PrinterOSClient(address: loopback + "/redirect", sessionToken: account.token,
                                           session: session, allowLoopbackHTTP: true)
        do {
            try await redirect.checkSession()
            preconditionFailure("Followed a redirect carrying session credentials")
        } catch PrinterFileTransferError.http(307) {}
        let original = try FileManager.default.attributesOfItem(atPath: source.path)
        let modified = original[.modificationDate] as! Date
        try Data("G28\nG1 X16\n".utf8).write(to: source, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path)
        do {
            _ = try client.quickPrintURL(for: job, source: source)
            preconditionFailure("Opened Quick Print for an obsolete file")
        } catch PrinterOSError.staleJob {}

        let (events, _) = try await session.data(from: URL(string: loopback + "/fixture-state")!)
        let expected: [Any] = ["generate_login_token", "login_with_token", "login_with_token",
                               ["upload": ["project_id": "3"]], ["file_update": 70],
                               ["upload": ["project_name": "New + project", "project_color": "grey"]], ["file_update": 71],
                               ["upload": [String: String]()], ["file_update": 72]]
        let expectedData = try JSONSerialization.data(withJSONObject: expected, options: .sortedKeys)
        let recordedData = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: events), options: .sortedKeys)
        precondition(expectedData == recordedData, "only browser authorization, uploads and metadata updates reached the fixture")
        print("PASS: 3DPrinterOS authorization, scoped accounts, project uploads, and Quick Print handoff")
    }

    @MainActor
    private static func testCredentialScope(_ account: PrinterOSSession) throws {
        let domain = "OrcaPrinterOSFixture.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        var keys: [UUID: String] = [:]
        let credentials = PrinterCredentialStore(
            read: { keys[$0] ?? "" }, write: { keys[$0] = $1 }, remove: { keys.removeValue(forKey: $0) }
        )
        let connections = PrinterConnections(defaults: defaults, credentials: credentials)
        let address = "https://example.test/staging"
        let kind = PrinterOSClient.kind
        connections.save(name: "First", address: address, kind: kind, apiKey: account.token, printerOSAccount: account.email)
        connections.save(name: "Second", address: address, kind: kind, apiKey: "second-session", printerOSAccount: "second@example.test")
        let restored = PrinterConnections(defaults: defaults, credentials: credentials)
        precondition(restored.printers.count == 2, "two account credentials on one server")
        let first = restored.printers[0]
        let second = restored.printers[1]
        let firstKey = try restored.apiKey(for: first)
        precondition(firstKey == account.token, "first account credential")
        precondition(!restored.setRemoteRoute(for: first, address: "https://example.test/other", enabled: true),
                     "credential remains scoped to its original service")
        let metadata = defaults.data(forKey: "orca.ios.printer-connections.v1")!
        precondition(!String(decoding: metadata, as: UTF8.self).contains(account.token), "secrets stay in credential storage")
        try restored.clearPrinterOSSession(address: address, account: account.email, token: account.token)
        let secondKey = try restored.apiKey(for: second)
        precondition(keys[first.id] == nil && secondKey == "second-session", "sign-out affects only the matching account")
    }
}
