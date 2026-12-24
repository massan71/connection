import Foundation

struct PeerRequest: Codable {
    var op: String
    var path: String?, to: String?, token: String?
    var offset: Int64?, length: Int?, size: Int64?
    var stamp: String?
    var isFolder: Bool?
}
struct PeerReply: Codable {
    struct Entry: Codable { var name: String; var kind: Int; var size: Int64?; var modified: Double? }
    var error: String?
    var entries: [Entry]?
    var token: String?, stamp: String?
    var mayChange: Bool?
    var isPending: Bool?
}
enum PeerMessage {
    static func encode<T: Encodable>(_ head: T, _ body: Data = Data()) throws -> Data {
        let h = try JSONEncoder().encode(head)
        return UInt32(h.count).bytes + h + body
    }
    static func decode<T: Decodable>(_ type: T.Type, _ d: Data) throws -> (T, Data) {
        guard d.count >= 4 else { throw PeerProblem.broken }
        let n = d.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard d.count >= 4 + n, let h = try? JSONDecoder().decode(T.self, from: d.dropFirst(4).prefix(n)) else { throw PeerProblem.broken }
        return (h, d.dropFirst(4 + n))
    }
}

/// Lets one task in at a time, in order.
actor Turnstile {
    private var busy = false, waiting: [CheckedContinuation<Void, Never>] = []
    func enter() async { if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true } }
    func leave() { if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() } }
}

/// Runs `body`; when it takes too long, `expire` must make it fail.
func withDeadline<T: Sendable>(_ seconds: Double, expire: @escaping @Sendable () -> Void, _ body: () async throws -> T) async throws -> T {
    let clock = Task { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)); expire() }
    defer { clock.cancel() }
    return try await body()
}

public struct PeerStatus: Sendable, Equatable {
    public var route: PeerRoute
    public var lastProof: Date
    public var proofs: Int
    public var isPostQuantum: Bool
}

/// A paired Mac's shared folder, behind the same interface as any server.
public final class PeerSession: SegmentedSession, @unchecked Sendable {
    /// Both Macs prove themselves again this often, with new encryption keys.
    static let proofInterval = 30.0
    static let proofBytes: Int64 = 1 << 30

    private let connector: PeerConnector
    private let onLog: @Sendable (LogLine) -> Void
    private let turn = Turnstile()
    private let lock = NSLock()
    private var channel: SecureChannel?, route = PeerRoute.sameNetwork, proofs = 0, cancelled = false
    private var pieceSize = 256 << 10

    public init(_ connector: PeerConnector, onLog: @escaping @Sendable (LogLine) -> Void = { _ in }) { self.connector = connector; self.onLog = onLog }

    public var status: PeerStatus? {
        lock.withLock { channel.map { PeerStatus(route: route, lastProof: $0.proven, proofs: proofs, isPostQuantum: $0.isPostQuantum) } }
    }
    public func cancel() { lock.withLock { cancelled = true; return channel }?.link.close() }
    private func drop() { lock.withLock { let c = channel; channel = nil; return c }?.link.close() }

    private func ready() async throws -> SecureChannel {
        if lock.withLock({ cancelled }) { throw RemoteError(reason: .cancelled, message: "Cancelled") }
        if let c = lock.withLock({ channel }) { return c }
        let (c, r) = try await connector.open()
        guard lock.withLock({ if !cancelled { channel = c; route = r; proofs += 1 }; return !cancelled }) else { c.link.close(); throw RemoteError(reason: .cancelled, message: "Cancelled") }
        onLog(LogLine(outgoing: false, text: "Connected (\(r.name)). Identity proven, AES-256-GCM\(c.isPostQuantum ? " with post-quantum keys" : "")."))
        return c
    }
    private func renew(_ c: SecureChannel) async throws {
        try await c.send(PeerMessage.encode(PeerRequest(op: "renew")))
        try await c.prove(connector.keys, isCaller: true, find: connector.find, expected: connector.id)
        lock.withLock { proofs += 1 }
        onLog(LogLine(outgoing: false, text: "Identity proven again, new keys in use."))
    }

