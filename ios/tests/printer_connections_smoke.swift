import Foundation

private final class PrinterFixtureProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, String))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let handler = Self.handler, let url = request.url else { throw URLError(.badURL) }
            let (status, body) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    override func stopLoading() {}
}

private final class SerialFixtureChannel: PrinterTCPChannel {
    private var replies: [String]
    private(set) var commands: [String] = []
    private(set) var closed = false

    init(_ replies: [String]) { self.replies = replies }

    func write(_ data: Data) async throws { commands.append(String(decoding: data, as: UTF8.self)) }
    func read(timeout: TimeInterval) async throws -> Data {
        replies.isEmpty ? Data() : Data(replies.removeFirst().utf8)
    }
    func close() { closed = true }
}

private enum PlateUploadFixtureError: Error { case changedReview }

@main
struct PrinterConnectionsSmoke {
    @MainActor
    static func main() async throws {
        let domain = "OrcaPrinterConnectionsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        var keys: [UUID: String] = [:]
        var failWrites = false
        let credentials = PrinterCredentialStore(
            read: { keys[$0] ?? "" },
            write: { id, key in
                if failWrites { throw ConnectionError.credential }
                keys[id] = key
            },
            remove: { keys.removeValue(forKey: $0) }
        )
        let store = PrinterConnections(defaults: defaults, credentials: credentials)
        store.save(name: "Workshop", address: "http://klipper.local/", kind: "Moonraker", apiKey: "secret-one")
        store.save(name: "Office", address: "https://octopi.local/octoprint", kind: "OctoPrint", apiKey: "secret-two")
        precondition(store.printers.count == 2)
        let first = store.printers[0]
        let firstKey = try store.apiKey(for: first)
        precondition(firstKey == "secret-one")
        store.save(name: "Renamed", address: "http://klipper.local", kind: "Moonraker", apiKey: "updated-secret")
        precondition(store.printers.count == 2 && store.printers[0].id == first.id)
        store.setRemoteRoute(for: store.printers[0], address: "https://printer.example.test/moonraker", enabled: true)
        precondition(store.printers[0].connectionAddress == "https://printer.example.test/moonraker")
        precondition(store.printers[0].address == "http://klipper.local")
        let remoteKey = try store.apiKey(for: store.printers[0])
        precondition(remoteKey == "updated-secret")
        store.setRemoteRoute(for: store.printers[0], address: "https://user:password@printer.example.test", enabled: true)
        precondition(store.printers[0].remoteAddress == "https://printer.example.test/moonraker")
        let restored = PrinterConnections(defaults: defaults, credentials: credentials)
        precondition(restored.printers == store.printers)
        let restoredKey = try restored.apiKey(for: first)
        precondition(restoredKey == "updated-secret")
        store.link(first, toCloudPrinter: "cloud-printer-1")
        let linked = PrinterConnections(defaults: defaults, credentials: credentials)
        precondition(linked.printers[0].cloudPrinterID == "cloud-printer-1")
        let linkedKey = try linked.apiKey(for: linked.printers[0])
        precondition(linkedKey == "updated-secret")
        store.link(store.printers[1], toCloudPrinter: "cloud-printer-1")
        precondition(store.printers[0].cloudPrinterID == nil && store.printers[1].cloudPrinterID == "cloud-printer-1")
        let data = defaults.data(forKey: "orca.ios.printer-connections.v1")!
        precondition(!String(decoding: data, as: UTF8.self).contains("secret"))
        failWrites = true
        store.save(name: "Failed", address: "http://another.local", kind: "Moonraker", apiKey: "key")
        precondition(store.printers.count == 2 && defaults.data(forKey: "orca.ios.printer-connections.v1") == data)
        failWrites = false
        store.remove(first)
        precondition(store.printers.count == 1 && keys[first.id] == nil)
        let secondKey = try store.apiKey(for: store.printers[0])
        precondition(secondKey == "secret-two")
        for invalid in ["file:///tmp/job", "javascript:alert(1)", "http://", "printer.local", "https://user:password@printer.local", "http://printer.local?key=secret", "http://printer.local/#fragment", "http://printer.local:70000"] {
            precondition(PrinterConnection.validatedURL(invalid) == nil, invalid)
        }
        for valid in ["http://printer.local", "https://printer.local/path", "http://[::1]:7125"] {
            precondition(PrinterConnection.validatedURL(valid) != nil, valid)
        }
        for invalid in ["", "http://printer.local", "https://printer.local", "tcp://user:password@printer.local", "tcp://printer.local/path", "tcp://printer.local?key=x", "tcp://printer.local/#fragment", "tcp://printer.local:0", "tcp://printer.local:70000"] {
            precondition(PrinterConnection.validatedTCPURL(invalid) == nil, invalid)
        }
        for valid in ["printer.local", "printer.local:8899", "tcp://printer.local", "tcp://[::1]:8899"] {
            precondition(PrinterConnection.validatedTCPURL(valid)?.port == 8899, valid)
        }
        store.save(name: "Legacy", address: "tcp://PRINTER.local/", kind: "Flashforge TCP", apiKey: "")
        let legacy = store.printers.last!
        precondition(legacy.kind == "Flashforge TCP" && legacy.address == "tcp://printer.local:8899")
        store.setRemoteRoute(for: legacy, address: "tcp://printer.tailnet.test:8899", enabled: true)
        precondition(store.printers.last!.connectionAddress == "tcp://printer.tailnet.test:8899")
        store.setRemoteRoute(for: legacy, address: "https://printer.tailnet.test", enabled: true)
        precondition(store.printers.last!.remoteAddress == "tcp://printer.tailnet.test:8899")
        let password = " duet-fixture &+?#é "
        store.save(name: "Duet", address: "duet-fixture.test:8080/printer/", kind: DuetClient.kind, apiKey: password)
        let duet = store.printers.last!
        precondition(duet.address == "http://duet-fixture.test:8080/printer")
        precondition(store.setRemoteRoute(for: duet, address: "https://proxy-fixture.test/reprap", enabled: true))
        precondition(!store.setRemoteRoute(for: duet, address: "https://user:password@proxy-fixture.test", enabled: true))
        let withDuet = PrinterConnections(defaults: defaults, credentials: credentials)
        precondition(withDuet.printers == store.printers)
        let remoteDuet = withDuet.printers.last!
        let duetKey = try withDuet.apiKey(for: remoteDuet)
        precondition(remoteDuet.connectionAddress == "https://proxy-fixture.test/reprap" && duetKey == password)
        let metadata = defaults.data(forKey: "orca.ios.printer-connections.v1")!
        precondition(!String(decoding: metadata, as: UTF8.self).contains("duet-fixture &"))
        precondition(store.setRemoteRoute(for: duet, address: "duet-tailnet.test", enabled: true))
        precondition(store.printers.last!.connectionAddress == "http://duet-tailnet.test")
        let repetierKind = RepetierClient.kind
        let repetierAddress = "repetier-fixture.test:3344"
        let repetierKey = "fixture-server-private-key"
        store.save(name: "First queue", address: repetierAddress, kind: repetierKind, apiKey: repetierKey, queueSlug: "tower")
        let firstQueue = store.printers.last!
        store.save(name: "Second queue", address: repetierAddress, kind: repetierKind, apiKey: "other-queue-key", queueSlug: "bench_2")
        let secondQueue = store.printers.last!
        precondition(firstQueue.id != secondQueue.id && firstQueue.address == secondQueue.address)
        store.save(name: "Missing queue", address: repetierAddress, kind: repetierKind, apiKey: "missing")
        precondition(store.printers.last?.id == secondQueue.id)
        precondition(store.setRemoteRoute(for: firstQueue, address: "https://proxy-fixture.test/repetier", enabled: true))
        precondition(!store.setRemoteRoute(for: firstQueue, address: "https://bad:credentials@proxy-fixture.test", enabled: true))
        let withRepetier = PrinterConnections(defaults: defaults, credentials: credentials)
        let remoteRepetier = withRepetier.printers.first(where: { $0.id == firstQueue.id })!
        let remoteRepetierKey = try withRepetier.apiKey(for: remoteRepetier)
        let otherQueueKey = try withRepetier.apiKey(for: secondQueue)
        precondition(remoteRepetier.queueSlug == "tower" && remoteRepetier.connectionAddress == "https://proxy-fixture.test/repetier")
        precondition(secondQueue.queueSlug == "bench_2" && remoteRepetierKey == repetierKey && otherQueueKey == "other-queue-key")
        let savedRepetier = String(decoding: defaults.data(forKey: "orca.ios.printer-connections.v1")!, as: UTF8.self)
        precondition(!savedRepetier.contains(repetierKey) && !savedRepetier.contains(otherQueueKey))
        let prusaAddress = "http://prusa-fixture.test"
        let prusaKind = PrusaLinkClient.kind
        store.save(name: "Legacy PrusaLink", address: prusaAddress, kind: prusaKind, apiKey: "legacy-prusa-key")
        let legacyPrusa = store.printers.last!
        let oldOptions = try store.prusaLinkOptions(for: legacyPrusa)
        precondition(legacyPrusa.prusaLink == nil && oldOptions.authentication == .apiKey("legacy-prusa-key") && oldOptions.storage == nil)
        let digestCredentials = PrusaLinkDigestCredentials(username: "fixture-user", password: " fixture-password ")
        let newOptions = PrusaLinkConnectionOptions(authentication: .digest(digestCredentials), storage: "/usb")
        store.save(name: "Direct PrusaLink", address: prusaAddress, kind: prusaKind, apiKey: "", prusaLink: newOptions)
        let modernPrusa = store.printers.last!
        precondition(modernPrusa.id == legacyPrusa.id)
        precondition(store.setRemoteRoute(for: modernPrusa, address: "https://proxy-fixture.test/prusa", enabled: true))
        let restoredPrusa = PrinterConnections(defaults: defaults, credentials: credentials)
        let remotePrusa = restoredPrusa.printers.last!
        let restoredOptions = try restoredPrusa.prusaLinkOptions(for: remotePrusa)
        precondition(restoredOptions.authentication == newOptions.authentication && restoredOptions.storage == "/usb")
        precondition(remotePrusa.connectionAddress == "https://proxy-fixture.test/prusa")
        let savedPrusa = String(decoding: defaults.data(forKey: "orca.ios.printer-connections.v1")!, as: UTF8.self)
        precondition(!savedPrusa.contains(digestCredentials.username) && !savedPrusa.contains(digestCredentials.password))
        let astroKey = "fixture-astro-key"
        store.save(name: "AstroBox", address: "astrobox-fixture.test:8000", kind: AstroBoxClient.kind, apiKey: astroKey)
        let astroPrinter = store.printers.last!
        precondition(astroPrinter.address == "http://astrobox-fixture.test:8000")
        precondition(store.setRemoteRoute(for: astroPrinter, address: "https://proxy-fixture.test/astro", enabled: true))
        store.save(name: "FlashAir", address: "flashair-fixture.test", kind: FlashAirClient.kind, apiKey: "do-not-store")
        let flashPrinter = store.printers.last!
        precondition(flashPrinter.address == "http://flashair-fixture.test")
        precondition(store.setRemoteRoute(for: flashPrinter, address: "proxy-fixture.test/flash", enabled: true))
        let withTCP = PrinterConnections(defaults: defaults, credentials: credentials)
        precondition(withTCP.printers == store.printers)
        let savedAstro = withTCP.printers.first { $0.id == astroPrinter.id }!
        let savedFlash = withTCP.printers.first { $0.id == flashPrinter.id }!
        let persistedAstroKey = try withTCP.apiKey(for: savedAstro)
        let persistedFlashKey = try withTCP.apiKey(for: savedFlash)
        precondition(persistedAstroKey == astroKey && persistedFlashKey.isEmpty)
        let savedStorageHosts = String(decoding: defaults.data(forKey: "orca.ios.printer-connections.v1")!, as: UTF8.self)
        precondition(!savedStorageHosts.contains(astroKey) && !savedStorageHosts.contains("do-not-store"))
        failWrites = true
        let mksKind = SerialPrintHostKind.mks.rawValue
        let esp3dKind = SerialPrintHostKind.esp3d.rawValue
        store.save(name: "MKS test", address: "mks-fixture.test:8001/mks", kind: mksKind, apiKey: "unused-secret")
        let mks = store.printers.last!
        precondition(mks.kind == mksKind && mks.address == "http://mks-fixture.test:8001/mks")
        store.save(name: "ESP3D test", address: "esp3d.local", kind: esp3dKind, apiKey: "unused-secret")
        let esp3d = store.printers.last!
        precondition(esp3d.kind == esp3dKind && esp3d.address == "http://esp3d.local")
        precondition(store.setRemoteRoute(for: esp3d, address: "https://esp3d-fixture.test/esp3d", enabled: true))
        precondition(!store.setRemoteRoute(for: esp3d, address: "http://user:password@esp3d-fixture.test", enabled: true))
        let withSerial = PrinterConnections(defaults: defaults, credentials: credentials)
        let savedESP3D = withSerial.printers.last!
        let savedMKSKey = try withSerial.apiKey(for: mks)
        let savedESP3DKey = try withSerial.apiKey(for: savedESP3D)
        precondition(savedMKSKey.isEmpty && savedESP3DKey.isEmpty && keys[mks.id] == nil && keys[esp3d.id] == nil)
        precondition(savedESP3D.connectionAddress == "https://esp3d-fixture.test/esp3d")
        let savedSerial = String(decoding: defaults.data(forKey: "orca.ios.printer-connections.v1")!, as: UTF8.self)
        precondition(!savedSerial.contains("unused-secret") && !savedSerial.contains("user:password"))
        failWrites = false
        let corrupt = Data("invalid json".utf8)
        defaults.set(corrupt, forKey: "orca.ios.printer-connections.v1")
        let damaged = PrinterConnections(defaults: defaults, credentials: credentials)
        damaged.save(name: "Replacement", address: "http://printer.local", kind: "Moonraker", apiKey: "")
        precondition(defaults.data(forKey: "orca.ios.printer-connections.v1") == corrupt)
        print("PASS: multiple printers, credential isolation, reload, update, removal, failed writes, URL validation and corrupt storage")
        try await testDuet(address: remoteDuet.connectionAddress, password: duetKey)
        try await testRepetier(address: remoteRepetier.connectionAddress, apiKey: remoteRepetierKey)
        try await testPrintHostTransfers()
        try await testSlicedPlateUploads()
        try await testPrusaLink(address: remotePrusa.connectionAddress, options: restoredOptions)
        try await testPrusaConnect()
        try await testAstroBox(address: savedAstro.connectionAddress, key: persistedAstroKey)
        try await testFlashAir(address: savedFlash.connectionAddress)
        try await testSerialHosts(mksAddress: mks.connectionAddress, esp3dAddress: savedESP3D.connectionAddress)
    }

