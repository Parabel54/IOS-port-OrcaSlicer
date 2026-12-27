import Foundation

private func report(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

private func fail(_ message: String, line: Int = #line) -> Never {
    report("FAIL: elegoo_link line \(line) · \(message)")
    exit(1)
}

private func verify(_ condition: @autoclosure () -> Bool, line: Int = #line) {
    if !condition() { fail("assertion failed", line: line) }
}

@main
struct ElegooLinkSmoke {
    @MainActor
    static func main() async {
        do { try await run() }
        catch { fail("unexpected error: \(error)") }
    }

    @MainActor
    static func run() async throws {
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
        let address = "http://127.0.0.1:\(port)"
        let domain = "OrcaElegooFixture.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        var keys: [UUID: String] = [:]
        let credentials = PrinterCredentialStore(
            read: { keys[$0] ?? "" }, write: { keys[$0] = $1 }, remove: { keys.removeValue(forKey: $0) }
        )
        let connections = PrinterConnections(defaults: defaults, credentials: credentials)
        connections.save(name: "Fixture", address: "elegoo.local", kind: ElegooLinkMode.sdcp.rawValue, apiKey: "test-sdcp")
        let saved = connections.printers[0]
        verify(saved.address == "http://elegoo.local")
        verify(connections.setRemoteRoute(for: saved, address: "127.0.0.1:\(port)", enabled: true))
        let restored = PrinterConnections(defaults: defaults, credentials: credentials)
        let printer = restored.printers[0]
        let key = try restored.apiKey(for: printer)
        verify(printer.connectionAddress == address && key == "test-sdcp")
        let metadata = defaults.data(forKey: "orca.ios.printer-connections.v1")!
        verify(!String(decoding: metadata, as: UTF8.self).contains(key))

        let session = PrinterHostHTTP.makeSession()
        defer { session.invalidateAndCancel() }
        let sdcp = try ElegooLinkClient(address: printer.connectionAddress, mode: .sdcp, apiKey: key, session: session, socketURL: { url in
            verify(url == URL(string: "ws://127.0.0.1:3030/websocket"))
            return URL(string: "ws://127.0.0.1:\(port)/websocket")!
        })
        let cc2 = try ElegooLinkClient(address: address + "/cc2", mode: .cc2, apiKey: "test+cc2#token", session: session)
        verify(ElegooLinkClient.webSocketURL(for: cc2.endpoint) == nil)
        verify(ElegooLinkClient.webSocketURL(for: URL(string: "https://127.0.0.1")) == nil)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("fixture job.gcode")
        var gcode = Data(repeating: 59, count: 1_048_576)
        gcode.append(contentsOf: "\nG28\nG1 X5\n".utf8)
        try gcode.write(to: source)

        let job = try await sdcp.upload(source: source)
        let cc2Job = try await cc2.upload(source: source)
        verify(job.mode == .sdcp && cc2Job.mode == .cc2)
        let info = try await cc2.connect()
        verify(info == "fixture-cc2")
        let defaultCC2 = try ElegooLinkClient(address: address + "/default", mode: .cc2, apiKey: "", session: session)
        let defaultInfo = try await defaultCC2.connect()
        verify(defaultInfo == "fixture-default-token")
        do {
            _ = try await ElegooLinkClient(address: address + "/cc2", mode: .cc2, apiKey: "wrong", session: session).connect()
            fail("Accepted an invalid CC2 code")
        } catch ElegooLinkError.credentials {}
        do {
            try await cc2.start(cc2Job, source: source, options: ElegooLinkStartOptions())
            fail("Issued a CC2 start")
        } catch ElegooLinkError.route {}
        do {
            try await sdcp.start(cc2Job, source: source, options: ElegooLinkStartOptions())
            fail("Started an upload across transport routes")
        } catch ElegooLinkError.fileChanged {}

        let options = ElegooLinkStartOptions(calibrate: true, recordTimelapse: true, pcBuildPlate: true)
        try await sdcp.start(job, source: source, options: options)
        do {
            try await sdcp.start(job, source: source, options: options)
            fail("Accepted an unmatched acknowledgement before the rejection")
        } catch ElegooLinkError.rejected(1) {}
        do {
            _ = try await ElegooLinkClient(address: address + "/failure", mode: .sdcp, apiKey: "test-sdcp", session: session)
                .upload(source: source)
            fail("Accepted a rejected multipart chunk")
        } catch ElegooLinkError.response {}
        do {
            _ = try await ElegooLinkClient(address: address + "/redirect", mode: .sdcp, apiKey: "test-sdcp", session: session)
                .connect()
            fail("Followed a credential-bearing redirect")
        } catch PrinterFileTransferError.http(307) {}
        try Data("G28\n".utf8).write(to: source)
        do {
            try await sdcp.start(job, source: source, options: options)
            fail("Started a stale file")
        } catch ElegooLinkError.fileChanged {}

        let (data, _) = try await session.data(from: URL(string: address + "/fixture-state")!)
        let events = try JSONSerialization.jsonObject(with: data) as! [Any]
        verify(events.compactMap { $0 as? String } == ["start", "start"])
        let uploads = events.compactMap { $0 as? [Any] }
        verify(uploads.compactMap { $0.first as? String } == [
            "/uploadFile/upload", "/uploadFile/upload", "/cc2/upload", "/cc2/upload", "/failure/uploadFile/upload"
        ])
        verify(uploads.compactMap { $0[1] as? Int } == [0, 1_048_576, 0, 1_048_576, 0])
        verify(uploads[0][2] as? String == uploads[1][2] as? String)
        print("PASS: Elegoo SDCP and CC2 probes, authenticated chunk protocols and confirmed SDCP start")
    }
}
