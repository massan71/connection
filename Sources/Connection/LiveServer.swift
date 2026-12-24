import AppKit
import FTPCore
import Observation

/// Everything needed to open another connection to a server, from any thread.
struct SessionFactory: Sendable {
    let server: Server
    let password: String
    let account: OAuthAccount?
    let questions: SSHQuestions
    var keys: VaultKeys?
    var custody: CustodyLog?
    var connector: PeerConnector?
    let log: @Sendable (LogLine) -> Void

    var ssh: SSHEndpoint {
        var e = SSHEndpoint(host: server.host, port: server.port ?? 22, user: server.user, identityFile: server.identityFile.isEmpty ? nil : server.identityFile)
        e.proxy = server.proxy
        #if DEBUG
        // Test copies leave the real list of known servers alone.
        if let d = ProcessInfo.processInfo.environment["CONNECTION_DATA_DIR"] { e.extraOptions = ["UserKnownHostsFile=\(d)/known_hosts"] }
        #endif
        return e
    }
    /// The server itself, without encryption on top.
    func raw() -> RemoteSession {
        switch server.kind {
        case .sftp: return SFTPSession(ssh, answer: { [questions] in questions.answer($0) }, onLog: log)
        case .ftp:
            var e = Endpoint(host: server.host, port: server.port ?? server.defaultPort, user: server.user, password: password,
                             security: server.security, allowUntrustedCertificate: server.allowUntrusted)
            e.proxy = server.proxy
            return FTPSession(e, onLog: log)
        case .webdav:
            var e = WebDAVEndpoint(url: server.address!, user: server.user, password: password, allowUntrustedCertificate: server.allowUntrusted)
            e.proxy = server.proxy
            return WebDAVSession(e, onLog: log)
        case .s3:
            var e = S3Endpoint(url: server.address!, region: server.region, accessKey: server.user, secretKey: password, bucket: server.bucket)
            e.proxy = server.proxy
            return S3Session(e, onLog: log)
        case .azure:
            var e = AzureEndpoint(account: server.user, key: password, container: server.bucket)
            e.proxy = server.proxy
            return AzureSession(e, onLog: log)
        case .googleDrive: return GoogleDriveSession(account!, onLog: log)
        case .dropbox: return DropboxSession(account!, onLog: log)
        case .oneDrive: return OneDriveSession(account!, onLog: log)
        case .sharePoint: return SharePointSession(account!, site: server.address!, onLog: log)
        case .box: return BoxSession(account!, onLog: log)
        case .mac: return PeerSession(connector!, onLog: log)
        case .evidence: return LocalSession(useTrash: false)
        }
    }
    func make() -> RemoteSession {
        guard let keys else { return raw() }
        let vault = EncryptedSession(raw(), base: server.encryptedFolder, keys: keys)
        guard let custody else { return vault }
        return AntiTamperSession(vault, log: custody)
    }
}

@MainActor @Observable
final class LiveServer: Identifiable {
    struct Line: Identifiable { let id: Int; let line: LogLine }
    let id = UUID()
    private(set) var server: Server
    let factory: SessionFactory
    let session: RemoteSession
    let pool: FastAdapt
    let home: String
    private(set) var log: [Line] = []
    private(set) var mounts: [String: MountServer] = [:]   // by folder
    @ObservationIgnored private let sink: LogSink

    var isAntiTamper: Bool { factory.custody != nil }
    var antiTamper: AntiTamperSession? { session as? AntiTamperSession }
    var place: String { server.place }
    var peer: PeerSession? { session as? PeerSession }
    /// How the link to a paired Mac was last proven; refreshed regularly.
    var security: PeerStatus?

    private init(_ server: Server, _ factory: SessionFactory, _ session: RemoteSession, _ home: String, _ sink: LogSink, onLearn: @escaping @Sendable (Int) -> Void) {
        self.server = server; self.factory = factory; self.session = session; self.home = home; self.sink = sink
        pool = FastAdapt(limit: server.maxConnections, learned: server.learned, make: { factory.make() }, onLearn: onLearn)
        sink.live = self
    }

    func note(_ l: LogLine) { add(l) }
    fileprivate func add(_ l: LogLine) {
        log.append(Line(id: (log.last?.id ?? 0) + 1, line: l))
        if log.count > 2_000 { log.removeFirst(500) }
    }

