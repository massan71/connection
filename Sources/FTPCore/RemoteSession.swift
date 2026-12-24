import Foundation

/// What every kind of server can do. Paths are absolute and "/"-separated.
public protocol RemoteSession: AnyObject, Sendable {
    /// Signs in and returns the starting directory.
    func connect() async throws -> String
    func list(_ directory: String) async throws -> [RemoteEntry]
    func makeDirectory(_ path: String) async throws
    func rename(_ from: String, to: String) async throws
    /// Deletes an entry, including a folder's contents. Links are removed, never followed.
    func delete(_ entry: RemoteEntry, in directory: String) async throws
    /// Fails if `local` already exists; never leaves a partial file there.
    func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws
    /// Replaces any existing remote file.
    func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws
    /// Permanently stops this session, aborting whatever is running.
    func cancel()
}

extension RemoteSession {
    /// Creates the folder unless it is already there.
    public func ensureDirectory(_ path: String) async throws {
        do { try await makeDirectory(path) } catch let error as RemoteError where error.reason == .refused {
            do { _ = try await list(path) } catch { throw error }
        }
    }
}

public struct RemoteError: LocalizedError, Sendable {
    public enum Reason: Sendable { case cancelled, login, certificate, tlsUnavailable, refused, network, local }
    public var reason: Reason
    public var message: String
    public var errorDescription: String? { message }
    public init(reason: Reason, message: String) { self.reason = reason; self.message = message }
}

/// A SOCKS5 proxy such as Tor. Server names are looked up by the proxy, and if it
/// is down connections fail rather than going out directly.
public struct SOCKSProxy: Codable, Hashable, Sendable {
    public var host: String
    public var port: Int
    public init(host: String, port: Int) { self.host = host; self.port = port }
    public static let torBrowser = SOCKSProxy(host: "127.0.0.1", port: 9150)
    public static let torService = SOCKSProxy(host: "127.0.0.1", port: 9050)
}

public struct LogLine: Sendable {
    public var outgoing: Bool
    public var text: String
}

public enum RemotePath {
    public static func join(_ dir: String, _ name: String) -> String {
        dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }
    public static func parent(_ path: String) -> String {
        "/" + path.split(separator: "/").dropLast().joined(separator: "/")
    }
    public static func normalize(_ path: String) -> String {
        "/" + path.split(separator: "/").joined(separator: "/")
    }
}

enum LocalFile {
    static func error(_ what: String) -> RemoteError {
        RemoteError(reason: .local, message: "\(what): \(String(cString: strerror(errno)))")
    }

    /// Writes to a hidden ".part" file and moves it into place only on success.
    static func writeAtomically(to local: URL, _ body: (Int32) throws -> Void) throws {
        let folder = local.deletingLastPathComponent()
        let part = folder.appendingPathComponent(".connection-\(UUID().uuidString).part")
        let fd = open(part.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw error("Can’t write to \(folder.path)") }
        do {
            defer { close(fd) }
            try body(fd)
        } catch { unlink(part.path); throw error }
        do { try FileManager.default.moveItem(at: part, to: local) } catch {
            unlink(part.path)
            throw RemoteError(reason: .local, message: error.localizedDescription)
        }
    }

    static func read(_ local: URL, _ body: (Int32, Int64) throws -> Void) throws {
        let fd = open(local.path, O_RDONLY | O_CLOEXEC)
        var info = stat()
        guard fd >= 0 else { throw error("Can’t read \(local.lastPathComponent)") }
        defer { close(fd) }
        guard fstat(fd, &info) == 0 else { throw error("Can’t read \(local.lastPathComponent)") }
        try body(fd, info.st_size)
    }
}

extension LocalFile {
    /// Moves a finished temporary download into place, even from another disk.
    static func place(_ temporary: URL, at local: URL) throws {
        let part = local.deletingLastPathComponent().appendingPathComponent(".connection-\(UUID().uuidString).part")
        do {
            try FileManager.default.moveItem(at: temporary, to: part)
            try FileManager.default.moveItem(at: part, to: local)
        } catch {
            unlink(part.path)
            throw RemoteError(reason: .local, message: error.localizedDescription)
        }
    }
}