    private func call(_ r: PeerRequest, _ body: Data = Data(), repeatable: Bool = false, progress: ((Int) -> Void)? = nil) async throws -> (PeerReply, Data) {
        await turn.enter()
        do {
            var tries = 0
            while true {
                do {
                    let c = try await ready()
                    let result = try await withTaskCancellationHandler {
                        try await withDeadline(connector.patience(lock.withLock { route }), expire: { c.link.close() }) {
                            if Date().timeIntervalSince(c.proven) > Self.proofInterval || c.bytesSinceProof > Self.proofBytes { try await renew(c) }
                            try await c.send(PeerMessage.encode(r, body))
                            return try await PeerMessage.decode(PeerReply.self, c.receive(progress: progress))
                        }
                    } onCancel: { c.link.close() }
                    if let e = result.0.error { throw RemoteError(reason: .refused, message: e) }
                    await turn.leave()
                    return result
                } catch let e as RemoteError where e.reason == .refused { throw e }
                catch {
                    drop()
                    if Task.isCancelled { throw RemoteError(reason: .cancelled, message: "Cancelled") }
                    // A link that went quiet, e.g. while a Mac slept, is replaced. Failed identity checks never are.
                    guard repeatable, tries == 0, (error as? RemoteError)?.reason == .network, !lock.withLock({ cancelled }) else { throw error }
                    tries += 1
                }
            }
        } catch { await turn.leave(); throw error }
    }

    /// Proves both identities right now. The app calls this regularly while a connection is open.
    public func check() async throws {
        await turn.enter()
        do {
            let c = try await ready()
            try await withDeadline(connector.patience(lock.withLock { route }), expire: { c.link.close() }) { try await renew(c) }
            await turn.leave()
        } catch { drop(); await turn.leave(); throw error }
    }

