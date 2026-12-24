import CryptoKit
import Foundation

/// A server's file, opened on this Mac. Tells when it was saved with different contents, and whether someone else changed it on the server.
public actor FileEditor {
    public nonisolated let remote: String, folder: URL, local: URL
    private var mark: Change.Mark
    private var sent = ""                    // fingerprint of what the server has
    private var last: Stamp?, looked: Stamp?

    /// `folder` must not exist yet; it's only for this file.
    public init(_ entry: RemoteEntry, in directory: String, folder: URL) {
        remote = RemotePath.join(directory, entry.name); self.folder = folder
        local = folder.appendingPathComponent(entry.name); mark = .init(entry)
    }
    public func open(_ pool: FastAdapt) async throws {
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) } catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
        do { try await pool.run([FileJob(isUpload: false, remote: remote, local: local, size: mark.size ?? 0)]) } catch { try? FileManager.default.removeItem(at: folder); throw error }
        // As with any download, macOS checks programs in it before running them.
        let q = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));Connection;"
        _ = q.withCString { setxattr(local.path, "com.apple.quarantine", $0, strlen($0), 0, 0) }
        sent = try Self.fingerprint(local); looked = Stamp(local); last = looked
        note()
    }

    /// A copy of the file if it was saved with other contents and has been left alone since the last call. nil: nothing to send.
    public func saved() throws -> URL? {
        guard let now = Stamp(local) else { return nil }   // apps replace files when saving, so it can be gone for a moment
        defer { last = now }
        guard now == last, now != looked else { return nil }
        return try copyIfDifferent(now)
    }
    /// The same, without waiting for the file to settle; for closing.
    public func unsent() throws -> URL? { try Stamp(local).flatMap { try copyIfDifferent($0) } }
    private func copyIfDifferent(_ now: Stamp) throws -> URL? {
        let copy = folder.appendingPathComponent(".sending-\(UUID().uuidString)")
        do { try FileManager.default.copyItem(at: local, to: copy) } catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
        if try Self.fingerprint(copy) != sent { return copy }
        try? FileManager.default.removeItem(at: copy); looked = now
        return nil
    }

    /// Has the file on the server been changed or removed since it was opened or last sent?
    public func changedElsewhere(_ session: RemoteSession) async throws -> Bool {
        try await session.list(RemotePath.parent(remote)).first { $0.name == (remote as NSString).lastPathComponent }.map { !mark.matches(.init($0)) } ?? true
    }
    /// After `copy` was uploaded.
    public func didSend(_ copy: URL, _ session: RemoteSession) async throws {
        sent = try Self.fingerprint(copy)
        try? FileManager.default.removeItem(at: copy)
        looked = nil   // looked at once more, in case it was saved again meanwhile
        if let e = try await session.list(RemotePath.parent(remote)).first(where: { $0.name == (remote as NSString).lastPathComponent }) { mark = .init(e) }
        note()
    }
    public func close() { try? FileManager.default.removeItem(at: folder) }

    private static let noteName = ".connection-edit.json"
    private struct Note: Codable { var name: String, remote: String, sent: String }
    private func note() { try? JSONEncoder().encode(Note(name: local.lastPathComponent, remote: remote, sent: sent)).write(to: folder.appendingPathComponent(Self.noteName), options: .atomic) }
    private static func fingerprint(_ u: URL) throws -> String { Checksum.hex(try Checksum.hash(u, SHA256())) }

    /// Clears what an earlier run left behind, and returns the files with changes that never reached the server.
    public static func leftovers(in parent: URL) -> [URL] {
        var out: [URL] = []
        for folder in (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? [] {
            guard let d = try? Data(contentsOf: folder.appendingPathComponent(noteName)), let n = try? JSONDecoder().decode(Note.self, from: d) else { continue }
            let file = folder.appendingPathComponent(n.name)
            if let now = try? fingerprint(file), now != n.sent { out.append(file) } else { try? FileManager.default.removeItem(at: folder) }
        }
        return out
    }
}

/// Tells whether a file on this Mac was touched.
public struct Stamp: Codable, Equatable, Sendable {
    var size: Int64, modified: Int64, node: UInt64
    init?(_ url: URL) {
        var s = stat()
        guard lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { return nil }
        size = s.st_size; modified = Int64(s.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(s.st_mtimespec.tv_nsec); node = s.st_ino
    }
}
