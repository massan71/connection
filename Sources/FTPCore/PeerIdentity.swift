import CryptoKit
import Foundation
import LocalAuthentication

/// What another Mac may know about this one: its public keys. Private keys never leave the Mac that made them.
public struct PeerIdentity: Codable, Hashable, Sendable {
    public var name: String
    /// Proves this Mac, at the start of every connection and again and again while it lasts (P-256).
    public let sign: Data
    /// Signs artifact handovers, after Touch ID or the Mac's password (P-256).
    public let approve: Data
    /// Opens artifacts sealed for this Mac (P-256, together with `kem`).
    public let agree: Data
    /// ML-KEM-1024, against future quantum computers. nil on macOS versions without it.
    public let kem: Data?

    public var fingerprint: String {
        var h = SHA256()
        for part in [sign, approve, agree, kem ?? Data()] { h.update(data: UInt32(part.count).bytes); h.update(data: part) }
        return h.finalize().hex
    }
    /// For people to read out and compare.
    public var readableFingerprint: String {
        let f = Array(fingerprint.prefix(32))
        return stride(from: 0, to: 32, by: 4).map { String(f[$0..<$0 + 4]) }.joined(separator: " ")
    }
}

/// This Mac's private keys. In the Secure Enclave where there is one, so that not even this app can read them out:
/// what gets saved is then only usable by this Mac's chip.
public struct PeerKeys: Codable, Sendable {
    struct Key: Codable, Sendable { var hardware: Bool; var data: Data }
    private var signing: Key, approving: Key, agreeing: Key, kem: Key?
    public private(set) var identity: PeerIdentity
    /// Off only for tests, which can't press a finger on the sensor.
    private var asks: Bool

    public var usesSecureEnclave: Bool { signing.hardware }
    public func renamed(_ name: String) -> PeerKeys { var k = self; k.identity.name = name; return k }

    public static func generate(name: String, hardware: Bool = SecureEnclave.isAvailable, asks: Bool = true) throws -> PeerKeys {
        let s: Key, a: Key, g: Key, sp: Data, ap: Data, gp: Data
        if hardware {
            let x = try SecureEnclave.P256.Signing.PrivateKey(); s = Key(hardware: true, data: x.dataRepresentation); sp = x.publicKey.x963Representation
            guard let present = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, asks ? [.privateKeyUsage, .userPresence] : [.privateKeyUsage], nil) else {
                throw RemoteError(reason: .local, message: "This Mac couldn’t create a protected signing key.")
            }
            let y = try SecureEnclave.P256.Signing.PrivateKey(accessControl: present); a = Key(hardware: true, data: y.dataRepresentation); ap = y.publicKey.x963Representation
            let z = try SecureEnclave.P256.KeyAgreement.PrivateKey(); g = Key(hardware: true, data: z.dataRepresentation); gp = z.publicKey.x963Representation
        } else {
            let x = P256.Signing.PrivateKey(); s = Key(hardware: false, data: x.rawRepresentation); sp = x.publicKey.x963Representation
            let y = P256.Signing.PrivateKey(); a = Key(hardware: false, data: y.rawRepresentation); ap = y.publicKey.x963Representation
            let z = P256.KeyAgreement.PrivateKey(); g = Key(hardware: false, data: z.rawRepresentation); gp = z.publicKey.x963Representation
        }
        var kem: Key?, kp: Data?
        if #available(macOS 26, *) {
            if hardware, let k = try? SecureEnclave.MLKEM1024.PrivateKey() { kem = Key(hardware: true, data: k.dataRepresentation); kp = k.publicKey.rawRepresentation }
            else { let k = try MLKEM1024.PrivateKey(); kem = Key(hardware: false, data: k.integrityCheckedRepresentation); kp = k.publicKey.rawRepresentation }
        }
        return PeerKeys(signing: s, approving: a, agreeing: g, kem: kem, identity: PeerIdentity(name: name, sign: sp, approve: ap, agree: gp, kem: kp), asks: asks)
    }

    func prove(_ data: Data) throws -> Data {
        signing.hardware ? try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: signing.data).signature(for: data).derRepresentation
            : try P256.Signing.PrivateKey(rawRepresentation: signing.data).signature(for: data).derRepresentation
    }
    /// Waits for Touch ID or the Mac's password, so never call it on the main thread.
    func approve(_ data: Data, reason: String) throws -> Data {
        let context = LAContext()
        context.localizedReason = reason
        if approving.hardware {
            do { return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: approving.data, authenticationContext: context).signature(for: data).derRepresentation }
            catch { throw RemoteError(reason: .cancelled, message: "The handover wasn’t signed.") }
        }
        if asks {
            let done = DispatchSemaphore(value: 0); nonisolated(unsafe) var ok = false
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { r, _ in ok = r; done.signal() }
            done.wait()
            guard ok else { throw RemoteError(reason: .cancelled, message: "The handover wasn’t signed.") }
        }
        return try P256.Signing.PrivateKey(rawRepresentation: approving.data).signature(for: data).derRepresentation
    }
    func agree(with other: Data) throws -> Data {
        let p = try P256.KeyAgreement.PublicKey(x963Representation: other)
        let s = agreeing.hardware ? try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: agreeing.data).sharedSecretFromKeyAgreement(with: p)
            : try P256.KeyAgreement.PrivateKey(rawRepresentation: agreeing.data).sharedSecretFromKeyAgreement(with: p)
        return s.withUnsafeBytes { Data($0) }
    }
    func decapsulate(_ c: Data) throws -> Data {
        guard #available(macOS 26, *), let kem else { throw PeerProblem.broken }
        let s = kem.hardware ? try SecureEnclave.MLKEM1024.PrivateKey(dataRepresentation: kem.data).decapsulate(c)
            : try MLKEM1024.PrivateKey(integrityCheckedRepresentation: kem.data).decapsulate(c)
        return s.withUnsafeBytes { Data($0) }
    }
}