    public func connect() async throws -> String { _ = try await call(.init(op: "hello"), repeatable: true); return "/" }
    public func mayChange() async throws -> Bool { try await call(.init(op: "hello"), repeatable: true).0.mayChange ?? false }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        // Large folders arrive in the reply's body.
        let (_, body) = try await call(.init(op: "list", path: directory), repeatable: true)
        guard let list = try? JSONDecoder().decode([PeerReply.Entry].self, from: body) else { throw PeerProblem.broken }
        return list.filter { !$0.name.isEmpty && !$0.name.contains("/") && $0.name != "." && $0.name != ".." }.map {
            RemoteEntry(name: $0.name, kind: $0.kind == 1 ? .directory : $0.kind == 2 ? .symlink : .file, size: $0.size, modified: $0.modified.map(Date.init(timeIntervalSince1970:)))
        }
    }
    public func makeDirectory(_ path: String) async throws { _ = try await call(.init(op: "mkdir", path: path)) }
    public func rename(_ from: String, to: String) async throws { _ = try await call(.init(op: "rename", path: from, to: to)) }
    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        _ = try await call(.init(op: "delete", path: RemotePath.join(directory, entry.name), isFolder: entry.kind == .directory))
    }

    /// Bigger pieces on fast links, smaller on slow ones, so progress stays smooth.
    private func adjust(_ started: Date, _ n: Int) {
        let t = Date().timeIntervalSince(started)
        lock.withLock { if t < 0.25, n >= pieceSize { pieceSize = min(pieceSize * 2, 8 << 20) } else if t > 1 { pieceSize = max(pieceSize / 2, 128 << 10) } }
    }
    private func fetch(_ path: String, _ range: Range<Int64>, _ stamp: String, into fd: Int32, _ progress: @escaping @Sendable (Int64) -> Void) async throws {
        var at = range.lowerBound
        while at < range.upperBound {
            let n = Int(min(Int64(lock.withLock { pieceSize }), range.upperBound - at)), began = Date()
            var shown: Int64 = 0
            let base = at - range.lowerBound
            let (_, d) = try await call(.init(op: "read", path: path, offset: at, length: n, stamp: stamp), repeatable: true) { shown += Int64($0); progress(base + min(shown, Int64(n))) }
            guard d.count == n else { throw RemoteError(reason: .refused, message: "“\((path as NSString).lastPathComponent)” changed while it was being copied.") }
            try LocalFile.write(d, to: fd, at: at)
            adjust(began, n); at += Int64(n); progress(at - range.lowerBound)
        }
    }
    private func look(_ path: String) async throws -> (Int64, String) {
        let r = try await call(.init(op: "look", path: path), repeatable: true).0
        guard let s = r.stamp, let size = Int64(s.split(separator: ".").first ?? ""), size >= 0 else { throw PeerProblem.broken }
        return (size, s)
    }
    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let (size, stamp) = try await look(path)
        if FileManager.default.fileExists(atPath: local.path) { throw RemoteError(reason: .local, message: "“\(local.lastPathComponent)” already exists.") }
        let part = local.deletingLastPathComponent().appendingPathComponent(".connection-\(UUID().uuidString).part")
        let fd = open(part.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw LocalFile.error("Can’t write to \(local.deletingLastPathComponent().path)") }
        do {
            defer { close(fd) }
            try await fetch(path, 0..<size, stamp, into: fd, progress)
        } catch { unlink(part.path); throw error }
        try LocalFile.place(part, at: local)
    }
    public func downloadSegment(_ path: String, _ range: Range<Int64>, into fd: Int32, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await fetch(path, range, look(path).1, into: fd, progress)
    }

    public func beginSegments(_ path: String) async throws -> String {
        guard let t = try await call(.init(op: "begin", path: path)).0.token else { throw PeerProblem.broken }
        return t
    }
    private func push(_ local: URL, _ range: Range<Int64>, _ token: String, _ progress: @escaping @Sendable (Int64) -> Void) async throws {
        let file: FileHandle
        do { file = try FileHandle(forReadingFrom: local); try file.seek(toOffset: UInt64(range.lowerBound)) } catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
        defer { try? file.close() }
        var at = range.lowerBound
        while at < range.upperBound {
            let n = Int(min(Int64(lock.withLock { pieceSize }), range.upperBound - at)), began = Date()
            guard let d = try? file.read(upToCount: n), d.count == n else { throw RemoteError(reason: .local, message: "“\(local.lastPathComponent)” changed while it was being copied.") }
            // Writing the same piece twice is harmless.
            _ = try await call(.init(op: "write", token: token, offset: at), d, repeatable: true)
            adjust(began, n); at += Int64(n); progress(at - range.lowerBound)
        }
    }
    public func uploadSegment(_ local: URL, _ range: Range<Int64>, number: Int, to path: String, token: String, progress: @escaping @Sendable (Int64) -> Void) async throws -> String {
        try await push(local, range, token, progress); return String(range.upperBound)
    }
    public func finishSegments(_ path: String, token: String, tags: [String]) async throws {
        _ = try await call(.init(op: "finish", token: token, size: tags.compactMap { Int64($0) }.max() ?? 0))
    }
    public func abortSegments(_ path: String, token: String) async { _ = try? await call(.init(op: "abort", token: token)) }

    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: local.resolvingSymlinksInPath().path))?[.size] as? Int64 else { throw RemoteError(reason: .local, message: "Can’t read “\(local.lastPathComponent)”.") }
        let token = try await beginSegments(path)
        do { try await push(local, 0..<size, token, progress); _ = try await call(.init(op: "finish", token: token, size: size)) }
        catch { await abortSegments(path, token: token); throw error }
    }

    /// Delivers sealed artifacts and waits until the other person accepts and signs for them.
    /// The proof is checked before it is returned.
    public func handOver(_ p: Handover.Package, to other: PeerIdentity, progress: @escaping @Sendable (Int64) -> Void, waiting: @escaping @Sendable () -> Void) async throws -> HandoverProof {
        guard let token = try await call(.init(op: "offer", size: p.size)).0.token else { throw PeerProblem.broken }
        do {
            try await push(p.url, 0..<p.size, token, progress)
            _ = try await call(.init(op: "deliver", token: token, size: p.size))
            waiting()
            while true {
                let (r, body) = try await call(.init(op: "outcome", token: token), repeatable: true)
                if r.isPending == true { try await Task.sleep(nanoseconds: 1_000_000_000); continue }
                guard let proof = try? JSONDecoder().decode(HandoverProof.self, from: body), proof.problems().isEmpty, proof.manifest == p.manifest, proof.manifestSignature == p.signature,
                      proof.sender.fingerprint == connector.keys.identity.fingerprint, proof.receiver.fingerprint == other.fingerprint else {
                    throw RemoteError(reason: .certificate, message: "The other Mac’s receipt isn’t valid, so this handover isn’t proven.")
                }
                return proof
            }
        } catch { await abortSegments("", token: token); throw error is CancellationError ? RemoteError(reason: .cancelled, message: "Cancelled") : error }
    }
}

