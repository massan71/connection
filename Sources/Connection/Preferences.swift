import FTPCore
import SwiftUI

/// Settings that several places read. The names are what's stored.
enum Prefs {
    static let appearance = "appearance", startFolder = "startFolder", showsHidden = "showsHiddenFiles", compares = "comparesAtLaunch"
    static let opensTransfers = "opensTransfersPanel", clearsFinished = "clearsFinishedTransfers", connections = "newServerConnections"
    static let reopens = "reopensLastConnection", lastConnection = "lastConnection", doubleClick = "doubleClickOnServer"
    static func bool(_ key: String, _ standard: Bool) -> Bool { UserDefaults.standard.object(forKey: key) == nil ? standard : UserDefaults.standard.bool(forKey: key) }
    /// The folder this Mac's side opens in; home if none was chosen or it's gone.
    static var firstFolder: String {
        guard let f = UserDefaults.standard.string(forKey: startFolder), !f.isEmpty else { return NSHomeDirectory() }
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: f, isDirectory: &isFolder) && isFolder.boolValue ? f : NSHomeDirectory()
    }
    static var newServer: Server {
        var s = Server()
        if let n = UserDefaults.standard.object(forKey: connections) as? Int { s.maxConnections = min(max(n, 1), 16) }
        return s
    }
    @MainActor static func applyAppearance() {
        switch UserDefaults.standard.string(forKey: appearance) {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }
}

