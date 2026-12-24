import Foundation

/// Drive knows files by ID and allows duplicate names; this maps it onto paths.
public final class GoogleDriveSession: RemoteSession, @unchecked Sendable {
    private struct Item {
        var id: String          // the item itself
        var target: String      // what it opens: differs from `id` for shortcuts
        var type: String
        var export: String?     // Google Docs have no bytes and are converted on download
    }
    private static let folder = "application/vnd.google-apps.folder"
    private static let shortcut = "application/vnd.google-apps.shortcut"
    private static let office = "application/vnd.openxmlformats-officedocument."
    private static let exports: [String: (ext: String, type: String)] = [
        "application/vnd.google-apps.document": ("docx", office + "wordprocessingml.document"),
        "application/vnd.google-apps.spreadsheet": ("xlsx", office + "spreadsheetml.sheet"),
        "application/vnd.google-apps.presentation": ("pptx", office + "presentationml.presentation"),
        "application/vnd.google-apps.drawing": ("pdf", "application/pdf"),
    ]

    private let cloud: CloudClient
    private let api: String, uploadAPI: String
    private let lock = NSLock()
    private var known: [String: Item] = ["/": Item(id: "root", target: "root", type: GoogleDriveSession.folder)]

    public init(_ account: OAuthAccount, api: String = "https://www.googleapis.com/drive/v3",
                uploadAPI: String = "https://www.googleapis.com/upload/drive/v3", onLog: (@Sendable (LogLine) -> Void)? = nil) {
        cloud = CloudClient(account, onLog: onLog)
        self.api = api; self.uploadAPI = uploadAPI
    }
    public func cancel() { cloud.http.cancel() }

