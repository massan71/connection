import CryptoKit
import Foundation

/// Two Macs meeting through storage both can reach: any server Connection supports.
///
/// They leave each other small sealed files. The storage sees only random-looking names and encrypted contents;
/// it can delay or delete files, which ends the connection, but never read or change them unnoticed.
public actor Mailbox {
    public typealias Opener = @Sendable () async throws -> RemoteSession
    private let make: Opener, folder: String, key: SymmetricKey
    /// "a" or "b": which of the two this Mac is.
    private let me: String, other: String
    private var reader: RemoteSession?, writer: RemoteSession?
    private let writing = Turnstile()
    private var loop: Task<Void, Never>?
    private var lastActive = Date(), idlePause: Double
    private var streams: [String: RelayLink] = [:], finished: Set<String> = [], seen: Set<String> = [], troubled: [String: (since: Date, size: Int64?)] = [:], spoiled: Set<String> = []
    private var answers: [String: CheckedContinuation<Data?, Never>] = [:]
    private var outstanding: [String: Set<Int>] = [:]
    private var onOffer: (@Sendable (_ id: String, _ offer: Data) -> Void)?, onStream: (@Sendable (PeerLink) -> Void)?
    private var isClosed = false, failures = 0
    private static let window = 8, piece = 1 << 20

    /// `folder`: a folder both Macs agreed on. Inside it, a name derived from the key keeps pairs apart.
    public init(_ make: @escaping Opener, folder: String, key: SymmetricKey, isFirst: Bool, idlePause: Double = 8) {
        self.make = make; me = isFirst ? "a" : "b"; other = isFirst ? "b" : "a"; self.idlePause = idlePause
        self.key = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Data("mailbox contents".utf8), outputByteCount: 32)
        let name = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Data("mailbox name".utf8), outputByteCount: 16).withUnsafeBytes { Array($0).hex }
        self.folder = RemotePath.join(folder, "cnx-" + name)
    }
    public func listen(onOffer: (@Sendable (String, Data) -> Void)? = nil, onStream: (@Sendable (PeerLink) -> Void)? = nil) {
        self.onOffer = onOffer; self.onStream = onStream; start()
    }
    public func close() {
        isClosed = true; loop?.cancel(); reader?.cancel(); writer?.cancel()
        streams.values.forEach { $0.fail() }; streams = [:]
        answers.values.forEach { $0.resume(returning: nil) }; answers = [:]
    }

    private func start() { if loop == nil, !isClosed { loop = Task { [weak self] in while let self, !Task.isCancelled, await self.round() {} } } }

    private func readerReady() async throws -> RemoteSession {
        if let r = reader { return r }
        let r = try await make(); _ = try await r.connect()
        try await r.ensureDirectory(folder); reader = r; return r
    }
    private func put(_ name: String, _ d: Data) async throws {
        let sealed = try AES.GCM.seal(d, using: key, authenticating: Data(name.utf8)).combined!
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("connection-\(UUID().uuidString)")
        try sealed.write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        await writing.enter()
        do {
            for attempt in 0... {
                do {
                    if writer == nil { let w = try await make(); _ = try await w.connect(); try await w.ensureDirectory(folder); writer = w }
                    try await writer!.upload(temp, to: RemotePath.join(folder, name)) { _ in }
                    break
                } catch { writer?.cancel(); writer = nil; if attempt == 2 || isClosed { throw error } }
            }
            await writing.leave()
        } catch { await writing.leave(); throw error }
        lastActive = Date()
    }
    private func take(_ name: String, _ size: Int64?, _ r: RemoteSession) async throws -> Data? {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("connection-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try await r.download(RemotePath.join(folder, name), to: temp) { _ in }
        guard let box = try? AES.GCM.SealedBox(combined: Data(contentsOf: temp)), let d = try? AES.GCM.open(box, using: key, authenticating: Data(name.utf8)) else {
            // Perhaps still being written. If it stays unreadable without growing, someone changed it.
            if let t = troubled[name], t.size == size {
                if Date().timeIntervalSince(t.since) > 20 { try? await remove(name, r); troubled[name] = nil; spoiled.insert(name); return Data() }
            } else { troubled[name] = (Date(), size) }
            return nil
        }
        troubled[name] = nil
        try await remove(name, r)
        return d
    }
    private func remove(_ name: String, _ r: RemoteSession) async throws { try await r.delete(RemoteEntry(name: name, kind: .file, size: nil, modified: nil), in: folder) }

    /// Looks once at what the other Mac left.
    private func round() async -> Bool {
        do {
            let r = try await readerReady()
            let before = outstanding, list = try await r.list(folder)
            failures = 0
            let names = Set(list.map(\.name))
            // What the other side has collected makes room for more.
            for (id, numbers) in before {
                let left = numbers.filter { names.contains("\(other)-r-\(id)-\(String(format: "%08d", $0))") }
                outstanding[id]?.subtract(numbers.subtracting(left)); streams[id]?.roomChanged(outstanding[id]?.count ?? 0)
                if outstanding[id]?.isEmpty == true, streams[id] == nil { outstanding[id] = nil }
            }
            var active = false
            for e in list.filter({ $0.name.hasPrefix(me + "-") }).sorted(by: { $0.name < $1.name }) {
                let p = e.name.split(separator: "-").map(String.init)
                guard p.count >= 3 else { continue }
                switch p[1] {
                case "o":
                    guard let onOffer, !seen.contains(p[2]), let d = try await take(e.name, e.size, r) else { continue }
                    active = true; seen.insert(p[2]); if !d.isEmpty { onOffer(p[2], d) }
                case "w": if let c = answers[p[2]], let d = try await take(e.name, e.size, r) { active = true; if answers.removeValue(forKey: p[2]) != nil { c.resume(returning: d) } }
                case "r":
                    guard p.count == 4, let n = Int(p[3]) else { continue }
                    let id = p[2]
                    if finished.contains(id) { try? await remove(e.name, r); continue }
                    if streams[id] == nil {
                        guard n == 0, let onStream, streams.count < 32 else { continue }
                        let s = RelayLink(self, id); streams[id] = s; onStream(s)
                    }
                    guard let s = streams[id], n == s.expected, let d = try await take(e.name, e.size, r) else { continue }
                    active = true; s.expected += 1
                    // Both Macs stop: this one now, the other when it is told, or finds that message altered too.
                    if spoiled.remove(e.name) != nil { s.fail(PeerProblem.broken); Task { await ended(s) }; continue }
                    if d.isEmpty { s.fail(); forget(id) } else { s.arrived(d) }
                default: continue
                }
            }
            // Leftovers of connections that broke off.
            for e in list where Date().timeIntervalSince(e.modified ?? Date()) > 86_400 && !streams.keys.contains(where: e.name.contains) { try? await remove(e.name, r) }
            if active { lastActive = Date() }
        } catch {
            reader?.cancel(); reader = nil; failures += 1
            if failures == 6 { streams.values.forEach { $0.fail() }; streams = [:] }
        }
        let quiet = Date().timeIntervalSince(lastActive), busy = !streams.isEmpty || !answers.isEmpty
        let pause = failures > 0 ? min(30, pow(2, Double(failures))) : quiet < 5 && busy ? 0.15 : busy ? min(2, quiet / 10) : idlePause
        // Cut short when this Mac starts something itself.
        let until = Date() + pause
        while Date() < until, !Task.isCancelled { try? await Task.sleep(nanoseconds: 100_000_000); if pause > 2, failures == 0, !streams.isEmpty || !answers.isEmpty { break } }
        return !isClosed
    }

    // MARK: Finding each other

    /// Leaves an offer and waits for the other Mac's answer; nil when none comes in time.
    public func ask(_ offer: Data, for seconds: Double) async throws -> Data? {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        lastActive = Date(); start()
        try await put("\(other)-o-\(id)", offer)
        let clock = Task { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)); giveUp(id) }
        defer { clock.cancel() }
        return await withCheckedContinuation { answers[id] = $0 }
    }
    private func giveUp(_ id: String) { answers.removeValue(forKey: id)?.resume(returning: nil) }
    public func answer(_ id: String, _ d: Data) async throws { try await put("\(other)-w-\(id)", d) }

    // MARK: Passing data through the storage

    public func open() throws -> PeerLink {
        guard !isClosed else { throw PeerProblem.gone }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(), s = RelayLink(self, id)
        streams[id] = s; lastActive = Date(); start(); return s
    }
    fileprivate func write(_ d: Data, _ s: RelayLink) async throws {
        var at = d.startIndex
        repeat {
            let end = min(at + Self.piece, d.endIndex)
            while (outstanding[s.id]?.count ?? 0) >= Self.window {
                guard streams[s.id] != nil else { throw PeerProblem.gone }
                try await s.waitForRoom(Self.window)
            }
            guard streams[s.id] != nil else { throw PeerProblem.gone }
            let n = s.next; s.next += 1
            try await put("\(other)-r-\(s.id)-\(String(format: "%08d", n))", d[at..<end])
            outstanding[s.id, default: []].insert(n); at = end
        } while at < d.endIndex
    }
    fileprivate func ended(_ s: RelayLink) async {
        guard streams[s.id] != nil else { return }
        forget(s.id); try? await put("\(other)-r-\(s.id)-\(String(format: "%08d", s.next))", Data())
    }
    private func forget(_ id: String) { streams[id] = nil; finished.insert(id) }
}