struct SettingsView: View {
    private enum Page: String, CaseIterable, Identifiable {
        case general, files, transfers, rewind, cloud, macs, proof
        var id: Self { self }
        var name: String { switch self { case .general: "General"; case .files: "Files"; case .transfers: "Transfers"; case .rewind: "Rewind"; case .cloud: "Cloud"; case .macs: "Macs"; case .proof: "Proof" } }
        var symbol: String { switch self { case .general: "switch.2"; case .files: "folder.fill"; case .transfers: "arrow.up.arrow.down.circle.fill"; case .rewind: "clock.arrow.circlepath"; case .cloud: "cloud.fill"; case .macs: "desktopcomputer"; case .proof: "checkmark.seal.fill" } }
        var tone: Tone { switch self { case .general: .gray; case .files: .blue; case .transfers: .orange; case .rewind: .violet; case .cloud: .cyan; case .macs: .pink; case .proof: .gold } }
    }
    @Environment(AppModel.self) private var app
    @State private var page = Page.general
    @AppStorage(Prefs.appearance) private var appearance = "system"
    @AppStorage(BookmarkBar.setting) private var showsBookmarks = true
    @AppStorage(Prefs.reopens) private var reopens = false
    @AppStorage(Prefs.startFolder) private var startFolder = ""
    @AppStorage(Prefs.showsHidden) private var showsHidden = false
    @AppStorage(Prefs.compares) private var compares = false
    @AppStorage(Prefs.doubleClick) private var doubleClick = "edit"
    @AppStorage(TextEditors.setting) private var editor = ""
    @AppStorage(DropZone.setting) private var dropZone = false
    @AppStorage(DropZone.server) private var dropServer = ""
    @AppStorage(DropZone.folder) private var dropFolder = ""
    @AppStorage(Prefs.opensTransfers) private var opensTransfers = true
    @AppStorage(Prefs.clearsFinished) private var clearsFinished = false
    @AppStorage(Prefs.connections) private var connections = 8
    @AppStorage("undoLimitMB") private var limit = 500
    @AppStorage("addressServer") private var address = MacCenter.addressServer
    @AppStorage("timestampAuthority") private var authority = ""
    @State private var fingerprint = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) { ForEach(Page.allCases) { p in Button { page = p } label: { IconLabel(name: p.name, symbol: p.symbol, tone: p.tone, isOn: page == p) }.buttonStyle(.icon(isOn: page == p)).accessibilityAddTraits(page == p ? .isSelected : []) } }
                .frame(maxWidth: .infinity).padding(.vertical, 6).background(.bar)
            Divider()
            VStack(alignment: .leading, spacing: 14) { content }.padding(.vertical, 24).padding(.horizontal, 28).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 640).fixedSize(horizontal: false, vertical: true).navigationTitle(page.name)
        .onChange(of: appearance) { Prefs.applyAppearance() }
        .onAppear { if !app.macs.peers.isEmpty { fingerprint = (try? app.macs.identity().identity.readableFingerprint) ?? "" } }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .general:
            PrefTitle("How Connection looks and starts", "Colors show which connection you’re looking at, in either appearance.")
            PrefRow("Appearance") { Picker("Appearance", selection: $appearance) { Text("Same as this Mac").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark") }.labelsHidden().fixedSize() }
            PrefRow("Bookmarks") { Toggle("Show the bookmark bar", isOn: $showsBookmarks) }
            PrefRow("When it opens", "On the side it was last on. You may be asked for a password.") { Toggle("Open the last connection again", isOn: $reopens) }
        case .files:
            PrefTitle("Working with files", "The first folder and what both sides show apply the next time Connection opens.")
            PrefRow("Double-click on a server", "Edited files are sent back each time you save them, and Rewind keeps the version before.") {
                Picker("Double-click on a server", selection: $doubleClick) { Text("Edits the file").tag("edit"); Text("Copies it to the other side").tag("copy") }.labelsHidden().fixedSize()
            }
            PrefRow("Text and code", "Other files open in their usual app.") {
                Picker("Text and code", selection: $editor) { Text("Automatic").tag(""); ForEach(TextEditors.installed, id: \.id) { Text($0.name).tag($0.id) } }.labelsHidden().fixedSize()
            }
            PrefRow("This Mac opens in") {
                HStack {
                    Text(startFolder.isEmpty ? "Your home folder" : (startFolder as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                    Button("Choose…") { let o = NSOpenPanel(); o.canChooseDirectories = true; o.canChooseFiles = false; if o.runModal() == .OK { startFolder = o.url?.path ?? "" } }.buttonStyle(.soft(.blue))
                    if !startFolder.isEmpty { Button("Use Home") { startFolder = "" }.buttonStyle(.soft(.gray)) }
                }.controlSize(.small)
            }
            PrefRow("Both sides") { VStack(alignment: .leading, spacing: 6) { Toggle("Show hidden files", isOn: $showsHidden); Toggle("Compare the two sides", isOn: $compares) } }
        case .transfers:
            PrefTitle("How files are moved", "FastAdapt finds how many connections are fastest, up to the limit of each server.")
            PrefRow("New servers use") { Stepper("Up to \(connections) connection\(connections == 1 ? "" : "s")", value: $connections, in: 1...16).monospacedDigit() }
            PrefRow("When one starts") { Toggle("Open the Transfers panel", isOn: $opensTransfers) }
            PrefRow("When one is done") { Toggle("Remove it from the list", isOn: $clearsFinished) }
            PrefRow("Menu bar", "Drop files on the icon to send them, even when the window is closed. An empty folder means the one the server starts in.") {
                Toggle("Show the Connection icon", isOn: $dropZone).onChange(of: dropZone) { app.dropZone.update() }
                if dropZone {
                    HStack {
                        Picker("Send to", selection: $dropServer) { Text("Choose a server").tag(""); ForEach(app.servers.filter { $0.kind != .evidence }) { Text($0.title).tag($0.id.uuidString) } }.fixedSize()
                        TextField("Folder", text: $dropFolder, prompt: Text("Folder on the server")).labelsHidden()
                    }
                }
            }
        case .rewind:
            PrefTitle("Going back in time", "Old versions are kept on this Mac for 30 days, up to 5 GB in total. They aren’t encrypted.")
            PrefRow("Keep up to") { HStack { TextField("Keep up to", value: $limit, format: .number.grouping(.never)).labelsHidden().frame(width: 80); Text("MB for each change") } }
            PrefRow("History") {
                Button("Forget All History…", systemImage: "trash") {
                    Task { if await Dialogs.choose("Forget all history?", "Rewind won’t be able to undo anything done until now. This can’t be undone.", ["Forget", "Cancel"], critical: true) == 0 { app.history.clear() } }
                }.buttonStyle(.soft(.red))
            }
        case .cloud:
            PrefTitle("Sign in to cloud services", "These services only let registered apps in. Create an app with each one you use, set its redirect address to \(OAuthAccount.redirectURI), and paste its client ID here.")
            CloudAppFields(name: "Google Drive", group: "google", page: "https://console.cloud.google.com/apis/credentials", secret: true, kind: .googleDrive)
            CloudAppFields(name: "Dropbox", group: "dropbox", page: "https://www.dropbox.com/developers/apps", secret: false, kind: .dropbox)
            CloudAppFields(name: "OneDrive, SharePoint", group: "microsoft", page: "https://entra.microsoft.com/#view/Microsoft_AAD_RegisteredApps", secret: false, kind: .oneDrive)
            CloudAppFields(name: "Box", group: "box", page: "https://app.box.com/developers/console", secret: true, kind: .box)
        case .macs:
            PrefTitle("Direct links between Macs", "Keys are made on each Mac and never leave it.")
            if let p = app.macs.problem { PrefRow("") { Label(p, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Tone.orange.ink) } }
            PrefRow("This Mac’s fingerprint") { Text(fingerprint.isEmpty ? "Made when you first pair a Mac" : fingerprint).font(fingerprint.isEmpty ? .body : .system(.callout, design: .monospaced)).foregroundStyle(fingerprint.isEmpty ? .secondary : .primary).textSelection(.enabled) }
            PrefRow("Address service", "Only when connecting over the internet, this service (Cloudflare’s, unless you change it) is asked which public address your router uses. It learns nothing about your files or the other Mac. Your router may also be asked to let the link through. Changes apply when Connection is reopened.") {
                TextField("Address service", text: $address, prompt: Text("None")).labelsHidden()
            }
        case .proof:
            PrefTitle("Proving when a handover happened", "An outside authority can confirm the time, instead of relying on the Macs’ clocks.")
            PrefRow("Timestamp service", "Only a fingerprint is sent. Enter the address of an RFC 3161 service.") { TextField("Timestamp service", text: $authority, prompt: Text("Off")).labelsHidden() }
        }
    }
}

private let labelWidth: CGFloat = 160
private struct PrefTitle: View {
    let title: String, text: String
    init(_ title: String, _ text: String) { self.title = title; self.text = text }
    var body: some View {
        VStack(alignment: .leading, spacing: 3) { Text(title).font(.title3.bold()); Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }.padding(.leading, labelWidth + 10)
        Divider()
    }
}
private struct PrefRow<Content: View>: View {
    let label: String, note: String?
    let content: Content
    init(_ label: String, _ note: String? = nil, @ViewBuilder content: () -> Content) { self.label = label; self.note = note; self.content = content() }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label.isEmpty ? "" : label + ":").frame(width: labelWidth, alignment: .trailing)
            VStack(alignment: .leading, spacing: 5) { content; if let note { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) } }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
private struct CloudAppFields: View {
    let name: String, group: String, page: String, secret: Bool, kind: ServerKind
    @State private var id = ""
    @State private var key = ""
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            HStack(spacing: 6) { Text(name + ":"); Badge(symbol: kind.symbol, tone: kind.tone, size: 20) }.frame(width: labelWidth, alignment: .trailing)
            VStack(spacing: 6) {
                TextField("\(name) client ID", text: $id, prompt: Text("Client ID")).labelsHidden().onChange(of: id) { UserDefaults.standard.set(id.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "client.\(group)") }
                if secret { SecureField("\(name) client secret", text: $key, prompt: Text("Client secret")).labelsHidden().onChange(of: key) { Keychain.set(.clientSecret, group, key.trimmingCharacters(in: .whitespacesAndNewlines)) } }
            }
            Link("Get one", destination: URL(string: page)!).font(.callout).padding(.top, 2)
        }
        .onAppear { id = UserDefaults.standard.string(forKey: "client.\(group)") ?? ""; if secret { key = Keychain.get(.clientSecret, group) ?? "" } }
    }
}
