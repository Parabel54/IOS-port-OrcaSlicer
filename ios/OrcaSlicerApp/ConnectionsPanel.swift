import SwiftUI
import SafariServices
import WebKit

// Safari handles the hosted account flow and its cookies; no passwords or web tokens
// are copied into the slicer. A portal session is distinct from native preset sync.
struct ConnectionBrowser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

struct PrinterConnectionsPanel: View {
    @ObservedObject var account: OrcaCloudAccount
    @ObservedObject var engine: OrcaEngine
    @ObservedObject var connections: PrinterConnections
    let address: String
    let kind: String
    let apiKey: String
    let serialNumber: String?
    var queueSlug: String? = nil
    var obicoPrinterID: String? = nil
    var printerOSAccount: String? = nil
    var simplyPrintConnectionID: UUID? = nil
    var prusaLink: PrusaLinkConnectionOptions? = nil
    let onOpenPresets: () -> Void
    let onSelect: (PrinterConnection) -> Void
    @State private var name = ""
    @State private var remotePrinter: PrinterConnection?
    @State private var browser: BrowserDestination?

    private struct BrowserDestination: Identifiable {
        let id = UUID()
        let url: URL
    }

    private var printerWebURL: URL? {
        guard kind != "Flashforge TCP" else { return nil }
        if kind == ObicoClient.kind, let obicoPrinterID {
            return ObicoClient.controlURL(address: address, printerID: obicoPrinterID)
        }
        return PrinterConnection.validatedAddress(address, kind: kind)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            CloudAccountPanel(account: account, engine: engine, connections: connections, onOpenPresets: onOpenPresets)
            Button("Open cloud website") {
                browser = BrowserDestination(url: URL(string: "https://cloud.orcaslicer.com")!)
            }
            Divider()
            Text("Saved printers").font(.headline)
            ForEach(connections.printers) { printer in
                HStack {
                    Button { onSelect(printer) } label: {
                        VStack(alignment: .leading) {
                            Text(printer.name)
                            Text("\(printer.kind) · \(printer.connectionAddress)").font(.caption)
                            if let queue = printer.queueSlug { Text("Printer queue: \(queue)").font(.caption) }
                            if let id = printer.obicoPrinterID { Text("Obico printer: \(id)").font(.caption) }
                            if let account = printer.printerOSAccount { Text(account).font(.caption) }
                            if let storage = printer.prusaLink?.storage { Text("Storage: \(storage)").font(.caption) }
                        }
                    }
                    Spacer()
                    Button { remotePrinter = printer } label: { Image(systemName: "network") }
                        .accessibilityLabel(Text("Remote access for \(printer.name)"))
                    Button(role: .destructive) { connections.remove(printer) } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel(Text("Remove saved printer"))
                }
            }
            TextField("Printer name", text: $name)
                .textFieldStyle(.roundedBorder)
            Button("Save current connection") {
                connections.save(name: name, address: address, kind: kind, apiKey: apiKey,
                                 serialNumber: serialNumber, queueSlug: queueSlug, obicoPrinterID: obicoPrinterID,
                                 printerOSAccount: printerOSAccount, simplyPrintConnectionID: simplyPrintConnectionID,
                                 prusaLink: prusaLink)
            }
            if !connections.message.isEmpty {
                Text(connections.message).font(.caption)
            }
            Divider()
            NavigationLink("Post-processing plugins") { NativeProcessingPanel(engine: engine) }
            Button("Open printer web interface") {
                if let url = printerWebURL {
                    browser = BrowserDestination(url: url)
                }
            }
            .disabled(printerWebURL == nil)
        }
        .buttonStyle(.bordered)
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .sheet(item: $browser) { ConnectionBrowser(url: $0.url) }
        .sheet(item: $remotePrinter) { printer in
            RemotePrinterRoutePanel(printer: printer, connections: connections)
        }
    }
}

