import CryptoKit
import Foundation

/// One line of the custody log.
public struct CustodyEntry: Codable, Identifiable, Sendable {
    public enum Action: String, Codable, Sendable { case opened, stored, retrieved, verified, handedOver, received }
    public var id: String              // random; also part of the file name
    public var date: Date              // this Mac's clock, not a certified timestamp
    public var action: Action
    public var by: String
    public var path: String
    public var size: Int64?
    public var sha256: String?
    public var note: String?
    /// Fingerprints of the entries this one follows. Usually one; two when people worked at the same time.
    public var after: [String]
}

public struct CustodyReport: Sendable {
    public var intact: [String] = []
    /// Stored according to the log, but no longer there.
    public var missing: [String] = []
    /// There, but not the file that was logged.
    public var altered: [String] = []
    /// There, but never logged.
    public var unlogged: [String] = []
    /// Problems with the log itself.
    public var logProblems: [String] = []
    public var isClean: Bool { missing.isEmpty && altered.isEmpty && unlogged.isEmpty && logProblems.isEmpty }
}

/// The custody log: every entry is a separate encrypted file that names the
/// fingerprint of the one before, so removing or changing any of them shows.
///
/// Limits worth knowing: anyone who has the folder's password could write entries, and
/// a server can only be caught dropping the newest entries by a Mac that has seen them.
public actor CustodyLog {
    static let folder = "/.custody"
    public let person: String
    private let key: SymmetricKey
    private var entries: [String: CustodyEntry] = [:]   // by fingerprint
    private var remembered: Set<String>
    private var loaded = false
    private let remember: @Sendable (Set<String>) -> Void
    public private(set) var problems: [String] = []

    /// `remembered`: the newest fingerprints this Mac has seen; `remember` saves them.
    public init(keys: VaultKeys, person: String, remembered: Set<String>, remember: @escaping @Sendable (Set<String>) -> Void) {
        key = keys.log; self.person = person; self.remembered = remembered; self.remember = remember
    }

    private struct Signed: Codable { var entry: Data; var mac: Data }
    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e }()

    func load(_ vault: EncryptedSession) async throws {
        var found: [String: CustodyEntry] = [:]
        problems = []
        if try await vault.list("/").contains(where: { $0.name == ".custody" }) {
            for file in try await vault.list(Self.folder) {
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: temp) }
                do {
                    try await vault.download(RemotePath.join(Self.folder, file.name), to: temp) { _ in }
                    let signed = try JSONDecoder().decode(Signed.self, from: Data(contentsOf: temp))
                    guard HMAC<SHA512>.isValidAuthenticationCode(signed.mac, authenticating: signed.entry, using: key) else { throw CocoaError(.coderInvalidValue) }
                    let entry = try JSONDecoder().decode(CustodyEntry.self, from: signed.entry)
                    guard file.name.hasSuffix("-\(entry.id).json") else { throw CocoaError(.coderInvalidValue) }
                    found[Self.fingerprint(signed.entry)] = entry
                } catch let e as RemoteError where e.reason != .refused { throw e }
                catch { problems.append("The log entry “\(file.name)” is damaged or was altered.") }
            }
        }
        let gaps = Set(found.values.flatMap(\.after)).subtracting(found.keys)
        if !gaps.isEmpty { problems.append("\(gaps.count) log entr\(gaps.count == 1 ? "y is" : "ies are") missing from the middle of the log.") }
        let dropped = remembered.subtracting(found.keys)
        if !dropped.isEmpty { problems.append("The end of the log is missing: this Mac has seen newer entries than the server now shows.") }
        entries = found
        loaded = true
        if dropped.isEmpty { remembered = heads; remember(remembered) }
    }

    private var heads: Set<String> { Set(entries.keys).subtracting(entries.values.flatMap(\.after)) }
    /// Note this somewhere else, such as in the case file, to prove the log's state later.
    public var fingerprint: String { heads.sorted().map { String($0.prefix(32)) }.joined(separator: "+") }
    public var all: [CustodyEntry] { entries.values.sorted { $0.date < $1.date } }
    func stored(_ path: String) -> CustodyEntry? { entries.values.first { $0.action == .stored && $0.path == path } }
    func ready(_ vault: EncryptedSession) async throws { if !loaded { try await load(vault) } }

    func add(_ action: CustodyEntry.Action, _ path: String, size: Int64? = nil, sha256: String? = nil, note: String? = nil, _ vault: EncryptedSession) async throws {
        let entry = CustodyEntry(id: UUID().uuidString.lowercased(), date: Date(), action: action, by: person, path: path, size: size,
                                 sha256: sha256, note: note, after: heads.sorted())
        let data = try Self.encoder.encode(entry)
        let signed = Signed(entry: data, mac: Data(HMAC<SHA512>.authenticationCode(for: data, using: key)))
        // Counted before the upload: another entry written meanwhile then follows this one.
        let print = Self.fingerprint(data)
        entries[print] = entry
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try Self.encoder.encode(signed).write(to: temp)
        do {
            try await vault.ensureDirectory(Self.folder)
            try await vault.upload(temp, to: "\(Self.folder)/\(Int(entry.date.timeIntervalSince1970 * 1000))-\(entry.id).json") { _ in }
        } catch { if !entries.values.contains(where: { $0.after.contains(print) }) { entries[print] = nil }; throw error }
        remembered = heads; remember(remembered)
    }
    private static func fingerprint(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    /// For the case file: plain text that others can read without this app.
    public func export() -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]; e.dateEncodingStrategy = .iso8601
        struct Export: Encodable { var exported = Date(); var fingerprint: String; var problems: [String]; var entries: [CustodyEntry] }
        return (try? e.encode(Export(fingerprint: fingerprint, problems: problems, entries: all))) ?? Data()
    }
}