extension LocalFile {
    static func write(_ d: Data, to fd: Int32, at offset: Int64) throws {
        try d.withUnsafeBytes { b in
            var done = 0
            while done < b.count {
                let n = pwrite(fd, b.baseAddress! + done, b.count - done, offset + Int64(done))
                if n < 0 { if errno == EINTR { continue }; throw error("Can’t write the file") }
                done += n
            }
        }
    }
}

// MARK: The other end

/// Answers paired Macs. Everything is limited to the folder shared with that Mac, and checked again for every request.
final class PeerServer: @unchecked Sendable {
    private struct Incoming { var peer: String; var part: URL; var target: URL?; var fd: Int32; var room: Int64?; var delivering = false; var result: Result<HandoverProof, Error>? }
    let keys: PeerKeys
    let find: @Sendable (String) -> Peer?
    /// Asks this Mac's user about delivered artifacts. Must remove nothing: the package is deleted afterwards.
    let receive: @Sendable (URL, Peer) async throws -> HandoverProof
    let onLog: @Sendable (LogLine) -> Void
    private let lock = NSLock()
    private var incoming: [String: Incoming] = [:], links: [String: Int] = [:]
    private var open: [ObjectIdentifier: PeerLink] = [:]

    init(keys: PeerKeys, find: @escaping @Sendable (String) -> Peer?, onLog: @escaping @Sendable (LogLine) -> Void, receive: @escaping @Sendable (URL, Peer) async throws -> HandoverProof) {
        self.keys = keys; self.find = find; self.onLog = onLog; self.receive = receive
    }
    func closeAll() { lock.withLock { Array(open.values) }.forEach { $0.close() } }

    func serve(_ link: PeerLink, patience: Double) async {
        let c = SecureChannel(link)
        guard lock.withLock({ if open.count < 64 { open[ObjectIdentifier(link)] = link }; return open[ObjectIdentifier(link)] != nil }) else { return link.close() }
        defer { link.close(); lock.withLock { open[ObjectIdentifier(link)] = nil } }
        do { try await withDeadline(patience, expire: { link.close() }) { try await c.prove(keys, isCaller: false, find: find, expected: nil) } }
        catch { onLog(LogLine(outgoing: false, text: "Refused a connection: \(error.localizedDescription)")); return }
        guard let peer = c.peer else { return }
        lock.withLock { links[peer.id, default: 0] += 1 }
        onLog(LogLine(outgoing: false, text: "\(peer.identity.name) connected, identity proven."))
        do {
            while true {
                // The other side proves itself every 30 seconds; one that stops doing so is cut off.
                let left = max(1, 100 + patience - Date().timeIntervalSince(c.proven))
                let (r, body) = try await withDeadline(left, expire: { link.close() }) { try await PeerMessage.decode(PeerRequest.self, c.receive()) }
                guard let now = find(peer.id), now.identity.fingerprint == peer.id else { throw PeerProblem.stranger }   // unpaired meanwhile
                if r.op == "renew" { try await withDeadline(patience, expire: { link.close() }) { try await c.prove(keys, isCaller: false, find: find, expected: nil) }; continue }
                let answer: Data
                do { answer = try await handle(r, body, now) } catch {
                    answer = try PeerMessage.encode(PeerReply(error: error.localizedDescription))
                }
                try await withDeadline(max(patience, 60), expire: { link.close() }) { try await c.send(answer) }
            }
        } catch {
            if let e = error as? RemoteError, e.reason == .certificate { onLog(LogLine(outgoing: false, text: "\(peer.identity.name): \(e.message)")) }
        }
        // The last connection took its unfinished uploads with it.
        let stale = lock.withLock { () -> [Incoming] in
            links[peer.id, default: 1] -= 1
            guard links[peer.id] == 0 else { return [] }
            let gone = incoming.filter { $0.value.peer == peer.id && !$0.value.delivering }
            gone.keys.forEach { incoming[$0] = nil }
            return Array(gone.values)
        }
        for s in stale { Darwin.close(s.fd); unlink(s.part.path) }
        onLog(LogLine(outgoing: false, text: "\(peer.identity.name) disconnected."))
    }

