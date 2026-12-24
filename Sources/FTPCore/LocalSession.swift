import Foundation

/// This Mac, behind the same interface as a server, so either pane can show it.
public final class LocalSession: RemoteSession, @unchecked Sendable {
    private let useTrash: Bool
    private let lock = NSLock()
    private var cancelled = false
    public init(useTrash: Bool = true) { self.useTrash = useTrash }
    public func cancel() { lock.withLock { cancelled = true } }

    private func run<T: Sendable>(_ body: @escaping @Sendable (FileManager) throws -> T) async throws -> T {
        if lock.withLock({ cancelled }) { throw RemoteError(reason: .cancelled, message: "Cancelled") }
        return try await withCheckedThrowingContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                do { c.resume(returning: try body(FileManager())) }
                catch let e as RemoteError { c.resume(throwing: e) }
                catch { c.resume(throwing: RemoteError(reason: .refused, message: error.localizedDescription)) }
            }
        }
    }

    public func connect() async throws -> String { NSHomeDirectory() }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        try await run { fm in
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
            return try fm.contentsOfDirectory(at: URL(fileURLWithPath: directory, isDirectory: true),
                                              includingPropertiesForKeys: Array(keys)).map { url in
                let v = try? url.resourceValues(forKeys: keys)
                let kind: RemoteEntry.Kind = v?.isSymbolicLink == true ? .symlink : v?.isDirectory == true ? .directory : .file
                return RemoteEntry(name: url.lastPathComponent, kind: kind, size: kind == .file ? v?.fileSize.map(Int64.init) : nil,
                                   modified: v?.contentModificationDate)
            }
        }
    }
    public func makeDirectory(_ path: String) async throws {
        try await run { try $0.createDirectory(atPath: path, withIntermediateDirectories: false) }
    }
    public func rename(_ from: String, to: String) async throws { try await run { try $0.moveItem(atPath: from, toPath: to) } }
    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        let url = URL(fileURLWithPath: RemotePath.join(directory, entry.name))
        try await run { [useTrash] fm in
            if useTrash { try fm.trashItem(at: url, resultingItemURL: nil) } else { try fm.removeItem(at: url) }
        }
    }
    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await copy(URL(fileURLWithPath: path), local, replace: false, progress)
    }
    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await copy(local, URL(fileURLWithPath: path), replace: true, progress)
    }
    private func copy(_ from: URL, _ to: URL, replace: Bool, _ progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await run { fm in
            let part = to.deletingLastPathComponent().appendingPathComponent(".connection-\(UUID().uuidString).part")
            defer { try? fm.removeItem(at: part) }
            try fm.copyItem(at: from.resolvingSymlinksInPath(), to: part)   // instant clone on the same disk
            if replace, fm.fileExists(atPath: to.path) { _ = try fm.replaceItemAt(to, withItemAt: part) }
            else { try fm.moveItem(at: part, to: to) }
            progress((try? fm.attributesOfItem(atPath: to.path)[.size] as? Int64) ?? 0)
        }
    }
}