/// A Mac this one was paired with.
public struct Peer: Codable, Identifiable, Hashable, Sendable {
    public struct MeetingPlace: Codable, Hashable, Sendable {
        public var server: UUID, folder: String
        public init(server: UUID, folder: String) { self.server = server; self.folder = folder }
    }
    public var identity: PeerIdentity
    /// Worked out by both Macs on their own when pairing; never sent.
    var secret: Data
    /// What that Mac sees here; nil: nothing.
    public var sharedFolder: String?
    public var mayChange = false
    public var meetingPlace: MeetingPlace?
    /// "host:port", for a Mac that can be reached directly, such as over a VPN.
    public var address: String?
    public var id: String { identity.fingerprint }
    public init(identity: PeerIdentity, secret: Data) { self.identity = identity; self.secret = secret }
    func derived(_ purpose: String) -> SymmetricKey {
        HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), info: Data("connection \(purpose)".utf8), outputByteCount: 32)
    }
}

enum PeerProblem {
    static let broken = RemoteError(reason: .certificate, message: "The secure connection failed a check, so it was closed. Nothing more was sent.")
    static let impostor = RemoteError(reason: .certificate, message: "Blocked: whatever answered isn’t the Mac you paired with. Its identity doesn’t match. If that Mac was reinstalled, pair it again; otherwise someone may be trying to get in between.")
    static let stranger = RemoteError(reason: .login, message: "Blocked: whatever answered either isn’t the Mac you paired with, or no longer accepts this one. If the pairing was removed there, pair again and compare the digits; otherwise someone may be trying to get in between.")
    static let gone = RemoteError(reason: .network, message: "The connection to the other Mac ended.")
}

extension FixedWidthInteger { var bytes: Data { withUnsafeBytes(of: bigEndian) { Data($0) } } }
extension Sequence where Element == UInt8 { var hex: String { map { String(format: "%02x", $0) }.joined() } }

// MARK: A secure channel over any link

/// Moves bytes between two Macs, in order. Knows nothing about security.
public protocol PeerLink: AnyObject, Sendable {
    func write(_ data: Data) async throws
    /// The next bytes, at least one.
    func read() async throws -> Data
    func close()
}

/// Encrypts and authenticates everything on a link. A single wrong, missing, repeated or reordered byte ends it.
/// Used by one task at a time.
final class SecureChannel: @unchecked Sendable {
    let link: PeerLink
    private var buffer = Data()
    private var sealing: SymmetricKey?, opening: SymmetricKey?
    private var sent: UInt64 = 0, received: UInt64 = 0
    /// Ties the next identity check to this very connection.
    private(set) var binding = Data()
    private(set) var peer: Peer?
    private(set) var isPostQuantum = false
    private(set) var proven = Date.distantPast
    private(set) var bytesSinceProof: Int64 = 0
    private static let piece = 1 << 16

    init(_ link: PeerLink) { self.link = link }

    private func take(_ n: Int) async throws -> Data {
        while buffer.count < n {
            let d = try await link.read()
            if buffer.isEmpty { buffer = d } else { buffer.append(d) }
        }
        let d = Data(buffer.prefix(n))
        buffer = buffer.dropFirst(n)
        if buffer.isEmpty { buffer = Data() }
        return d
    }
    private static func nonce(_ n: UInt64) throws -> AES.GCM.Nonce { try AES.GCM.Nonce(data: Data(count: 4) + n.bytes) }