    static func testDuet(address: String, password: String) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PrinterFixtureProtocol.self]
        let session = PrinterHostHTTP.makeSession(configuration: config)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            session.invalidateAndCancel()
            PrinterFixtureProtocol.handler = nil
            try? FileManager.default.removeItem(at: directory)
        }
        let contents = Data("; fixture\nG90\n".utf8)
        let filename = "Fixture + #&é.gcode"
        let source = directory.appendingPathComponent(filename)
        try contents.write(to: source)
        let duet = try DuetClient(address: address, password: password, session: session)
        let firmwareKey = "123456"
        let modelJob = #"{"file":{"fileName":"0:/gcodes/Fixture.gcode","size":400},"filePosition":100}"#
        var commands: [String] = []
        var firmwareDisconnects = 0
        var firmwareUploads = 0
        var firmwareUploadError = 0
        PrinterFixtureProtocol.handler = { request in
            let url = request.url!
            let query = queryItems(url)
            precondition(url.host == "proxy-fixture.test" && url.path.hasPrefix("/reprap/"))
            let path = url.lastPathComponent
            let key = request.value(forHTTPHeaderField: "X-Session-Key")
            if path == "rr_connect" {
                precondition(request.httpMethod == "GET" && key == nil)
                precondition(query["password"] == password && query["sessionKey"] == "yes")
                precondition(query["time"]?.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$"#, options: .regularExpression) != nil)
                precondition(url.absoluteString.contains("%2B") && url.absoluteString.contains("%23") && url.absoluteString.contains("%26"))
                return (200, #"{"err":0,"sessionKey":123456}"#)
            }
            precondition(key == firmwareKey && query["password"] == nil)
            switch path {
            case "rr_model":
                if query["key"] == "state.status" { return (200, #"{"result":"processing"}"#) }
                precondition(query["key"] == "job" && query["flags"] == "d2")
                return (200, "{\"result\":\(modelJob)}")
            case "rr_upload":
                firmwareUploads += 1
                precondition(request.httpMethod == "POST" && query["name"] == "0:/gcodes/\(filename)" && query["time"] != nil)
                checkUpload(request, size: contents.count)
                return (200, "{\"err\":\(firmwareUploadError)}")
            case "rr_gcode":
                precondition(request.httpMethod == "GET")
                commands.append(query["gcode"]!)
                return (200, #"{"buff":256}"#)
            case "rr_disconnect":
                firmwareDisconnects += 1
                return (200, #"{"err":0}"#)
            default: preconditionFailure("Unexpected firmware path \(path)")
            }
        }
        let status = try await duet.status()
        precondition(status.state == "processing" && status.progress == 0.25 && status.filename == "0:/gcodes/Fixture.gcode")
        let job = try await duet.upload(source: source)
        precondition(job.source == source && job.filename == filename && commands.isEmpty && firmwareDisconnects == 2)
        let otherDuet = try DuetClient(address: "https://different-fixture.test", password: password, session: session)
        do { try await otherDuet.start(job, action: .print); preconditionFailure("Job was accepted on another route") }
        catch DuetError.wrongJob {}
        try await duet.start(job, action: .simulate)
        try await duet.start(job, action: .print)
        precondition(commands == ["M37 P\"0:/gcodes/\(filename)\"", "M32 \"0:/gcodes/\(filename)\""] && firmwareDisconnects == 4)
        firmwareUploadError = 1
        do { _ = try await duet.upload(source: source); preconditionFailure("Firmware upload failure was ignored") }
        catch DuetError.uploadRejected {}
        precondition(firmwareDisconnects == 5 && commands.count == 2)

        firmwareUploadError = 0
        let batchRoute = SlicedPlateStorageRoute(endpoint: duet.endpoint, target: .duet(password: password))
        let batchReceipt = try await batchRoute.upload(source: source, beforeUpload: {}, session: session)
        precondition(batchReceipt.filename == filename && firmwareUploads == 3 && commands.count == 2)
        do {
            _ = try await batchRoute.upload(source: source, beforeUpload: { throw PlateUploadFixtureError.changedReview },
                                            session: session)
            preconditionFailure("Duet sent a file after the review changed")
        } catch PlateUploadFixtureError.changedReview {}
        precondition(firmwareDisconnects == 7 && firmwareUploads == 3 && commands.count == 2)

        let defaultDuet = try DuetClient(address: "http://duet-fixture.test", password: "", session: session)
        PrinterFixtureProtocol.handler = { request in
            let url = request.url!
            switch url.path {
            case "/rr_connect":
                precondition(queryItems(url)["password"] == "reprap")
                return (200, #"{"err":0}"#)
            case "/rr_model": return (404, "")
            case "/rr_status":
                precondition(queryItems(url)["type"] == "3" && request.value(forHTTPHeaderField: "X-Session-Key") == nil)
                return (200, #"{"status":"S","fractionPrinted":75.0}"#)
            case "/rr_disconnect": return (200, #"{"err":0}"#)
            default: preconditionFailure("Unexpected request on legacy firmware")
            }
        }
        let legacy = try await defaultDuet.status()
        precondition(legacy.state == "paused" && legacy.progress == 0.75)

        let frameworkKey = "fixture-dsf-session"
        var frameworkCommands: [String] = []
        var frameworkDisconnects = 0
        var emulatedDisconnects = 0
        var frameworkEmulated = true
        var frameworkUploadStatus = 201
        var frameworkCommandReply = ""
        PrinterFixtureProtocol.handler = { request in
            let url = request.url!
            let key = request.value(forHTTPHeaderField: "X-Session-Key")
            precondition(url.host == "duet-fixture.test")
            switch url.path {
            case "/rr_connect":
                precondition(key == nil && queryItems(url)["password"] == "reprap")
                return frameworkEmulated ? (200, #"{"err":0,"isEmulated":true}"#) : (404, "")
            case "/rr_disconnect":
                precondition(key == nil)
                emulatedDisconnects += 1
                return (200, #"{"err":0}"#)
            case "/machine/connect":
                precondition(key == nil && queryItems(url)["password"] == "reprap")
                return (200, #"{"sessionKey":"fixture-dsf-session"}"#)
            default: break
            }
            precondition(key == frameworkKey && url.query == nil)
            switch url.path {
            case "/machine/status": return (404, "")
            case "/machine/model": return (200, "{\"state\":{\"status\":\"processing\"},\"job\":\(modelJob)}")
            case "/machine/file/gcodes/\(filename)":
                precondition(request.httpMethod == "PUT")
                checkUpload(request, size: contents.count)
                return (frameworkUploadStatus, "")
            case "/machine/code":
                precondition(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "Content-Type") == "text/plain; charset=utf-8")
                frameworkCommands.append(try String(decoding: body(request), as: UTF8.self))
                return (200, frameworkCommandReply)
            case "/machine/disconnect":
                frameworkDisconnects += 1
                return (204, "")
            default: preconditionFailure("Unexpected SBC path \(url.path)")
            }
        }
        let frameworkStatus = try await defaultDuet.status()
        precondition(frameworkStatus.state == "processing" && frameworkStatus.progress == 0.25 && emulatedDisconnects == 1)
        frameworkEmulated = false
        let frameworkJob = try await defaultDuet.upload(source: source)
        precondition(frameworkCommands.isEmpty && frameworkDisconnects == 2)
        try await defaultDuet.start(frameworkJob, action: .print)
        frameworkCommandReply = "Error: fixture-dsf-session"
        do { try await defaultDuet.start(frameworkJob, action: .simulate); preconditionFailure("Rejected G-code was accepted") }
        catch DuetError.commandRejected {}
        frameworkUploadStatus = 200
        do { _ = try await defaultDuet.upload(source: source); preconditionFailure("Upload returned an unexpected status") }
        catch DuetError.http(200) {}
        precondition(frameworkCommands == ["M32 \"0:/gcodes/\(filename)\"", "M37 P\"0:/gcodes/\(filename)\""] && frameworkDisconnects == 5)
        frameworkUploadStatus = 201
        let frameworkBatchRoute = SlicedPlateStorageRoute(endpoint: defaultDuet.endpoint, target: .duet(password: ""))
        let frameworkReceipt = try await frameworkBatchRoute.upload(source: source, beforeUpload: {}, session: session)
        precondition(frameworkReceipt.filename == filename && frameworkCommands.count == 2 && frameworkDisconnects == 6)


        PrinterFixtureProtocol.handler = { _ in preconditionFailure("Invalid filename reached the network") }
        let unsafe = directory.appendingPathComponent("bad\"name.gcode")
        try contents.write(to: unsafe)
        do { _ = try await duet.upload(source: unsafe); preconditionFailure("Unsafe G-code filename accepted") }
        catch DuetError.invalidFile {}
        PrinterFixtureProtocol.handler = { request in
            precondition(request.url?.lastPathComponent == "rr_connect")
            return (200, #"{"err":1}"#)
        }
        do { _ = try await duet.status(); preconditionFailure("Incorrect firmware password accepted") }
        catch DuetError.password {}
        PrinterFixtureProtocol.handler = { request in
            throw URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLErrorKey: request.url!])
        }
        do { _ = try await duet.status(); preconditionFailure("Transport failure ignored") }
        catch DuetError.unreachable {}
        print("PASS: Duet RRF and DSF status, authenticated upload, explicit print and simulation, disconnect, safe filenames and sanitized failures")
    }

    static func testRepetier(address: String, apiKey: String) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PrinterFixtureProtocol.self]
        let session = PrinterHostHTTP.makeSession(configuration: config)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            session.invalidateAndCancel()
            PrinterFixtureProtocol.handler = nil
            try? FileManager.default.removeItem(at: directory)
        }

        let source = directory.appendingPathComponent("Repetier + #é.gcode")
        let contents = "; isolated fixture\nG90\n"
        try Data(contents.utf8).write(to: source)
        let client = try RepetierClient(address: address, apiKey: apiKey, session: session)
        let queueJSON = #"{"data":[{"name":"Delta Tower","slug":"tower","active":true,"online":1,"job":"none"}, {"name":"Bench","slug":"bench_2","online":false,"job":"Example.gcode"}]}"#
        var queuesReply = queueJSON
        var serverReply = #"{"software":"Repetier-Server","name":"Custom Branding","version":"1.4.10"}"#
        var uploadPaths: [String] = []
        var uploadReply = "{}"
        PrinterFixtureProtocol.handler = { request in
            let url = request.url!
            precondition(url.host == "proxy-fixture.test" && url.query == nil && url.path.hasPrefix("/repetier/printer/"))
            precondition(request.value(forHTTPHeaderField: "X-Api-Key") == apiKey)
            switch url.path {
            case "/repetier/printer/info":
                precondition(request.httpMethod == "GET")
                return (200, serverReply)
            case "/repetier/printer/list":
                precondition(request.httpMethod == "GET")
                return (200, queuesReply)
            case "/repetier/printer/model/tower", "/repetier/printer/job/bench_2":
                precondition(request.httpMethod == "POST")
                precondition(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=OrcaGCode") == true)
                uploadPaths.append(url.path)
                return (200, uploadReply)
            default: preconditionFailure("Unexpected Repetier request \(url.path)")
            }
        }

        let queues = try await client.queues()
        precondition(queues.map(\.slug) == ["tower", "bench_2"] && uploadPaths.isEmpty)
        precondition(queues[0].displayName == "Delta Tower" && queues[0].online == true && queues[0].active == true)
        precondition(queues[1].online == false && queues[1].job == "Example.gcode")
        let storageUpload = try client.prepareUpload(source: source, action: .store)
        let printUpload = try client.prepareUpload(source: source, action: .print)
        defer {
            try? FileManager.default.removeItem(at: storageUpload.url)
            try? FileManager.default.removeItem(at: printUpload.url)
        }
        let storageBody = try String(contentsOf: storageUpload.url, encoding: .utf8)
        let printBody = try String(contentsOf: printUpload.url, encoding: .utf8)
        for (upload, body) in [(storageUpload, storageBody), (printUpload, printBody)] {
            precondition(body.contains("name=\"a\"\r\n\r\nupload\r\n"))
            precondition(body.contains("name=\"filename\"; filename=\"\(source.lastPathComponent)\""))
            precondition(body.hasSuffix("\(contents)\r\n--\(upload.boundary)--\r\n"))
            precondition(!body.contains(apiKey))
        }
        precondition(!storageBody.contains("name=\"autostart\"\r\n"))
        precondition(printBody.contains("name=\"autostart\"\r\n\r\ntrue\r\n"))
        precondition(printBody.contains("name=\"name\"\r\n\r\n\(source.lastPathComponent)\r\n"))
        let stored = try await client.upload(source: source, queue: "tower", action: .store)
        precondition(stored == source.lastPathComponent && uploadPaths == ["/repetier/printer/model/tower"])
        let started = try await client.upload(source: source, queue: "bench_2", action: .print)
        precondition(started == stored && uploadPaths == ["/repetier/printer/model/tower", "/repetier/printer/job/bench_2"])

        for unavailable in ["removed_queue", "../tower"] {
            do { _ = try await client.upload(source: source, queue: unavailable, action: .print); preconditionFailure("Unavailable queue accepted") }
            catch RepetierError.queue {}
        }
        precondition(uploadPaths.count == 2)
        let batchRoute = SlicedPlateStorageRoute(endpoint: client.endpoint,
            target: .repetier(key: apiKey, queue: "tower", name: queues[0].displayLabel))
        let batchReceipt = try await batchRoute.upload(source: source, beforeUpload: {}, session: session)
        precondition(batchReceipt.filename == stored && uploadPaths.count == 3 &&
                     uploadPaths.last == "/repetier/printer/model/tower")
        serverReply = #"{"name":"Repetier-Server Lite","version":"0.92.3"}"#
        let legacyQueues = try await client.queues()
        precondition(legacyQueues.map(\.slug) == queues.map(\.slug))
        queuesReply = #"{"data":[{"slug":"tower"},{"slug":"tower"}]}"#
        do { _ = try await client.queues(); preconditionFailure("Ambiguous printer queues accepted") }
        catch RepetierError.invalidResponse {}
        queuesReply = queueJSON
        uploadReply = #"{"error":"Internal fixture response with private details"}"#
        do { _ = try await client.upload(source: source, queue: "tower", action: .store); preconditionFailure("Server error was ignored") }
        catch RepetierError.rejected {}
        serverReply = #"{"software":"OctoPrint","name":"Repetier proxy"}"#
        do { _ = try await client.queues(); preconditionFailure("Wrong host type accepted") }
        catch RepetierError.wrongServer {}
        PrinterFixtureProtocol.handler = { _ in (403, "private details") }
        do { _ = try await client.queues(); preconditionFailure("Authorization failure ignored") }
        catch RepetierError.apiKey {}
        print("PASS: Repetier Server queue lookup, route and credential isolation, storage upload, and confirmed autostart request")
    }

    static func testPrintHostTransfers() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PrinterFixtureProtocol.self]
        let session = PrinterHostHTTP.makeSession(configuration: config)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).gcode")
        try Data("; fixture\nG90\n".utf8).write(to: source)
        defer {
            session.invalidateAndCancel()
            PrinterFixtureProtocol.handler = nil
            try? FileManager.default.removeItem(at: source)
        }

        let endpoint = URL(string: "https://transfer-fixture.test/gateway")!
        let moonraker = PrinterFileTransfer(api: .moonraker, endpoint: endpoint, apiKey: "transfer-fixture-key", session: session)
        let octoPrint = PrinterFileTransfer(api: .octoPrint, endpoint: endpoint, apiKey: "transfer-fixture-key", session: session)
        var uploads: [String] = []
        var starts: [String] = []
        var reply = (500, "")
        PrinterFixtureProtocol.handler = { request in
            let url = request.url!
            precondition(url.host == "transfer-fixture.test" && url.query == nil && request.httpMethod == "POST")
            precondition(request.value(forHTTPHeaderField: "X-Api-Key") == "transfer-fixture-key")
            switch url.path {
            case "/gateway/server/files/upload", "/gateway/api/files/local":
                uploads.append(url.path)
                return reply
            case "/gateway/printer/print/start":
                let json = try JSONDecoder().decode([String: String].self, from: body(request))
                starts.append(json["filename"]!)
                return (200, #"{"result":"ok"}"#)
            default: preconditionFailure("Unexpected print endpoint \(url.path)")
            }
        }

        let failures = [(500, ""), (403, #"{"error":"denied"}"#), (200, "{}"), (200, "not json"),
                        (201, #"{"result":{"item":{"path":"../wrong.gcode"}}}"#),
                        (201, #"{"result":{"item":{"path":"wrong.gcode","root":"config"}}}"#)]
        for failure in failures {
            reply = failure
            do { _ = try await moonraker.send(source: source, start: true); preconditionFailure("Invalid upload allowed a Moonraker start") }
            catch is PrinterFileTransferError {}
        }
        precondition(uploads.count == failures.count && starts.isEmpty)
        let remotePath = "selected folder/Server + #.gcode"
        // Moonraker's native upload response is a top-level object.
        reply = (201, #"{"item":{"path":"selected folder/Server + #.gcode","root":"gcodes"},"print_started":false,"print_queued":false}"#)
        let uploaded = try await moonraker.send(source: source, start: false)
        precondition(uploaded == remotePath && starts.isEmpty)
        let started = try await moonraker.send(source: source, start: true)
        precondition(started == remotePath && starts == [remotePath])
        reply = (201, #"{"item":{"path":"selected folder/Server + #.gcode"},"print_queued":true}"#)
        let alreadyQueued = try await moonraker.send(source: source, start: true)
        precondition(alreadyQueued == remotePath && starts == [remotePath])

        reply = (403, "")
        do { _ = try await octoPrint.send(source: source, start: true); preconditionFailure("Failed OctoPrint transfer was accepted") }
        catch PrinterFileTransferError.http(403) {}
        reply = (201, #"{"files":{"local":{"path":"new.gcode"}}}"#)
        _ = try await octoPrint.send(source: source, start: false)
        let octoStarted = try await octoPrint.send(source: source, start: true)
        precondition(octoStarted == "new.gcode" && starts == [remotePath])
        precondition(uploads.suffix(3).allSatisfy { $0 == "/gateway/api/files/local" })

        let fixtures: [(PrinterFileTransfer, Bool, String)] = [(moonraker, true, "false"), (octoPrint, false, "false"), (octoPrint, true, "true")]
        for (client, start, printValue) in fixtures {
            let upload = try client.prepareUpload(source: source, start: start)
            defer { try? FileManager.default.removeItem(at: upload.url) }
            let contents = try String(contentsOf: upload.url, encoding: .utf8)
            precondition(contents.contains("name=\"print\"\r\n\r\n\(printValue)\r\n"))
            precondition(contents.contains("name=\"file\"; filename=\"\(source.lastPathComponent)\""))
        }
        print("PASS: failed transfers never start a prior file, and explicit starts address only the current upload")
    }

    @MainActor
    static func testSlicedPlateUploads() async throws {
        typealias Batch = SlicedPlateUploadBatch
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PrinterFixtureProtocol.self]
        let session = PrinterHostHTTP.makeSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            PrinterFixtureProtocol.handler = nil
            try? FileManager.default.removeItem(at: dir)
        }

        let items = try [0, 2, 4, 5].map { id in
            let source = dir.appendingPathComponent("plate_\(id + 1).gcode")
            try Data("; Plate \(id + 1)\nG90\n".utf8).write(to: source)
            return try Batch.Item(id: id, source: source, printerModel: "Flashforge AD5X", gcodeFlavor: "klipper")
        }
        let selection: Set<Int> = [0, 4, 5]
        let endpoint = URL(string: "https://batch-fixture.test/gateway")!
        for (api, path) in [(PrinterFileTransfer.API.moonraker, "/gateway/server/files/upload"),
                            (.octoPrint, "/gateway/api/files/local")] {
            let client = PrinterFileTransfer(api: api, endpoint: endpoint, apiKey: "batch-key", session: session)
            let form = try client.prepareUpload(source: items[0].source, start: false)
            defer { try? FileManager.default.removeItem(at: form.url) }
            let multipart = try String(contentsOf: form.url, encoding: .utf8)
            precondition(multipart.contains("name=\"print\"\r\n\r\nfalse\r\n"))
            precondition(multipart.contains("filename=\"plate_1.gcode\""))

            var requests = 0
            PrinterFixtureProtocol.handler = { request in
                precondition(request.url?.host == "batch-fixture.test" && request.url?.path == path)
                precondition(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "X-Api-Key") == "batch-key")
                requests += 1
                if requests == 2 { return (409, "") }
                let remote = "received_\(requests).gcode"
                return api == .moonraker
                    ? (201, #"{"result":{"item":{"path":"\#(remote)","root":"gcodes"}}}"#)
                    : (201, #"{"files":{"local":{"path":"\#(remote)"}}}"#)
            }

            var outcomes: [Int: Batch.Outcome] = [:]
            var attempted: [Int] = []
            let upload: (Batch.Item, Batch.Validation) async throws -> Batch.Receipt = { item, validate in
                attempted.append(item.id)
                return try await client.uploadOnly(source: item.source, beforeUpload: validate)
            }
            func report(_ item: Batch.Item, _ outcome: Batch.Outcome) {
                outcomes[item.id] = outcome
            }

            let first = Batch.pending(items, selected: selection, outcomes: outcomes)
            let completed = await Batch.run(first, isCurrent: { true }, upload: upload, report: report)
            precondition(completed && attempted == [0, 4, 5] && requests == 3)
            precondition(outcomes[0] == .uploaded(.init(filename: "received_1.gcode")) && outcomes[5] == .uploaded(.init(filename: "received_3.gcode")))
            guard case .failed? = outcomes[4] else { preconditionFailure("Missing failure for plate 5") }
            let retry = Batch.pending(items, selected: selection, outcomes: outcomes)
            let retried = await Batch.run(retry, isCurrent: { true }, upload: upload, report: report)
            precondition(retried && attempted == [0, 4, 5, 4] && requests == 4)
            precondition(outcomes[4] == .uploaded(.init(filename: "received_4.gcode")))
            precondition(Batch.pending(items, selected: selection, outcomes: outcomes).isEmpty)

            var current = true
            let stopped = await Batch.run(first, isCurrent: { current }, upload: upload) { item, outcome in
                report(item, outcome)
                current = false
            }
            precondition(!stopped && requests == 5 && attempted == [0, 4, 5, 4, 0])
            current = true
            let blocked = await Batch.run(first, isCurrent: { current }, upload: { item, validate in
                current = false
                return try await client.uploadOnly(source: item.source, beforeUpload: validate)
            }, report: { _, _ in preconditionFailure("A changed route must prevent the staged request") })
            precondition(!blocked && requests == 5)

            outcomes = [:]
            let submitted: [Int] = selection.sorted()
            var remaining = submitted
            PrinterFixtureProtocol.handler = { request in
                precondition(request.url?.path == path)
                let id = remaining.removeFirst()
                switch id {
                case 0: return (503, "Unavailable after upload")
                case 4: throw URLError(.networkConnectionLost)
                default:
                    return api == .moonraker
                        ? (201, #"{"item":{"path":"stored.gcode","root":"gcodes"}}"#)
                        : (201, #"{"files":{"local":{"path":"stored.gcode"}}}"#)
                }
            }
            let ended = await Batch.run(first, isCurrent: { true }, upload: upload, report: report)
            precondition(ended && remaining.isEmpty)
            guard case .unconfirmed? = outcomes[0], case .unconfirmed? = outcomes[4] else {
                preconditionFailure("An ambiguous response was marked safe to retry")
            }
            precondition(outcomes[5] == .uploaded(.init(filename: "stored.gcode")))
            precondition(Batch.pending(items, selected: selection, outcomes: outcomes).isEmpty)

            if api == .moonraker {
                outcomes = [:]
                var remoteAttempts = 0
                PrinterFixtureProtocol.handler = { request in
                    precondition(request.url?.path == path)
                    remoteAttempts += 1
                    return (201, #"{"item":{"path":"started.gcode","root":"gcodes"},"print_started":true}"#)
                }
                let stopped = await Batch.run(first, isCurrent: { true }, upload: upload, report: report)
                precondition(stopped && remoteAttempts == 1 && outcomes.count == 1)
                guard case .uploaded(let receipt)? = outcomes[0] else { preconditionFailure("Missing remote warning") }
                precondition(receipt.stopsBatch && receipt.warning != nil && receipt.filename == "started.gcode")
                precondition(Batch.pending(items, selected: selection, outcomes: outcomes).isEmpty)
            }

        }

        try Data("; File modified after review\nG90\n".utf8).write(to: items[0].source, options: .atomic)
        let stale = await Batch.run(items, isCurrent: { true }, upload: { _, _ in
            preconditionFailure("The reviewed file was replaced")
        }, report: { _, _ in preconditionFailure("No request was sent") })
        precondition(!stale)
        print("PASS: upload-only multipart, selected plates, refused versus unconfirmed retries, and stopping on unexpected remote starts")
    }

    static func testPrusaLink(address: String, options: PrusaLinkConnectionOptions) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PrinterFixtureProtocol.self]
        let session = PrinterHostHTTP.makeSession(configuration: config)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            session.invalidateAndCancel()
            PrinterFixtureProtocol.handler = nil
            try? FileManager.default.removeItem(at: directory)
        }
        let filename = "Prusa + % #é.gcode"
        let source = directory.appendingPathComponent(filename)
        let contents = Data("; fixture\nG90\n".utf8)
        try contents.write(to: source)

        let key = "prusa-api-fixture"
        let modern = try PrusaLinkClient(address: address, authentication: .apiKey(key), session: session)
        let modernVersion = #"{"api":"0.1","text":"PrusaLink MK4","capabilities":{"upload-by-put":true}}"#
        var storageList = #"{"storage_list":[{"name":"USB drive","path":"/usb","available":true,"free_space":"512000"},{"name":"SD card","path":"/sdcard","ro":true},{"path":"/offline","available":false},{"path":"/full","available":true,"free_space":0},{"path":"/../wrong","available":true}]}"#
        var rawUploads: [String?] = []
        var uploadStatus = 201
        var canceled = false
        PrinterFixtureProtocol.handler = { request in
            let url = request.url!
            precondition(url.host == "proxy-fixture.test" && url.query == nil && url.path.hasPrefix("/prusa/api/"))
            precondition(request.value(forHTTPHeaderField: "X-Api-Key") == key)
            switch (request.httpMethod, url.path) {
            case ("GET", "/prusa/api/version"): return (200, modernVersion)
            case ("GET", "/prusa/api/v1/storage"): return (200, storageList)
            case ("GET", "/prusa/api/v1/status"):
                return (200, #"{"job":{"progress":25},"printer":{"state":"PRINTING","temp_nozzle":205,"target_nozzle":210,"temp_bed":62,"target_bed":65}}"#)
            case ("GET", "/prusa/api/v1/job"): return (200, #"{"id":7}"#)
            case ("DELETE", "/prusa/api/v1/job/7"):
                canceled = true
                return (204, "")
            case ("PUT", "/prusa/api/v1/files/usb/\(filename)"):
                precondition(url.absoluteString.contains("%25") && url.absoluteString.contains("%23"))
                precondition(request.value(forHTTPHeaderField: "Content-Type") == "text/x.gcode")
                precondition(request.value(forHTTPHeaderField: "Content-Length") == String(contents.count))
                precondition(request.value(forHTTPHeaderField: "Overwrite") == "?1")
                rawUploads.append(request.value(forHTTPHeaderField: "Print-After-Upload"))
                return (uploadStatus, "")
            default: preconditionFailure("Unexpected direct PrusaLink request \(request.httpMethod ?? "") \(url.path)")
            }
        }
        let connection = try await modern.connect()
        precondition(connection.usesPUT && connection.storage.count == 1 && connection.storage[0].path == "/usb")
        let status = try await modern.status()
        precondition(status.state == "PRINTING" && status.progress == 0.25 && status.nozzleTarget == 210 && status.bed == 62)
        _ = try await modern.upload(source: source, storage: nil, start: false)
        _ = try await modern.upload(source: source, storage: options.storage, start: true)
        precondition(rawUploads == [nil, "?1"])
        do { _ = try await modern.upload(source: source, storage: "/sdcard", start: true); preconditionFailure("Read-only storage was accepted") }
        catch PrusaLinkError.storage {}
        precondition(rawUploads.count == 2)
        uploadStatus = 404
        do { _ = try await modern.upload(source: source, storage: "/usb", start: true); preconditionFailure("PUT failure was ignored") }
        catch PrusaLinkError.http(404) {}
        precondition(rawUploads == [nil, "?1", "?1"])
        try await modern.cancel()
        precondition(canceled)

        uploadStatus = 201
        let batchRoute = SlicedPlateStorageRoute(endpoint: modern.endpoint,
            target: .prusaLink(.apiKey(key), storage: "/usb"))
        let batchReceipt = try await batchRoute.upload(source: source, beforeUpload: {}, session: session)
        precondition(batchReceipt.filename == filename && rawUploads == [nil, "?1", "?1", nil])
        storageList = #"{"storage_list":[{"name":"Local","path":"/local","available":true}]}"#
        do {
            _ = try await batchRoute.upload(source: source, beforeUpload: {}, session: session)
            preconditionFailure("Batch switched away from the reviewed storage")
        } catch PrusaLinkError.storage {}
        precondition(rawUploads.count == 4)

        guard case .digest(let credentials) = options.authentication else { preconditionFailure("Digest credentials missing") }
        let digest = PrinterHostDigest(endpoint: modern.endpoint, credentials: credentials)
        func protectionSpace(host: String = "proxy-fixture.test", port: Int = 443, method: String = NSURLAuthenticationMethodHTTPDigest) -> URLProtectionSpace {
            URLProtectionSpace(host: host, port: port, protocol: "https", realm: "printer-fixture", authenticationMethod: method)
        }
        let offered = digest.credential(for: protectionSpace(), previousFailures: 0)
        precondition(offered?.user == credentials.username && offered?.password == credentials.password && offered?.persistence == URLCredential.Persistence.none)
        precondition(digest.credential(for: protectionSpace(host: "wrong.test"), previousFailures: 0) == nil)
        precondition(digest.credential(for: protectionSpace(port: 444), previousFailures: 0) == nil)
        precondition(digest.credential(for: protectionSpace(method: NSURLAuthenticationMethodHTTPBasic), previousFailures: 0) == nil)
        precondition(digest.credential(for: protectionSpace(), previousFailures: 1) == nil)

        let compatible = try PrusaLinkClient(address: address, authentication: options.authentication, session: session)
        var legacyUploads = 0
        PrinterFixtureProtocol.handler = { request in
            let url = request.url!
            precondition(request.value(forHTTPHeaderField: "X-Api-Key") == nil && url.query == nil)
            switch (request.httpMethod, url.path) {
            case ("GET", "/prusa/api/version"): return (200, #"{"api":"0.1","text":"OctoPrint 1.11"}"#)
            case ("GET", "/prusa/api/v1/storage"), ("GET", "/prusa/api/v1/status"): return (404, "")
            case ("GET", "/prusa/api/job"): return (200, #"{"state":"Printing","progress":{"completion":60},"job":{"file":{"name":"current.gcode"}}}"#)
            case ("GET", "/prusa/api/printer"): return (200, #"{"temperature":{"tool0":{"actual":210}}}"#)
            case ("POST", "/prusa/api/files/local"):
                precondition(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
                precondition(request.value(forHTTPHeaderField: "Print-After-Upload") == nil)
                legacyUploads += 1
                return (201, "")
            default: preconditionFailure("Unexpected legacy PrusaLink request \(url.path)")
            }
        }
        let legacy = try await compatible.connect()
        let legacyStatus = try await compatible.status()
        precondition(!legacy.usesPUT && legacy.storage.first?.path == "/local")
        precondition(legacyStatus.state == "Printing" && legacyStatus.progress == 0.6 && legacyStatus.filename == "current.gcode" && legacyStatus.nozzle == 210)
        _ = try await compatible.upload(source: source, storage: nil, start: false)
        _ = try await compatible.upload(source: source, storage: "/local", start: true)
        precondition(legacyUploads == 2)
        let legacyBatch = SlicedPlateStorageRoute(endpoint: compatible.endpoint,
            target: .prusaLink(options.authentication, storage: "/local"))
        let legacyReceipt = try await legacyBatch.upload(source: source, beforeUpload: {}, session: session)
        precondition(legacyReceipt.filename == filename && legacyUploads == 3)
        PrinterFixtureProtocol.handler = { _ in (401, "private fixture details") }
        do { _ = try await compatible.upload(source: source, storage: nil, start: true); preconditionFailure("Failed credentials permitted an upload") }
        catch PrusaLinkError.credentials {}
        print("PASS: PrusaLink saved credential migration, Digest credential scope, direct PUT, filtered storage, job controls and legacy multipart")
    }

    @MainActor
    static func testPrusaConnect() async throws {
        let domain = "OrcaPrusaConnectTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        var keys: [UUID: String] = [:]
        let store = PrinterConnections(defaults: defaults, credentials: PrinterCredentialStore(
            read: { keys[$0] ?? "" }, write: { keys[$0] = $1 }, remove: { keys.removeValue(forKey: $0) }
        ))
        let service = PrusaConnectClient.defaultAddress
        let kind = PrusaConnectClient.kind
        store.save(name: "Workshop MK4", address: service, kind: kind, apiKey: "fixture-key-one")
        store.save(name: "Office CORE One", address: service, kind: kind, apiKey: "fixture-key-two")
        precondition(store.printers.count == 2)
        let first = store.printers[0]
        store.save(name: first.name, address: service, kind: kind, apiKey: "fixture-key-updated")
        precondition(store.printers.count == 2 && store.printers[0].id == first.id)
        let firstKey = try store.apiKey(for: first)
        let secondKey = try store.apiKey(for: store.printers[1])
        precondition(firstKey == "fixture-key-updated" && secondKey == "fixture-key-two")
        let saved = String(decoding: defaults.data(forKey: "orca.ios.printer-connections.v1")!, as: UTF8.self)
        precondition(!saved.contains("fixture-key"))
        precondition(!store.setRemoteRoute(for: first, address: "https://elsewhere.example", enabled: true))
        precondition(PrinterConnection.validatedAddress("http://outside.example", kind: kind) == nil)
        precondition(PrinterConnection.validatedAddress("https://user:secret@example.test", kind: kind) == nil)
        do {
            _ = try PrusaConnectClient.validatedAPIKey("bad\r\nkey")
            preconditionFailure("A multiline API key was accepted")
        } catch PrusaConnectError.credentials {}

        let fixture = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("prusa_connect_fixture.py")
        try await testPrusaConnectLoopback(fixture: fixture)
    }

    @MainActor
    static func testPrusaConnectLoopback(fixture: URL) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Let Python report its bound port over a pipe. A cold interpreter on
        // an Apple runner can outlast a five-second marker-file polling loop.
        enum StartupError: Error { case missingFixture, invalidPort, exited(Int32) }
        guard FileManager.default.isReadableFile(atPath: fixture.path) else { throw StartupError.missingFixture }
        let output = Pipe()
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", fixture.path, directory.appendingPathComponent("stop").path]
        server.standardOutput = output
        try server.run()
        defer {
            _ = FileManager.default.createFile(atPath: directory.appendingPathComponent("stop").path, contents: nil)
            server.waitUntilExit()
        }
        var bytes = Data()
        while let next = try output.fileHandleForReading.read(upToCount: 1), let byte = next.first, byte != 10 {
            bytes.append(byte)
            guard bytes.count <= 5 else { throw StartupError.invalidPort }
        }
        guard server.isRunning else { throw StartupError.exited(server.terminationStatus) }
        guard let port = UInt16(String(decoding: bytes, as: UTF8.self)), port > 0 else { throw StartupError.invalidPort }
        FileHandle.standardError.write(Data("Prusa Connect loopback ready.\n".utf8))

        let key = "fixture-prusa-connect-key"
        let source = directory.appendingPathComponent("Prusa + % #.gcode")
        try Data("; local fixture only\nG90\n; exact upload bytes\n".utf8).write(to: source)
        let folder = "/Workshop jobs/v2/"
        func client(_ service: String) throws -> PrusaConnectClient {
            try PrusaConnectClient(address: "http://127.0.0.1:\(port)/\(service)", apiKey: key, language: "cs-CZ")
        }

        let legacy = try client("legacy")
        let version = try await legacy.connect()
        precondition(version == "OctoPrint 1.10")
        let stored = try await legacy.upload(source: source, folder: folder, action: .store)
        precondition(stored.filename == source.lastPathComponent && stored.message == "Stored by POST" && !stored.warning)
        let queued = try await legacy.upload(source: source, folder: folder, action: .queue)
        precondition(queued.message == "Queued by POST" && !queued.warning)
        let warning = try await legacy.upload(source: source, folder: folder, action: .print)
        precondition(warning.warning && warning.message == "Check the sheet; key ••••")

        let modern = try client("modern")
        let raw = try await modern.upload(source: source, folder: folder, action: .store)
        let rawPrint = try await modern.upload(source: source, folder: folder, action: .print)
        let queuedModern = try await modern.upload(source: source, folder: folder, action: .queue)
        precondition(raw.message == "Stored by PUT" && rawPrint.message == "Started by PUT")
        precondition(queuedModern.message == "Queued by POST")

        do {
            _ = try await client("unauthorized").upload(source: source, folder: folder, action: .print)
            preconditionFailure("A rejected API key permitted upload")
        } catch PrusaConnectError.credentials {}
        do {
            _ = try await client("wrong").connect()
            preconditionFailure("An incompatible host passed the version probe")
        } catch PrusaConnectError.wrongServer {}
        do {
            _ = try await client("redirect").connect()
            preconditionFailure("The API key followed a redirect")
        } catch PrusaConnectError.http(307) {}
        do {
            _ = try await client("rejected").upload(source: source, folder: folder, action: .store)
            preconditionFailure("A rejected upload was shown as completed")
        } catch PrusaConnectError.http(409) {}
        do {
            _ = try await modern.upload(source: source, folder: "../wrong", action: .print)
            preconditionFailure("An invalid upload folder was accepted")
        } catch PrinterFileTransferError.invalidFolder {}
        typealias Batch = SlicedPlateUploadBatch
        let cleanFolder = try PrinterHostHTTP.uploadFolder(folder)
        let legacyBatch = SlicedPlateStorageRoute(endpoint: legacy.endpoint,
            target: .prusaConnect(key: key, folder: cleanFolder, language: "cs-CZ"))
        let legacyReceipt = try await legacyBatch.upload(source: source, beforeUpload: {})
        precondition(legacyReceipt.filename == source.lastPathComponent && legacyReceipt.warning == nil)

        let batchRoute = SlicedPlateStorageRoute(endpoint: try client("batch").endpoint,
            target: .prusaConnect(key: key, folder: cleanFolder, language: "cs-CZ"))
        let plates = try [0, 1, 3, 7].map { index in
            let file = directory.appendingPathComponent("plate_\(index + 1).gcode")
            try Data("; Plate \(index + 1)\nG90\n".utf8).write(to: file)
            return try Batch.Item(id: index, source: file, printerModel: "", gcodeFlavor: "marlin")
        }
        let selection: Set<Int> = [0, 1, 3]
        var outcomes: [Int: Batch.Outcome] = [:]
        let send: (Batch.Item, Batch.Validation) async throws -> Batch.Receipt = { item, validate in
            try await batchRoute.upload(source: item.source, beforeUpload: validate)
        }
        func report(_ item: Batch.Item, _ outcome: Batch.Outcome) {
            outcomes[item.id] = outcome
        }

        let reviewed = Batch.pending(plates, selected: selection, outcomes: outcomes)
        let completed = await Batch.run(reviewed, isCurrent: { true }, upload: send, report: report)
        precondition(completed && outcomes.count == 3)
        precondition(outcomes[0] == .uploaded(.init(filename: "plate_1.gcode", warning: "Check the sheet; key ••••")))
        guard case .failed? = outcomes[1] else { preconditionFailure("The failed batch upload was not reported") }
        precondition(outcomes[3] == .uploaded(.init(filename: "plate_4.gcode")))
        let retry = Batch.pending(plates, selected: selection, outcomes: outcomes)
        precondition(retry.map(\.id) == [1])
        let retried = await Batch.run(retry, isCurrent: { true }, upload: send, report: report)
        precondition(retried && outcomes[1] == .uploaded(.init(filename: "plate_2.gcode")))

        var isCurrent = true
        let stopped = await Batch.run([plates[3]], isCurrent: { isCurrent }, upload: { item, validate in
            try await batchRoute.upload(source: item.source, beforeUpload: {
                isCurrent = false
                try validate()
            })
        }, report: { _, _ in preconditionFailure("A stale review sent a Prusa Connect upload") })
        precondition(!stopped)
        print("PASS: Prusa Connect API key and language, exact streamed PUT and multipart bytes, queue, 202 warning and HTTP failures")
    }

    static func testAstroBox(address: String, key: String) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PrinterFixtureProtocol.self]
        let session = PrinterHostHTTP.makeSession(configuration: config)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            session.invalidateAndCancel()
            PrinterFixtureProtocol.handler = nil
            try? FileManager.default.removeItem(at: directory)
        }
        let source = directory.appendingPathComponent("Selected + #é.gcode")
        let gcode = "; fixture\nG90\n"
        try Data(gcode.utf8).write(to: source)
        let client = try AstroBoxClient(address: address, apiKey: key, session: session)
        var requests: [String] = []
        var versionReply = (200, #"{"api":"0.1","text":"OctoPrint 1.0"}"#)
        var uploadReply = (201, "")
        PrinterFixtureProtocol.handler = { request in
            let url = request.url!
            precondition(url.host == "proxy-fixture.test" && url.scheme == "https" && url.query == nil)
            precondition(request.value(forHTTPHeaderField: "X-Api-Key") == key)
            requests.append(url.path)
            switch (request.httpMethod, url.path) {
            case ("GET", "/astro/api/version"): return versionReply
            case ("POST", "/astro/api/files/local"):
                precondition(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
                return uploadReply
            default: preconditionFailure("Unexpected AstroBox request \(url.path)")
            }
        }
        do { _ = try await client.upload(source: source, start: true); preconditionFailure("Wrong host accepted") }
        catch AstroBoxError.wrongServer {}
        versionReply = (200, #"{"text":"AstroBox"}"#)
        do { _ = try await client.upload(source: source, start: true); preconditionFailure("Malformed host accepted") }
        catch PrinterFileTransferError.invalidResponse {}
        versionReply = (401, "Private fixture key")
        do { _ = try await client.upload(source: source, start: true); preconditionFailure("Rejected key accepted") }
        catch PrinterFileTransferError.http(401) {}
        precondition(requests == Array(repeating: "/astro/api/version", count: 3))

        versionReply = (200, #"{"api":"0.1","text":"AstroBox 1.1"}"#)
        try await client.connect()
        precondition(requests.last == "/astro/api/version")
        for start in [false, true] {
            let folder = start ? "/jobs/print + #é/" : ""
            let upload = try client.prepareUpload(source: source, folder: folder, start: start)
            defer { try? FileManager.default.removeItem(at: upload.url) }
            let body = try String(contentsOf: upload.url, encoding: .utf8)
            precondition(body.contains("name=\"print\"\r\n\r\n\(start ? "true" : "false")\r\n"))
            precondition(body.contains("name=\"path\"\r\n\r\n\(start ? "jobs/print + #é" : "")\r\n"))
            precondition(body.contains("name=\"file\"; filename=\"\(source.lastPathComponent)\""))
            precondition(body.contains(gcode))
            let result = try await client.upload(source: source, folder: folder, start: start)
            precondition(result == source.lastPathComponent)
            precondition(Array(requests.suffix(2)) == ["/astro/api/version", "/astro/api/files/local"])
        }
        uploadReply = (200, #"{"error":"rejected"}"#)
        do { _ = try await client.upload(source: source, start: true); preconditionFailure("Endpoint error was ignored") }
        catch PrinterFileTransferError.invalidResponse {}
        precondition(requests.count == 10)
        uploadReply = (201, "")
        let batchRoute = SlicedPlateStorageRoute(endpoint: client.endpoint,
            target: .astrobox(key: key, folder: "jobs/print + #é"))
        let batchReceipt = try await batchRoute.upload(source: source, beforeUpload: {}, session: session)
        precondition(batchReceipt.filename == source.lastPathComponent && requests.count == 12 &&
                     requests.last == "/astro/api/files/local")
        do {
            _ = try AstroBoxClient(address: address, apiKey: "bad\r\nheader", session: session)
            preconditionFailure("An invalid API key was accepted")
        } catch AstroBoxError.apiKey {}
        let unkeyed = try AstroBoxClient(address: address, apiKey: "", session: session)
        PrinterFixtureProtocol.handler = { request in
            precondition(request.url?.path == "/astro/api/version" && request.value(forHTTPHeaderField: "X-Api-Key") == nil)
            return (200, #"{"api":"0.1"}"#)
        }
        try await unkeyed.connect()
        print("PASS: AstroBox version and credential handshake, destination path, and selected-file print flag")
    }

    static func testFlashAir(address: String) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PrinterFixtureProtocol.self]
        let session = PrinterHostHTTP.makeSession(configuration: config)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            session.invalidateAndCancel()
            PrinterFixtureProtocol.handler = nil
            try? FileManager.default.removeItem(at: directory)
        }
        let source = directory.appendingPathComponent("Flash Air.gcode")
        try Data("; fixture\nG90\n".utf8).write(to: source)
        let client = try FlashAirClient(address: address, session: session)
        let date = ISO8601DateFormatter().date(from: "2026-06-23T21:04:11Z")!
        let utc = TimeZone(secondsFromGMT: 0)!
        precondition(FlashAirClient.timestamp(date, timeZone: utc) == "0x5cd7a885")
        let folder = "jobs/test + &% #é"
        var requests: [String] = []
        var enabled = true
        var rejected: String?
        var expectedDirectory = "/"
        PrinterFixtureProtocol.handler = { request in
            let url = request.url!
            precondition(url.scheme == "http" && url.host == "proxy-fixture.test")
            precondition(request.value(forHTTPHeaderField: "X-Api-Key") == nil)
            precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
            let query = queryItems(url)
            switch (request.httpMethod, url.path) {
            case ("GET", "/flash/command.cgi"):
                precondition(query == ["op": "118"])
                requests.append("probe")
                return (200, enabled ? "1\r\n" : "0\r\n")
            case ("GET", "/flash/upload.cgi") where query["WRITEPROTECT"] != nil:
                precondition(query.count == 2 && query["WRITEPROTECT"] == "ON")
                precondition(query["FTIME"]?.range(of: #"^0x[0-9a-f]{8}$"#, options: .regularExpression) != nil)
                requests.append("protect")
                return (200, rejected == "protect" ? "FAIL" : "SUCCESS")
            case ("GET", "/flash/upload.cgi"):
                precondition(query == ["UPDIR": expectedDirectory])
                if expectedDirectory != "/" { precondition(url.absoluteString.contains("%2B") && url.absoluteString.contains("%26")) }
                requests.append("folder")
                return (200, rejected == "folder" ? "<html><body>NO SUCCESS</body></html>" : "<html><body>SUCCESS</body></html>")
            case ("POST", "/flash/upload.cgi"):
                precondition(query.isEmpty)
                precondition(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
                requests.append("file")
                return (200, rejected == "file" ? "FAIL" : "SUCCESS\r\n")
            default: preconditionFailure("Unexpected FlashAir request \(url.path)")
            }
        }
        try await client.connect()
        precondition(requests == ["probe"])
        do { _ = try await client.upload(source: source, folder: "jobs/../wrong"); preconditionFailure("Invalid folder accepted") }
        catch PrinterFileTransferError.invalidFolder {}
        precondition(requests == ["probe"])
        enabled = false
        do { _ = try await client.upload(source: source); preconditionFailure("Disabled uploads were ignored") }
        catch FlashAirError.uploadDisabled {}
        precondition(requests == ["probe", "probe"])
        enabled = true
        for (step, sequence) in [("protect", ["probe", "protect"]),
                                 ("folder", ["probe", "protect", "folder"]),
                                 ("file", ["probe", "protect", "folder", "file"])] {
            requests = []
            rejected = step
            do { _ = try await client.upload(source: source); preconditionFailure("FlashAir rejection was ignored") }
            catch FlashAirError.rejected {}
            precondition(requests == sequence)
        }
        rejected = nil
        for selectedFolder in ["", folder] {
            requests = []
            expectedDirectory = "/" + selectedFolder
            let filename = try await client.upload(source: source, folder: selectedFolder)
            precondition(filename == source.lastPathComponent)
            precondition(requests == ["probe", "protect", "folder", "file"])
        }
        print("PASS: FlashAir read-only probe, packed timestamp, root and encoded folder, and sequenced upload failure handling")
    }

    static func testSerialHosts(mksAddress: String, esp3dAddress: String) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PrinterFixtureProtocol.self]
        let session = PrinterHostHTTP.makeSession(configuration: config)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            session.invalidateAndCancel()
            PrinterFixtureProtocol.handler = nil
            try? FileManager.default.removeItem(at: directory)
        }
        let source = directory.appendingPathComponent("Sélect + #é.gcode")
        let unsafe = directory.appendingPathComponent("file;different.gcode")
        for url in [source, unsafe] { try Data("; fixture\nG90\n".utf8).write(to: url) }
        let probe = SerialFixtureChannel(["T:19.8\r\no", "K\r\n"])
        let rejected = SerialFixtureChannel(["echo:open failed\nok\n"])
        let disconnected = SerialFixtureChannel(["File selected\r\n"])
        let start = SerialFixtureChannel(["File selected\no", "k\n", "ok\r\n"])
        var channels = [probe, rejected, disconnected, start]
        var waits = 0
        let mks = try SerialPrintHostClient(kind: .mks, address: mksAddress, session: session,
                                            makeConsole: { channels.removeFirst() }, waitForStorage: { waits += 1 })
        let esp3d = try SerialPrintHostClient(kind: .esp3d, address: esp3dAddress, session: session,
                                              makeConsole: { preconditionFailure("ESP3D opened a TCP console") },
                                              waitForStorage: { waits += 1 })
        let shortName = "S_lect__.gco"
        var requests: [String] = []
        var mksReply = (200, #"{"err":0}"#)
        var espUploadReply = (200, "")
        var espSelectReply = (200, "File selected\nok\n")
        PrinterFixtureProtocol.handler = { request in
            let url = request.url!
            let query = queryItems(url)
            precondition(request.value(forHTTPHeaderField: "X-Api-Key") == nil)
            precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
            switch (request.httpMethod, url.path) {
            case ("POST", "/mks/upload"):
                precondition(url.host == "mks-fixture.test" && url.port == 8001)
                precondition(query == ["X-Filename": source.lastPathComponent])
                precondition(url.absoluteString.contains("%2B%20%23"))
                precondition(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
                requests.append("MKS upload")
                return mksReply
            case ("POST", "/esp3d/upload_serial"):
                precondition(url.host == "esp3d-fixture.test" && url.scheme == "https" && query.isEmpty)
                precondition(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=OrcaGCode") == true)
                requests.append("ESP3D upload")
                return espUploadReply
            case ("GET", "/esp3d/command"):
                precondition(url.host == "esp3d-fixture.test" && url.scheme == "https" && query.count == 1)
                switch query["plain"] {
                case "M105": requests.append("M105"); return (200, "ok T:19.8\n")
                case "M23 \(shortName)": requests.append("M23"); return espSelectReply
                case "M24": requests.append("M24"); return (200, "ok\n")
                default: preconditionFailure("Unexpected ESP3D command")
                }
            default: preconditionFailure("Unexpected serial host request \(url.path)")
            }
        }

        try await mks.connect()
        precondition(requests.isEmpty && probe.commands == ["M105\n"] && probe.closed)
        do { _ = try await mks.upload(source: unsafe); preconditionFailure("Unsafe MKS filename accepted") }
        catch PrinterFileTransferError.invalidFile {}
        precondition(requests.isEmpty)
        mksReply = (200, #"{"err":3}"#)
        do { _ = try await mks.upload(source: source); preconditionFailure("MKS rejected upload accepted") }
        catch SerialPrintHostError.rejected {}
        mksReply = (200, "not JSON")
        do { _ = try await mks.upload(source: source); preconditionFailure("Malformed MKS response accepted") }
        catch SerialPrintHostError.invalidReply {}
        mksReply = (200, #"{"err":"0"}"#)
        let mksJob = try await mks.upload(source: source)
        precondition(mksJob.filename == source.lastPathComponent && requests == Array(repeating: "MKS upload", count: 3))
        let wrongMKSHost = try SerialPrintHostClient(kind: .mks, address: "other-fixture.test", session: session,
                                                     makeConsole: { preconditionFailure("Wrong host console opened") })
        do { try await wrongMKSHost.start(mksJob, source: source); preconditionFailure("MKS accepted a different route") }
        catch SerialPrintHostError.wrongJob {}
        do { try await mks.start(mksJob, source: unsafe); preconditionFailure("MKS accepted a changed source") }
        catch SerialPrintHostError.wrongJob {}
        precondition(waits == 0 && channels.count == 3)
        let selection = "M23 \(source.lastPathComponent)\n"
        do { try await mks.start(mksJob, source: source); preconditionFailure("MKS ignored a failed file select") }
        catch SerialPrintHostError.rejected {}
        precondition(rejected.commands == [selection] && rejected.closed)
        do { try await mks.start(mksJob, source: source); preconditionFailure("MKS ignored EOF before acknowledgement") }
        catch SerialPrintHostError.consoleUnavailable {}
        precondition(disconnected.commands == [selection] && disconnected.closed)
        try await mks.start(mksJob, source: source)
        precondition(start.commands == [selection, "M24\n"] && start.closed && waits == 3)

        requests = []
        try await esp3d.connect()
        espUploadReply = (200, "Error: upload failed")
        do { _ = try await esp3d.upload(source: source); preconditionFailure("ESP3D ignored a failed upload") }
        catch SerialPrintHostError.rejected {}
        espUploadReply = (200, "")
        let espJob = try await esp3d.upload(source: source)
        precondition(espJob.filename == shortName && requests == ["M105", "ESP3D upload", "ESP3D upload"])
        let sameRouteMKS = try SerialPrintHostClient(kind: .mks, address: esp3dAddress, session: session,
                                                     makeConsole: { preconditionFailure("Wrong transport opened") })
        do { try await sameRouteMKS.start(espJob, source: source); preconditionFailure("A different host type accepted ESP3D's job") }
        catch SerialPrintHostError.wrongJob {}
        espSelectReply = (200, "echo:open failed\n")
        do { try await esp3d.start(espJob, source: source); preconditionFailure("ESP3D ignored a failed file select") }
        catch SerialPrintHostError.rejected {}
        precondition(requests.last == "M23")
        espSelectReply = (503, "Unavailable")
        do { try await esp3d.start(espJob, source: source); preconditionFailure("ESP3D ignored a failed command request") }
        catch PrinterFileTransferError.http(503) {}
        precondition(Array(requests.suffix(2)) == ["M23", "M23"])
        espSelectReply = (200, "File selected\nok\n")
        try await esp3d.start(espJob, source: source)
        precondition(Array(requests.suffix(2)) == ["M23", "M24"] && waits == 6)
        print("PASS: MKS TCP acknowledgements and raw upload, ESP3D HTTP and 8.3 upload, explicit start and route/source isolation")
    }

    static func queryItems(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.compactMap { item in item.value.map { (item.name, $0) } })
    }

    static func checkUpload(_ request: URLRequest, size: Int) {
        precondition(request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
        precondition(request.value(forHTTPHeaderField: "Content-Length") == String(size))
    }

    static func body(_ request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { throw URLError(.cannotDecodeRawData) }
        stream.open()
        defer { stream.close() }
        var output = Data()
        var bytes = [UInt8](repeating: 0, count: 256)
        while true {
            let count = stream.read(&bytes, maxLength: bytes.count)
            if count == 0 { return output }
            guard count > 0 else { throw URLError(.cannotDecodeRawData) }
            output.append(contentsOf: bytes.prefix(count))
        }
    }
}
