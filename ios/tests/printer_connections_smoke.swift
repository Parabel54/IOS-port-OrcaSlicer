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
        let withTCP = PrinterConnections(defaults: defaults, credentials: credentials)
        precondition(withTCP.printers == store.printers)
        let corrupt = Data("invalid json".utf8)
        defaults.set(corrupt, forKey: "orca.ios.printer-connections.v1")
        let damaged = PrinterConnections(defaults: defaults, credentials: credentials)
        damaged.save(name: "Replacement", address: "http://printer.local", kind: "Moonraker", apiKey: "")
        precondition(defaults.data(forKey: "orca.ios.printer-connections.v1") == corrupt)
        print("PASS: multiple printers, credential isolation, reload, update, removal, failed writes, URL validation and corrupt storage")
        try await testDuet(address: remoteDuet.connectionAddress, password: duetKey)
        try await testRepetier(address: remoteRepetier.connectionAddress, apiKey: remoteRepetierKey)
        try await testPrintHostTransfers()
        try await testPrusaLink(address: remotePrusa.connectionAddress, options: restoredOptions)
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
        reply = (201, #"{"result":{"item":{"path":"selected folder/Server + #.gcode","root":"gcodes"}}}"#)
        let uploaded = try await moonraker.send(source: source, start: false)
        precondition(uploaded == remotePath && starts.isEmpty)
        let started = try await moonraker.send(source: source, start: true)
        precondition(started == remotePath && starts == [remotePath])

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
        let storageList = #"{"storage_list":[{"name":"USB drive","path":"/usb","available":true,"free_space":"512000"},{"name":"SD card","path":"/sdcard","ro":true},{"path":"/offline","available":false},{"path":"/full","available":true,"free_space":0},{"path":"/../wrong","available":true}]}"#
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
        PrinterFixtureProtocol.handler = { _ in (401, "private fixture details") }
        do { _ = try await compatible.upload(source: source, storage: nil, start: true); preconditionFailure("Failed credentials permitted an upload") }
        catch PrusaLinkError.credentials {}
        print("PASS: PrusaLink saved credential migration, Digest credential scope, direct PUT, filtered storage, job controls and legacy multipart")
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
