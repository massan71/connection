import CryptoKit
import Foundation

/// What a sender signs when handing artifacts to another Mac.
public struct HandoverManifest: Codable, Sendable {
    public struct File: Codable, Hashable, Sendable { public var name: String; public var size: Int64; public var sha256: String }
    public var version = 1
    public var id: String
    public var from: String, fromName: String, to: String, toName: String   // fingerprints of the Macs' keys
    public var person: String
    public var note: String
    public var sent: Date, expires: Date                                     // the sending Mac's clock
    public var files: [File]
}
/// What the receiver signs in return, once every file has been checked.
public struct HandoverReceipt: Codable, Sendable {
    public var version = 1
    public var handover: String
    public var manifestSHA256: String
    public var from: String, to: String
    public var person: String
    public var received: Date                                                // the receiving Mac's clock
    public var statement = "Every file arrived and matches its SHA-256 fingerprint."
}

/// Both signatures with everything needed to check them. Holds no file contents and no secrets.
public struct HandoverProof: Codable, Sendable {
    public var about = "Signatures are ECDSA P-256 with SHA-256 over the exact bytes of “manifest” and “receipt” (base64). Keys are X9.63. They show which Macs’ keys signed, not who was at the keyboard; times come from those Macs."
    public var manifest: Data, manifestSignature: Data
    public var receipt: Data, receiptSignature: Data
    public var sender: PeerIdentity, receiver: PeerIdentity

    public var contents: HandoverManifest? { try? Handover.decoder.decode(HandoverManifest.self, from: manifest) }
    public var confirmation: HandoverReceipt? { try? Handover.decoder.decode(HandoverReceipt.self, from: receipt) }
    /// What a trusted timestamp covers.
    public var digest: Data { Data(SHA256.hash(data: manifest + manifestSignature + receipt + receiptSignature)) }
    /// Empty when everything holds. Compare the two fingerprints with the Macs themselves to know whose keys these are.
    public func problems() -> [String] {
        var p: [String] = []
        guard let m = contents, let r = confirmation else { return ["This isn’t a complete handover proof."] }
        if !Handover.valid(manifestSignature, manifest, sender.approve) { p.append("The sender’s signature is wrong.") }
        if !Handover.valid(receiptSignature, receipt, receiver.approve) { p.append("The receiver’s signature is wrong.") }
        if m.from != sender.fingerprint || r.from != m.from { p.append("The sending Mac doesn’t match.") }
        if m.to != receiver.fingerprint || r.to != m.to { p.append("The receiving Mac doesn’t match.") }
        if r.handover != m.id || r.manifestSHA256 != SHA256.hash(data: manifest).hex { p.append("The receipt belongs to a different handover.") }
        return p
    }
    public func file() -> Data { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]; return (try? e.encode(self)) ?? Data() }
}

public enum Handover {
    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; e.dateEncodingStrategy = .iso8601; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
    static func valid(_ signature: Data, _ data: Data, _ key: Data) -> Bool {
        guard let k = try? P256.Signing.PublicKey(x963Representation: key), let s = try? P256.Signing.ECDSASignature(derRepresentation: signature) else { return false }
        return k.isValidSignature(s, for: data)
    }

    /// Opens only with the receiving Mac's private keys, so whatever carries it can't read it.
    private struct Envelope: Codable { var version = 1; var key: Data; var kem: Data?; var contents: Data }
    private struct Contents: Codable { var manifest: Data; var signature: Data }
    private static let piece = 1 << 20

