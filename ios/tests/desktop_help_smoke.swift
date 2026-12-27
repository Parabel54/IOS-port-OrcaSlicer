import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
struct DesktopHelpSmoke {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(description: message) }
    }

    @MainActor
    static func main() async {
        do {
            guard CommandLine.arguments.count == 3 else { throw Failure(description: "Expected fixture and hints.ini paths") }
            try checkCatalog(at: CommandLine.arguments[2])
            try await checkBuilds(server: CommandLine.arguments[1])
            print("PASS: desktop tips and iOS build checks")
        } catch {
            FileHandle.standardError.write(Data("Desktop Help fixture failed: \(error)\n".utf8))
            exit(1)
        }
    }

    static func checkCatalog(at path: String) throws {
        let source = try String(contentsOfFile: path, encoding: .utf8)
        let tips = DesktopTip.catalog(from: source)
        let sectionCount = source.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("[hint:") }.count
        try expect(tips.count == sectionCount && tips.count > 30, "The complete desktop catalog must parse")
        try expect(tips.first?.documentation?.host == "www.orcaslicer.com", "First tip lost its documentation link")
        try expect(tips.first { $0.id == "STEP" }?.body.contains("\n") == true, "Tip paragraph break was lost")
        let faceTip = tips.first { $0.id == "Lay on Face" }
        try expect(faceTip?.body.contains("\"Place on face\" function or press the F key") == true, "Tip escaped quotes or emphasis rendered incorrectly")
        try expect(tips.allSatisfy { !$0.body.contains("<b>") }, "Tip emphasis leaked markup")
        try expect(DesktopTip.wrapped(-1, count: tips.count) == tips.count - 1, "Previous tip should wrap")
        try expect(DesktopTip.wrapped(tips.count, count: tips.count) == 0, "Next tip should wrap")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 0)
        let tomorrow = start.addingTimeInterval(86_400)
        try expect(DesktopTip.dailyIndex(count: tips.count, on: start, calendar: calendar) == 0, "Epoch tip drift")
        try expect(DesktopTip.dailyIndex(count: tips.count, on: tomorrow, calendar: calendar) == 1, "Tip should rotate by day")
        let broken = "[hint:Bad link]\ntext = Title\\nBody\ndocumentation_link = https://www.orcaslicer.com.example/wiki/item"
        try expect(DesktopTip.catalog(from: broken).first?.documentation == nil, "Accepted an unrecognized help destination")
    }

    @MainActor
    static func checkBuilds(server: String) async throws {
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", server]
        process.standardOutput = output
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        var portData = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), let first = byte.first, first != 10 {
            portData.append(first)
            if portData.count > 5 { throw Failure(description: "Unexpected fixture port output") }
        }
        guard let port = Int(String(decoding: portData, as: UTF8.self)),
              let origin = URL(string: "http://127.0.0.1:\(port)") else {
            throw Failure(description: "Fixture did not provide a loopback port")
        }

        let installed = String(repeating: "a", count: 40)
        let branch = "ios/modernization"
        try expect(PortBuildSource(repository: "port/..", branch: branch, revision: installed) == nil, "Repository path must be valid")
        try expect(PortBuildSource(repository: "port/newer", branch: "../tag", revision: installed) == nil, "Branch path must be valid")
        try expect(PortBuildSource(repository: "port/newer", branch: branch, revision: "abc123") == nil, "Short revisions are ambiguous")

        let client = PortBuildUpdateClient(api: origin)
        let expected: [(String, PortBuildUpdate.Relation)] = [
            ("newer", .newer), ("same", .same), ("ahead", .installedAhead),
            ("diverged", .diverged), ("no-build", .noBuild),
        ]
        for (project, relation) in expected {
            let source = PortBuildSource(repository: "port/\(project)", branch: branch, revision: installed)!
            let checked = try await client.check(source)
            try expect(checked.relation == relation, "Unexpected revision comparison for \(project)")
            let path = project == "no-build" ? "actions/workflows/ios-engine.yml" : "actions/runs/731"
            try expect(checked.details.absoluteString == "https://github.com/port/\(project)/\(path)", "Unexpected GitHub link: \(checked.details)")
        }
        for project in ["malformed", "inconsistent", "redirect", "rate"] {
            let source = PortBuildSource(repository: "port/\(project)", branch: branch, revision: installed)!
            do {
                _ = try await client.check(source)
                throw Failure(description: "Accepted \(project) response")
            } catch let error as PortBuildUpdateError {
                switch (project, error) {
                case ("malformed", .invalidResponse), ("inconsistent", .invalidResponse),
                     ("redirect", .status(302)), ("rate", .rateLimit): break
                default: throw Failure(description: "Incorrect failure for \(project): \(error)")
                }
            }
        }

        process.terminate()
        process.waitUntilExit()
        let source = PortBuildSource(repository: "port/newer", branch: branch, revision: installed)!
        do {
            _ = try await client.check(source)
            throw Failure(description: "Unexpected success with server offline")
        } catch PortBuildUpdateError.unavailable {}
    }
}