    /// Asks whatever needs asking, then signs in. nil: the user backed out.
    static func open(_ original: Server, app: AppModel) async throws -> LiveServer? {
        var server = original
        if server.isPlain, !server.plainAccepted, server.proxy == nil {
            guard let decided = await decidePlain(server) else { return nil }
            server = decided; app.save(server)
        }
        let account: OAuthAccount? = try server.kind.cloud.map { provider in
            guard let client = CloudApps.client(provider) else {
                throw RemoteError(reason: .login, message: "\(server.kind.name) needs a client ID first. Add it in Preferences → Cloud.")
            }
            guard let token = Keychain.get(.refresh, server.id.uuidString) else {
                throw RemoteError(reason: .login, message: "Sign in to \(server.kind.name) first: edit this connection and choose Sign In.")
            }
            let key = server.id.uuidString
            return OAuthAccount(provider: provider, client: client, refreshToken: token, proxy: server.proxy) { Keychain.set(.refresh, key, $0) }
        }
        var password = Keychain.get(.password, server.id.uuidString)
        if password == nil, server.kind.cloud == nil, ![.sftp, .mac, .evidence].contains(server.kind), !(server.kind == .ftp && server.user.isEmpty) {
            password = await Dialogs.ask("Password for “\(server.title)”", server.user, secure: true, button: "Connect")
            if password == nil { return nil }
        }
        let sink = LogSink()
        var factory = SessionFactory(server: server, password: password ?? "", account: account,
                                     questions: SSHQuestions(server: server.title, saved: password, usesKey: !server.identityFile.isEmpty),
                                     log: { line in sink.add(line) })
        if server.kind == .mac { factory.connector = try app.macs.connector(server.host) }
        if server.encryption != .off {
            let raw = factory.raw()
            _ = try await raw.connect()
            defer { raw.cancel() }
            guard let keys = try await unlock(server, raw) else { return nil }
            factory.keys = keys
            if keys.isAntiTamper {
                factory.custody = custody(server, keys)
            } else if server.encryption == .antiTamper {
                throw RemoteError(reason: .refused, message: "This folder is encrypted, but without Anti-Tamper. Choose “Encrypted” for it, or pick another folder.")
            }
        }
        let session = factory.make()
        var home = try await session.connect()
        if !server.startPath.isEmpty, server.encryption == .off { home = RemotePath.normalize(server.startPath) }
        let id = server.id
        return LiveServer(server, factory, session, home, sink) { n in Task { @MainActor in app.learned(n, for: id) } }
    }

    /// For meeting places: opens a server without asking anything.
    static func quiet(_ server: Server, asks: Bool = true) throws -> SessionFactory {
        let account: OAuthAccount? = try server.kind.cloud.map { p in
            guard let c = CloudApps.client(p), let t = Keychain.get(.refresh, server.id.uuidString) else { throw RemoteError(reason: .login, message: "Sign in to “\(server.title)” first.") }
            let key = server.id.uuidString
            return OAuthAccount(provider: p, client: c, refreshToken: t, proxy: server.proxy) { Keychain.set(.refresh, key, $0) }
        }
        let password = Keychain.get(.password, server.id.uuidString)
        if server.isPlain, !server.plainAccepted, server.proxy == nil { throw RemoteError(reason: .refused, message: "Connect to “\(server.title)” once, to decide about its unencrypted connection.") }
        return SessionFactory(server: server, password: password ?? "", account: account, questions: SSHQuestions(server: server.title, saved: password, usesKey: !server.identityFile.isEmpty, asks: asks), log: { _ in })
    }

    /// For Watchtower and Live Folders: connects with what's saved, and fails rather than asking.
    static func background(_ server: Server, app: AppModel) async throws -> LiveServer {
        var factory = try quiet(server, asks: false)
        if server.kind.cloud == nil, server.kind != .sftp, Keychain.get(.password, server.id.uuidString) == nil, !(server.kind == .ftp && server.user.isEmpty) {
            throw RemoteError(reason: .login, message: "Its password isn’t saved. Connect to “\(server.title)”, or save the password in its settings.")
        }
        if server.encryption != .off {
            guard let saved = Keychain.get(.vault, server.id.uuidString) else { throw RemoteError(reason: .login, message: "Its encrypted folder is locked. Connect to “\(server.title)” to unlock it.") }
            let raw = factory.raw()
            _ = try await raw.connect()
            defer { raw.cancel() }
            let keys = try await EncryptedSession.unlock(on: raw, base: server.encryptedFolder, secret: saved)
            factory.keys = keys
            if keys.isAntiTamper { factory.custody = custody(server, keys) }
        }
        let session = factory.make(), home = try await session.connect(), id = server.id
        return LiveServer(server, factory, session, home, LogSink()) { n in Task { @MainActor in app.learned(n, for: id) } }
    }
    private static func custody(_ server: Server, _ keys: VaultKeys) -> CustodyLog {
        let memory = "custody." + server.place
        return CustodyLog(keys: keys, person: server.person, remembered: Set(UserDefaults.standard.stringArray(forKey: memory) ?? [])) { UserDefaults.standard.set(Array($0), forKey: memory) }
    }