/// One stream of numbered files in a mailbox.
private final class RelayLink: PeerLink, @unchecked Sendable {
    let id: String
    var expected = 0, next = 0        // used only by the mailbox
    private let box: Mailbox
    private let lock = NSLock()
    private var ready = Data(), failure: RemoteError?, used = 0
    private var reader: CheckedContinuation<Data, Error>?, writer: (Int, CheckedContinuation<Void, Error>)?
    init(_ box: Mailbox, _ id: String) { self.box = box; self.id = id }

    func write(_ data: Data) async throws { if let e = lock.withLock({ failure }) { throw e }; try await box.write(data, self) }
    func read() async throws -> Data {
        try await withCheckedThrowingContinuation { c in
            lock.lock(); defer { lock.unlock() }
            if !ready.isEmpty { let d = ready; ready = Data(); c.resume(returning: d) } else if let failure { c.resume(throwing: failure) } else { reader = c }
        }
    }
    func arrived(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        if let c = reader { reader = nil; c.resume(returning: d) } else { ready.append(d) }
    }
    func roomChanged(_ n: Int) {
        lock.lock(); defer { lock.unlock() }
        used = n; if let (limit, c) = writer, n < limit { writer = nil; c.resume() }
    }
    func waitForRoom(_ limit: Int) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.lock(); defer { lock.unlock() }
            if let failure { c.resume(throwing: failure) } else { used = limit; writer = (limit, c) }
        }
    }
    func fail(_ why: RemoteError = PeerProblem.gone) {
        lock.lock(); defer { lock.unlock() }
        if failure == nil { failure = why }; reader?.resume(throwing: failure!); reader = nil; writer?.1.resume(throwing: failure!); writer = nil
    }
    func close() { fail(); Task { await box.ended(self) } }
}
