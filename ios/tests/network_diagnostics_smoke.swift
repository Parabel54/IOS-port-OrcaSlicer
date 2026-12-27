import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private struct SmokeFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func check(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) throws {
    if !condition() { throw SmokeFailure(message: "line \(line): \(message)") }
}

@main
struct NetworkDiagnosticsSmoke {
    @MainActor
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("Network diagnostics fixture failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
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
        guard let port = UInt16(String(decoding: portLine, as: UTF8.self)),
              let base = URL(string: "http://127.0.0.1:\(port)"),
              let saved = URL(string: base.absoluteString + "/token-path?key=fixture-secret#private-fragment"),
              let origin = NetworkDiagnosticTarget.origin(saved) else { throw SmokeFailure(message: "Invalid fixture address") }
        try check(origin.absoluteString == base.absoluteString + "/", "probe removes path, query and fragment")
        try check(NetworkDiagnosticTarget.origin(URL(string: "http://secret:password@127.0.0.1")!) == nil,
                  "reject credentials in an endpoint")
        let target = NetworkDiagnosticTarget(title: "Personal printer name", route: .primary, transport: .http(origin))
        let remote = NetworkDiagnosticTarget(title: "Private VPN profile", route: .remote,
                                             transport: .http(base.appendingPathComponent("redirect")))
        let tcp = NetworkDiagnosticTarget(title: "Private TCP profile", route: .remote,
                                          transport: .tcp(host: "127.0.0.1", port: port))
        let localResult = await NetworkDiagnostics.run(target)
        let remoteResult = await NetworkDiagnostics.run(remote)
        let tcpResult = await NetworkDiagnostics.run(tcp)
        try check(localResult.outcome == .http(401), "an authentication response establishes HTTP reachability")
        try check(remoteResult.outcome == .http(307), "redirect target is never probed")
        try check(localResult.elapsedMilliseconds >= 0 && remoteResult.elapsedMilliseconds >= 0, "captures elapsed time")
        #if canImport(Network)
        try check(tcpResult.outcome == .tcpConnected, "real loopback TCP reaches the listening port")
        #else
        try check(tcpResult.outcome == .unsupported, "platform without Network reports unavailable transport")
        #endif

        let slow = NetworkDiagnosticTarget(title: "Slow host", route: .publicSite,
                                           transport: .http(base.appendingPathComponent("timeout")))
        let timed = await NetworkDiagnostics.run(slow, timeout: 1)
        try check(timed.outcome == .timeout, "bounded HTTP wait")
        let cancellation = Task {
            try? await Task.sleep(for: .seconds(1))
            return await NetworkDiagnostics.run(slow)
        }
        cancellation.cancel()
        let cancelled = await cancellation.value
        try check(cancelled.outcome == .cancelled, "propagates cancellation")

        let report = NetworkDiagnostics.redactedReport(version: "2.5.4", revision: "abc123", system: "18.1.0",
                                                        rows: [(target, localResult), (remote, remoteResult), (tcp, tcpResult)])
        let forbidden = ["Personal printer name", "Private VPN profile", "Private TCP profile", "127.0.0.1",
                         "token-path", "fixture-secret", "private-fragment", target.id.uuidString, String(port)]
        try check(forbidden.allSatisfy { !report.contains($0) }, "report does not expose endpoints, names, IDs or secrets")
        try check(report.contains("[primary, HTTP] HTTP 401") && report.contains("[remote, HTTP] HTTP 307"),
                  "report preserves useful route and status information")
        let (data, _) = try await URLSession.shared.data(from: base.appendingPathComponent("fixture-state"))
        let seen = try JSONDecoder().decode([String].self, from: data)
        try check(seen == ["/", "/redirect", "/timeout"], "only selected unauthenticated HEAD checks reached the peer")
        print("PASS: network diagnostics reachability, redirects, deadlines, cancellation and report redaction")
    }
}
