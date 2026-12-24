#if DEBUG || CHECKS
import CryptoKit
import Foundation
@testable import FTPCore

/// Storage that changes one bit of everything passing through it, once told to.
private final class VandalSession: RemoteSession, @unchecked Sendable {
    private let s = LocalSession(useTrash: false), active: Box<Bool>
    init(_ a: Box<Bool>) { active = a }
    func connect() async throws -> String { try await s.connect() }
    func list(_ d: String) async throws -> [RemoteEntry] { try await s.list(d) }
    func makeDirectory(_ p: String) async throws { try await s.makeDirectory(p) }
    func rename(_ f: String, to: String) async throws { try await s.rename(f, to: to) }
    func delete(_ e: RemoteEntry, in d: String) async throws { try await s.delete(e, in: d) }
    func download(_ p: String, to l: URL, progress: @escaping @Sendable (Int64) -> Void) async throws { try await s.download(p, to: l, progress: progress) }
    func upload(_ l: URL, to p: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        if active.value { var d = try Data(contentsOf: l); d[d.count / 2] ^= 1; try d.write(to: l) }
        try await s.upload(l, to: p, progress: progress)
    }
    func cancel() { s.cancel() }
}

/// Two connected ends in memory, with someone in between who may change what passes.
final class MemoryLink: PeerLink, @unchecked Sendable {
    typealias Tap = @Sendable (_ fromFirst: Bool, _ d: Data) -> Data?
    private let lock = NSLock()
    private var ready = Data(), closed = false, reader: CheckedContinuation<Data, Error>?
    private weak var other: MemoryLink?
    private let first: Bool; private var tap: Tap = { $1 }
    private init(_ first: Bool) { self.first = first }
    static func pair(_ tap: @escaping Tap = { $1 }) -> (MemoryLink, MemoryLink) {
        let a = MemoryLink(true), b = MemoryLink(false)
        a.other = b; b.other = a; a.tap = tap; b.tap = tap; return (a, b)
    }
    func write(_ d: Data) async throws {
        if lock.withLock({ closed }) { throw PeerProblem.gone }
        if let d = tap(first, d) { other?.arrived(d) }
    }
    private func arrived(_ d: Data) { lock.lock(); defer { lock.unlock() }; if let r = reader { reader = nil; r.resume(returning: d) } else { ready.append(d) } }
    func read() async throws -> Data {
        try await withCheckedThrowingContinuation { c in
            lock.lock(); defer { lock.unlock() }
            if !ready.isEmpty { let d = ready; ready = Data(); c.resume(returning: d) } else if closed { c.resume(throwing: PeerProblem.gone) } else { reader = c }
        }
    }
    private func end() { lock.lock(); defer { lock.unlock() }; closed = true; reader?.resume(throwing: PeerProblem.gone); reader = nil }
    func close() { end(); other?.end() }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock(); private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { lock.withLock { v } } set { lock.withLock { v = newValue } } }
}

struct TwoMacs {
    var a: PeerKeys, b: PeerKeys
    var bSeenByA: Peer, aSeenByB: Peer
    static func make() async throws -> TwoMacs {
        let a = try PeerKeys.generate(name: "Mac A", hardware: false, asks: false), b = try PeerKeys.generate(name: "Mac B", hardware: false, asks: false)
        let (x, y) = MemoryLink.pair()
        async let one = PeerPairing.run(x, a, isCaller: true) { _, _ in true }
        async let two = PeerPairing.run(y, b, isCaller: false) { _, _ in true }
        return try await TwoMacs(a: a, b: b, bSeenByA: one, aSeenByB: two)
    }
    func channels(_ tap: @escaping MemoryLink.Tap = { $1 }, a: PeerKeys? = nil, b: PeerKeys? = nil, bKnowsA: Peer?? = nil) async throws -> (SecureChannel, SecureChannel) {
        let (x, y) = MemoryLink.pair(tap), c = SecureChannel(x), d = SecureChannel(y), known = bKnowsA ?? aSeenByB, them = bSeenByA
        async let one: Void = { do { try await c.prove(a ?? self.a, isCaller: true, find: { $0 == them.id ? them : nil }, expected: them.id) } catch { x.close(); throw error } }()
        async let two: Void = { do { try await d.prove(b ?? self.b, isCaller: false, find: { $0 == known?.id ? known : nil }, expected: nil) } catch { y.close(); throw error } }()
        do { try await one } catch { _ = try? await two; throw error }
        try await two
        return (c, d)
    }
}
private func temporary(_ body: (URL) async throws -> Void) async throws {
    let t = FileManager.default.temporaryDirectory.appendingPathComponent("connectioncheck-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: t, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: t) }
    try await body(t)
}
private func random(_ n: Int) -> Data { var d = Data(count: n); d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }; return d }