    public func connect() async throws -> String { _ = try await list("/"); return "/" }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        let directory = RemotePath.normalize(directory)
        let parent = try await find(directory)
        var entries: [RemoteEntry] = [], items: [String: Item] = [:], page: String?
        repeat {
            var query = [("q", "'\(parent.target)' in parents and trashed = false"), ("pageSize", "1000"), ("orderBy", "createdTime"),
                         ("fields", "nextPageToken,files(id,name,mimeType,size,modifiedTime,shortcutDetails)"),
                         ("supportsAllDrives", "true"), ("includeItemsFromAllDrives", "true")]
            if let page { query.append(("pageToken", page)) }
            let reply = try CloudClient.check(try await cloud.json("GET", "\(api)/files?" + Percent.query(query))).json
            for file in reply["files"] as? [[String: Any]] ?? [] {
                guard let id = file["id"] as? String, let type = file["mimeType"] as? String else { continue }
                let export = Self.exports[type]
                var name = (file["name"] as? String ?? "").replacingOccurrences(of: "/", with: "∕")
                if let export { name += ".\(export.ext)" }
                guard ListingParser.isSafe(name) else { continue }
                if items[name] != nil {   // same name twice: number the later ones
                    let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
                    var n = 2
                    repeat { name = "\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)"); n += 1 } while items[name] != nil
                }
                let target = (file["shortcutDetails"] as? [String: Any])?["targetId"] as? String
                items[name] = Item(id: id, target: target ?? id, type: type, export: export?.type)
                let kind: RemoteEntry.Kind = type == Self.folder ? .directory : type == Self.shortcut ? .symlink : .file
                entries.append(RemoteEntry(name: name, kind: kind, size: (file["size"] as? String).flatMap { Int64($0) },
                                           modified: ISODate.parse(file["modifiedTime"] as? String)))
            }
            page = reply["nextPageToken"] as? String
        } while page != nil

        lock.withLock {
            let prefix = directory == "/" ? "/" : directory + "/"
            // Forget old children, but keep deeper paths that still lead to the same item.
            for path in known.keys where path != "/" && path.hasPrefix(prefix) {
                let first = String(path.dropFirst(prefix.count).split(separator: "/")[0])
                if items[first]?.id != known[prefix + first]?.id || !path.dropFirst(prefix.count).contains("/") { known[path] = nil }
            }
            for (name, item) in items { known[prefix + name] = item }
        }
        return entries
    }

    public func makeDirectory(_ path: String) async throws {
        let parent = try await find(RemotePath.parent(path))
        if try await exists(path) { throw RemoteError(reason: .refused, message: "Something with that name already exists.") }
        try CloudClient.check(try await cloud.json("POST", "\(api)/files?supportsAllDrives=true", [
            "name": (path as NSString).lastPathComponent, "mimeType": Self.folder, "parents": [parent.target]]))
        forget(path)
    }

    public func rename(_ from: String, to: String) async throws {
        let item = try await find(from)
        var name = (to as NSString).lastPathComponent
        // The extension shown for a Google Doc isn't part of its real name.
        if let ext = Self.exports[item.type]?.ext, name.hasSuffix(".\(ext)") { name = String(name.dropLast(ext.count + 1)) }
        var url = "\(api)/files/\(Percent.encode(item.id))?supportsAllDrives=true"
        if RemotePath.parent(from) != RemotePath.parent(to) {
            let old = try await find(RemotePath.parent(from)), new = try await find(RemotePath.parent(to))
            url += "&" + Percent.query([("removeParents", old.target), ("addParents", new.target)])
        }
        try CloudClient.check(try await cloud.json("PATCH", url, ["name": name]))
        forget(from); forget(to)
    }

    /// Moves to Drive's trash.
    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        let path = RemotePath.join(directory, entry.name)
        let item = try await find(path)
        try CloudClient.check(try await cloud.json("PATCH", "\(api)/files/\(Percent.encode(item.id))?supportsAllDrives=true", ["trashed": true]))
        forget(path)
    }

    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let item = try await find(path)
        let url = "\(api)/files/\(Percent.encode(item.target))" + (item.export.map { "/export?" + Percent.query([("mimeType", $0)]) }
            ?? "?alt=media&supportsAllDrives=true")
        try CloudClient.check(try await cloud.download(CloudClient.request("GET", url), to: local, progress: progress))
    }

    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await Intact.upload(path) {
            let want = Checksum.hex(try Checksum.md5(.file(local))!)
            return Intact.matches(try await send(local, to: path, progress: progress).json["md5Checksum"] as? String, want)
        }
    }

    private func send(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws -> HTTPResponse {
        let parent = try await find(RemotePath.parent(path))
        let old = try await exists(path) ? try await find(path) : nil
        if old?.export != nil {
            throw RemoteError(reason: .refused, message: "A Google document with that name already exists and can’t be replaced by a file.")
        }
        let query = "?uploadType=resumable&supportsAllDrives=true&fields=id,md5Checksum"
        let start = old == nil
            ? try await cloud.json("POST", "\(uploadAPI)/files" + query, ["name": (path as NSString).lastPathComponent, "parents": [parent.target]])
            : try await cloud.json("PATCH", "\(uploadAPI)/files/\(Percent.encode(old!.target))" + query, [:])
        try CloudClient.check(start)
        guard let location = start.header("Location"), let url = URL(string: location), url.host == URL(string: uploadAPI)?.host
        else { throw CloudClient.unexpected }
        var request = CloudClient.request("PUT", location)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let answer = try CloudClient.check(try await cloud.send(request, .file(local), progress: progress))
        forget(path)
        return answer
    }

    // MARK: Paths to IDs

    private func find(_ path: String) async throws -> Item {
        let path = RemotePath.normalize(path)
        if let item = lock.withLock({ known[path] }) { return item }
        _ = try await list(RemotePath.parent(path))
        guard let item = lock.withLock({ known[path] }) else {
            throw RemoteError(reason: .refused, message: "The server refused: No such file or folder")
        }
        return item
    }
    private func exists(_ path: String) async throws -> Bool {
        _ = try await list(RemotePath.parent(path))   // always ask, to avoid creating duplicates
        return lock.withLock { known[RemotePath.normalize(path)] != nil }
    }
    private func forget(_ path: String) {
        let path = RemotePath.normalize(path)
        lock.withLock { for key in known.keys where key == path || key.hasPrefix(path + "/") { known[key] = nil } }
    }
}