struct RemotePrinterRoutePanel: View {
    let printer: PrinterConnection
    @ObservedObject var connections: PrinterConnections
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var enabled = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection route") {
                    Text(printer.name)
                    Text("Local: \(printer.address)").font(.caption)
                    TextField("Remote or VPN printer URL", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Toggle("Use remote route", isOn: $enabled)
                }
                Section("Access from other networks") {
                    if printer.kind == "Flashforge TCP" {
                        Text("Enable Tailscale or WireGuard on this device and your home network. Enter the printer’s reachable VPN address, such as tcp://printer.home:8899. An HTTP relay cannot carry this TCP connection.")
                    } else if printer.kind == CrealityPrintClient.kind {
                        Text("Use a direct printer address on your VPN for HTTP uploads and WebSocket starts on port 9999. HTTPS relay routes support upload.")
                    } else if printer.kind == ElegooLinkMode.sdcp.rawValue {
                        Text("Use a direct printer address on your VPN for WebSocket starts on port 3030. HTTPS relay routes support uploads.")
                    } else if printer.kind == SerialPrintHostKind.mks.rawValue {
                        Text("Use an address that reaches both the printer's HTTP server and TCP port 8080, such as its address on your VPN.")
                    } else if printer.kind == SimplyPrintClient.kind {
                        Text("SimplyPrint accounts use the hosted SimplyPrint service.")
                    } else if printer.kind == PrinterOSClient.kind {
                        Text("A saved 3DPrinterOS session uses its original HTTPS service address.")
                    } else if printer.kind == ObicoClient.kind {
                        Text("Use a route with the same scheme, host and port as the saved Obico server.")
                    } else {
                        Text("Use a VPN such as Tailscale or WireGuard on this device and your home network, or enter a reachable HTTPS relay URL. The printer must be reachable through that route.")
                    }
                    Text("Orca Cloud preset sync does not provide a tunnel to LAN printers.")
                    if PrinterConnection.hasCredential(kind: printer.kind) {
                        Text("Your saved printer credentials are also used for the remote route.")
                    }
                }
                if !connections.message.isEmpty { Text(connections.message) }
                Button("Save route") {
                    if connections.setRemoteRoute(for: printer, address: address, enabled: enabled) { dismiss() }
                }
            }.navigationTitle("Remote access")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
                .onAppear { address = printer.remoteAddress ?? ""; enabled = printer.useRemote == true; connections.message = "" }
        }
    }
}

struct ObicoLoginSheet: View {
    let login: ObicoLogin
    let onResult: (Result<String, ObicoError>) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(login.endpoint.absoluteString)
                    .font(.caption)
                    .padding()
                ObicoLoginBrowser(login: login, onResult: onResult)
            }
            .navigationTitle("Sign in to Obico")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

private struct ObicoLoginBrowser: UIViewRepresentable {
    let login: ObicoLogin
    let onResult: (Result<String, ObicoError>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(login: login, onResult: onResult) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: login.authorizationURL))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.navigationDelegate = nil
        webView.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let login: ObicoLogin
        let onResult: (Result<String, ObicoError>) -> Void
        private var completed = false

        init(login: ObicoLogin, onResult: @escaping (Result<String, ObicoError>) -> Void) {
            self.login = login
            self.onResult = onResult
        }

        private func complete(_ result: Result<String, ObicoError>) {
            guard !completed else { return }
            completed = true
            onResult(result)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url, login.acceptsOrigin(url) else {
                decisionHandler(.cancel)
                if action.targetFrame?.isMainFrame != false { complete(.failure(.login)) }
                return
            }
            guard let frame = action.targetFrame else {
                decisionHandler(.cancel)
                return
            }
            if frame.isMainFrame, let result = login.result(for: url) {
                decisionHandler(.cancel)
                complete(result)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            guard let url = response.response.url, login.acceptsOrigin(url) else {
                decisionHandler(.cancel)
                if response.isForMainFrame { complete(.failure(.login)) }
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let url = webView.url, let result = login.result(for: url) { complete(result) }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as? URLError)?.code != .cancelled { complete(.failure(.login)) }
        }
    }
}
