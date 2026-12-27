import CryptoKit
import UIKit
#if ORCA_BUNDLED_PLUGINS
import SwiftUI
import WebKit
#endif

// A simulator-only harness for the SceneKit renderer and bundled plugin bridges.
@main
@MainActor
final class PreviewSmokeApp: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private var started = false
    private var phase = "launch"

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        writeReceipt([:], diagnostics: [:], completed: false)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        guard !started else { return }
        started = true
        // Finish UIKit's launch transaction before loading Python and compiling shaders.
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            await runChecks()
        }
    }

    private func runChecks() async {
        var diagnostics: [String: String] = [:]
        let layeredSnapshot = ProcessInfo.processInfo.environment["ORCA_GRAPHICS_SOURCE"].map { _ in
            FileManager.default.temporaryDirectory.appendingPathComponent("layered-beads.png")
        }
        let checks: [(String, () -> Bool)] = [
            ("bundled_plugin", NativePostProcessing.bundledPluginSmokeTest),
            ("camera", { PlateSceneView.cameraSmokeTest(includePreview: false, includePaint: false,
                onFailure: { diagnostics["camera"] = $0 }) }),
            ("painted_filaments_gpu", PlateSceneView.filamentPaintSmokeTest),
            ("collision_volume_overlay", PlateSceneView.collisionVolumeSmokeTest),
            ("imex_toolhead_overlay", PlateSceneView.imexToolheadSmokeTest),
            ("realistic_view", PlateSceneView.realisticViewSmokeTest),
            ("realistic_toolpaths", GCodePathGeometry.realisticToolpathsSmokeTest),
            ("progressive_ranges", GCodePathGeometry.progressiveCursorSmokeTest),
            ("progressive_gpu", GCodePathGeometry.progressiveGPUSmokeTest),
            ("layered_beads_gpu", { GCodePathGeometry.layeredBeadGPUSmokeTest(snapshotURL: layeredSnapshot) }),
            ("preview_geometry", { GCodePathGeometry.previewSmokeTest(includeProgressive: false,
                onFailure: { diagnostics["preview_geometry"] = $0 }) }),
            ("toolpath_obj_selection", {
                do { return try ToolpathOBJSelectionSmoke.run() }
                catch { diagnostics["toolpath_obj_selection"] = error.localizedDescription; return false }
            })
        ]
        var results: [String: Bool] = [:]
        for (name, check) in checks {
            phase = name
            writeReceipt(results, diagnostics: diagnostics, completed: false)
            results[name] = autoreleasepool { check() }
            NSLog("%@: %@", results[name] == true ? "PASS" : "FAIL", name)
            writeReceipt(results, diagnostics: diagnostics, completed: false)
            // Let SceneKit flush deferred resources between expensive snapshots.
            try? await Task.sleep(for: .milliseconds(35))
        }
        phase = "scene_benchmark"
        writeReceipt(results, diagnostics: diagnostics, completed: false)
        results["scene_benchmark"] = await sceneBenchmarkSmokeTest()
        NSLog("scene_benchmark: %@", results["scene_benchmark"] == true ? "PASS" : "FAIL")
        writeReceipt(results, diagnostics: diagnostics, completed: false)
        #if ORCA_BUNDLED_PLUGINS
        phase = "bundled_dock_panel"
        writeReceipt(results, diagnostics: diagnostics, completed: false)
        let dockFailure = await bundledDockPanelFailure()
        diagnostics["bundled_dock_panel"] = dockFailure
        results["bundled_dock_panel"] = dockFailure == nil
        NSLog("%@: bundled_dock_panel", dockFailure == nil ? "PASS" : "FAIL")
        phase = "bundled_fuzzy_slices"
        writeReceipt(results, diagnostics: diagnostics, completed: false)
        let fuzzyFailure = bundledFuzzySlicesFailure()
        diagnostics["bundled_fuzzy_slices"] = fuzzyFailure
        results["bundled_fuzzy_slices"] = fuzzyFailure == nil
        if let fuzzyFailure {
            NSLog("FAIL: bundled_fuzzy_slices: %@", fuzzyFailure)
        } else {
            NSLog("PASS: bundled_fuzzy_slices")
        }
        #endif
        writeReceipt(results, diagnostics: diagnostics, completed: true)
    }

    #if ORCA_BUNDLED_PLUGINS
    private func bundledFuzzySlicesFailure() -> String? {
        guard let library = Bundle.main.url(forResource: "OrcaPython", withExtension: nil) else {
            return "Missing bundled Python resources"
        }
        var error = [CChar](repeating: 0, count: 2048)
        let result = error.withUnsafeMutableBufferPointer { buffer in
            orca_test_bundled_fuzzy(library.path, buffer.baseAddress, buffer.count)
        }
        guard result != 0 else { return nil }
        let detail = String(cString: error)
        return detail.isEmpty ? "Fuzzy Slices fixture failed without a Python diagnostic" : detail
    }

    private func bundledDockPanelFailure() async -> String? {
        guard let window, let previous = window.rootViewController else { return "Missing smoke test window" }
        let initial = DockPlateObject(name: "Spool 東京 🐋 <img>", volumes: 3, instances: 2)
        let updated = DockPlateObject(name: "Updated plate", volumes: 1, instances: 5)
        var plate = [initial]
        var dismissed = false
        let hosting = UIHostingController(rootView: BundledDockPanel(plate: { plate }, dismiss: { dismissed = true }))
        window.rootViewController = hosting
        defer { window.rootViewController = previous }

        // Mounting the SwiftUI panel can consume most of a cold simulator's
        // startup time. Give WebKit its own deadline once its view is on screen.
        guard let webView = await waitForDockValue(until: .now + .seconds(30), poll: {
            let web = dockWebView(in: hosting.view)
            return web?.window === window ? web : nil
        }) else {
            return "No WKWebView attached to the dock panel window within 30 seconds"
        }
        if let failure = await dockRowsFailure(in: webView, expecting: initial, until: .now + .seconds(45)) {
            return "Initial page refresh: \(failure)"
        }

        plate = [updated]
        webView.evaluateJavaScript("document.getElementById('refresh').click()", completionHandler: nil)
        if let failure = await dockRowsFailure(in: webView, expecting: updated, until: .now + .seconds(8)) {
            return "Refresh button: \(failure)"
        }

        webView.evaluateJavaScript("document.getElementById('close').click()", completionHandler: nil)
        guard await waitForDockValue(until: .now + .seconds(5), poll: { dismissed ? true : nil }) != nil else {
            return "The plugin's Close button did not dismiss the panel"
        }
        return nil
    }

    private func dockWebView(in view: UIView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        for subview in view.subviews {
            if let webView = dockWebView(in: subview) { return webView }
        }
        return nil
    }

    private struct DockSnapshot: Decodable {
        let documentURL: String
        let readyState: String
        let headings: [String]
        let rows: [[String]]
        let containsImage: Bool
    }

    private func dockRowsFailure(in webView: WKWebView, expecting object: DockPlateObject,
                                 until deadline: ContinuousClock.Instant) async -> String? {
        let script = """
            JSON.stringify({
                documentURL: document.location.href,
                readyState: document.readyState,
                childCount: document.body?.childElementCount ?? 0,
                headings: Array.from(document.querySelectorAll('thead th'), cell => cell.textContent),
                rows: Array.from(document.querySelectorAll('#rows tr'), row =>
                    Array.from(row.cells, cell => cell.textContent)),
                containsImage: document.querySelector('#rows img') !== null,
                status: document.getElementById('status')?.textContent ?? ''
            })
            """
        let columns = ["Name", "Parts", "Copies"]
        let rows = [[object.name, String(object.volumes), String(object.instances)]]
        var pending = false
        var lastResult: String?
        var matched = false
        let success = await waitForDockValue(until: deadline) {
            if matched { return true }
            // Keep polling bounded if WebKit never replies and avoid queueing duplicate reads.
            if !pending && !webView.isLoading {
                pending = true
                webView.evaluateJavaScript(script) { result, error in
                    pending = false
                    let response = result as? String ?? error?.localizedDescription ?? "Missing page data"
                    lastResult = response
                    if let page = try? JSONDecoder().decode(DockSnapshot.self, from: Data(response.utf8)) {
                        matched = page.documentURL == "https://orca-dock.invalid/panel" &&
                            page.readyState == "complete" && page.headings == columns &&
                            page.rows == rows && !page.containsImage
                    }
                }
            }
            return nil
        }
        guard success == nil && !matched else { return nil }
        let detail = lastResult ?? (pending ? "No JavaScript response" : "No DOM probe completed")
        return "\(detail) (attached: \(webView.window != nil), loading: \(webView.isLoading), progress: \(webView.estimatedProgress))"
    }

    private func waitForDockValue<Value>(until deadline: ContinuousClock.Instant, poll: () -> Value?) async -> Value? {
        while .now < deadline {
            if let value = poll() { return value }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }
    #endif

    private func writeReceipt(_ results: [String: Bool], diagnostics: [String: String], completed: Bool) {
        var receipt: [String: Any] = [
            "source": ProcessInfo.processInfo.environment["ORCA_GRAPHICS_SOURCE"] ?? "unknown",
            "phase": completed ? "finished" : phase,
            "tests": results, "diagnostics": diagnostics, "completed": completed,
            "passed": completed && results.values.allSatisfy { $0 },
            "scope": "SceneKit camera, geometry, GPU, and the bundled G-code Stamp, Dock Panel Demo, and Fuzzy Slices plugins."
        ]
        do {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("preview-renderer.json")
            if completed, let bytes = try? Data(contentsOf: file.deletingLastPathComponent().appendingPathComponent("layered-beads.png")) {
                receipt["frameSHA256"] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            }
            if completed {
                let names = ["prepare-xray.png", "outline-clear.png", "outline-left.png", "outline-right.png", "painted-filaments.png", "cursor-half.png", "cursor-full.png"]
                var frames: [String: String] = [:]
                for name in names {
                    let url = file.deletingLastPathComponent().appendingPathComponent(name)
                    if let data = try? Data(contentsOf: url) {
                        frames[name] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    }
                }
                receipt["fixtures"] = frames
            }
            try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
        } catch { NSLog("Cannot write graphics test receipt: %@", error.localizedDescription) }
    }
}
