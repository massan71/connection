import Foundation

/// The document libraries of one SharePoint site. Each library is a folder at the top.
public final class SharePointSession: RemoteSession, @unchecked Sendable {
    private let account: OAuthAccount
    private let cloud: CloudClient
    private let graph: String, site: URL, chunk: Int
    private let onLog: (@Sendable (LogLine) -> Void)?
    private let lock = NSLock()
    private var libraries: [String: OneDriveSession] = [:]
    private var cancelled = false

    /// `site`: the address shown in the browser, e.g. https://contoso.sharepoint.com/sites/Marketing
    public init(_ account: OAuthAccount, site: URL, graph: String = "https://graph.microsoft.com/v1.0", chunk: Int = 32 * 327_680,
                onLog: (@Sendable (LogLine) -> Void)? = nil) {
        self.account = account; self.site = site; self.graph = graph; self.chunk = chunk; self.onLog = onLog
        cloud = CloudClient(account, onLog: onLog)
    }
    public func cancel() {
        cloud.http.cancel()
        lock.withLock { cancelled = true; libraries.values.forEach { $0.cancel() } }
    }
    public func connect() async throws -> String { _ = try await list("/"); return "/" }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        if RemotePath.normalize(directory) != "/" { let (l, p) = try await route(directory); return try await l.list(p) }
        // Keep just "/sites/Name" (or "/teams/Name"), since people paste the address of whatever page they're on.
        let parts = site.path.split(separator: "/")
        let path = parts.count >= 2 && ["sites", "teams"].contains(parts[0].lowercased()) ? "/\(parts[0])/\(parts[1])" : ""
        let found = try CloudClient.check(try await cloud.json("GET", "\(graph)/sites/\(site.host ?? "")" + (path.isEmpty ? "" : ":" + Percent.encode(path, keepSlash: true)))).json
        guard let id = found["id"] as? String else { throw CloudClient.unexpected }
        let drives = try CloudClient.check(try await cloud.json("GET", "\(graph)/sites/\(id)/drives?$select=id,name")).json
        var all: [String: OneDriveSession] = [:]
        for drive in drives["value"] as? [[String: Any]] ?? [] {
            guard let id = drive["id"] as? String, let name = drive["name"] as? String, ListingParser.isSafe(name) else { continue }
            all[name] = OneDriveSession(account, drive: "\(graph)/drives/\(Percent.encode(id))", parentPrefix: "/drives/\(id)/root:", chunk: chunk, onLog: onLog)
        }
        lock.withLock { libraries = all; if cancelled { all.values.forEach { $0.cancel() } } }
        return all.keys.map { RemoteEntry(name: $0, kind: .directory) }
    }

    private func route(_ path: String) async throws -> (OneDriveSession, String) {
        let parts = path.split(separator: "/", maxSplits: 1)
        guard let name = parts.first.map(String.init) else { throw Self.top }
        if lock.withLock({ libraries.isEmpty }) { _ = try await list("/") }
        guard let library = lock.withLock({ libraries[name] }) else { throw RemoteError(reason: .refused, message: "There’s no library named “\(name)”.") }
        return (library, "/" + (parts.count > 1 ? String(parts[1]) : ""))
    }
    /// For changes: the libraries themselves can't be changed here.
    private func inside(_ path: String) async throws -> (OneDriveSession, String) {
        let r = try await route(path)
        if r.1 == "/" { throw Self.top }
        return r
    }
    private static let top = RemoteError(reason: .refused, message: "Open a library first. Libraries themselves can only be changed on the SharePoint site.")

    public func makeDirectory(_ path: String) async throws { let (l, p) = try await inside(path); try await l.makeDirectory(p) }
    public func rename(_ from: String, to: String) async throws {
        let (a, p) = try await inside(from), (b, q) = try await inside(to)
        guard a === b else { throw RemoteError(reason: .refused, message: "Files can’t be moved between libraries. Copy them instead.") }
        try await a.rename(p, to: q)
    }
    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        let (l, p) = try await inside(RemotePath.join(directory, entry.name)); try await l.delete(entry, in: RemotePath.parent(p))
    }
    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let (l, p) = try await inside(path); try await l.download(p, to: local, progress: progress)
    }
    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let (l, p) = try await inside(path); try await l.upload(local, to: p, progress: progress)
    }
}