    private static func refused(_ m: String) -> RemoteError { RemoteError(reason: .refused, message: m) }
    /// The real place of a shared path. Neither ".." nor a link can lead out of the shared folder.
    private func real(_ path: String?, _ peer: Peer, itself: Bool = true) throws -> URL {
        guard let folder = peer.sharedFolder, let base = realpath(folder, nil) else { throw Self.refused("That Mac isn’t sharing a folder with this one.") }
        defer { free(base) }
        let root = String(cString: base), parts = (path ?? "/").split(separator: "/").map(String.init)
        guard !parts.contains(where: { $0 == "." || $0 == ".." || $0.contains("\0") || ($0.hasPrefix(".connection-") && $0.hasSuffix(".part")) }) else { throw Self.refused("That name can’t be used.") }
        let full = ([root == "/" ? "" : root] + parts).joined(separator: "/")
        // What must exist and stay inside: the item itself, or only the folder around it.
        let check = parts.isEmpty ? root : itself ? full : (full as NSString).deletingLastPathComponent
        guard let found = realpath(check, nil) else { throw Self.refused("“\(parts.last ?? "/")” isn’t there.") }
        defer { free(found) }
        let place = String(cString: found)
        guard root == "/" || place == root || place.hasPrefix(root + "/") else { throw Self.refused("That’s outside the shared folder.") }
        return URL(fileURLWithPath: full.isEmpty ? "/" : full)
    }
    private func stamp(_ url: URL) throws -> (String, Int64) {
        var s = stat()
        guard stat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { throw Self.refused("“\(url.lastPathComponent)” isn’t a file.") }
        return ("\(s.st_size).\(s.st_mtimespec.tv_sec).\(s.st_mtimespec.tv_nsec).\(s.st_ino)", s.st_size)
    }

