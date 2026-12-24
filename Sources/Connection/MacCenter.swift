import AppKit
import FTPCore
import Observation

/// The paired Macs, readable from any thread.
final class MacBook: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Peer] = []
    init() { if let s = Keychain.get(.macs, "paired"), let l = try? JSONDecoder().decode([Peer].self, from: Data(s.utf8)) { list = l } }
    var all: [Peer] { lock.withLock { list } }
    func find(_ id: String) -> Peer? { lock.withLock { list.first { $0.id == id } } }
    @discardableResult
    func change(_ body: (inout [Peer]) -> Void) -> Bool {
        lock.withLock { body(&list); return (try? JSONEncoder().encode(list)).map { Keychain.set(.macs, "paired", String(decoding: $0, as: UTF8.self)) } ?? false }
    }
}

/// This Mac's identity, the Macs it is paired with, and everything that passes between them.
@MainActor @Observable
final class MacCenter {
    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private let folder: URL
    @ObservationIgnored let book = MacBook()
    @ObservationIgnored private var keys: PeerKeys?
    @ObservationIgnored private var host: PeerHost?
    @ObservationIgnored private var connectors: [String: PeerConnector] = [:]
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    private(set) var version = 0
    /// Why other Macs can't reach this one, if so.
    private(set) var problem: String?

