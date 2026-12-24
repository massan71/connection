import FTPCore
import SwiftUI

struct ServerEditor: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State var server: Server
    @State private var password = ""
    @State private var refresh: String?
    @State private var signIn: Task<Void, Never>?
    @State private var problem: String?
    private enum Route: Hashable { case direct, tor, custom }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Type", selection: $server.kind) { ForEach(ServerKind.addable) { Label($0.name, systemImage: $0.symbol).tag($0) } }
                    TextField("Name", text: $server.name, prompt: Text(server.title))
                }
                Section { address }
                Section("Protection") {
                    Picker("Files", selection: $server.encryption) {
                        Text("Stored as they are").tag(Encryption.off); Text("Encrypted on this Mac first").tag(Encryption.on); Text("Encrypted with Anti-Tamper").tag(Encryption.antiTamper)
                    }
                    if server.encryption != .off {
                        TextField("Folder", text: $server.encryptedFolder, prompt: Text("/private"))
                        if server.encryption == .antiTamper { TextField("Your name in the custody log", text: $server.person) }
                        Text(server.encryption == .on ? "File contents and names are encrypted with AES-256. You’ll choose a password when you connect; without it or the recovery key, the files can’t be opened."
                             : "For artifacts that must stay exactly as collected. Items can’t be replaced or deleted from this app, are checked whenever they’re retrieved, and are recorded in a tamper-evident log. Times come from this Mac’s clock.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("Route", selection: route) { Text("Direct").tag(Route.direct); Text("Tor").tag(Route.tor); Text("SOCKS proxy").tag(Route.custom) }
                    if server.proxy != nil {
                        TextField("Proxy address", text: Binding(get: { server.proxy?.host ?? "" }, set: { server.proxy?.host = $0 }))
                        TextField("Proxy port", value: Binding(get: { server.proxy?.port ?? 0 }, set: { server.proxy?.port = $0 }), format: .number.grouping(.never))
                        Text("Tor Browser uses port 9150, the tor service 9050. It has to be running when you connect.").font(.caption).foregroundStyle(.secondary)
                    }
                    if server.isPlain { Label("Without encryption, your password and files can be read on the way.", systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange) }
                }
                Section("Speed") {
                    Stepper("FastAdapt: up to \(server.maxConnections) connections", value: $server.maxConnections, in: 1...16)
                    if let n = server.learned { Text("\(n) worked best last time.").font(.caption).foregroundStyle(.secondary) }
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                if let problem { Text(problem).foregroundStyle(.red).font(.callout).lineLimit(2) }
                Spacer()
                Button("Cancel") { signIn?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(!server.isComplete || !proxyIsValid)
            }.padding()
        }
        .frame(width: 500, height: 620)
        .onAppear { password = Keychain.get(.password, server.id.uuidString) ?? ""; refresh = Keychain.get(.refresh, server.id.uuidString) }
        .onDisappear { signIn?.cancel() }
    }
    private var proxyIsValid: Bool { server.proxy.map { !$0.host.isEmpty && !$0.host.contains(" ") && (1...65_535).contains($0.port) } ?? true }
    private var route: Binding<Route> {
        Binding(get: { server.proxy == nil ? .direct : [.torBrowser, .torService].contains(server.proxy!) ? .tor : .custom },
                set: { server.proxy = $0 == .direct ? nil : $0 == .tor ? .torBrowser : SOCKSProxy(host: "127.0.0.1", port: 1080) })
    }

    @ViewBuilder private var address: some View {
        switch server.kind {
        case .sftp:
            TextField("Server", text: $server.host, prompt: Text("example.com"))
            TextField("Port", value: $server.port, format: .number.grouping(.never), prompt: Text("22"))
            TextField("User", text: $server.user, prompt: Text(NSUserName()))
            SecureField("Password", text: $password, prompt: Text("Leave empty to use your keys or be asked"))
            HStack {
                TextField("Key file", text: $server.identityFile, prompt: Text("From ~/.ssh, automatically"))
                Button("Choose…") {
                    let p = NSOpenPanel(); p.showsHiddenFiles = true; p.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh")
                    if p.runModal() == .OK { server.identityFile = p.url?.path ?? "" }
                }
            }
            start
        case .ftp:
            TextField("Server", text: $server.host, prompt: Text("ftp.example.com"))
            Picker("Encryption", selection: $server.security) { Text("TLS (recommended)").tag(Security.explicitTLS); Text("Implicit TLS").tag(Security.implicitTLS); Text("None").tag(Security.none) }
            TextField("Port", value: $server.port, format: .number.grouping(.never), prompt: Text(String(server.defaultPort)))
            TextField("User", text: $server.user, prompt: Text("Leave empty for anonymous"))
            SecureField("Password", text: $password, prompt: Text("Leave empty to be asked"))
            if server.security != .none { untrusted }
            start
        case .webdav:
            TextField("Address", text: $server.host, prompt: Text("https://cloud.example.com/remote.php/dav/files/me"))
            TextField("User", text: $server.user)
            SecureField("Password", text: $password, prompt: Text("Leave empty to be asked"))
            untrusted
            start
        case .s3:
            Picker("Service", selection: $server.preset) { ForEach(S3Preset.allCases) { Text($0.name).tag($0) } }
                .onChange(of: server.preset) { server.region = server.preset.defaultRegion; server.host = "" }
            if server.preset == .r2 { TextField("Account ID", text: $server.host) }
            if server.preset == .other { TextField("Address", text: $server.host, prompt: Text("https://s3.example.com")) }
            if server.preset != .r2 { TextField("Region", text: $server.region) }
            TextField("Access key", text: $server.user)
            SecureField("Secret key", text: $password, prompt: Text("Leave empty to be asked"))
            TextField("Bucket", text: $server.bucket, prompt: Text("Leave empty to see all"))
        case .azure:
            TextField("Storage account", text: $server.user)
            SecureField("Access key", text: $password, prompt: Text("Leave empty to be asked"))
            TextField("Container", text: $server.bucket, prompt: Text("Leave empty to see all"))
        case .mac, .evidence: EmptyView()
        case .googleDrive, .dropbox, .oneDrive, .sharePoint, .box:
            if server.kind == .sharePoint { TextField("Site address", text: $server.host, prompt: Text("https://company.sharepoint.com/sites/Team")) }
            if CloudApps.client(server.kind.cloud!) == nil {
                Text("\(server.kind.name) needs a client ID before you can sign in. Add it in Settings → Cloud Apps.").foregroundStyle(.secondary)
                SettingsLink { Text("Open Settings…") }
            } else {
                LabeledContent(refresh == nil ? "Not signed in" : "Signed in") {
                    if signIn != nil { ProgressView().controlSize(.small); Button("Stop") { signIn?.cancel() } }
                    else { Button(refresh == nil ? "Sign In…" : "Sign In Again…") { startSignIn() } }
                }
            }
        }
    }
    private var untrusted: some View {
        Toggle("Allow untrusted certificates", isOn: $server.allowUntrusted).help("Only for servers you know: this turns off the check that you’ve reached the right one.")
    }
    private var start: some View { TextField("Start in folder", text: $server.startPath, prompt: Text("Where the server puts you")) }

    private func startSignIn() {
        guard let provider = server.kind.cloud, let client = CloudApps.client(provider) else { return }
        problem = nil
        let proxy = server.proxy
        signIn = Task {
            do { refresh = try await OAuthAccount.signIn(provider, client: client, proxy: proxy) { url in Task { @MainActor in NSWorkspace.shared.open(url) } } }
            catch let e as RemoteError where e.reason == .cancelled {} catch { problem = error.localizedDescription }
            signIn = nil
        }
    }
    private func save() {
        var s = server
        for key in [\Server.host, \.user, \.bucket, \.region] { s[keyPath: key] = s[keyPath: key].trimmingCharacters(in: .whitespacesAndNewlines) }
        if s.encryption != .off { s.encryptedFolder = RemotePath.normalize(s.encryptedFolder) }
        if let old = app.servers.first(where: { $0.id == s.id }), old.host != s.host || old.proxy != s.proxy || old.security != s.security { s.plainAccepted = false; s.learned = nil }
        guard Keychain.set(.password, s.id.uuidString, password), Keychain.set(.refresh, s.id.uuidString, refresh) else { problem = "Couldn’t save the password in your keychain."; return }
        app.save(s); dismiss()
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @AppStorage("undoLimitMB") private var limit = 500
    var body: some View {
        TabView {
            Form {
                TextField("Keep up to this many MB per change", value: $limit, format: .number.grouping(.never))
                Text("Old versions are kept on this Mac for 30 days, up to 5 GB in total. They aren’t encrypted.").font(.caption).foregroundStyle(.secondary)
                Button("Forget All History…") {
                    Task { if await Dialogs.choose("Forget all history?", "Rewind won’t be able to undo anything done until now. This can’t be undone.", ["Forget", "Cancel"], critical: true) == 0 { app.history.clear() } }
                }
            }.formStyle(.grouped).tabItem { Label("Rewind", systemImage: "clock.arrow.circlepath") }
            Form {
                Text("These services only let registered apps in. Create an app with each one you use, set its redirect address to \(OAuthAccount.redirectURI), and paste its client ID here.").font(.callout).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                CloudAppFields(name: "Google Drive", group: "google", page: "https://console.cloud.google.com/apis/credentials", secret: true)
                CloudAppFields(name: "Dropbox", group: "dropbox", page: "https://www.dropbox.com/developers/apps", secret: false)
                CloudAppFields(name: "OneDrive and SharePoint", group: "microsoft", page: "https://entra.microsoft.com/#view/Microsoft_AAD_RegisteredApps", secret: false)
                CloudAppFields(name: "Box", group: "box", page: "https://app.box.com/developers/console", secret: true)
            }.formStyle(.grouped).tabItem { Label("Cloud Apps", systemImage: "cloud") }
            MacSettings().tabItem { Label("Macs", systemImage: "desktopcomputer") }
        }.frame(width: 540, height: 480)
    }
}
private struct CloudAppFields: View {
    let name: String, group: String, page: String, secret: Bool
    @State private var id = ""
    @State private var key = ""
    var body: some View {
        Section {
            TextField("Client ID", text: $id).onChange(of: id) { UserDefaults.standard.set(id.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "client.\(group)") }
            if secret { SecureField("Client secret", text: $key).onChange(of: key) { Keychain.set(.clientSecret, group, key.trimmingCharacters(in: .whitespacesAndNewlines)) } }
        } header: { HStack { Text(name); Spacer(); Link("Get one", destination: URL(string: page)!).font(.callout) } }
        .onAppear { id = UserDefaults.standard.string(forKey: "client.\(group)") ?? ""; if secret { key = Keychain.get(.clientSecret, group) ?? "" } }
    }
}