    private static func contentKey(_ secret: Data, _ key: Data, _ kem: Data?, _ from: String, _ to: String) -> SymmetricKey {
        HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: Data(SHA512.hash(data: key + (kem ?? Data()))), info: Data("connection handover 1|\(from)|\(to)".utf8), outputByteCount: 32)
    }
    private static func seal(_ d: Data, _ key: SymmetricKey, _ file: Int, _ n: Int64, last: Bool) throws -> Data {
        let b = try AES.GCM.seal(d, using: key, nonce: AES.GCM.Nonce(data: UInt32(file).bytes + UInt64(n).bytes), authenticating: Data([last ? 1 : 0]))
        return b.ciphertext + b.tag
    }
    private static func unseal(_ d: Data, _ key: SymmetricKey, _ file: Int, _ n: Int64, last: Bool) throws -> Data {
        guard d.count >= 16 else { throw damaged }
        do { return try AES.GCM.open(.init(nonce: .init(data: UInt32(file).bytes + UInt64(n).bytes), ciphertext: d.dropLast(16), tag: d.suffix(16)), using: key, authenticating: Data([last ? 1 : 0])) }
        catch { throw damaged }
    }
    private static let damaged = RemoteError(reason: .certificate, message: "The sealed artifacts are damaged or aren’t meant for this Mac. Nothing was kept.")

    public struct Package: Sendable { public let url: URL; public let manifest: Data; public let signature: Data; public let size: Int64 }

    /// Fingerprints the files, has the user approve and sign, then seals everything for the receiving Mac.
    public static func pack(_ files: [(name: String, url: URL)], _ me: PeerKeys, to other: PeerIdentity, person: String, note: String, validFor: TimeInterval = 86_400) async throws -> Package {
        try await background {
            guard !files.isEmpty, files.count < 100_000 else { throw RemoteError(reason: .refused, message: "There are no files to hand over.") }
            let listed = try files.map { f -> HandoverManifest.File in
                let (h, n) = try sha256(f.url)
                return .init(name: f.name, size: n, sha256: h)
            }
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let m = HandoverManifest(id: UUID().uuidString.lowercased(), from: me.identity.fingerprint, fromName: me.identity.name, to: other.fingerprint, toName: other.name,
                                     person: person, note: note, sent: now, expires: now + validFor, files: listed)
            let manifest = try encoder.encode(m)
            let signature = try me.approve(manifest, reason: "sign the handover of \(files.count == 1 ? "“\(files[0].name)”" : "\(files.count) files") to \(other.name)")

            let once = P256.KeyAgreement.PrivateKey()
            var secret = try once.sharedSecretFromKeyAgreement(with: .init(x963Representation: other.agree)).withUnsafeBytes { Data($0) }, kem: Data?
            if #available(macOS 26, *), let k = other.kem {
                let r = try MLKEM1024.PublicKey(rawRepresentation: k).encapsulate()
                kem = r.encapsulated; secret += r.sharedSecret.withUnsafeBytes { Data($0) }
            }
            let public_ = once.publicKey.x963Representation, key = contentKey(secret, public_, kem, m.from, m.to)
            let head = try JSONEncoder().encode(Envelope(key: public_, kem: kem, contents: seal(JSONEncoder().encode(Contents(manifest: manifest, signature: signature)), key, 0, 0, last: true)))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("connection-handover-\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: url.path, contents: UInt32(head.count).bytes + head, attributes: [.posixPermissions: 0o600]) else { throw LocalFile.error("Can’t write a temporary file") }
            do {
                let out = try FileHandle(forWritingTo: url)
                defer { try? out.close() }
                try out.seekToEnd()
                for (i, f) in files.enumerated() {
                    let file = try FileHandle(forReadingFrom: f.url)
                    defer { try? file.close() }
                    var n: Int64 = 0, left = listed[i].size, hash = SHA256()
                    repeat {
                        let d = try file.read(upToCount: Int(min(Int64(piece), left))) ?? Data()
                        guard d.count == Int(min(Int64(piece), left)) else { throw RemoteError(reason: .local, message: "“\(f.name)” changed while it was being sealed. Nothing was sent.") }
                        left -= Int64(d.count); hash.update(data: d)
                        try out.write(contentsOf: seal(d, key, i + 1, n, last: left == 0)); n += 1
                    } while left > 0
                    guard hash.finalize().hex == listed[i].sha256 else { throw RemoteError(reason: .local, message: "“\(f.name)” changed while it was being sealed. Nothing was sent.") }
                }
                return Package(url: url, manifest: manifest, signature: signature, size: Int64(try out.offset()))
            } catch { try? FileManager.default.removeItem(at: url); throw error }
        }
    }

    public struct Opened: Sendable { public let manifest: HandoverManifest; public let raw: Data; public let signature: Data; public let folder: URL }

    /// Opens a package, and hands out files only when signature, sender, receiver, expiry and every fingerprint are right.
    /// `isNew` says whether a handover with this id was never received before.
    public static func open(_ package: URL, _ me: PeerKeys, from other: PeerIdentity, isNew: @escaping @Sendable (String) -> Bool) async throws -> Opened {
        try await background {
            let file = try FileHandle(forReadingFrom: package)
            defer { try? file.close() }
            func exactly(_ n: Int) throws -> Data {
                var d = Data()
                while d.count < n { guard let more = try file.read(upToCount: n - d.count), !more.isEmpty else { throw damaged }; d += more }
                return d
            }
            let n = try exactly(4).reduce(0) { $0 << 8 | Int($1) }
            guard n < 64 << 20, let e = try? JSONDecoder().decode(Envelope.self, from: exactly(n)), e.version == 1, (e.kem == nil) == (me.identity.kem == nil) || other.kem == nil else { throw damaged }
            guard var secret = try? me.agree(with: e.key) else { throw damaged }
            if let k = e.kem { guard let s = try? me.decapsulate(k) else { throw damaged }; secret += s }
            let key = contentKey(secret, e.key, e.kem, other.fingerprint, me.identity.fingerprint)
            guard let c = try? JSONDecoder().decode(Contents.self, from: unseal(e.contents, key, 0, 0, last: true)), let m = try? decoder.decode(HandoverManifest.self, from: c.manifest) else { throw damaged }
            guard valid(c.signature, c.manifest, other.approve), m.from == other.fingerprint else { throw RemoteError(reason: .certificate, message: "The signature isn’t the paired Mac’s. Nothing was kept.") }
            guard m.to == me.identity.fingerprint else { throw RemoteError(reason: .certificate, message: "These artifacts were signed over to a different Mac. Nothing was kept.") }
            guard isNew(m.id) else { throw RemoteError(reason: .refused, message: "This handover was already received once. It can’t be delivered again.") }
            guard m.expires > Date(), m.sent < Date() + 600 else { throw RemoteError(reason: .refused, message: "This handover has expired, or the two Macs’ clocks disagree.") }

            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("connection-received-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                guard Set(m.files.map { $0.name.lowercased() }).count == m.files.count else { throw damaged }
                for (i, f) in m.files.enumerated() {
                    let parts = f.name.split(separator: "/", omittingEmptySubsequences: false)
                    guard f.size >= 0, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\0") }) else { throw damaged }
                    let url = folder.appendingPathComponent(f.name)
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw LocalFile.error("Can’t write “\(f.name)”") }
                    let out = try FileHandle(forWritingTo: url)
                    defer { try? out.close() }
                    var left = f.size, hash = SHA256(), k: Int64 = 0
                    repeat {
                        let size = Int(min(Int64(piece), left)), d = try unseal(exactly(size + 16), key, i + 1, k, last: left - Int64(size) == 0)
                        left -= Int64(size); k += 1; hash.update(data: d); try out.write(contentsOf: d)
                    } while left > 0
                    guard hash.finalize().hex == f.sha256 else { throw RemoteError(reason: .certificate, message: "“\(f.name)” doesn’t match its signed fingerprint. Nothing was kept.") }
                }
                guard try file.read(upToCount: 1)?.isEmpty ?? true else { throw damaged }
            } catch { try? FileManager.default.removeItem(at: folder); throw error }
            return Opened(manifest: m, raw: c.manifest, signature: c.signature, folder: folder)
        }
    }

    /// Signs the receipt, after Touch ID, and returns the finished proof.
    public static func acknowledge(_ o: Opened, _ me: PeerKeys, from other: PeerIdentity, person: String) async throws -> HandoverProof {
        try await background {
            let r = HandoverReceipt(handover: o.manifest.id, manifestSHA256: SHA256.hash(data: o.raw).hex, from: o.manifest.from, to: o.manifest.to, person: person, received: Date())
            let data = try encoder.encode(r)
            return HandoverProof(manifest: o.raw, manifestSignature: o.signature, receipt: data, receiptSignature: try me.approve(data, reason: "sign for receiving artifacts from \(other.name)"),
                                 sender: other, receiver: me.identity)
        }
    }

    static func sha256(_ url: URL) throws -> (String, Int64) {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var hash = SHA256(), size: Int64 = 0
            while let d = try file.read(upToCount: 1 << 20), !d.isEmpty { hash.update(data: d); size += Int64(d.count) }
            return (hash.finalize().hex, size)
        } catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
    }
    static func background<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                do { c.resume(returning: try body()) } catch let e as RemoteError { c.resume(throwing: e) }
                catch { c.resume(throwing: RemoteError(reason: .local, message: error.localizedDescription)) }
            }
        }
    }
}

