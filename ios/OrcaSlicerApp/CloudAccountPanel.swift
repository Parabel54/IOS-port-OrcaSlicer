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
    @State private var pluginBrowser: PluginBrowser?

    private struct PluginBrowser: Identifiable {
        let url: URL
        var id: URL { url }
    }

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
                    do {
                        let profiles = try engine.exportLocalCloudProfiles()
                        Task { await account.uploadLocalProfiles(profiles) }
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
        .sheet(item: $pluginBrowser) { ConnectionBrowser(url: $0.url) }
        .task(id: account.signedIn) {
            if !account.signedIn { await account.loadLoginMethods() }
        }
    }

    private var pluginSection: some View {
        DisclosureGroup("Cloud plugins") {
            VStack(alignment: .leading, spacing: 10) {
                Group {
                    #if ORCA_BUNDLED_PLUGINS
                    Text("Run Dock Panel Demo from the Files menu. Configure Inset Every Slice and G-code Stamp in Process. Downloaded cloud plugins still require desktop OrcaSlicer.")
                    #else
                    Text("Configure native G-code post-processing in Process. Cloud plugins still require desktop OrcaSlicer.")
                    #endif
                }
                .font(.caption).foregroundStyle(.secondary)
                Button {
                    pluginBrowser = PluginBrowser(url: OrcaCloudEndpoints.pluginHub)
                } label: {
                    Label("Browse Plugin Hub", systemImage: "safari")
                }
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
                    ForEach(inventory) { plugin in
                        pluginRow(plugin)
                    }
                }
            }
            .padding(.vertical, 6)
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
