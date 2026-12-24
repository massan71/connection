import Foundation

public final class OneDriveSession: RemoteSession, @unchecked Sendable {
    private let cloud: CloudClient
    private let drive: String, parentPrefix: String
    private let chunk: Int

    /// `chunk` must be a multiple of 320 KiB.
    public init(_ account: OAuthAccount, drive: String = "https://graph.microsoft.com/v1.0/me/drive", parentPrefix: String = "/drive/root:",
                chunk: Int = 32 * 327_680, onLog: (@Sendable (LogLine) -> Void)? = nil) {
        cloud = CloudClient(account, onLog: onLog)
        self.drive = drive; self.parentPrefix = parentPrefix; self.chunk = chunk
    }
    public func cancel() { cloud.http.cancel() }

    public func connect() async throws -> String { _ = try await list("/"); return "/" }

    private func item(_ path: String, _ action: String = "") -> String {
        let clean = RemotePath.normalize(path)
        if clean == "/" { return drive + "/root" + (action.isEmpty ? "" : "/" + action) }
        return drive + "/root:" + Percent.encode(clean, keepSlash: true) + (action.isEmpty ? "" : ":/" + action)
    }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        var next: String? = item(directory, "children") + "?$top=200&$select=name,size,folder,package,lastModifiedDateTime"
        var entries: [RemoteEntry] = []
        while let url = next {
            let reply = try CloudClient.check(try await cloud.json("GET", url)).json
            for item in reply["value"] as? [[String: Any]] ?? [] {
                guard let name = item["name"] as? String, ListingParser.isSafe(name) else { continue }
                let folder = item["folder"] != nil
                entries.append(RemoteEntry(name: name, kind: folder ? .directory : .file, size: folder ? nil : (item["size"] as? NSNumber)?.int64Value,
                                           modified: ISODate.parse(item["lastModifiedDateTime"] as? String)))
            }
            next = reply["@odata.nextLink"] as? String
            // The token goes along with this request, so it must stay on the same host.
            if let link = next, URL(string: link)?.host != URL(string: drive)?.host { throw CloudClient.unexpected }
        }
        return entries
    }

    public func makeDirectory(_ path: String) async throws {
        try CloudClient.check(try await cloud.json("POST", item(RemotePath.parent(path), "children"), [
            "name": (path as NSString).lastPathComponent, "folder": [String: Any](), "@microsoft.graph.conflictBehavior": "fail"]))
    }

    public func rename(_ from: String, to: String) async throws {
        var body: [String: Any] = ["name": (to as NSString).lastPathComponent]
        let parent = RemotePath.parent(to)
        if parent != RemotePath.parent(from) {
            body["parentReference"] = ["path": parentPrefix + (parent == "/" ? "" : parent)]
        }
        try CloudClient.check(try await cloud.json("PATCH", item(from), body))
    }

    /// OneDrive moves deleted items to its recycle bin.
    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        try CloudClient.check(try await cloud.json("DELETE", item(RemotePath.join(directory, entry.name))))
    }

    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try CloudClient.check(try await cloud.download(CloudClient.request("GET", item(path, "content")), to: local, progress: progress))
    }

    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await Intact.upload(path) {
            let want = try Checksum.quickXor(local), sent = try FileChunks(local).size
            var stored = try await send(local, to: path, progress: progress).json
            func hash() -> String? { ((stored["file"] as? [String: Any])?["hashes"] as? [String: Any])?["quickXorHash"] as? String }
            if hash() == nil { stored = try CloudClient.check(try await cloud.send(CloudClient.request("GET", item(path)))).json }
            return Intact.matches(hash(), want, size: (stored["size"] as? NSNumber)?.int64Value, sent: sent)
        }
    }

    private func send(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws -> HTTPResponse {
        let file = try FileChunks(local)
        if file.size <= Int64(chunk) {
            var request = CloudClient.request("PUT", item(path, "content"))
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            return try CloudClient.check(try await cloud.send(request, .data(try file.next(chunk)), progress: progress))
        }
        let start = try CloudClient.check(try await cloud.json("POST", item(path, "createUploadSession"),
                                                               ["item": ["@microsoft.graph.conflictBehavior": "replace"]]))
        guard let url = start.json["uploadUrl"] as? String, URL(string: url) != nil else { throw CloudClient.unexpected }
        var offset: Int64 = 0, last = start
        while offset < file.size {
            let data = try file.next(chunk)
            guard !data.isEmpty else { throw RemoteError(reason: .local, message: "The file changed while it was being uploaded.") }
            // The link itself is the permission: Microsoft says not to send the token here.
            var request = CloudClient.request("PUT", url)
            request.setValue("bytes \(offset)-\(offset + Int64(data.count) - 1)/\(file.size)", forHTTPHeaderField: "Content-Range")
            let base = offset
            last = try CloudClient.check(try await cloud.http.send(request, .data(data), progress: { progress(base + $0) }))
            offset += Int64(data.count)
        }
        return last
    }
}