    init(_ app: AppModel, folder: URL) {
        self.app = app; self.folder = folder
        if !book.all.isEmpty { Task { await start() } }
        // Every 30 seconds both Macs prove themselves again on every open connection. One failure ends it.
        heartbeat = Task { [weak self] in
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 30_000_000_000); await self?.checkAll() }
        }
    }
    var peers: [Peer] { _ = version; return book.all }
    var isReachable: Bool { host != nil && !book.all.isEmpty }
    static var macName: String { Host.current().localizedName ?? "Mac" }

    func identity() throws -> PeerKeys {
        if let keys { return keys }
        if let s = Keychain.get(.macKeys, "this") {
            // Never silently replaced: every paired Mac would see a different Mac.
            guard let k = try? JSONDecoder().decode(PeerKeys.self, from: Data(s.utf8)) else { throw RemoteError(reason: .local, message: "This Mac’s keys can’t be read from the keychain.") }
            keys = k; return k
        }
        guard book.all.isEmpty else { throw RemoteError(reason: .local, message: "This Mac’s keys are missing from the keychain. Unpair and pair your Macs again.") }
        let k: PeerKeys
        #if DEBUG
        // Test copies can't answer Touch ID.
        k = try PeerKeys.generate(name: ProcessInfo.processInfo.environment["CONNECTION_MAC_NAME"] ?? Self.macName, asks: ProcessInfo.processInfo.environment["CONNECTION_DATA_DIR"] == nil)
        #else
        k = try PeerKeys.generate(name: Self.macName)
        #endif
        guard Keychain.set(.macKeys, "this", String(decoding: try JSONEncoder().encode(k), as: UTF8.self)) else { throw RemoteError(reason: .local, message: "This Mac’s keys couldn’t be saved in the keychain.") }
        keys = k; return k
    }
    private func options(_ log: @escaping @Sendable (LogLine) -> Void = { _ in }) -> PeerNetworkOptions {
        var o = PeerNetworkOptions(addressServer: UserDefaults.standard.string(forKey: "addressServer") ?? Self.addressServer)
        o.torProxy = { await LiveServer.findTor() }; o.onLog = log
        return o
    }
    nonisolated static let addressServer = "stun.cloudflare.com:3478"

    func start() async {
        guard host == nil else { return }
        do {
            let h = PeerHost(keys: try identity(), options: options(), find: { [book] in book.find($0) }) { [weak self] package, peer in
                guard let self else { throw RemoteError(reason: .cancelled, message: "Connection was closed there.") }
                return try await self.receive(package, peer)
            }
            host = h
            try await h.start()
            problem = nil
            for p in book.all { await watch(p) }
        } catch { host = nil; problem = error.localizedDescription }
    }
    func stop() { host?.stop(); host = nil }

    // MARK: Meeting places

    func mailboxOpener(_ id: UUID) throws -> Mailbox.Opener {
        guard let s = app.servers.first(where: { $0.id == id }) else { throw RemoteError(reason: .local, message: "The meeting place was removed from your connections.") }
        let f = try LiveServer.quiet(s)
        return { f.raw() }
    }
    private func watch(_ p: Peer) async {
        guard let host, let keys else { return }
        let box = p.meetingPlace.flatMap { m in (try? mailboxOpener(m.server)).map { p.mailbox($0, folder: m.folder, me: keys.identity) } }
        await host.watch(p, box)
    }

    func connector(_ id: String) throws -> PeerConnector {
        if let c = connectors[id] { return c }
        let keys = try identity()
        let log: @Sendable (LogLine) -> Void = { [weak self] line in Task { @MainActor in self?.app.live.values.first { $0.server.host == id }?.note(line) } }
        let c = PeerConnector(id, keys: keys, options: options(log), find: { [book] in book.find($0) }) { [weak self] p in
            guard let m = p.meetingPlace, let open = try await self?.mailboxOpener(m.server) else { return nil }
            return p.mailbox(open, folder: m.folder, me: keys.identity)
        }
        connectors[id] = c; return c
    }

    private func checkAll() async {
        for l in app.live.values { if let p = l.peer { await check(l, p) } }
    }
    func check(_ l: LiveServer, _ p: PeerSession) async {
        do { try await p.check(); l.security = p.status } catch {
            l.security = nil
            await app.disconnect(l)
            let failed = (error as? RemoteError)?.reason != .network
            if failed { Dialogs.show("Connection to “\(l.server.title)” closed", error.localizedDescription) }
            else { for p in [app.left, app.right] where !p.isOpen { p.error = "“\(l.server.title)”: \(error.localizedDescription)" } }
        }
    }

    // MARK: Pairing

    func pairable() async throws -> (PeerHost, PeerKeys) {
        await start()
        guard let host, let keys else { throw RemoteError(reason: .local, message: problem ?? "This Mac can’t be reached.") }
        return (host, keys)
    }
    func add(_ p: Peer, meeting: Peer.MeetingPlace?) async -> Server {
        var p = p
        p.meetingPlace = meeting
        if let old = book.find(p.id) { p.sharedFolder = old.sharedFolder; p.mayChange = old.mayChange; p.meetingPlace = meeting ?? old.meetingPlace; p.address = old.address }
        let saved = p
        if !book.change({ $0.removeAll { $0.id == saved.id }; $0.append(saved) }) { Dialogs.show("Couldn’t save the pairing", "The keychain didn’t accept it. It lasts until you quit.") }
        version += 1
        if let c = connectors.removeValue(forKey: p.id) { await c.close() }
        var s = app.servers.first { $0.kind == .mac && $0.host == saved.id } ?? Server()
        s.kind = .mac; s.host = saved.id; if s.name.isEmpty { s.name = saved.identity.name }
        app.save(s); await watch(saved)
        return s
    }
    func update(_ p: Peer) async {
        book.change { l in if let i = l.firstIndex(where: { $0.id == p.id }) { l[i] = p } }
        version += 1; await watch(p)
    }
    func forget(_ id: String) {
        book.change { $0.removeAll { $0.id == id } }
        version += 1
        let c = connectors.removeValue(forKey: id), h = host
        if let p = Optional(id), let h { Task { await h.unwatch(p) } }
        Task { await c?.close() }
        if book.all.isEmpty { stop() }
    }

    // MARK: Evidence and handovers

    /// The Anti-Tamper folder on this Mac that keeps received artifacts and the proofs of every handover.
    func evidence() async throws -> AntiTamperSession {
        let s: Server
        if let known = app.servers.first(where: { $0.kind == .evidence }) { s = known } else {
            let url = folder.appendingPathComponent("Evidence")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var new = Server()
            new.name = "Evidence on This Mac"; new.kind = .evidence; new.encryption = .antiTamper; new.encryptedFolder = url.path
            let password = PeerInvitation().text + PeerInvitation().text, disk = LocalSession(useTrash: false)
            let (_, recovery) = try await EncryptedSession.create(on: disk, base: url.path, password: password, antiTamper: true)
            guard Keychain.set(.vault, new.id.uuidString, password) else {
                try? FileManager.default.removeItem(at: url); throw RemoteError(reason: .local, message: "The evidence folder’s password couldn’t be saved in the keychain.")
            }
            app.save(new)
            while await !Dialogs.secret("Recovery key for your evidence", "Artifacts from other Macs, and the proof of each handover, are kept in an encrypted Anti-Tamper folder on this Mac. Its password is in your keychain. Keep this key somewhere else, in case this Mac is lost.", recovery) {}
            s = new
        }
        guard let live = try await app.connect(s), let a = live.antiTamper else { throw RemoteError(reason: .cancelled, message: "The evidence folder wasn’t opened.") }
        return a
    }
    private static func safe(_ s: String) -> String { String(s.map { $0 == "/" || $0 == ":" || $0.isNewline ? "-" : $0 }.prefix(60)) }

    private func keep(_ proof: HandoverProof, in place: String, _ a: AntiTamperSession) async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("connection-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try proof.file().write(to: temp)
        try await a.upload(temp, to: place + "/Proof.json") { _ in }
        // Optional, and never a reason for the handover itself to fail.
        if let t = UserDefaults.standard.string(forKey: "timestampAuthority"), !t.isEmpty, let url = URL(string: t) {
            do { try await TrustedTimestamp.request(proof.digest, from: url).write(to: temp); try await a.upload(temp, to: place + "/Timestamp.tsr") { _ in } }
            catch { Dialogs.show("No trusted timestamp", "The handover is complete and signed, but the timestamp service didn’t confirm it: \(error.localizedDescription)") }
        }
    }

    private func receive(_ package: URL, _ peer: Peer) async throws -> HandoverProof {
        let keys = try identity(), a = try await evidence()
        let known = Set(await a.log.all.filter { $0.action == .received }.compactMap(\.note))
        let o = try await Handover.open(package, keys, from: peer.identity) { !known.contains("Handover \($0)") }
        defer { try? FileManager.default.removeItem(at: o.folder) }
        let m = o.manifest
        NSApp.requestUserAttention(.criticalRequest)
        guard await ArrivalWindow.ask(m, from: peer) else { throw RemoteError(reason: .refused, message: "They were declined.") }
        let day = m.sent.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()), place = "/Received/\(day) \(Self.safe(peer.identity.name)) \(m.id.prefix(8))"
        try await a.ensureDirectory("/Received"); try await a.ensureDirectory(place); try await a.ensureDirectory(place + "/Artifacts")
        for f in m.files {
            var at = place + "/Artifacts"
            for part in f.name.split(separator: "/").dropLast() { at += "/" + part; try await a.ensureDirectory(at) }
            try await a.upload(o.folder.appendingPathComponent(f.name), to: place + "/Artifacts/" + f.name) { _ in }
        }
        let proof = try await Handover.acknowledge(o, keys, from: peer.identity, person: person)
        try await a.record(.received, place, sha256: proof.confirmation?.manifestSHA256, note: "Handover \(m.id)")
        try await keep(proof, in: place, a)
        showEvidence()
        return proof
    }
    /// Checks an exported proof, and says whose keys signed it.
    func checkProof() {
        let o = NSOpenPanel(); o.allowedContentTypes = [.json]; o.message = "Choose a handover’s Proof.json"
        guard o.runModal() == .OK, let u = o.url else { return }
        guard let p = try? JSONDecoder().decode(HandoverProof.self, from: Data(contentsOf: u)), let m = p.contents, let r = p.confirmation else { return Dialogs.show("This isn’t a handover proof", "Choose the Proof.json saved in Evidence.") }
        let problems = p.problems()
        guard problems.isEmpty else { return Dialogs.show("This proof doesn’t hold", problems.joined(separator: "\n")) }
        let me = (try? identity())?.identity.fingerprint
        func who(_ i: PeerIdentity) -> String { "\(i.name) – " + (i.fingerprint == me ? "this Mac" : book.find(i.fingerprint) != nil ? "a Mac you paired with" : "not known here; compare its fingerprint") + "\n\(i.readableFingerprint)" }
        Dialogs.show("Both signatures hold", "From \(who(p.sender))\n\nTo \(who(p.receiver))\n\nSent by \(m.person), \(m.sent.formatted()). Signed for by \(r.person).\n\n" + m.files.prefix(8).map { "\($0.name)\nSHA-256 \($0.sha256)" }.joined(separator: "\n") + (m.files.count > 8 ? "\n… and \(m.files.count - 8) more" : ""))
    }
    private func showEvidence() { Task { for p in [app.left, app.right] where p.live?.server.kind == .evidence { await p.reload() } } }
    var person: String { UserDefaults.standard.string(forKey: "person").flatMap { $0.isEmpty ? nil : $0 } ?? NSFullUserName() }

    func handOver(_ r: HandoverRequest, person: String, note: String) {
        guard let session = r.from.session, let peer = book.find(r.to.host) else { return }
        UserDefaults.standard.set(person, forKey: "person")
        let title = r.items.count == 1 ? "“\(r.items[0].name)”" : "\(r.items.count) items", t = Transfer("Hand over \(title) to \(r.to.title)", "signature", .pink)
        app.begin(t, in: r.from)
        let from = r.from.path, live = r.from.live
        t.task = Task {
            let staging = FileManager.default.temporaryDirectory.appendingPathComponent("connection-\(UUID().uuidString)")
            var package: Handover.Package?
            defer { try? FileManager.default.removeItem(at: staging); if let package { try? FileManager.default.removeItem(at: package.url) } }
            do {
                var files: [(name: String, url: URL)] = [], jobs: [FileJob] = [], queue = r.items.map { ($0, $0.name) }
                while let (e, path) = queue.popLast() {
                    let full = RemotePath.join(from, path)
                    switch e.kind {
                    case .directory: queue += try await session.list(full).map { ($0, path + "/" + $0.name) }
                    case .symlink: throw RemoteError(reason: .refused, message: "“\(path)” is a link. Hand over the original instead.")
                    case .file:
                        let local = live == nil ? URL(fileURLWithPath: full) : staging.appendingPathComponent(path)
                        files.append((path, local)); jobs.append(FileJob(isUpload: false, remote: full, local: local, size: e.size ?? 0))
                    }
                }
                if let live {
                    t.phase = "Fetching"
                    for j in jobs { try FileManager.default.createDirectory(at: j.local.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
                    try await live.pool.run(jobs)
                }
                t.phase = "Connecting"
                let a = try await evidence()
                guard let l = try await app.connect(r.to), let mac = l.peer else { throw RemoteError(reason: .cancelled, message: "Cancelled") }
                t.phase = "Fingerprinting and signing"
                let p = try await Handover.pack(files.sorted { $0.name < $1.name }, identity(), to: peer.identity, person: person, note: note)
                package = p
                t.phase = "Sending sealed"; t.total = p.size
                let proof = try await mac.handOver(p, to: peer.identity, progress: { n in Task { @MainActor in t.update(TransferProgress(bytes: n, files: 0, connections: 1)) } },
                                                   waiting: { Task { @MainActor in if t.state == .running { t.phase = "Waiting for \(r.to.title) to sign"; t.done = t.total; t.speeds = [] } } })
                let m = proof.contents!, place = "/Sent/\(m.sent.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())) \(Self.safe(peer.identity.name)) \(m.id.prefix(8))"
                try await a.ensureDirectory("/Sent"); try await a.ensureDirectory(place)
                try await a.record(.handedOver, place, sha256: proof.confirmation?.manifestSHA256, note: "Handover \(m.id)")
                try await keep(proof, in: place, a)
                showEvidence()
                t.state = .done; t.phase = "Received and signed. Proof saved in Evidence"; app.finished(t)
            } catch {
                let c = (error as? RemoteError)?.reason == .cancelled || error is CancellationError
                t.state = c ? .cancelled : .failed(error.localizedDescription); t.phase = c ? "Cancelled" : "Failed"
            }
            t.connections = 0
        }
    }
}

struct HandoverRequest: Identifiable { let id = UUID(); let items: [RemoteEntry]; let from: Pane; let to: Server }
