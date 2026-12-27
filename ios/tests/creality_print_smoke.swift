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

@main
struct CrealityPrintSmoke {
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
        precondition(original.address == "http://creality.local")
        precondition(store.setRemoteRoute(for: original, address: "127.0.0.1:\(port)", enabled: true))
        precondition(!store.setRemoteRoute(for: original, address: "http://user:key@127.0.0.1:\(port)", enabled: true))
        let restored = PrinterConnections(defaults: defaults, credentials: credentials)
        let route = restored.printers[0]
        let apiKey = try restored.apiKey(for: route)
        precondition(route.id == original.id && route.connectionAddress == address && apiKey == token)
        let saved = defaults.data(forKey: "orca.ios.printer-connections.v1")!
        precondition(!String(decoding: saved, as: UTF8.self).contains(token))

        let sourceDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let source = sourceDir.appendingPathComponent("calibration é+#%.gcode")
        try Data("G28\nG1 X5\n".utf8).write(to: source)
        let filename = "calibration_é+#%.gcode"
        let list = LoopbackCrealitySocket([
            #"{"heart_beat":1}"#,
            #"{"retGcodeFileInfo":{"fileInfo":"/usr/data/printer_data/gcodes/prints:calibration_é+#%.gcode:18:other;"}}"#
        ])
        let start = LoopbackCrealitySocket([])
        let client = try CrealityPrintClient(address: route.connectionAddress, apiKey: apiKey, socket: { url in
            precondition(url == URL(string: "ws://127.0.0.1:9999/"))
            return list.frames.isEmpty ? list : start
        })
        let info = try await client.connect()
        precondition(info.model == "F001" && !info.supportsCFS)
        let job = try await client.upload(source: source, folder: "prints")
        precondition(job.filename == filename && job.remotePath == "prints/" + filename)
        precondition(list.frames.isEmpty && start.frames.isEmpty)
        precondition(job.matches(endpoint: endpoint, source: source))
        precondition(CrealityPrintClient.webSocketURL(for: URL(string: address + "/k1")) == nil)
        precondition(CrealityPrintClient.webSocketURL(for: URL(string: "https://127.0.0.1")) == nil)
        precondition(CrealityPrintClient.webSocketURL(for: URL(string: "http://[::1]:3000")) == URL(string: "ws://[::1]:9999/"))

        do {
            _ = try await client.prepareStart(job, source: sourceDir.appendingPathComponent("other.gcode"), filaments: [])
            preconditionFailure("Started a different source")
        } catch CrealityPrintError.wrongJob {}
        let legacyPlan = try await client.prepareStart(job, source: source, filaments: [])
        precondition(legacyPlan.filePath == "/usr/data/printer_data/gcodes/prints/" + filename)
        do {
            try await client.start(legacyPlan, source: source, selection: .spool, calibrate: false) { false }
            preconditionFailure("Started after the selection changed")
        } catch CrealityPrintError.wrongJob {}
        precondition(list.frames.last == "ok" && start.frames.isEmpty)

        let missing = #"{"retGcodeFileInfo2":[{"path":"/usr/data/../printer_data/gcodes/prints/calibration_é+#%.gcode"},{"path":"/usr/data/printer_data/gcodes/prints/not-calibration.gcode"}]}"#
        let noMatch = LoopbackCrealitySocket(Array(repeating: missing, count: 4))
        let noMatchClient = try CrealityPrintClient(address: route.connectionAddress, apiKey: apiKey, socket: { _ in noMatch })
        do {
            _ = try await noMatchClient.prepareStart(job, source: source, filaments: [])
            preconditionFailure("Started an unlisted or invalid path")
        } catch CrealityPrintError.fileNotListed {}
        precondition(noMatch.frames.count == 4 && noMatch.frames.allSatisfy { $0.contains("reqGcodeFile") })

        let liveLoopback: @Sendable (URL) -> any CrealityPrintSocket = { url in
            precondition(url == URL(string: "ws://127.0.0.1:9999/"))
            let fixtureSocket = URL(string: "ws://127.0.0.1:\(port)/")!
            return CrealityURLSessionSocket(url: fixtureSocket, session: PrinterHostHTTP.session)
        }
        let socketClient = try CrealityPrintClient(address: route.connectionAddress, apiKey: apiKey, socket: liveLoopback)
        let spool = try await socketClient.prepareStart(job, source: source, filaments: [])
        try await socketClient.start(spool, source: source, selection: .spool, calibrate: false)