func checkPeer(_ what: String) async throws {
    switch what {
    case "security": try await security()
    case "files": try await files()
    case "handover": try await handover()
    case "direct": try await direct()
    case "mailbox": try await mailbox()
    default: throw Failure(description: "unknown peer check \(what)")
    }
}

// MARK: Pairing, handshake and attacks

private func security() async throws {
    let a = try PeerKeys.generate(name: "A", hardware: false, asks: false), b = try PeerKeys.generate(name: "B", hardware: false, asks: false), evil = try PeerKeys.generate(name: "B", hardware: false, asks: false)
    let shown = Box<[String]>([])
    let (x, y) = MemoryLink.pair()
    async let one = PeerPairing.run(x, a, isCaller: true) { _, d in shown.value.append(d); return true }
    async let two = PeerPairing.run(y, b, isCaller: false) { _, d in shown.value.append(d); return true }
    let (pb, pa) = try await (one, two)
    try expect(Set(shown.value).count == 1 && shown.value.count == 2 && shown.value[0].count == 11, "both Macs show the same digits: \(shown.value[0])")
    try expect(pb.id == b.identity.fingerprint && pa.id == a.identity.fingerprint && pb.secret == pa.secret && pb.secret.count == 32, "both arrive at the same secret without sending it")
    let hasPQ = a.identity.kem != nil
    print("  note post-quantum keys available on this macOS: \(hasPQ)")

    // Someone in between, with keys of their own towards each side.
    shown.value = []
    let (a1, e1) = MemoryLink.pair(), (e2, b1) = MemoryLink.pair()
    async let v1 = PeerPairing.run(a1, a, isCaller: true) { _, d in shown.value.append(d); return false }
    async let v2 = PeerPairing.run(e1, evil, isCaller: false) { _, _ in true }
    async let v3 = PeerPairing.run(e2, evil, isCaller: true) { _, _ in true }
    async let v4 = PeerPairing.run(b1, b, isCaller: false) { _, d in shown.value.append(d); return false }
    let caught = Box(0)
    do { _ = try await v1 } catch { caught.value += 1 }; a1.close()
    do { _ = try await v4 } catch { caught.value += 1 }; b1.close()
    _ = try? await v2; _ = try? await v3
    try expect(shown.value.count == 2 && shown.value[0] != shown.value[1] && caught.value == 2, "someone in between: the digits differ (\(shown.value.joined(separator: " / "))), nothing is paired")

    let macs = try await TwoMacs.make()
    let (c, d) = try await macs.channels()
    try expect(c.isPostQuantum == hasPQ && c.binding == d.binding, "identities proven, post-quantum: \(c.isPostQuantum)")
    let big = random(3_000_000)
    async let got = d.receive(); try await c.send(big)
    try expect(try await got == big, "3 MB through the channel")
    let old = c.binding
    async let r1: Void = c.prove(macs.a, isCaller: true, find: { _ in macs.bSeenByA }, expected: macs.bSeenByA.id)
    async let r2: Void = d.prove(macs.b, isCaller: false, find: { _ in macs.aSeenByB }, expected: nil)
    _ = try await (r1, r2)
    try expect(c.binding == d.binding && c.binding != old, "identities proven again mid-connection, with new keys")

    try await expectError(.login, "an impostor with the same name answers") { _ = try await macs.channels(b: evil) }
    func posing(_ mine: PeerKeys, as other: PeerIdentity) throws -> PeerKeys {   // own private keys behind someone else's public ones
        var j = try JSONSerialization.jsonObject(with: JSONEncoder().encode(mine)) as! [String: Any]
        j["identity"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(other))
        return try JSONDecoder().decode(PeerKeys.self, from: JSONSerialization.data(withJSONObject: j))
    }
    let mask = try posing(evil, as: macs.b.identity), mask2 = try posing(evil, as: macs.a.identity)
    try await expectError(.certificate, "an impostor showing the real Mac’s public keys answers") { _ = try await macs.channels(b: mask) }
    try await expectError(.login, "an impostor showing the real Mac’s public keys calls") { _ = try await macs.channels(a: mask2) }
    try await expectError(.login, "a Mac that isn’t paired calls") { _ = try await macs.channels(bKnowsA: .some(nil)) }
    try await expectError(.login, "a stranger claims to be a paired Mac") { _ = try await macs.channels(a: evil) }
    // Stolen identity keys but not the pairing secret
    var wrong = macs.aSeenByB; wrong.secret = random(32)
    let (g, h) = try await macs.channels(bKnowsA: .some(wrong))
    try await g.send(Data("x".utf8))
    try await expectError(.certificate, "right keys, wrong pairing secret") { _ = try await h.receive() }

    if hasPQ {
        for fromCaller in [true, false] {
            do {
                _ = try await macs.channels({ first, d in
                    guard first == fromCaller, d.count > 4, var j = try? JSONSerialization.jsonObject(with: d.dropFirst(4)) as? [String: Any], j["kem"] != nil else { return d }
                    j["kem"] = nil; let n = try! JSONSerialization.data(withJSONObject: j); return UInt32(n.count).bytes + n
                })
                try expect(false, "post-quantum keys removed on the way")
            } catch let e as RemoteError { try expect(true, "post-quantum keys removed on the way (\(fromCaller ? "there" : "back")) → \(e.message)") }
        }
    }
    for (name, attack) in [("one bit changed", 0), ("repeated", 1), ("dropped", 2), ("sent back", 3), ("cut short", 4)] {
        let armed = Box(0), kept = Box(Data())
        let (c, d) = try await macs.channels({ first, x in
            guard armed.value > 0, first else { return x }
            armed.value += 1
            switch attack {
            case 0: var y = Data(x); y[y.count / 2] ^= 1; return y
            case 1: return x + x
            case 2: return armed.value == 2 ? nil : x
            case 3: if armed.value == 2 { kept.value = x }; return kept.value
            default: return x.dropLast(3) + Data([0, 0, 0])
            }
        })
        armed.value = 1
        try await c.send(Data("first message".utf8)); try await c.send(Data("second message".utf8))
        do {
            let one = try await d.receive()
            if attack == 1 || attack == 3 { try expect(one == Data("first message".utf8), "\(name): the genuine message passes once") }
            _ = try await d.receive(); try expect(false, "\(name) data")
        } catch let e as RemoteError { try expect(e.reason == .certificate, "\(name) data → \(e.message)") }
    }

    // What the server side enforces
    try await temporary { t in
        try "hello".write(to: t.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        var allowed = macs.aSeenByB; allowed.sharedFolder = t.path
        let known = Box<Peer?>(allowed)
        let server = PeerServer(keys: macs.b, find: { _ in known.value }, onLog: { _ in }) { _, _ in throw PeerProblem.gone }
        let (x, y) = MemoryLink.pair(), c = SecureChannel(x)
        Task { await server.serve(y, patience: 10) }
        try await c.prove(macs.a, isCaller: true, find: { _ in macs.bSeenByA }, expected: macs.bSeenByA.id)
        func ask(_ r: PeerRequest) async throws -> PeerReply { try await c.send(PeerMessage.encode(r)); return try await PeerMessage.decode(PeerReply.self, c.receive()).0 }
        try expect(try await ask(.init(op: "look", path: "/a.txt")).stamp != nil, "a paired Mac may look")
        known.value = nil
        try await c.send(PeerMessage.encode(PeerRequest(op: "list", path: "/")))
        try await expectError(.network, "unpaired in the middle of a connection") { _ = try await c.receive() }
    }
    #if arch(arm64)
    if SecureEnclave.isAvailable {
        let s = try PeerKeys.generate(name: "Enclave", hardware: true, asks: false), t = try PeerKeys.generate(name: "Other", hardware: true, asks: false)
        let (x, y) = MemoryLink.pair()
        async let one = PeerPairing.run(x, s, isCaller: true) { _, _ in true }
        async let two = PeerPairing.run(y, t, isCaller: false) { _, _ in true }
        let (p, q) = try await (one, two)
        try expect(p.secret == q.secret && s.usesSecureEnclave, "pairing with keys locked in the Secure Enclave")
        let saved = try JSONDecoder().decode(PeerKeys.self, from: JSONEncoder().encode(s))
        try expect(P256.Signing.PublicKey.verify(try saved.prove(Data("x".utf8)), Data("x".utf8), s.identity.sign), "saved Secure Enclave keys work again")
    }
    #endif
    let i = PeerInvitation()
    try expect(PeerInvitation(i.text.lowercased() + " ") != nil && PeerInvitation(String(i.text.dropLast())) == nil, "invitations: \(i.text.count) characters, typos in length refused")
}
private extension P256.Signing.PublicKey {
    static func verify(_ s: Data, _ d: Data, _ key: Data) -> Bool { (try? P256.Signing.PublicKey(x963Representation: key).isValidSignature(.init(derRepresentation: s), for: d)) ?? false }
}

// MARK: Shared folders over a real connection

private func files() async throws {
    let macs = try await TwoMacs.make()
    try await temporary { t in
        let shared = t.appendingPathComponent("shared"), outside = t.appendingPathComponent("outside")
        for d in [shared, outside] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try "secret".write(to: outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        var allowed = macs.aSeenByB; allowed.sharedFolder = shared.path; allowed.mayChange = true
        let known = Box<Peer?>(allowed)
        let host = PeerHost(keys: macs.b, options: PeerNetworkOptions(), find: { $0 == known.value?.id ? known.value : nil }) { _, _ in throw PeerProblem.gone }
        try await host.start(announce: false)
        defer { host.stop() }
        var them = macs.bSeenByA; them.address = "127.0.0.1:\(host.port)"
        let target = them
        func connector(_ p: Peer = target) -> PeerConnector { var o = PeerNetworkOptions(); o.searchesNetwork = false; return PeerConnector(p.id, keys: macs.a, options: o, find: { $0 == p.id ? p : nil }) { _ in nil } }
        let link = connector(), session = PeerSession(link)
        try await exercise(session, base: "/")
        try await exerciseUndo(PeerSession(link), base: "/")
        try expect(session.status?.route == .address, "status: \(session.status!)")
        let before = session.status!.proofs; try await session.check()
        try expect(session.status!.proofs == before + 1, "identity check on demand")

        // Out of the shared folder?
        symlink(outside.path, shared.appendingPathComponent("way out").path)
        symlink(outside.appendingPathComponent("secret.txt").path, shared.appendingPathComponent("link.txt").path)
        let to = t.appendingPathComponent("got")
        for p in ["/../outside/secret.txt", "/way out/secret.txt", "/link.txt"] { try await expectError(.refused, "reading \(p)") { try await session.download(p, to: to) { _ in } } }
        try await expectError(.refused, "listing through a link") { _ = try await session.list("/way out") }
        try await expectError(.refused, "writing through a link") { try await session.upload(outside.appendingPathComponent("secret.txt"), to: "/way out/new") { _ in } }
        try await expectError(.refused, "deleting the shared folder itself") { try await session.delete(RemoteEntry(name: "..", kind: .directory, size: nil, modified: nil), in: "/") }
        try expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["secret.txt"], "nothing outside was touched")
        for n in ["way out", "link.txt"] { unlink(shared.appendingPathComponent(n).path) }

        // Large file over several connections
        let source = t.appendingPathComponent("large"), back = t.appendingPathComponent("large-back"), data = random(200_000_000)
        try data.write(to: source)
        let pool = FastAdapt(limit: 8, learned: nil, make: { PeerSession(link) })
        var began = Date()
        try await pool.run([FileJob(isUpload: true, remote: "/large", local: source, size: Int64(data.count))])
        let up = Date().timeIntervalSince(began); began = Date()
        try await pool.run([FileJob(isUpload: false, remote: "/large", local: back, size: Int64(data.count))])
        try expect(try Data(contentsOf: back) == data, String(format: "200 MB both ways, encrypted, on this Mac: %.0f MB/s up, %.0f MB/s down", 200 / up, 200 / Date().timeIntervalSince(began)))
        await pool.close()

        allowed.mayChange = false; known.value = allowed
        try await expectError(.refused, "read-only: upload") { try await session.upload(source, to: "/no") { _ in } }
        try await expectError(.refused, "read-only: delete") { try await session.delete(RemoteEntry(name: "large", kind: .file, size: nil, modified: nil), in: "/") }
        allowed.sharedFolder = nil; known.value = allowed
        try await expectError(.refused, "nothing shared") { _ = try await session.list("/") }
        try await Task.sleep(nanoseconds: 300_000_000)
        try expect(try FileManager.default.contentsOfDirectory(atPath: shared.path).filter { $0.hasSuffix(".part") }.isEmpty, "no partial files left")

        // Someone else at the paired Mac's address
        let evil = try PeerKeys.generate(name: "Mac B", hardware: false, asks: false)
        let fake = PeerHost(keys: evil, options: PeerNetworkOptions(), find: { _ in macs.aSeenByB }) { _, _ in throw PeerProblem.gone }
        try await fake.start(announce: false)
        defer { fake.stop() }
        var trap = macs.bSeenByA; trap.address = "127.0.0.1:\(fake.port)"
        try await expectError(.login, "someone else at its address") { _ = try await PeerSession(connector(trap)).connect() }
        await link.close()

        // Found by itself on the network
        let announced = PeerHost(keys: macs.b, options: PeerNetworkOptions(), find: { $0 == known.value?.id ? known.value : nil }) { _, _ in throw PeerProblem.gone }
        try await announced.start()
        defer { announced.stop() }
        let finder = PeerConnector(macs.bSeenByA.id, keys: macs.a, options: PeerNetworkOptions(), find: { _ in macs.bSeenByA }) { _ in nil }, found = PeerSession(finder)
        _ = try await found.connect()
        try expect(found.status?.route == .sameNetwork, "found by itself on this network")
        await finder.close()
    }
}

// MARK: Signed handovers

private func handover() async throws {
    let macs = try await TwoMacs.make(), third = try PeerKeys.generate(name: "Third", hardware: false, asks: false)
    try await temporary { t in
        let disk = t.appendingPathComponent("disk image.dd"), empty = t.appendingPathComponent("empty"), content = random(5_300_000)
        try content.write(to: disk); try Data().write(to: empty)
        let items = [(name: "case 7/disk image.dd", url: disk), (name: "empty.log", url: empty)]
        let seen = Box<Set<String>>([]), accept = Box(true), got = Box<[String: Data]>([:])
        let host = PeerHost(keys: macs.b, options: PeerNetworkOptions(), find: { $0 == macs.aSeenByB.id ? macs.aSeenByB : nil }) { package, peer in
            let o = try await Handover.open(package, macs.b, from: peer.identity) { !seen.value.contains($0) }
            defer { try? FileManager.default.removeItem(at: o.folder) }
            guard accept.value else { throw RemoteError(reason: .refused, message: "Declined.") }
            seen.value.insert(o.manifest.id)
            for f in o.manifest.files { got.value[f.name] = try Data(contentsOf: o.folder.appendingPathComponent(f.name)) }
            return try await Handover.acknowledge(o, macs.b, from: peer.identity, person: "Receiver")
        }
        try await host.start(announce: false)
        defer { host.stop() }
        var them = macs.bSeenByA; them.address = "127.0.0.1:\(host.port)"
        let target = them
        var o = PeerNetworkOptions(); o.searchesNetwork = false
        let session = PeerSession(PeerConnector(target.id, keys: macs.a, options: o, find: { _ in target }) { _ in nil })
        func pack(_ keys: PeerKeys = macs.a, to: PeerIdentity = macs.b.identity, valid: TimeInterval = 3_600) async throws -> Handover.Package { try await Handover.pack(items, keys, to: to, person: "Sender", note: "Case 7", validFor: valid) }

        let p = try await pack()
        let sealed = try Data(contentsOf: p.url)
        try expect(sealed.range(of: Data("disk image".utf8)) == nil && sealed.range(of: content.prefix(64)) == nil, "the sealed package shows neither names nor contents")
        let proof = try await session.handOver(p, to: macs.b.identity, progress: { _ in }, waiting: {})
        try expect(got.value["case 7/disk image.dd"] == content && got.value["empty.log"] == Data(), "artifacts arrived intact, though nothing is shared with that Mac")
        try expect(proof.problems().isEmpty && proof.contents?.person == "Sender" && proof.confirmation?.person == "Receiver", "both signatures hold")
        try await expectError(.refused, "the same handover again") { _ = try await session.handOver(p, to: macs.b.identity, progress: { _ in }, waiting: {}) }
        accept.value = false
        try await expectError(.refused, "declined") { _ = try await session.handOver(try await pack(), to: macs.b.identity, progress: { _ in }, waiting: {}) }

        try await expectError(.certificate, "opened by a different Mac") { _ = try await Handover.open(p.url, third, from: macs.a.identity) { _ in true } }
        try await expectError(.certificate, "claimed to be from a different Mac") { _ = try await Handover.open(p.url, macs.b, from: third.identity) { _ in true } }
        let short = try await pack(valid: -5)
        try await expectError(.refused, "expired") { _ = try await Handover.open(short.url, macs.b, from: macs.a.identity) { _ in true } }
        for (n, at) in [("header", 200), ("contents", sealed.count - 100), ("cut short", -1), ("extended", -2)] {
            let bad = t.appendingPathComponent("bad"); var d = sealed
            if at >= 0 { d[at] ^= 1 } else if at == -1 { d = d.dropLast(5_000) } else { d += Data([0]) }
            try d.write(to: bad)
            try await expectError(.certificate, "tampered: \(n)") { _ = try await Handover.open(bad, macs.b, from: macs.a.identity) { _ in true } }
        }
        var forged = proof; forged.manifest = Data(String(decoding: proof.manifest, as: UTF8.self).replacingOccurrences(of: "Case 7", with: "Case 8").utf8)
        try expect(forged.problems().count >= 2, "changed proof: \(forged.problems().joined(separator: " "))")
        forged = proof; forged.receiver = third.identity
        try expect(!forged.problems().isEmpty, "proof with another receiver: \(forged.problems()[0])")

        // Can anyone check it without this app?
        func openssl(_ data: Data, _ sig: Data, _ key: Data) throws -> Bool {
            let pem = try P256.Signing.PublicKey(x963Representation: key).pemRepresentation
            let k = t.appendingPathComponent("k.pem"), s = t.appendingPathComponent("s"), d = t.appendingPathComponent("d")
            try pem.write(to: k, atomically: true, encoding: .utf8); try sig.write(to: s); try data.write(to: d)
            let r = Process(); r.executableURL = URL(fileURLWithPath: "/usr/bin/openssl"); r.arguments = ["dgst", "-sha256", "-verify", k.path, "-signature", s.path, d.path]; r.standardOutput = FileHandle.nullDevice; r.standardError = FileHandle.nullDevice
            try r.run(); r.waitUntilExit(); return r.terminationStatus == 0
        }
        let exported = try JSONDecoder().decode(HandoverProof.self, from: proof.file())
        try expect(try openssl(exported.manifest, exported.manifestSignature, exported.sender.approve) && openssl(exported.receipt, exported.receiptSignature, exported.receiver.approve), "openssl confirms both signatures in the exported proof")
        try? FileManager.default.removeItem(at: p.url); try? FileManager.default.removeItem(at: short.url)

        // A stand-in timestamp authority, if the script started one
        if let u = ProcessInfo.processInfo.environment["TSA_URL"].flatMap(URL.init(string:)) {
            let token = try await TrustedTimestamp.request(proof.digest, from: u)
            try token.write(to: URL(fileURLWithPath: ProcessInfo.processInfo.environment["TSA_OUT"]!)); try proof.digest.hex.write(toFile: ProcessInfo.processInfo.environment["TSA_OUT"]! + ".digest", atomically: true, encoding: .utf8)
            try expect(token.count > 500, "timestamp received (\(token.count) bytes)")
        }
    }
}

// MARK: Direct links through simulated routers

final class SimulatedInternet: @unchecked Sendable {
    enum Router { case normal, strict }   // strict: a different outside port for every destination
    final class Site { let ip: Data, router: Router; var ports: [String: UInt16] = [:], inside: [UInt16: (Wire, Set<NetAddress>)] = [:], next: UInt16 = 40_000; init(_ ip: Data, _ r: Router) { self.ip = ip; router = r } }
    final class Wire: DatagramSocket, @unchecked Sendable {
        let net: SimulatedInternet, site: Site, port: UInt16; var receive: (DispatchQueue, (Data, NetAddress) -> Void)?
        init(_ n: SimulatedInternet, _ s: Site, _ p: UInt16) { net = n; site = s; port = p }
        func send(_ d: Data, to: NetAddress) { net.queue.async { self.net.carry(d, self, to) } }
        func start(_ q: DispatchQueue, _ f: @escaping (Data, NetAddress) -> Void) { net.queue.async { self.receive = (q, f) } }
        func close() { net.queue.async { self.receive = nil } }
    }
    let queue = DispatchQueue(label: "simulated internet"), delay: Double, loss: Double, rate: Double
    static let server = NetAddress(9, 9, 9, 9, 3478)
    private var sites: [Site] = [], free: [ObjectIdentifier: Double] = [:], nextPort: UInt16 = 5_000
    init(delay: Double = 0.02, loss: Double = 0, rate: Double = 25e6) { self.delay = delay; self.loss = loss; self.rate = rate }
    func site(_ n: UInt8, _ r: Router) -> Site { queue.sync { let s = Site(Data([80, 0, 0, n]), r); sites.append(s); return s } }
    func wire(_ s: Site) -> Wire { queue.sync { nextPort += 1; return Wire(self, s, nextPort) } }
    private func carry(_ d: Data, _ w: Wire, _ to: NetAddress) {
        let k = "\(w.port)" + (w.site.router == .strict ? "|\(to)" : ""), site = w.site
        let port = site.ports[k] ?? { site.next += 1; site.ports[k] = site.next; return site.next }()
        site.inside[port, default: (w, [])].1.insert(to)
        let from = NetAddress(ip: site.ip, port: port), now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        if Double.random(in: 0..<1) < loss { return }
        let start = max(now, free[ObjectIdentifier(site)] ?? 0), done = start + Double(d.count) / rate
        if start - now > 0.08 { return }   // the router's queue is full
        free[ObjectIdentifier(site)] = done
        queue.asyncAfter(deadline: .now() + (done - now) + delay) {
            if to == Self.server {
                var a = Data([1, 1, 0, 12, 0x21, 0x12, 0xA4, 0x42]) + d[8..<20] + Data([0, 0x20, 0, 8, 0, 1])
                a.append((from.port ^ 0x2112).bytes); a.append(contentsOf: zip(from.ip.suffix(4), [0x21, 0x12, 0xA4, 0x42] as [UInt8]).map { $0 ^ $1 })
                if let (q, f) = w.receive { q.async { f(a, Self.server) } }
            } else if let s = self.sites.first(where: { NetAddress(ip: $0.ip, port: 0).ip == to.ip }), let (target, open) = s.inside[to.port], open.contains(from), let (q, f) = target.receive { q.async { f(d, from) } }
        }
    }
}

private func direct() async throws {
    func link(_ net: SimulatedInternet, _ one: SimulatedInternet.Router, _ two: SimulatedInternet.Router, _ onStream: @escaping @Sendable (PeerLink) -> Void) async throws -> (DirectTunnel, DirectTunnel) {
        let secret = random(32), x = net.wire(net.site(1, one)), y = net.wire(net.site(2, two))
        let a = DirectTunnel(x, secret: secret, isCaller: true), b = DirectTunnel(y, secret: secret, isCaller: false, onStream: onStream)
        guard let pa = await a.publicAddress(via: SimulatedInternet.server), let pb = await b.publicAddress(via: SimulatedInternet.server) else { throw Failure(description: "no public address") }
        async let p: Void = a.punch(to: [pb], for: 3); async let q: Void = b.punch(to: [pa], for: 3)
        do { try await p } catch { _ = try? await q; throw error }
        try await q
        return (a, b)
    }
    let echo: @Sendable (PeerLink) -> Void = { l in Task { while let d = try? await l.read() { try await l.write(d) }; l.close() } }
    for (n, one, two) in [("two ordinary routers", SimulatedInternet.Router.normal, SimulatedInternet.Router.normal)] {
        let (a, b) = try await link(SimulatedInternet(), one, two, echo)
        let l = try await a.open(); try await l.write(Data("hello".utf8))
        try expect(try await l.read() == Data("hello".utf8), "\(n): direct link")
        a.close(); b.close()
    }
    for (n, one, two) in [("one strict router", SimulatedInternet.Router.strict, SimulatedInternet.Router.normal), ("two strict routers", .strict, .strict)] {
        try await expectError(.network, "\(n): no direct link") { _ = try await link(SimulatedInternet(), one, two, echo) }
    }
    // Speed and correctness on imperfect lines (25 MB/s, 40 ms there and back)
    for loss in [0, 0.005, 0.03] {
        let n = loss < 0.01 ? 60_000_000 : 8_000_000, data = random(n), seen = Box(SHA256()), count = Box(0), done = DispatchSemaphore(value: 0)
        let (a, b) = try await link(SimulatedInternet(loss: loss), .normal, .normal) { l in
            Task {
                var h = SHA256(), c = 0
                while c < n, let d = try? await l.read() { h.update(data: d); c += d.count }
                seen.value = h; count.value = c; done.signal(); try? await l.write(Data([1]))
            }
        }
        let began = Date(), l = try await a.open()
        var at = 0
        while at < n { let e = min(at + 1_000_000, n); try await l.write(data[at..<e]); at = e }
        _ = try await l.read()
        let t = Date().timeIntervalSince(began)
        try expect(count.value == n && seen.value.finalize() == SHA256.hash(data: data), String(format: "%d MB with %.1f%% of packets lost: intact, %.1f MB/s of 25", n / 1_000_000, loss * 100, Double(n) / 1e6 / t))
        a.close(); b.close()
    }
    // Real sockets on this Mac
    let secret = random(32), x = try UDPSocket(), y = try UDPSocket(), n = 200_000_000
    let a = DirectTunnel(x, secret: secret, isCaller: true)
    let b = DirectTunnel(y, secret: secret, isCaller: false) { l in Task { var c = 0; while c < n, let d = try? await l.read() { c += d.count }; try? await l.write(Data([c == n ? 1 : 0])) } }
    async let p: Void = a.punch(to: [NetAddress(127, 0, 0, 1, y.port)]); async let q: Void = b.punch(to: [NetAddress(127, 0, 0, 1, x.port)])
    _ = try await (p, q)
    let l = try await a.open(), block = random(1_000_000), began = Date()
    for _ in 0..<n / 1_000_000 { try await l.write(block) }
    try expect(try await l.read() == Data([1]), String(format: "real sockets on this Mac: %.0f MB/s", Double(n) / 1e6 / Date().timeIntervalSince(began)))
    a.close(); b.close()
}

// MARK: Meeting through storage

private func mailbox() async throws {
    let macs = try await TwoMacs.make()
    try await temporary { t in
        let store = t.appendingPathComponent("storage"), shared = t.appendingPathComponent("shared")
        for d in [store, shared] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try random(3_000_000).write(to: shared.appendingPathComponent("file.bin"))
        let vandal = Box(false)
        let open: Mailbox.Opener = { VandalSession(vandal) }
        var allowed = macs.aSeenByB; allowed.sharedFolder = shared.path; allowed.mayChange = true
        let peerA = allowed, peerB = macs.bSeenByA

        func attempt(_ one: SimulatedInternet.Router, _ two: SimulatedInternet.Router, tor: UInt16? = nil, _ body: (PeerSession) async throws -> Void) async throws {
            let net = SimulatedInternet(), s1 = net.site(1, one), s2 = net.site(2, two)
            var oa = PeerNetworkOptions(), ob = PeerNetworkOptions()
            oa.searchesNetwork = false
            oa.simulated = (SimulatedInternet.server, { _ in [] }); ob.simulated = oa.simulated
            oa.makeSocket = { net.wire(s1) }; ob.makeSocket = { net.wire(s2) }
            if let tor { oa.torProxy = { SOCKSProxy(host: "127.0.0.1", port: Int(tor)) }; ob.torControl = [tor + 1] }
            let host = PeerHost(keys: macs.b, options: ob, find: { $0 == peerA.id ? peerA : nil }) { _, _ in throw PeerProblem.gone }
            try await host.start(announce: false)
            await host.watch(peerA, peerA.mailbox(open, folder: store.path, me: macs.b.identity, idlePause: 1))
            let c = PeerConnector(peerB.id, keys: macs.a, options: oa, find: { _ in peerB }) { p in p.mailbox(open, folder: store.path, me: macs.a.identity) }
            let s = PeerSession(c)
            do { try await body(s) } catch { host.stop(); await c.close(); throw error }
            s.cancel(); await c.close(); host.stop()
        }
        let back = t.appendingPathComponent("back"), original = try Data(contentsOf: shared.appendingPathComponent("file.bin"))
        try await attempt(.normal, .normal) { s in
            _ = try await s.connect()
            try expect(s.status?.route == .direct, "ordinary routers: \(s.status!.route.name)")
            try await exercise(s, base: "/")
        }
        if let tor = ProcessInfo.processInfo.environment["FAKE_TOR"].flatMap(UInt16.init) {
            try await attempt(.strict, .strict, tor: tor) { s in
                _ = try await s.connect(); try expect(s.status?.route == .tor, "strict routers, tor running: \(s.status!.route.name)")
                try await s.download("/file.bin", to: back) { _ in }; try expect(try Data(contentsOf: back) == original, "file through the onion address"); try FileManager.default.removeItem(at: back)
            }
        }
        try await attempt(.strict, .normal) { s in
            let began = Date()
            _ = try await s.connect()
            try expect(s.status?.route == .relayed, String(format: "strict router: %@ after %.0f s", s.status!.route.name, Date().timeIntervalSince(began)))
            let names = Box<Set<String>>([]), peek = Box(true), plain = Box(false)
            let spy = Task.detached {
                while peek.value {
                    for case let u as URL in FileManager.default.enumerator(at: store, includingPropertiesForKeys: nil)! { names.value.insert(u.lastPathComponent); if let d = try? Data(contentsOf: u), d.range(of: original.prefix(32)) != nil || d.range(of: Data("file.bin".utf8)) != nil { plain.value = true } }
                    try? await Task.sleep(nanoseconds: 30_000_000)
                }
            }
            let t0 = Date()
            try await s.download("/file.bin", to: back) { _ in }
            try expect(try Data(contentsOf: back) == original, String(format: "3 MB through the storage in %.1f s", Date().timeIntervalSince(t0)))
            try expect(Set(try await s.list("/").map(\.name)) == ["file.bin"], "listing through the storage")
            peek.value = false; await spy.value
            try expect(names.value.count > 3 && !plain.value, "the storage saw \(names.value.count) sealed files, no names or contents")
        }
        try await Task.sleep(nanoseconds: 1_500_000_000)

        // Someone who controls the storage changes what passes through
        try await attempt(.strict, .strict) { s in
            _ = try await s.connect()
            vandal.value = true
            try? FileManager.default.removeItem(at: back)
            do { try await s.download("/file.bin", to: back) { _ in }; throw Failure(description: "altered data was accepted") }
            catch let e as RemoteError { try expect(!FileManager.default.fileExists(atPath: back.path), "tampered storage: nothing is accepted → \(e.message)") }
            vandal.value = false
        }

        // Pairing by invitation
        let a = try PeerKeys.generate(name: "New A", hardware: false, asks: false), b = try PeerKeys.generate(name: "New B", hardware: false, asks: false)
        let host = PeerHost(keys: b, options: PeerNetworkOptions(), find: { _ in nil }) { _, _ in throw PeerProblem.gone }
        let invitation = PeerInvitation(), digits = Box<[String]>([]), other = Box<Peer?>(nil)
        host.acceptPairing(named: nil, confirm: { _, d in digits.value.append(d); return true }) { r in other.value = try? r.get() }
        let box = await host.acceptPairing(invitation, open, folder: store.path)
        let p = try await PeerHost.pair(with: PeerInvitation(invitation.text)!, open, folder: store.path, keys: a) { _, d in digits.value.append(d); return true }
        for _ in 0..<50 where other.value == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        try expect(p.secret == other.value?.secret && digits.value.count == 2 && digits.value[0] == digits.value[1], "paired by invitation through the storage")
        await box.close(); host.stop()
    }
}
#endif