/// A trusted timestamp (RFC 3161): an outside authority signs that a fingerprint existed at a certain time.
/// Only the fingerprint is sent. The answer is kept as it came, to be checked with e.g. `openssl ts -verify`.
public enum TrustedTimestamp {
    public static func request(_ digest: Data, from authority: URL) async throws -> Data {
        let random = Data([0x01]) + SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }.prefix(8)
        func der(_ tag: UInt8, _ d: Data) -> Data { Data([tag, UInt8(d.count)]) + d }
        let algorithm = der(0x30, Data([0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00]))   // SHA-256
        let body = der(0x30, der(0x02, Data([1])) + der(0x30, algorithm + der(0x04, digest)) + der(0x02, random) + Data([0x01, 0x01, 0xFF]))
        var r = URLRequest(url: authority, timeoutInterval: 30)
        r.httpMethod = "POST"; r.httpBody = body
        r.setValue("application/timestamp-query", forHTTPHeaderField: "Content-Type")
        let failed = RemoteError(reason: .network, message: "The timestamp service didn’t give a valid answer.")
        let (d, response) = try await URLSession(configuration: .ephemeral).data(for: r)
        // Granted, and about exactly this fingerprint and this request.
        guard (response as? HTTPURLResponse)?.statusCode == 200, d.count < 1 << 20, d.range(of: digest) != nil, d.range(of: der(0x02, random)) != nil,
              let status = d.range(of: Data([0x02, 0x01]), in: 0..<min(16, d.count)), status.upperBound < d.count, d[status.upperBound] <= 1 else { throw failed }
        return d
    }
}
