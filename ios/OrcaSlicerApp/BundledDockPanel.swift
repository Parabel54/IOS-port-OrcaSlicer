#if ORCA_BUNDLED_PLUGINS
import SwiftUI
import WebKit

struct DockPlateObject: Codable, Sendable {
    let name: String
    let volumes: Int
    let instances: Int
}

// The bridge only dispatches a reviewed, packaged plugin. The web process never
// supplies a filename, Python module, object snapshot or panel identifier.
private actor DockBridge {
    static let shared = DockBridge()

    struct Request: Encodable, Sendable {
        let action: String
        let panel_id: Int?
        let objects: [DockPlateObject]
        let message: [String: String]?
    }

    struct Reply: Decodable, Sendable {
        let panel_id: Int
        let closed: Bool
        let visible: Bool
        let title: String?
        let html: String?
        let messages: [Message]

        struct Message: Codable, Sendable {
            let command: String
            let objects: [DockPlateObject]?
            let error: String?
        }
    }

    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    func dispatch(_ request: Request) throws -> Reply {
        guard let library = Bundle.main.url(forResource: "OrcaPython", withExtension: nil) else {
            throw Failure(detail: String(localized: "The bundled plugin resources are missing."))
        }
        let input = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        var error = [CChar](repeating: 0, count: 512)
        let response = error.withUnsafeMutableBufferPointer {
            orca_dispatch_bundled_dock_panel(library.path, input, $0.baseAddress, $0.count)
        }
        guard let response else { throw Failure(detail: String(cString: error)) }
        defer { orca_free_plugin_response(response) }
        let data = Data(bytes: response, count: strlen(response))
        let result = try JSONDecoder().decode(Reply.self, from: data)
        guard result.panel_id > 0, request.panel_id == nil || request.panel_id == result.panel_id else {
            throw Failure(detail: String(localized: "The plugin returned an invalid panel."))
        }
        return result
    }
}

@MainActor
struct BundledDockPanel: View {
    let plate: @MainActor () -> [DockPlateObject]?
    let dismiss: @MainActor () -> Void
    @StateObject private var panel = Panel()

    var body: some View {
        NavigationStack {
            Group {
                if let issue = panel.issue {
                    VStack(spacing: 12) {
                        Text(issue)
                        Button("Try again") { open() }
                    }.padding()
                } else if let page = panel.page {
                    DockPage(html: page, panel: panel, plate: plate, dismiss: dismiss)
                } else {
                    ProgressView("Opening plugin…")
                }
            }
            .navigationTitle(panel.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { panel.hide(); dismiss() }
                }
            }
        }
        .onAppear { open() }
        .onDisappear { panel.hide() }
    }

    private func open() {
        panel.issue = nil
        panel.page = nil
        panel.send("open", plate: plate, dismiss: dismiss)
    }

    @MainActor
    fileprivate final class Panel: ObservableObject {
        @Published var title = String(localized: "Plugins")
        @Published var page: String?
        @Published var issue: String?
        private var identifier: Int?
        private var pending: Task<Void, Never>?
        private var hidden = false

        func hide() {
            guard !hidden else { return }
            hidden = true
            // Dismissal can race the first Python import. Wait for the actual ID
            // before asking the desktop capability to keep this panel hidden.
            let previous = pending
            pending = Task { [self] in
                await previous?.value
                guard let identifier else { return }
                _ = try? await DockBridge.shared.dispatch(.init(action: "message", panel_id: identifier,
                                                                objects: [], message: ["command": "hide"]))
            }
        }

        func send(_ action: String, command: String? = nil, web: WKWebView? = nil,
                  plate: @escaping @MainActor () -> [DockPlateObject]?, dismiss: @escaping @MainActor () -> Void) {
            if action == "open" { hidden = false }
            let previous = pending
            pending = Task { [self, weak web] in
                await previous?.value
                guard !hidden, action == "open" || identifier != nil else { return }
                do {
                    let objects: [DockPlateObject]
                    if action == "close" || command == "hide" { objects = [] }
                    else if let snapshot = plate() { objects = snapshot }
                    else { throw DockBridge.Failure(detail: String(localized: "Wait for the current operation to finish.")) }
                    let reply = try await DockBridge.shared.dispatch(.init(action: action,
                        panel_id: action == "open" ? nil : identifier, objects: objects,
                        message: command.map { ["command": $0] }))
                    identifier = reply.closed ? nil : reply.panel_id
                    guard !hidden else { return }
                    guard reply.visible && !reply.closed else {
                        hidden = true
                        dismiss()
                        return
                    }
                    if action == "open" {
                        guard let html = reply.html, !html.isEmpty else {
                            throw DockBridge.Failure(detail: String(localized: "The plugin returned an empty page."))
                        }
                        title = reply.title ?? String(localized: "Plugins")
                        page = html
                    }
                    if let web, !reply.messages.isEmpty {
                        // iOS 18.5 Simulator lacks the Swift WebKit overlay.
                        // Keep delivery ordered on the callback API. Base64 keeps
                        // model names out of the JavaScript syntax entirely.
                        let payload = try JSONEncoder().encode(reply.messages).base64EncodedString()
                        let script = """
                            (() => {
                                const bytes = Uint8Array.from(atob('\(payload)'), c => c.charCodeAt(0));
                                window.orca.deliver(JSON.parse(new TextDecoder().decode(bytes)));
                            })()
                            """
                        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                            web.evaluateJavaScript(script, completionHandler: { _, error in
                                if let error { done.resume(throwing: error) }
                                else { done.resume(returning: ()) }
                            })
                        }
                    }
                } catch {
                    if !hidden { issue = error.localizedDescription }
                }
            }
        }
    }
}