    private static func unlock(_ server: Server, _ raw: RemoteSession) async throws -> VaultKeys? {
        let folder = server.encryptedFolder
        let here: [RemoteEntry]
        do { here = try await raw.list(folder) } catch let e as RemoteError where e.reason == .refused {
            // A folder that was set up before must not quietly be replaced by a new, empty one.
            guard Keychain.get(.vault, server.id.uuidString) == nil else { throw RemoteError(reason: .refused, message: "The encrypted folder “\(folder)” isn’t there any more, or can’t be opened: \(e.message)") }
            guard await Dialogs.choose("Create “\((folder as NSString).lastPathComponent)” on “\(server.title)”?", "The folder for encrypted files, “\(folder)”, doesn’t seem to exist there yet.", ["Create", "Cancel"]) == 0 else { return nil }
            try await raw.ensureDirectory(folder); here = []
        }
        if here.contains(where: { $0.name == EncryptedSession.vaultFile }) {
            if let saved = Keychain.get(.vault, server.id.uuidString), let keys = try? await EncryptedSession.unlock(on: raw, base: folder, secret: saved) { return keys }
            var text = "Enter the folder’s password, or its recovery key."
            while let typed = await Dialogs.ask("Unlock “\(server.title)”", text, secure: true, button: "Unlock") {
                do { return try await EncryptedSession.unlock(on: raw, base: folder, secret: typed) }
                catch let e as RemoteError where e.reason == .login { text = e.message }
            }
            return nil
        }
        let guarded = server.encryption == .antiTamper
        guard let password = await Dialogs.newPassword(guarded ? "Set up an Anti-Tamper folder" : "Set up an encrypted folder",
            "Files and names in “\(folder)” will be encrypted on this Mac before they’re uploaded (AES-256). Without this password or the recovery key, nobody can open them, including you."
            + (here.isEmpty ? "" : "\n\nThe \(here.count) items already there stay as they are and won’t be shown.")
            + (guarded ? "\n\nItems can’t be replaced, renamed or deleted from this app, and every one is logged with its SHA-256 fingerprint." : "\n\nRewind keeps old versions on this Mac unencrypted.")) else { return nil }
        let (keys, recovery) = try await EncryptedSession.create(on: raw, base: folder, password: password, antiTamper: guarded)
        while await !Dialogs.secret("Your recovery key", "Keep this somewhere safe, apart from this Mac. It’s the only way in if the password is lost, and it won’t be shown again.", recovery) {}
        return keys
    }

    private static func decidePlain(_ server: Server) async -> Server? {
        var s = server
        let choice = await Dialogs.choose("Encrypt the connection to “\(server.title)”?",
            "As it’s set up, your password and files would travel in the clear, where others on the network could read them.\n\nTor hides where you connect from, but the last stretch to this server would still be readable.",
            ["Use Encryption", "Go Through Tor", "Continue Unencrypted", "Cancel"])
        switch choice {
        case 0:
            if s.kind == .ftp { s.security = .explicitTLS } else { s.host = s.host.replacingOccurrences(of: "http://", with: "https://") }
        case 1:
            guard let tor = await findTor() else {
                Dialogs.show("Tor isn’t running", "Open Tor Browser, or start the tor service, and connect again."); return nil
            }
            s.proxy = tor; s.plainAccepted = true
        case 2: s.plainAccepted = true
        default: return nil
        }
        return s
    }
    static func findTor() async -> SOCKSProxy? {
        for p in [SOCKSProxy.torBrowser, .torService] {
            let open = await Task.detached { () -> Bool in
                let fd = socket(AF_INET, SOCK_STREAM, 0); defer { Darwin.close(fd) }
                var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(p.port).bigEndian; a.sin_addr.s_addr = inet_addr(p.host)
                return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
            }.value
            if open { return p }
        }
        return nil
    }

    // MARK: Finder

    func mount(_ folder: String, history: History, limit: Int64) async throws {
        if let old = mounts[folder]?.mountPoint { NSWorkspace.shared.open(URL(fileURLWithPath: old)); return }
        let session = factory.make(), name = folder == "/" ? server.title : (folder as NSString).lastPathComponent
        _ = try await session.connect()
        let m = try MountServer(.init(session: session, root: folder, name: name, history: history, place: place, undoLimit: limit) { [pool] in try await pool.run($0) })
        do { NSWorkspace.shared.open(URL(fileURLWithPath: try await m.mount())) } catch { try? await m.unmount(); throw error }
        mounts[folder] = m
    }
    func eject(_ folder: String) async throws { try await mounts[folder]?.unmount(); mounts[folder] = nil }

    /// Returns false if a drive is still in use.
    func close() async -> Bool {
        for (folder, m) in mounts { do { try await m.unmount(); mounts[folder] = nil } catch { return false } }
        session.cancel(); await pool.close()
        return true
    }
}

private final class LogSink: @unchecked Sendable {
    @MainActor weak var live: LiveServer?
    nonisolated init() {}
    nonisolated func add(_ l: LogLine) { DispatchQueue.main.async { MainActor.assumeIsolated { self.live?.add(l) } } }
}