    func send(_ message: Data) async throws {
        guard let sealing else { return try await link.write(UInt32(message.count).bytes + message) }
        var out = Data(capacity: message.count + message.count / Self.piece * 24 + 64), at = message.startIndex
        repeat {
            let end = min(at + Self.piece, message.endIndex), last = end == message.endIndex
            let head = UInt32(end - at + 17).bytes
            let box = try AES.GCM.seal(Data([last ? 1 : 0]) + message[at..<end], using: sealing, nonce: Self.nonce(sent), authenticating: head)
            sent += 1; at = end
            out.append(head); out.append(box.ciphertext); out.append(box.tag)
        } while at < message.endIndex
        bytesSinceProof += Int64(out.count)
        try await link.write(out)
    }
    func receive(limit: Int = 9 << 20, progress: ((Int) -> Void)? = nil) async throws -> Data {
        var out = Data()
        while true {
            let head = try await take(4), n = head.reduce(0) { $0 << 8 | Int($1) }
            guard let opening else {
                guard n <= Self.piece else { throw PeerProblem.broken }
                return try await take(n)
            }
            guard n >= 17, n <= Self.piece + 17, out.count + n <= limit + 17 else { throw PeerProblem.broken }
            let body = try await take(n)
            guard let box = try? AES.GCM.SealedBox(nonce: Self.nonce(received), ciphertext: body.prefix(n - 16), tag: body.suffix(16)),
                  let plain = try? AES.GCM.open(box, using: opening, authenticating: head) else { link.close(); throw PeerProblem.broken }
            received += 1; bytesSinceProof += Int64(n)
            out.append(plain.dropFirst()); progress?(n - 17)
            if plain.first == 1 { return out }
        }
    }

    // MARK: Proving who is there

    private struct Hello: Codable { var version = 1; var key: Data; var kem: Data?; var random: Data }
    private struct Proof: Codable { var fingerprint: String; var signature: Data }

    /// Both Macs prove their identities to each other and agree on new keys, which exist only for this connection.
    /// Repeated regularly inside the running channel. `find` returns the paired Mac with a fingerprint, or nil to refuse.
    ///
    /// The caller proves itself first, so a stranger who connects learns nothing about this Mac.
    func prove(_ me: PeerKeys, isCaller: Bool, find: (String) -> Peer?, expected: String?) async throws {
        let mine = Curve25519.KeyAgreement.PrivateKey(), before = binding, known = peer?.id
        let hello: Data, answer: Data
        var secret: Data, usedKEM = false
        do {
            if isCaller {
                var h = Hello(key: mine.publicKey.rawRepresentation, random: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
                var open: ((Data) throws -> Data)?
                if #available(macOS 26, *), me.identity.kem != nil {
                    let k = try MLKEM1024.PrivateKey(); h.kem = k.publicKey.rawRepresentation
                    open = { try k.decapsulate($0).withUnsafeBytes { Data($0) } }
                }
                hello = try JSONEncoder().encode(h); try await send(hello)
                answer = try await receive()
                let a = try JSONDecoder().decode(Hello.self, from: answer)
                secret = try mine.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: a.key)).withUnsafeBytes { Data($0) }
                if let c = a.kem, let open { secret += try open(c); usedKEM = true }
            } else {
                hello = try await receive()
                let h = try JSONDecoder().decode(Hello.self, from: hello)
                guard h.version == 1 else { throw PeerProblem.broken }
                secret = try mine.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: h.key)).withUnsafeBytes { Data($0) }
                var a = Hello(key: mine.publicKey.rawRepresentation, random: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
                if #available(macOS 26, *), me.identity.kem != nil, let k = h.kem {
                    let r = try MLKEM1024.PublicKey(rawRepresentation: k).encapsulate()
                    a.kem = r.encapsulated; secret += r.sharedSecret.withUnsafeBytes { Data($0) }; usedKEM = true
                }
                answer = try JSONEncoder().encode(a); try await send(answer)
            }
        } catch let e as RemoteError { throw e } catch { throw PeerProblem.broken }

        let transcript = Data(SHA512.hash(data: UInt32(hello.count).bytes + hello + UInt32(answer.count).bytes + answer + before))
        func key(_ label: String, _ extra: Data = Data()) -> SymmetricKey {
            HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: transcript + extra, info: Data("connection peer 1 \(label)".utf8), outputByteCount: 32)
        }
        func statement(_ role: String, _ from: String, _ to: String) -> Data { Data("connection peer 1 \(role)|\(from)|\(to)|".utf8) + transcript }
        let myPrint = me.identity.fingerprint, zero = try AES.GCM.Nonce(data: Data(count: 12))
        func sendProof(_ label: String, to other: String) async throws {
            let p = try JSONEncoder().encode(Proof(fingerprint: myPrint, signature: me.prove(statement(label, myPrint, other))))
            let b = try AES.GCM.seal(p, using: key(label), nonce: zero)
            try await send(b.ciphertext + b.tag)
        }
        func readProof(_ label: String) async throws -> Peer? {
            let d = try await receive()
            guard d.count > 16, let b = try? AES.GCM.SealedBox(nonce: zero, ciphertext: d.dropLast(16), tag: d.suffix(16)), let plain = try? AES.GCM.open(b, using: key(label)),
                  let p = try? JSONDecoder().decode(Proof.self, from: plain) else { throw PeerProblem.broken }
            guard let other = find(p.fingerprint), other.id == p.fingerprint, let k = try? P256.Signing.PublicKey(x963Representation: other.identity.sign),
                  let s = try? P256.Signing.ECDSASignature(derRepresentation: p.signature), k.isValidSignature(s, for: statement(label, p.fingerprint, myPrint)) else { return nil }
            return other
        }
        let other: Peer
        if isCaller {
            guard let expected else { throw PeerProblem.broken }
            try await sendProof("caller", to: expected)
            let them: Peer?
            do { them = try await readProof("host") } catch let e as RemoteError where e.reason == .network { throw known == nil ? PeerProblem.stranger : e }
            guard let them, them.id == expected else { link.close(); throw PeerProblem.impostor }
            other = them
        } else {
            guard let them = try await readProof("caller"), known == nil || known == them.id else { link.close(); throw PeerProblem.impostor }
            other = them
            try await sendProof("host", to: them.id)
        }
        // Two Macs that both have post-quantum keys never do without, whatever someone in between removed.
        guard usedKEM || other.identity.kem == nil || me.identity.kem == nil else { link.close(); throw PeerProblem.broken }
        let calls = key("caller data", other.secret), hosts = key("host data", other.secret)
        sealing = isCaller ? calls : hosts; opening = isCaller ? hosts : calls
        sent = 0; received = 0; bytesSinceProof = 0
        binding = key("binding", other.secret).withUnsafeBytes { Data($0) }
        isPostQuantum = usedKEM; peer = other; proven = Date()
    }
}