@MainActor
private struct DockPage: UIViewRepresentable {
    let html: String
    let panel: BundledDockPanel.Panel
    let plate: @MainActor () -> [DockPlateObject]?
    let dismiss: @MainActor () -> Void

    // A stable URL identifies the one in-memory response. Never load this
    // URL with a network request or accept a second navigation to it.
    static let documentURL = URL(string: "https://orca-dock.invalid/panel")!

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let scripts = config.userContentController
        scripts.add(context.coordinator, name: "dock")
        scripts.addUserScript(WKUserScript(source: """
            (() => {
              const listeners = [];
              const send = msg => window.webkit.messageHandlers.dock.postMessage(msg);
              window.orca = Object.freeze({
                postMessage: message => send({action:'message', command:message.command}),
                onMessage: fn => listeners.push(fn),
                close: () => send({action:'close'}),
                deliver: messages => messages.forEach(m => listeners.forEach(fn => fn(m)))
              });
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        let header = """
            <!doctype html><html><head>
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
            <style>
              :root { color-scheme:light dark; --orca-muted:GrayText; --orca-fg:CanvasText; --orca-border:GrayText; }
              body { font-family:-apple-system; overflow-wrap:anywhere; }
              button { font:inherit; min-height:44px; padding:0 14px; color:white; background:#007568; border:1px solid; border-radius:9px; }
              table { text-align:left; } th,td { padding:6px; border-bottom:1px solid var(--orca-border); }
              th:not(:first-child) { text-align:right; }
              body .note { display:none; } /* Desktop-only docking instructions */
            </style></head><body>
            """
        view.loadSimulatedRequest(URLRequest(url: Self.documentURL),
                                  responseHTML: header + html + "</body></html>")
        return view
    }

    func updateUIView(_ web: WKWebView, context: Context) { context.coordinator.parent = self }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "dock")
        web.navigationDelegate = nil
        web.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: DockPage
        private var acceptedInitialPage = false
        init(_ parent: DockPage) { self.parent = parent }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let allowed = !acceptedInitialPage && action.targetFrame?.isMainFrame == true &&
                action.navigationType == .other && action.request.url == DockPage.documentURL
            if allowed { acceptedInitialPage = true }
            decisionHandler(allowed ? .allow : .cancel)
            if !allowed && !acceptedInitialPage {
                loadFailed("initial navigation rejected")
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            loadFailed("provisional error " + String((error as NSError).code))
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            loadFailed("navigation error " + String((error as NSError).code))
        }

        private func loadFailed(_ detail: String) {
            // Leave URL strings, document contents and model names out of logs.
            if ProcessInfo.processInfo.environment["ORCA_GRAPHICS_SOURCE"] != nil {
                NSLog("Dock panel %@", detail)
            }
            parent.panel.issue = String(localized: "The plugin page could not load. Try opening it again.")
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard acceptedInitialPage, message.frameInfo.isMainFrame, message.name == "dock",
                  let web = message.webView, message.frameInfo.request.url == DockPage.documentURL,
                  let data = message.body as? [String: String], let action = data["action"] else { return }
            let command = data["command"]
            guard action == "close" || (action == "message" && (command == "refresh" || command == "hide")) else { return }
            parent.panel.send(action, command: command, web: web, plate: parent.plate, dismiss: parent.dismiss)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            parent.panel.issue = String(localized: "The plugin page stopped responding.")
        }
    }
}
#endif