    private func handle(_ r: PeerRequest, _ body: Data, _ peer: Peer) async throws -> Data {
        func ok(_ reply: PeerReply = PeerReply(), _ body: Data = Data()) throws -> Data { try PeerMessage.encode(reply, body) }
        func change() throws { guard peer.mayChange else { throw Self.refused("That Mac shares this folder for reading only.") } }
        let disk = LocalSession(useTrash: true)
        switch r.op {
        case "hello": return try ok(PeerReply(mayChange: peer.mayChange))
        case "list":
            let list = try await disk.list(real(r.path, peer).path).filter { !($0.name.hasPrefix(".connection-") && $0.name.hasSuffix(".part")) }
            return try ok(body: list.map { PeerReply.Entry(name: $0.name, kind: $0.kind == .directory ? 1 : $0.kind == .symlink ? 2 : 0, size: $0.size, modified: $0.modified?.timeIntervalSince1970) })
        case "look": return try ok(PeerReply(stamp: stamp(real(r.path, peer)).0))
        case "read":
            let url = try real(r.path, peer), (now, size) = try stamp(url)
            guard now == r.stamp else { throw Self.refused("“\(url.lastPathComponent)” changed while it was being copied.") }
            guard let at = r.offset, let n = r.length, at >= 0, n > 0, n <= 8 << 20, at + Int64(n) <= size else { throw PeerProblem.broken }
            return try await Handover.background {
                let f = try FileHandle(forReadingFrom: url)
                defer { try? f.close() }
                try f.seek(toOffset: UInt64(at))
                return try PeerMessage.encode(PeerReply(), f.read(upToCount: n) ?? Data())
            }
        case "mkdir": try change(); try await disk.makeDirectory(real(r.path, peer, itself: false).path); return try ok()
        case "rename":
            try change()
            let from = try real(r.path, peer, itself: false), to = try real(r.to, peer, itself: false)
            guard from.path != to.path, r.path?.split(separator: "/").isEmpty == false else { throw PeerProblem.broken }
            try await disk.rename(from.path, to: to.path); return try ok()
        case "delete":
            try change()
            guard r.path?.split(separator: "/").isEmpty == false else { throw Self.refused("The shared folder itself can’t be deleted.") }
            let url = try real(r.path, peer, itself: false)
            try await disk.delete(RemoteEntry(name: url.lastPathComponent, kind: r.isFolder == true ? .directory : .file, size: nil, modified: nil), in: url.deletingLastPathComponent().path)
            return try ok()
        case "begin":
            try change()
            let target = try real(r.path, peer, itself: false)
            guard r.path?.split(separator: "/").isEmpty == false else { throw PeerProblem.broken }
            return try ok(PeerReply(token: accept(Incoming(peer: peer.id, part: target.deletingLastPathComponent().appendingPathComponent(".connection-\(UUID().uuidString).part"), target: target, fd: -1))))
        case "offer":
            guard let size = r.size, size > 0 else { throw PeerProblem.broken }
            let folder = FileManager.default.temporaryDirectory
            let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
            guard free > size * 3 else { throw Self.refused("There isn’t enough free space on that Mac.") }
            return try ok(PeerReply(token: accept(Incoming(peer: peer.id, part: folder.appendingPathComponent("connection-handover-\(UUID().uuidString)"), target: nil, fd: -1, room: size))))
        case "write":
            guard let t = r.token, let at = r.offset, at >= 0 else { throw PeerProblem.broken }
            // Duplicated so that ending the upload elsewhere can't pull the file away mid-write.
            let fd = try lock.withLock { () -> Int32 in
                guard let i = incoming[t], i.peer == peer.id, !i.delivering, at + Int64(body.count) <= i.room ?? .max else { throw Self.refused("This upload has ended.") }
                return dup(i.fd)
            }
            defer { Darwin.close(fd) }
            try LocalFile.write(body, to: fd, at: at); return try ok()
        case "finish":
            guard let i = lock.withLock({ () -> Incoming? in guard let i = incoming[r.token ?? ""], i.peer == peer.id, i.target != nil else { return nil }; incoming[r.token!] = nil; return i }), let target = i.target else { throw Self.refused("This upload has ended.") }
            defer { Darwin.close(i.fd) }
            do {
                try change(); _ = try real(r.path ?? "/", peer)
                guard lseek(i.fd, 0, SEEK_END) == r.size else { throw Self.refused("The upload is incomplete.") }
                var s = stat()
                if stat(target.path, &s) == 0, s.st_mode & S_IFMT == S_IFDIR { throw Self.refused("There’s already a folder with that name.") }
                guard Darwin.rename(i.part.path, target.path) == 0 else { throw LocalFile.error("Can’t save “\(target.lastPathComponent)”") }
            } catch { unlink(i.part.path); throw error }
            return try ok()
        case "abort":
            if let i = lock.withLock({ () -> Incoming? in guard let i = incoming[r.token ?? ""], i.peer == peer.id, !i.delivering else { return nil }; incoming[r.token!] = nil; return i }) { Darwin.close(i.fd); unlink(i.part.path) }
            return try ok()
        case "deliver":
            guard let t = r.token, let i = lock.withLock({ () -> Incoming? in
                guard let i = incoming[t], i.peer == peer.id, i.target == nil, !i.delivering else { return nil }
                incoming[t]!.delivering = true; return i
            }) else { throw Self.refused("This handover has ended.") }
            Task {
                let result: Result<HandoverProof, Error>
                do {
                    guard lseek(i.fd, 0, SEEK_END) == i.room else { throw Self.refused("The artifacts didn’t arrive completely.") }
                    result = .success(try await receive(i.part, peer))
                } catch { result = .failure(error) }
                Darwin.close(i.fd); unlink(i.part.path)
                lock.withLock { incoming[t]?.result = result }
                try? await Task.sleep(nanoseconds: 600_000_000_000)
                lock.withLock { incoming[t] = nil }
            }
            return try ok()
        case "outcome":
            guard let i = lock.withLock({ incoming[r.token ?? ""] }), i.peer == peer.id, i.delivering else { throw Self.refused("This handover has ended.") }
            switch i.result {
            case nil: return try ok(PeerReply(isPending: true))
            case .success(let p): return try ok(PeerReply(), JSONEncoder().encode(p))
            case .failure(let e): throw Self.refused("The other Mac didn’t accept the artifacts: \(e.localizedDescription)")
            }
        default: throw Self.refused("The other Mac runs an older version of Connection.")
        }
        func ok(body: [PeerReply.Entry]) throws -> Data { try PeerMessage.encode(PeerReply(), JSONEncoder().encode(body)) }
    }
    private func accept(_ i: Incoming) throws -> String {
        var i = i
        i.fd = Darwin.open(i.part.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, i.target == nil ? 0o600 : 0o644)
        guard i.fd >= 0 else { throw LocalFile.error("Can’t save the file") }
        let token = UUID().uuidString, item = i
        guard lock.withLock({ if incoming.values.filter({ $0.peer == item.peer }).count < 64 { incoming[token] = item; return true }; return false }) else {
            Darwin.close(i.fd); unlink(i.part.path); throw Self.refused("Too many uploads at once.")
        }
        return token
    }
}
