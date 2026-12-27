import Foundation

private final class LoopbackCrealitySocket: CrealityPrintSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [String] = []
    private var replies: [String]

    init(_ replies: [String]) { self.replies = replies }

    var frames: [String] { lock.withLock { sent } }
    func send(_ text: String) async throws { lock.withLock { sent.append(text) } }
    func receive() async throws -> String {
        try lock.withLock {
            guard !replies.isEmpty else { throw URLError(.networkConnectionLost) }
            return replies.removeFirst()
        }
    }
    func close() {}
}

private func report(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

private func fail(_ message: String, line: Int = #line) -> Never {
    report("FAIL: creality_print line \(line) · \(message)")
    exit(1)
}

private func verify(_ condition: @autoclosure () -> Bool, line: Int = #line) {
    if !condition() { fail("assertion failed", line: line) }
}

@main
struct CrealityPrintSmoke {
    @MainActor
    static func main() async {
        do { try await run() }
        catch { fail("unexpected error: \(error)") }
    }

    @MainActor
    static func run() async throws {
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
        let address = "http://127.0.0.1:\(port)"
        let endpoint = URL(string: address)!
        let token = "loopback-api-key"
        let kind = CrealityPrintClient.kind
        let domain = "OrcaCrealityPrintTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        var keys: [UUID: String] = [:]
        let credentials = PrinterCredentialStore(
            read: { keys[$0] ?? "" }, write: { keys[$0] = $1 }, remove: { keys.removeValue(forKey: $0) }
        )
        let store = PrinterConnections(defaults: defaults, credentials: credentials)
        store.save(name: "Creality fixture", address: "creality.local", kind: kind, apiKey: token)
        let original = store.printers[0]
        verify(original.address == "http://creality.local")
        verify(store.setRemoteRoute(for: original, address: "127.0.0.1:\(port)", enabled: true))
        verify(!store.setRemoteRoute(for: original, address: "http://user:key@127.0.0.1:\(port)", enabled: true))
        let restored = PrinterConnections(defaults: defaults, credentials: credentials)
        let route = restored.printers[0]
        let apiKey = try restored.apiKey(for: route)
        verify(route.id == original.id && route.connectionAddress == address && apiKey == token)
        let saved = defaults.data(forKey: "orca.ios.printer-connections.v1")!
        verify(!String(decoding: saved, as: UTF8.self).contains(token))

        let sourceDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let source = sourceDir.appendingPathComponent("calibration e\u{301}+#%.gcode")
        try Data("G28\nG1 X5\n".utf8).write(to: source)
        let filename = "calibration_é+#%.gcode"
        let list = LoopbackCrealitySocket([
            #"{"heart_beat":1}"#,
            #"{"retGcodeFileInfo":{"fileInfo":"/usr/data/printer_data/gcodes/prints:calibration_é+#%.gcode:18:other;"}}"#
        ])
        let start = LoopbackCrealitySocket([])
        let client = try CrealityPrintClient(address: route.connectionAddress, apiKey: apiKey, socket: { url in
            verify(url == URL(string: "ws://127.0.0.1:9999/"))
            return list.frames.isEmpty ? list : start
        })
        report("Creality fixture · model probe and upload")
        let info = try await client.connect()
        verify(info.model == "F001" && !info.supportsCFS)
        let job = try await client.upload(source: source, folder: "prints")
        verify(job.filename.utf8.elementsEqual(filename.utf8) && job.remotePath == "prints/" + filename)
        verify(list.frames.isEmpty && start.frames.isEmpty)
        verify(job.matches(endpoint: endpoint, source: source))
        verify(CrealityPrintClient.webSocketURL(for: URL(string: address + "/k1")) == nil)
        verify(CrealityPrintClient.webSocketURL(for: URL(string: "https://127.0.0.1")) == nil)
        verify(CrealityPrintClient.webSocketURL(for: URL(string: "http://[::1]:3000")) == URL(string: "ws://[::1]:9999/"))

        do {
            _ = try await client.prepareStart(job, source: sourceDir.appendingPathComponent("other.gcode"), filaments: [])
            fail("Started a different source")
        } catch CrealityPrintError.wrongJob {}
        report("Creality fixture · recorded socket path validation")
        let legacyPlan = try await client.prepareStart(job, source: source, filaments: [])
        verify(legacyPlan.filePath == "/usr/data/printer_data/gcodes/prints/" + filename)
        do {
            try await client.start(legacyPlan, source: source, selection: .spool, calibrate: false) { false }
            fail("Started after the selection changed")
        } catch CrealityPrintError.wrongJob {}
        verify(list.frames.last == "ok" && start.frames.isEmpty)

        let missing = #"{"retGcodeFileInfo2":[{"path":"/usr/data/../printer_data/gcodes/prints/calibration_é+#%.gcode"},{"path":"/usr/data/printer_data/gcodes/prints/not-calibration.gcode"}]}"#
        let noMatch = LoopbackCrealitySocket(Array(repeating: missing, count: 4))
        let noMatchClient = try CrealityPrintClient(address: route.connectionAddress, apiKey: apiKey, socket: { _ in noMatch })
        do {
            _ = try await noMatchClient.prepareStart(job, source: source, filaments: [])
            fail("Started an unlisted or invalid path")
        } catch CrealityPrintError.fileNotListed {}
        verify(noMatch.frames.count == 4 && noMatch.frames.allSatisfy { $0.contains("reqGcodeFile") })

        let liveLoopback: @Sendable (URL) -> any CrealityPrintSocket = { url in
            verify(url == URL(string: "ws://127.0.0.1:9999/"))
            let fixtureSocket = URL(string: "ws://127.0.0.1:\(port)/")!
            return CrealityURLSessionSocket(url: fixtureSocket, session: PrinterHostHTTP.session)
        }
        let socketClient = try CrealityPrintClient(address: route.connectionAddress, apiKey: apiKey, socket: liveLoopback)
        report("Creality fixture · live socket spool start")
        let spool = try await socketClient.prepareStart(job, source: source, filaments: [])
        try await socketClient.start(spool, source: source, selection: .spool, calibrate: false)

        let cfsClient = try CrealityPrintClient(address: address, apiKey: "loopback-cfs-key", socket: liveLoopback)
        report("Creality fixture · two-color CFS mapping")
        let cfsJob = try await cfsClient.upload(source: source)
        let filaments = [CrealityPrintFilament(id: 0, materialType: "PLA", color: "#112233"),
                         CrealityPrintFilament(id: 2, materialType: "PETG", color: "#aabbcc")]
        let cfs = try await cfsClient.prepareStart(cfsJob, source: source, filaments: filaments)
        verify(cfs.supportsCFS && cfs.filePath == "/mnt/UDISK/printer_data/gcodes/" + filename)
        verify(!cfs.canUseSpool && cfs.slots.map(\.label) == ["3B", "5C"])
        let mapping = [0: CrealityPrintSlot.ID(box: 3, material: 1), 2: CrealityPrintSlot.ID(box: 5, material: 2)]
        for filament in filaments {
            verify(cfs.suggestedSlot(for: filament) == mapping[filament.id])
        }
        verify(!cfs.canMap([0: mapping[0]!]) && cfs.canMap(mapping))
        do {
            try await cfsClient.start(cfs, source: source, selection: .spool, calibrate: false)
            fail("Started a multi-filament file on the spool holder")
        } catch CrealityPrintError.mapping {}
        let changedSlot = LoopbackCrealitySocket([
            ##"{"boxsInfo":{"materialBoxs":[{"id":3,"type":0,"state":1,"materials":[{"id":1,"state":1,"type":"ABS","color":"#112233"}]}]}}"##
        ])
        let changedClient = try CrealityPrintClient(address: address, apiKey: "loopback-cfs-key", socket: { _ in changedSlot })
        do {
            try await changedClient.start(cfs, source: source, selection: .cfs(mapping), calibrate: true)
            fail("Started with a changed CFS slot")
        } catch CrealityPrintError.changedSlots {}
        verify(changedSlot.frames.count == 1 && changedSlot.frames[0].contains("boxsInfo"))
        let changedPath = LoopbackCrealitySocket([
            #"{"retGcodeFileInfo2":[{"path":"/mnt/UDISK/printer_data/gcodes/prints/calibration_é+#%.gcode"}]}"#
        ])
        let changedPathClient = try CrealityPrintClient(address: address, apiKey: apiKey, socket: { _ in changedPath })
        do {
            try await changedPathClient.start(spool, source: source, selection: .spool, calibrate: false)
            fail("Started with a changed printer-listed path")
        } catch CrealityPrintError.wrongJob {}
        verify(changedPath.frames.count == 1 && changedPath.frames[0].contains("reqGcodeFile"))
        try await cfsClient.start(cfs, source: source, selection: .cfs(mapping), calibrate: true)
        let external = try await cfsClient.prepareStart(cfsJob, source: source, filaments: [filaments[0]])
        verify(external.canUseSpool)
        try await cfsClient.start(external, source: source, selection: .spool, calibrate: false)

        report("Creality fixture · failure and redirect handling")
        let k1Client = try CrealityPrintClient(address: address + "/k1", apiKey: "")
        let k1Job = try await k1Client.upload(source: source)
        verify(k1Job.remotePath == filename)
        do {
            _ = try await k1Client.upload(source: source, folder: "prints")
            fail("Sent a folder to a CFS-capable model")
        } catch CrealityPrintError.folder {}
        do {
            _ = try await k1Client.prepareStart(k1Job, source: source, filaments: [])
            fail("Tried to start over a path-based HTTP relay")
        } catch CrealityPrintError.route {}
        do {
            _ = try await CrealityPrintClient(address: address + "/invalid", apiKey: "").connect()
            fail("Accepted unrelated JSON as Creality Print")
        } catch CrealityPrintError.printerInfo {}
        do {
            _ = try await CrealityPrintClient(address: address + "/redirect", apiKey: apiKey).connect()
            fail("Followed a credential-bearing redirect")
        } catch PrinterFileTransferError.http(307) {}
        do {
            _ = try await CrealityPrintClient(address: address + "/fail", apiKey: apiKey).upload(source: source)
            fail("Accepted a failed upload")
        } catch PrinterFileTransferError.http(500) {}

        report("Creality fixture · changed source validation")
        // Replace the file without changing its size or timestamp. An old URL's
        // cached resource values must never authorize a different local file.
        let originalVersion = try PrinterHostHTTP.FileVersion(source)
        try Data("G28\nG1 X6\n".utf8).write(to: source, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: originalVersion.modified], ofItemAtPath: source.path)
        let replacement = try PrinterHostHTTP.FileVersion(source)
        verify(originalVersion.size == replacement.size && originalVersion.fileNumber != replacement.fileNumber)
        do {
            _ = try await client.prepareStart(job, source: source, filaments: [])
            fail("Started an obsolete file")
        } catch CrealityPrintError.wrongJob {}

        let (data, _) = try await URLSession.shared.data(from: endpoint.appendingPathComponent("fixture-state"))
        let events = try JSONDecoder().decode([String].self, from: data)
        verify(!events.contains("redirect followed"))
        verify(events.filter { $0.hasPrefix("upload ") }.count == 3)
        let socketEvents = events.filter { ["list", "start", "boxes", "mapping", "mapped start", "spool start"].contains($0) }
        verify(socketEvents == [
            "list", "list", "start", "list", "boxes", "boxes", "list", "mapping", "mapped start",
            "list", "boxes", "boxes", "list", "spool start"
        ])
        print("PASS: Creality Print routes, multipart upload, CFS mapping, spool start, calibration and stale selection checks")
    }
}
