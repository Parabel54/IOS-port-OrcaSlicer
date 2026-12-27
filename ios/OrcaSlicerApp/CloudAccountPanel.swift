import SwiftUI

struct CloudAccountPanel: View {
    @ObservedObject var account: OrcaCloudAccount
    @ObservedObject var engine: OrcaEngine
    @ObservedObject var connections: PrinterConnections
    let onOpenPresets: () -> Void
    @State private var email = ""
    @State private var password = ""
    @State private var phone = ""
    @State private var verificationCode = ""
    @State private var organizationDomain = ""
    var body: some View {
        AnyView(VStack(alignment: .leading, spacing: 10) {
            Text("Orca Cloud").font(.headline)
            if account.signedIn {
                Text(account.displayName).font(.subheadline)
                HStack {
                    Button("Sync printers and presets") { Task { await account.sync() } }
                        .disabled(account.busy)
                    Button("Sign out", role: .destructive) { Task { await account.signOut() } }
                }
                Button("Upload local presets to Orca Cloud") {
                    guard let owner = account.ownerID else { return }
                    do {
                        let profiles = try engine.exportLocalCloudProfiles(owner: owner)
                        Task { await account.uploadLocalProfiles(profiles, owner: owner) }
                    } catch { account.message = error.localizedDescription }
                }.disabled(account.busy || engine.sessionBusy || engine.presetsLoading)
                Text("Cloud presets: \(account.profiles.filter { $0.kind == "printer" }.count) printers · \(account.profiles.filter { $0.kind == "filament" }.count) filaments · \(account.profiles.filter { $0.kind == "print" }.count) processes")
                    .font(.caption)
                Button("Open Print Settings for synced presets") {
                    engine.setCompatibleOnly(false)
                    onOpenPresets()
                }
                .disabled(account.busy || engine.sessionBusy || engine.presetsLoading)
                if !account.profileImportMessage.isEmpty { Text(account.profileImportMessage).font(.caption) }
                if let date = account.lastPresetSync {
                    Text("Presets last synced at \(date.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if account.printers.isEmpty, account.lastPrinterSync != nil {
                    Text("No printers are linked to this Orca Cloud account.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(account.printers) { printer in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(printer.name).font(.subheadline.bold())
                        Text(printer.online ? "Online" : "Offline").font(.caption)
                        if let model = printer.model { Text(model).font(.caption) }
                        if let state = printer.jobState { Text(state).font(.caption) }
                        if let role = printer.access_role { Text("Access: \(role)").font(.caption).foregroundStyle(.secondary) }
                        if let local = connections.printers.first(where: { $0.cloudPrinterID == printer.id }) {
                            Text("Local connection: \(local.name)").font(.caption)
                            Button("Unlink local connection") { connections.link(local, toCloudPrinter: nil) }
                        } else if !connections.printers.isEmpty {
                            Menu("Link a saved local connection") {
                                ForEach(connections.printers) { local in
                                    Button(local.name) { connections.link(local, toCloudPrinter: printer.id) }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
                Text("Cloud sync downloads printer, filament and process presets into the slicer as well as linked-printer status. Use Upload local presets to send local presets to this account. Local printer addresses and access codes stay on this device. New cloud printer registration is managed in Orca Cloud.")
                    .font(.caption).foregroundStyle(.secondary)
                pluginSection
            } else if account.needsMFACode || account.pendingPhone != nil {
                verificationForm
            } else {
                loginMethods
            }
            if account.busy { ProgressView(account.signingIn ? "Signing in…" : "Synchronizing…") }
            if account.signingIn || account.needsMFACode || account.pendingPhone != nil { Button("Cancel sign-in") { account.cancelSignIn() } }
            if !account.message.isEmpty { Text(account.message).font(.caption) }
        })
        .task(id: account.signedIn) {
            if !account.signedIn { await account.loadLoginMethods() }
        }
    }

    private var pluginSection: some View {
        DisclosureGroup("Cloud plugins") {
            CloudPluginInventory(account: account, query: "")
        }
    }

    private var loginMethods: AnyView {
        AnyView(VStack(alignment: .leading, spacing: 10) {
            ForEach(account.providers) { provider in
                Button("Sign in with \(provider.name)") {
                    Task { await account.signIn(provider: provider.id) }
                }
            }
            if account.emailEnabled {
                Divider()
                TextField("Email", text: $email)
                    .textContentType(.username)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Password", text: $password).textContentType(.password)
                Button("Sign in with email") {
                    let credential = password
                    password = ""
                    Task { await account.signIn(email: email, password: credential) }
                }
            }
            if account.phoneEnabled {
                Divider()
                TextField("Phone number with country code", text: $phone)
                    .textContentType(.telephoneNumber).keyboardType(.phonePad)
                Button("Send SMS sign-in code") { Task { await account.requestSMS(phone: phone) } }
            }
            if account.ssoEnabled {
                Divider()
                TextField("Organization domain", text: $organizationDomain)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Sign in with organization SSO") { Task { await account.signInSSO(domain: organizationDomain) } }
            }
        }.disabled(account.busy))
    }

    private var verificationForm: AnyView {
        AnyView(VStack(alignment: .leading, spacing: 10) {
            Text(account.needsMFACode ? account.mfaDescription : String(localized: "Enter the code sent to your phone."))
            TextField("Verification code", text: $verificationCode)
                .textContentType(.oneTimeCode).keyboardType(.numberPad)
            Button("Verify and sign in") {
                let code = verificationCode
                verificationCode = ""
                Task { await account.verifyCode(code) }
            }
        }.disabled(account.busy))
    }
}

/// Shared by the account panel and Files. A cloud subscription is independent
/// of the Python capabilities reviewed and packaged with this app.
struct CloudPluginInventory: View {
    @ObservedObject var account: OrcaCloudAccount
    let query: String
    @State private var pluginBrowser: PluginBrowser?

    private struct PluginBrowser: Identifiable {
        let url: URL
        var id: URL { url }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Cloud subscriptions and release notes are available here. Run downloaded plugins on desktop OrcaSlicer.")
                .font(.caption).foregroundStyle(.secondary)
            Button {
                pluginBrowser = PluginBrowser(url: OrcaCloudEndpoints.pluginHub)
            } label: {
                Label("Browse Plugin Hub", systemImage: "safari")
            }
            if !account.signedIn {
                Text("Sign in under Device → Orca Cloud to see your subscriptions.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                inventorySection
            }
        }
        .padding(.vertical, 6)
        .buttonStyle(.borderless)
        .sheet(item: $pluginBrowser) { ConnectionBrowser(url: $0.url) }
    }

    @ViewBuilder private var inventorySection: some View {
        Button {
            Task { await account.loadPlugins() }
        } label: {
            if account.pluginInventory == nil { Text("Load plugin inventory") }
            else { Text("Refresh plugin inventory") }
        }
        .disabled(account.busy)
        if !account.pluginMessage.isEmpty { Text(account.pluginMessage).font(.caption) }
        if let inventory = account.pluginInventory {
            if inventory.isEmpty {
                Text("This account has no owned or subscribed cloud plugins.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let matches = inventory.filter {
                query.isEmpty || [$0.name, $0.version, $0.id].compactMap { $0 }.joined(separator: " ").localizedStandardContains(query)
            }
            if !inventory.isEmpty && matches.isEmpty {
                Text("No matching cloud plugins").font(.caption)
            }
            ForEach(matches) { plugin in
                pluginRow(plugin)
            }
        }
    }

    private func pluginRow(_ plugin: OrcaCloudPlugin) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let name = plugin.name, !name.isEmpty {
                Text(verbatim: name).font(.subheadline.bold())
            } else {
                Text(verbatim: plugin.id).font(.subheadline.bold())
            }
            HStack(spacing: 8) {
                if plugin.isOwned { Text("Owned") }
                if plugin.isSubscribed { Text("Subscribed") }
                if let version = plugin.version, !version.isEmpty { Text("Cloud version \(version)") }
            }
            .font(.caption).foregroundStyle(.secondary)
            switch plugin.availability {
            case .available: Text("Available on Orca Cloud").font(.caption)
            case .notFound: Text("Unavailable on Orca Cloud").font(.caption)
            case .unauthorized: Text("Cloud access denied").font(.caption)
            }
            if let url = plugin.detailsURL {
                Button {
                    pluginBrowser = PluginBrowser(url: url)
                } label: {
                    Label("View on Orca Cloud", systemImage: "safari")
                }
            }
            if let releases = plugin.releases {
                if !releases.isEmpty {
                    DisclosureGroup("Changelog") {
                        ForEach(Array(releases.enumerated()), id: \.offset) { _, release in
                            VStack(alignment: .leading, spacing: 4) {
                                if let version = release.version { Text(verbatim: version).bold() }
                                if let notes = release.changelog { Text(verbatim: notes) }
                            }
                            .font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 4)
                        }
                    }
                } else {
                    Text("No releases in the changelog.").font(.caption).foregroundStyle(.secondary)
                }
            } else if plugin.availability == .available {
                Button("Load changelog") { Task { await account.loadPluginChangelog(plugin.id) } }
                    .disabled(account.busy)
            }
        }
        .padding(.vertical, 6)
    }
}

#if ORCA_BUNDLED_PLUGINS && ORCA_LINKED
struct PluginManagerView: View {
    @ObservedObject var engine: OrcaEngine
    @ObservedObject var account: OrcaCloudAccount
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var showCloud = false

    var body: some View {
        NavigationStack {
            List {
                Picker("Source", selection: $showCloud) {
                    Text("Installed").tag(false)
                    Text("Orca Cloud").tag(true)
                }
                .pickerStyle(.segmented)
                if showCloud {
                    CloudPluginInventory(account: account, query: query.trimmingCharacters(in: .whitespacesAndNewlines))
                } else {
                    let matches = BundledPlugin.allCases.filter { $0.matches(query) }
                    if matches.isEmpty { Text("No matching installed plugins") }
                    ForEach(matches) { plugin in
                        PluginManagerRow(engine: engine, plugin: plugin)
                    }
                    Section {
                        NavigationLink("G-code scripts and Zmod") { NativeProcessingPanel(engine: engine) }
                    } footer: {
                        Text("Enabled plugins apply to new slices on this device. Changes to slicing plugins clear the previous slice. Check Preview before sending a job.")
                    }
                }
            }
            .navigationTitle("Plugins")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search plugins")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct PluginManagerRow: View {
    @ObservedObject var engine: OrcaEngine
    let plugin: BundledPlugin

    var body: some View {
        HStack {
            NavigationLink {
                PluginManagerDetail(engine: engine, plugin: plugin)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: plugin.rawValue).font(.headline)
                    Text("Bundled · \(plugin.version)").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let key = plugin.activationKey {
                PluginActivation(engine: engine, name: plugin.rawValue, key: key)
                    .disabled(!plugin.isInstalled(in: Bundle.main.url(forResource: "OrcaPython", withExtension: nil)))
            } else {
                Text("On demand").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct PluginActivation: View {
    @ObservedObject var engine: OrcaEngine
    let name: String
    @AppStorage private var enabled: Bool

    init(engine: OrcaEngine, name: String, key: String) {
        self.engine = engine
        self.name = name
        _enabled = AppStorage(wrappedValue: false, key)
    }

    var body: some View {
        Toggle(isOn: Binding(get: { enabled }, set: { value in
            guard value != enabled else { return }
            enabled = value
            engine.layerPluginChanged()
        })) {
            Text("Enable \(name)")
        }
        .labelsHidden()
        .accessibilityLabel("Enable \(name)")
        .disabled(engine.sessionBusy || engine.presetsLoading || engine.sliceRunning)
    }
}

private struct PluginManagerDetail: View {
    @ObservedObject var engine: OrcaEngine
    let plugin: BundledPlugin
    @State private var panelOpen = false

    private var available: Bool {
        plugin.isInstalled(in: Bundle.main.url(forResource: "OrcaPython", withExtension: nil))
    }

    var body: some View {
        Form {
            Section("Plugin info") {
                LabeledContent("Source", value: String(localized: "Bundled"))
                LabeledContent("Author", value: plugin.author)
                LabeledContent("Installed version", value: plugin.version)
            }
            if plugin == .dock {
                Section {
                    Button("Run Dock Panel Demo") { panelOpen = true }
                        .disabled(!available || engine.sessionBusy || engine.presetsLoading || engine.sliceRunning)
                    Text("Lists the objects, parts and copies on the active plate. Refresh the panel to read the current plate again.")
                }
            } else {
                BundledPluginControls(engine: engine, selection: plugin)
                    .disabled(!available || engine.sessionBusy || engine.presetsLoading || engine.sliceRunning)
            }
            Section("Permissions") {
                switch plugin {
                case .dock: Text("Reads a snapshot of the active plate. Its web panel cannot browse external pages.")
                case .inset, .fuzzy, .twistify: Text("Changes the sliced contours of every part before walls and infill. The original meshes stay unchanged.")
                case .stamp: Text("Reads the exported G-code and writes a replacement file before sharing or sending.")
                }
            }
            Section("Diagnostics") {
                Text(verbatim: plugin.module).font(.caption.monospaced()).textSelection(.enabled)
                if available {
                    Label("Script and host files found", systemImage: "checkmark.circle")
                } else {
                    Label("Plugin files missing from this build", systemImage: "exclamationmark.triangle")
                }
            }
        }
        .navigationTitle(plugin.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $panelOpen) {
            BundledDockPanel(plate: { engine.pluginPlate() }, dismiss: { panelOpen = false })
        }
    }
}
#endif