// MARK: Pairing

/// Introduces two Macs. Both show the same nine digits; only if the people compare them and agree is anything saved.
///
/// The caller commits to its keys before seeing the other's, so someone in between gets a single
/// one-in-a-billion guess rather than time to search for keys that happen to give the same digits.
public enum PeerPairing {
    private struct Card: Codable { var identity: PeerIdentity; var random: Data }

    public static func run(_ link: PeerLink, _ me: PeerKeys, isCaller: Bool, confirm: @escaping @Sendable (_ other: PeerIdentity, _ digits: String) async -> Bool) async throws -> Peer {
        let c = SecureChannel(link), mine = try JSONEncoder().encode(Card(identity: me.identity, random: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }))
        do {
            let theirs: Data
            if isCaller {
                try await c.send(Data(SHA256.hash(data: mine)))
                theirs = try await c.receive()
                try await c.send(mine)
            } else {
                let promise = try await c.receive()
                try await c.send(mine)
                theirs = try await c.receive()
                guard Data(SHA256.hash(data: theirs)) == promise else { throw PeerProblem.broken }
            }
            let card = try JSONDecoder().decode(Card.self, from: theirs), pair = isCaller ? mine + theirs : theirs + mine
            guard card.identity.fingerprint != me.identity.fingerprint else { throw RemoteError(reason: .refused, message: "This Mac can’t be paired with itself.") }
            guard (1...100).contains(card.identity.name.count), [card.identity.sign, card.identity.approve].allSatisfy({ (try? P256.Signing.PublicKey(x963Representation: $0)) != nil }),
                  (try? P256.KeyAgreement.PublicKey(x963Representation: card.identity.agree)) != nil else { throw PeerProblem.broken }
            let n = SHA512.hash(data: Data("connection pairing 1".utf8) + pair).prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000_000
            let d = Array(String(format: "%09llu", n)), digits = [d[0..<3], d[3..<6], d[6..<9]].map { String($0) }.joined(separator: " ")
            guard await confirm(card.identity, digits) else { throw RemoteError(reason: .cancelled, message: "Pairing was cancelled.") }
            try await c.send(Data("ok".utf8))
            guard try await c.receive() == Data("ok".utf8) else { throw PeerProblem.broken }
            // Each now proves that it holds the private keys, and both arrive at a shared secret.
            let blank = Peer(identity: card.identity, secret: Data())
            try await c.prove(me, isCaller: isCaller, find: { $0 == blank.id ? blank : nil }, expected: blank.id)
            try await c.send(Data("done".utf8)); _ = try await c.receive()
            return Peer(identity: card.identity, secret: c.binding)
        } catch let e as RemoteError where e.reason == .network { throw RemoteError(reason: .network, message: "The other Mac cancelled the pairing or went away.") }
        catch is DecodingError { throw PeerProblem.broken }
    }
}
