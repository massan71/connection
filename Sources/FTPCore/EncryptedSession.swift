import CommonCrypto
import CryptoKit
import Foundation

/// The unlocked keys of an encrypted folder. Never stored as such.
public struct VaultKeys: Sendable {
    fileprivate let content: SymmetricKey
    fileprivate let names: SymmetricKey
    let log: SymmetricKey
    /// Write-once storage with a custody log. Sealed into the key file, so the server can't switch it off.
    public let isAntiTamper: Bool

    fileprivate init(master: Data, isAntiTamper: Bool) {
        self.isAntiTamper = isAntiTamper
        let key = SymmetricKey(data: master)
        content = HKDF<SHA512>.deriveKey(inputKeyMaterial: key, info: Data("connection content".utf8), outputByteCount: 32)
        log = HKDF<SHA512>.deriveKey(inputKeyMaterial: key, info: Data("connection custody log".utf8), outputByteCount: 32)
        names = HKDF<SHA512>.deriveKey(inputKeyMaterial: key, info: Data("connection names".utf8), outputByteCount: 32)
    }
}

/// A folder whose contents and names are encrypted on this Mac before they leave it.
///
/// What the server can still see: how many files there are, roughly how large, when
/// they change, and how folders nest. It can delete or swap whole files, but can't
/// read them or alter one unnoticed.
public final class EncryptedSession: RemoteSession, @unchecked Sendable {
    public static let vaultFile = "connection-vault.json"
    private let inner: RemoteSession
    private let base: String
    private let keys: VaultKeys

    /// `base`: the real folder on the server that holds the encrypted one.
    public init(_ inner: RemoteSession, base: String, keys: VaultKeys) {
        self.inner = inner; self.base = RemotePath.normalize(base); self.keys = keys
    }
    public func cancel() { inner.cancel() }

    // MARK: Setting up and unlocking

    private struct Vault: Codable {
        var version = 1
        var antiTamper: Bool
        var salt: Data
        var rounds: UInt32
        var byPassword: Data     // master key, sealed with the password
        var byRecovery: Data     // master key, sealed with the recovery key
    }
    private static let rounds: UInt32 = 1_000_000

    /// Turns `base` (an existing folder) into an encrypted one. Returns the recovery
    /// key, which is shown once: without it or the password the files are gone for good.
    public static func create(on session: RemoteSession, base: String, password: String, antiTamper: Bool = false) async throws -> (keys: VaultKeys, recoveryKey: String) {
        guard try await !session.list(base).contains(where: { $0.name == vaultFile }) else {
            throw RemoteError(reason: .refused, message: "This folder is already encrypted.")
        }
        let master = random(32), recovery = random(32), salt = random(32)
        let vault = Vault(antiTamper: antiTamper, salt: salt, rounds: rounds,
                          byPassword: try seal(master, stretch(password, salt, rounds), purpose("password", antiTamper)),
                          byRecovery: try seal(master, SymmetricKey(data: recovery), purpose("recovery", antiTamper)))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode(vault).write(to: file)
        try await session.upload(file, to: RemotePath.join(RemotePath.normalize(base), vaultFile)) { _ in }
        let text = Base32.encode(recovery).uppercased()
        let groups = stride(from: 0, to: text.count, by: 4).map { String(text.dropFirst($0).prefix(4)) }
        return (VaultKeys(master: master, isAntiTamper: antiTamper), groups.joined(separator: "-"))
    }

    /// `secret` is the password or the recovery key.
    public static func unlock(on session: RemoteSession, base: String, secret: String) async throws -> VaultKeys {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try await session.download(RemotePath.join(RemotePath.normalize(base), vaultFile), to: file) { _ in }
        // The server is not trusted: a silly number of rounds would only freeze the app.
        guard let vault = try? JSONDecoder().decode(Vault.self, from: Data(contentsOf: file)), vault.version == 1,
              (100_000...20_000_000).contains(vault.rounds), vault.salt.count >= 16 else {
            throw RemoteError(reason: .refused, message: "The encrypted folder’s key file is damaged or from a newer version.")
        }
        if let raw = Base32.decode(secret.filter { $0.isLetter || $0.isNumber }.lowercased()), raw.count == 32,
           let master = try? open(vault.byRecovery, SymmetricKey(data: raw), purpose("recovery", vault.antiTamper)) { return VaultKeys(master: master, isAntiTamper: vault.antiTamper) }
        if let master = try? open(vault.byPassword, stretch(secret, vault.salt, vault.rounds), purpose("password", vault.antiTamper)) { return VaultKeys(master: master, isAntiTamper: vault.antiTamper) }
        throw RemoteError(reason: .login, message: "That password doesn’t open this encrypted folder.")
    }