/// An encrypted folder for forensic artifacts: files go in once, can't be replaced,
/// renamed or deleted from here, and are checked against the log whenever they come out.
public final class AntiTamperSession: RemoteSession, @unchecked Sendable {
    private let vault: EncryptedSession
    public let log: CustodyLog
    public init(_ vault: EncryptedSession, log: CustodyLog) { self.vault = vault; self.log = log }
    public func cancel() { vault.cancel() }

    private static let readOnly = RemoteError(reason: .refused, message: "This is an Anti-Tamper folder: stored items can’t be changed or deleted.")

    public func connect() async throws -> String {
        let start = try await vault.connect()
        try await log.ready(vault)
        return start
    }
    public func list(_ directory: String) async throws -> [RemoteEntry] {
        try await vault.list(directory).filter { !(RemotePath.normalize(directory) == "/" && $0.name == ".custody") }
    }
    public func makeDirectory(_ path: String) async throws { try check(path); try await vault.makeDirectory(path) }
    public func rename(_ from: String, to: String) async throws { throw Self.readOnly }
    public func delete(_ entry: RemoteEntry, in directory: String) async throws { throw Self.readOnly }
    private func check(_ path: String) throws {
        if path.split(separator: "/").first == ".custody" { throw RemoteError(reason: .refused, message: "That name is reserved for the custody log.") }
    }

    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let path = RemotePath.normalize(path)
        try check(path)
        try await log.ready(vault)
        let name = (path as NSString).lastPathComponent
        if await log.stored(path) != nil { throw Self.readOnly }
        if try await vault.list(RemotePath.parent(path)).contains(where: { $0.name == name }) { throw Self.readOnly }
        let (hash, size) = try await Self.sha256(local)
        try await vault.upload(local, to: path, progress: progress)
        // Read it back: only what the server really holds gets logged.
        let (stored, _) = try await fetchHash(path)
        guard stored == hash else {
            throw RemoteError(reason: .refused, message: "“\(name)” changed while it was being stored, or the server didn’t keep it correctly. It wasn’t logged.")
        }
        try await log.add(.stored, path, size: size, sha256: hash, vault)
    }

    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let path = RemotePath.normalize(path)
        try await log.ready(vault)
        guard let entry = await log.stored(path) else {
            throw RemoteError(reason: .refused, message: "This file isn’t in the custody log, so its origin can’t be confirmed.")
        }
        let temp = local.deletingLastPathComponent().appendingPathComponent(".connection-\(UUID().uuidString).part")
        defer { try? FileManager.default.removeItem(at: temp) }
        try await vault.download(path, to: temp, progress: progress)
        let (hash, size) = try await Self.sha256(temp)
        guard hash == entry.sha256 else { throw RemoteError(reason: .refused, message: "This isn’t the file that was logged: its fingerprint doesn’t match. It wasn’t saved.") }
        try await log.add(.retrieved, path, size: size, sha256: hash, vault)
        do { try FileManager.default.moveItem(at: temp, to: local) } catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
    }

    /// Adds a line about something that happened outside the folder, such as a signed handover.
    public func record(_ action: CustodyEntry.Action, _ path: String, sha256: String? = nil, note: String) async throws {
        try await log.ready(vault)
        try await log.add(action, path, sha256: sha256, note: note, vault)
    }

    /// Reads everything back and compares it with the log.
    public func verify(progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> CustodyReport {
        try await log.load(vault)
        var report = CustodyReport(), present = Set<String>(), folders = ["/"]
        report.logProblems = await log.problems
        while let folder = folders.popLast() {
            for e in try await list(folder) {
                let path = RemotePath.join(folder, e.name)
                if e.kind == .directory { folders.append(path) } else { present.insert(path) }
            }
        }
        var logged: [String: String] = [:]
        for e in await log.all where e.action == .stored { logged[e.path] = e.sha256 }
        for (path, hash) in logged.sorted(by: { $0.key < $1.key }) {
            guard present.contains(path) else { report.missing.append(path); continue }
            progress(path)
            do { if try await fetchHash(path).0 == hash { report.intact.append(path) } else { report.altered.append(path) } }
            catch let e as RemoteError where e.reason == .refused { report.altered.append(path) }
        }
        report.unlogged = present.subtracting(logged.keys).sorted()
        try await log.add(.verified, "/", note: report.isClean ? "\(report.intact.count) intact"
            : "\(report.intact.count) intact, \(report.missing.count) missing, \(report.altered.count) altered, \(report.unlogged.count) unlogged, \(report.logProblems.count) log problems", vault)
        return report
    }

    private func fetchHash(_ path: String) async throws -> (String, Int64) {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try await vault.download(path, to: temp) { _ in }
        return try await Self.sha256(temp)
    }
    private static func sha256(_ url: URL) async throws -> (String, Int64) {
        try await Task.detached {
            do {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                var hash = SHA256(), size: Int64 = 0
                while let d = try file.read(upToCount: 1 << 20), !d.isEmpty { hash.update(data: d); size += Int64(d.count) }
                return (hash.finalize().map { String(format: "%02x", $0) }.joined(), size)
            } catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
        }.value
    }
}