        let cfsClient = try CrealityPrintClient(address: address, apiKey: "loopback-cfs-key", socket: liveLoopback)
        let cfsJob = try await cfsClient.upload(source: source)
        let filaments = [CrealityPrintFilament(id: 0, materialType: "PLA", color: "#112233"),
                         CrealityPrintFilament(id: 2, materialType: "PETG", color: "#aabbcc")]
        let cfs = try await cfsClient.prepareStart(cfsJob, source: source, filaments: filaments)
        precondition(cfs.supportsCFS && cfs.filePath == "/mnt/UDISK/printer_data/gcodes/" + filename)
        precondition(!cfs.canUseSpool && cfs.slots.map(\.label) == ["3B", "5C"])
        let mapping = [0: CrealityPrintSlot.ID(box: 3, material: 1), 2: CrealityPrintSlot.ID(box: 5, material: 2)]
        for filament in filaments {
            precondition(cfs.suggestedSlot(for: filament) == mapping[filament.id])
        }
        precondition(!cfs.canMap([0: mapping[0]!]) && cfs.canMap(mapping))
        do {
            try await cfsClient.start(cfs, source: source, selection: .spool, calibrate: false)
            preconditionFailure("Started a multi-filament file on the spool holder")
        } catch CrealityPrintError.mapping {}
        let changedSlot = LoopbackCrealitySocket([
            ##"{"boxsInfo":{"materialBoxs":[{"id":3,"type":0,"state":1,"materials":[{"id":1,"state":1,"type":"ABS","color":"#112233"}]}]}}"##
        ])
        let changedClient = try CrealityPrintClient(address: address, apiKey: "loopback-cfs-key", socket: { _ in changedSlot })
        do {
            try await changedClient.start(cfs, source: source, selection: .cfs(mapping), calibrate: true)
            preconditionFailure("Started with a changed CFS slot")
        } catch CrealityPrintError.changedSlots {}
        precondition(changedSlot.frames.count == 1 && changedSlot.frames[0].contains("boxsInfo"))
        let changedPath = LoopbackCrealitySocket([
            #"{"retGcodeFileInfo2":[{"path":"/mnt/UDISK/printer_data/gcodes/prints/calibration_é+#%.gcode"}]}"#
        ])
        let changedPathClient = try CrealityPrintClient(address: address, apiKey: apiKey, socket: { _ in changedPath })
        do {
            try await changedPathClient.start(spool, source: source, selection: .spool, calibrate: false)
            preconditionFailure("Started with a changed printer-listed path")
        } catch CrealityPrintError.wrongJob {}
        precondition(changedPath.frames.count == 1 && changedPath.frames[0].contains("reqGcodeFile"))
        try await cfsClient.start(cfs, source: source, selection: .cfs(mapping), calibrate: true)
        let external = try await cfsClient.prepareStart(cfsJob, source: source, filaments: [filaments[0]])
        precondition(external.canUseSpool)
        try await cfsClient.start(external, source: source, selection: .spool, calibrate: false)

        let k1Client = try CrealityPrintClient(address: address + "/k1", apiKey: "")
        let k1Job = try await k1Client.upload(source: source)
        precondition(k1Job.remotePath == filename)
        do {
            _ = try await k1Client.upload(source: source, folder: "prints")
            preconditionFailure("Sent a folder to a CFS-capable model")
        } catch CrealityPrintError.folder {}
        do {
            _ = try await k1Client.prepareStart(k1Job, source: source, filaments: [])
            preconditionFailure("Tried to start over a path-based HTTP relay")
        } catch CrealityPrintError.route {}
        do {
            _ = try await CrealityPrintClient(address: address + "/invalid", apiKey: "").connect()
            preconditionFailure("Accepted unrelated JSON as Creality Print")
        } catch CrealityPrintError.printerInfo {}
        do {
            _ = try await CrealityPrintClient(address: address + "/redirect", apiKey: apiKey).connect()
            preconditionFailure("Followed a credential-bearing redirect")
        } catch PrinterFileTransferError.http(307) {}
        do {
            _ = try await CrealityPrintClient(address: address + "/fail", apiKey: apiKey).upload(source: source)
            preconditionFailure("Accepted a failed upload")
        } catch PrinterFileTransferError.http(500) {}

        try Data("G28\n".utf8).write(to: source)
        do {
            _ = try await client.prepareStart(job, source: source, filaments: [])
            preconditionFailure("Started an obsolete file")
        } catch CrealityPrintError.wrongJob {}

        let (data, _) = try await URLSession.shared.data(from: endpoint.appendingPathComponent("fixture-state"))
        let events = try JSONDecoder().decode([String].self, from: data)
        precondition(!events.contains("redirect followed"))
        precondition(events.filter { $0.hasPrefix("upload ") }.count == 3)
        let socketEvents = events.filter { ["list", "start", "boxes", "mapping", "mapped start", "spool start"].contains($0) }
        precondition(socketEvents == [
            "list", "list", "start", "list", "boxes", "boxes", "list", "mapping", "mapped start",
            "list", "boxes", "boxes", "list", "spool start"
        ])
        print("PASS: Creality Print routes, multipart upload, CFS mapping, spool start, calibration and stale selection checks")
    }
}