    private static func purpose(_ name: String, _ antiTamper: Bool) -> String { antiTamper ? name + " anti-tamper" : name }
    private static func random(_ n: Int) -> Data { SymmetricKey(size: .init(bitCount: n * 8)).withUnsafeBytes { Data($0) } }
    private static func seal(_ data: Data, _ key: SymmetricKey, _ purpose: String) throws -> Data {
        try AES.GCM.seal(data, using: key, authenticating: Data(purpose.utf8)).combined!
    }
    private static func open(_ data: Data, _ key: SymmetricKey, _ purpose: String) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: Data(purpose.utf8))
    }
    private static func stretch(_ password: String, _ salt: Data, _ rounds: UInt32) throws -> SymmetricKey {
        let secret = Array(password.precomposedStringWithCompatibilityMapping.utf8).map { CChar(bitPattern: $0) }
        var out = [UInt8](repeating: 0, count: 32)
        let status = salt.withUnsafeBytes {
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), secret, secret.count, $0.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512), rounds, &out, out.count)
        }
        guard status == kCCSuccess else { throw RemoteError(reason: .local, message: "Couldn’t prepare the encryption key.") }
        return SymmetricKey(data: out)
    }

    // MARK: Names

    private static let suffix = ".cnx"

    /// The same name always encrypts the same way, or files couldn't be found again.
    /// The nonce is derived from the name itself, so it never repeats for different names.
    private func hide(_ name: String) throws -> String {
        let plain = Data(name.precomposedStringWithCanonicalMapping.utf8)
        guard plain.count <= 125 else { throw RemoteError(reason: .refused, message: "“\(name)” is too long for an encrypted folder. Names can have up to 125 characters.") }
        let box = try AES.GCM.seal(plain, using: keys.names, nonce: nonce(plain))
        return Base32.encode(box.combined!) + Self.suffix
    }
    private func reveal(_ name: String) -> String? {
        guard name.hasSuffix(Self.suffix), let data = Base32.decode(name.dropLast(Self.suffix.count).lowercased()),
              let box = try? AES.GCM.SealedBox(combined: data), let plain = try? AES.GCM.open(box, using: keys.names),
              Data(box.nonce) == Data(nonce(plain)) else { return nil }
        let name = String(decoding: plain, as: UTF8.self)
        return ListingParser.isSafe(name) ? name : nil
    }
    private func nonce(_ plain: Data) -> AES.GCM.Nonce {
        try! AES.GCM.Nonce(data: Data(HMAC<SHA512>.authenticationCode(for: plain, using: keys.names)).prefix(12))
    }
    private func real(_ path: String) throws -> String {
        try path.split(separator: "/").reduce(base) { RemotePath.join($0, try hide(String($1))) }
    }

    // MARK: Contents
    //
    // "CNX1" + 32-byte salt, then 64 KB pieces, each sealed with a key made for this
    // file alone. Each piece's nonce holds its number and whether it is the last, so
    // pieces can't be reordered, dropped or cut off without being noticed.

    private static let magic = Data("CNX1".utf8), headerSize = 36, piece = 65_536, tag = 16

    private static func nonce(_ number: UInt64, last: Bool) -> AES.GCM.Nonce {
        var d = Data([last ? 1 : 0, 0, 0, 0])
        withUnsafeBytes(of: number.bigEndian) { d.append(contentsOf: $0) }
        return try! AES.GCM.Nonce(data: d)
    }
    private func fileKey(_ header: Data) -> SymmetricKey {
        HKDF<SHA512>.deriveKey(inputKeyMaterial: keys.content, salt: header.suffix(32), info: Data("connection file".utf8), outputByteCount: 32)
    }
    static func plainSize(_ size: Int64) -> Int64? {
        let body = size - Int64(headerSize), whole = Int64(piece + tag)
        guard body >= Int64(tag) else { return nil }
        return body - (body + whole - 1) / whole * Int64(tag)
    }

    private func encrypt(_ source: URL, to target: URL) throws {
        let header = Self.magic + Self.random(32), key = fileKey(header)
        FileManager.default.createFile(atPath: target.path, contents: header, attributes: [.posixPermissions: 0o600])
        let input = try FileHandle(forReadingFrom: source), output = try FileHandle(forWritingTo: target)
        defer { try? input.close(); try? output.close() }
        try output.seekToEnd()
        var number: UInt64 = 0, current = try input.read(upToCount: Self.piece) ?? Data()
        while true {
            let next = try input.read(upToCount: Self.piece) ?? Data()
            let box = try AES.GCM.seal(current, using: key, nonce: Self.nonce(number, last: next.isEmpty), authenticating: header)
            try output.write(contentsOf: box.ciphertext + box.tag)
            if next.isEmpty { return }
            current = next; number += 1
        }
    }
    private func decrypt(_ source: URL, to fd: Int32) throws {
        let damaged = RemoteError(reason: .refused, message: "This file is damaged or was changed on the server, so it wasn’t decrypted.")
        let input = try FileHandle(forReadingFrom: source), output = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { try? input.close() }
        guard let header = try input.read(upToCount: Self.headerSize), header.count == Self.headerSize, header.prefix(4) == Self.magic else { throw damaged }
        let key = fileKey(header)
        var number: UInt64 = 0, current = try input.read(upToCount: Self.piece + Self.tag) ?? Data()
        while true {
            let next = try input.read(upToCount: Self.piece + Self.tag) ?? Data()
            guard current.count >= Self.tag,
                  let box = try? AES.GCM.SealedBox(nonce: Self.nonce(number, last: next.isEmpty), ciphertext: current.dropLast(Self.tag), tag: current.suffix(Self.tag)),
                  let plain = try? AES.GCM.open(box, using: key, authenticating: header) else { throw damaged }
            try output.write(contentsOf: plain)
            if next.isEmpty { return }
            current = next; number += 1
        }
    }
    /// Runs heavy work off the caller's thread and gives file errors our own type.
    private func work(_ body: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do { try body(); c.resume() } catch let e as RemoteError { c.resume(throwing: e) }
                catch { c.resume(throwing: RemoteError(reason: .local, message: error.localizedDescription)) }
            }
        }
    }

    // MARK: Operations

    public func connect() async throws -> String { _ = try await inner.connect(); return "/" }
    public func list(_ directory: String) async throws -> [RemoteEntry] {
        // Anything that isn't ours (the key file, files put there by other programs) stays out of sight.
        try await inner.list(real(directory)).compactMap { e in
            guard let name = reveal(e.name) else { return nil }
            var e = e
            e.name = name
            if e.kind == .file { e.size = e.size.flatMap(Self.plainSize) }
            return e
        }
    }
    public func makeDirectory(_ path: String) async throws { try await inner.makeDirectory(real(path)) }
    public func rename(_ from: String, to: String) async throws { try await inner.rename(real(from), to: real(to)) }
    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        var hidden = entry
        hidden.name = try hide(entry.name)
        try await inner.delete(hidden, in: real(directory))
    }
    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try await inner.download(real(path), to: temp, progress: progress)
        // Nothing reaches its final place until every piece has been verified.
        try await work { try LocalFile.writeAtomically(to: local) { try self.decrypt(temp, to: $0) } }
    }
    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let target = try real(path), temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try await work { try self.encrypt(local, to: temp) }
        try await inner.upload(temp, to: target, progress: progress)
    }
}

/// Lower-case letters and digits only, so names survive servers that ignore case.
enum Base32 {
    private static let letters = Array("abcdefghijklmnopqrstuvwxyz234567")
    static func encode(_ data: Data) -> String {
        var out = "", bits = 0, value = 0
        for byte in data {
            value = (value << 8 | Int(byte)) & 0xFFFF; bits += 8
            while bits >= 5 { out.append(letters[value >> (bits - 5) & 31]); bits -= 5 }
        }
        if bits > 0 { out.append(letters[value << (5 - bits) & 31]) }
        return out
    }
    static func decode<S: StringProtocol>(_ s: S) -> Data? {
        var out = Data(), bits = 0, value = 0
        for c in s {
            guard let v = letters.firstIndex(of: c) else { return nil }
            value = (value << 5 | v) & 0xFFFF; bits += 5
            if bits >= 8 { out.append(UInt8(value >> (bits - 8) & 255)); bits -= 8 }
        }
        return out
    }
}
