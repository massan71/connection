import CryptoKit
import Foundation

/// Box knows items by ID; this maps them onto paths.
public final class BoxSession: RemoteSession, @unchecked Sendable {
    private struct Item { var id: String; var folder: Bool }
    private let cloud: CloudClient
    private let api: String, uploadAPI: String
    private let chunkedFrom: Int64
    private let lock = NSLock()
    private var known: [String: Item] = ["/": Item(id: "0", folder: true)]

    /// Box wants files over 50 MB sent in chunks, and refuses chunks for files under 20 MB.
    public init(_ account: OAuthAccount, api: String = "https://api.box.com/2.0", uploadAPI: String = "https://upload.box.com/api/2.0",
                chunkedFrom: Int64 = 50_000_000, onLog: (@Sendable (LogLine) -> Void)? = nil) {
        cloud = CloudClient(account, onLog: onLog)
        self.api = api; self.uploadAPI = uploadAPI; self.chunkedFrom = chunkedFrom
    }
    public func cancel() { cloud.http.cancel() }
    public func connect() async throws -> String { _ = try await list("/"); return "/" }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        let directory = RemotePath.normalize(directory), parent = try await find(directory)
        guard parent.folder else { throw RemoteError(reason: .refused, message: "The server refused: That’s a file, not a folder") }
        var entries: [RemoteEntry] = [], items: [String: Item] = [:], marker: String?
        repeat {
            var query = [("fields", "id,type,name,size,modified_at"), ("limit", "1000"), ("usemarker", "true")]
            if let marker { query.append(("marker", marker)) }
            let reply = try check(try await cloud.json("GET", "\(api)/folders/\(parent.id)/items?" + Percent.query(query))).json
            for entry in reply["entries"] as? [[String: Any]] ?? [] {
                guard let id = entry["id"] as? String, let name = entry["name"] as? String, ListingParser.isSafe(name),
                      let type = entry["type"] as? String, type == "file" || type == "folder" else { continue }   // bookmarks have no contents
                items[name] = Item(id: id, folder: type == "folder")
                entries.append(RemoteEntry(name: name, kind: type == "folder" ? .directory : .file,
                                           size: type == "file" ? (entry["size"] as? NSNumber)?.int64Value : nil,
                                           modified: ISODate.parse(entry["modified_at"] as? String)))
            }
            marker = (reply["next_marker"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        } while marker != nil
        lock.withLock {
            let prefix = directory == "/" ? "/" : directory + "/"
            for path in known.keys where path != "/" && path.hasPrefix(prefix) {
                let first = String(path.dropFirst(prefix.count).split(separator: "/")[0])
                if items[first]?.id != known[prefix + first]?.id { known[path] = nil }
            }
            for name in Set(known.keys.filter { $0 != "/" && RemotePath.parent($0) == directory }) where items[(name as NSString).lastPathComponent] == nil { known[name] = nil }
            for (name, item) in items { known[prefix + name] = item }
        }
        return entries
    }

    public func makeDirectory(_ path: String) async throws {
        let parent = try await find(RemotePath.parent(path))
        try check(try await cloud.json("POST", "\(api)/folders", ["name": (path as NSString).lastPathComponent, "parent": ["id": parent.id]]))
        forget(path)
    }
    public func rename(_ from: String, to: String) async throws {
        let item = try await find(from)
        var body: [String: Any] = ["name": (to as NSString).lastPathComponent]
        if RemotePath.parent(from) != RemotePath.parent(to) { body["parent"] = ["id": try await find(RemotePath.parent(to)).id] }
        try check(try await cloud.json("PUT", "\(api)/\(item.folder ? "folders" : "files")/\(item.id)", body))
        forget(from); forget(to)
    }
    /// Moves to Box's trash.
    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        let path = RemotePath.join(directory, entry.name), item = try await find(path)
        try check(try await cloud.json("DELETE", "\(api)/" + (item.folder ? "folders/\(item.id)?recursive=true" : "files/\(item.id)")))
        forget(path)
    }
    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let item = try await find(path)
        try check(try await cloud.download(CloudClient.request("GET", "\(api)/files/\(item.id)/content"), to: local, progress: progress))
    }

    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await Intact.upload(path) {
            let want = Checksum.hex(try Checksum.hash(local, Insecure.SHA1()))   // SHA-1 is what Box reports
            return Intact.matches(try await send(local, to: path, progress: progress), want)
        }
    }

    /// Returns the SHA-1 of what Box stored. Large files return nil: Box itself checks each of their pieces.
    private func send(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws -> String? {
        let parent = try await find(RemotePath.parent(path)), name = (path as NSString).lastPathComponent
        _ = try await list(RemotePath.parent(path))   // is this a new file, or a new version of an old one?
        let old = lock.withLock { known[RemotePath.normalize(path)] }
        let file = try FileChunks(local)
        var stored: String?
        if file.size >= chunkedFrom { try await uploadChunks(file, name, parent, old, progress) } else {
            let boundary = "connection-\(UUID().uuidString)"
            let attributes = try JSONSerialization.data(withJSONObject: ["name": name, "parent": ["id": parent.id]] as [String: Any])
            var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"attributes\"\r\n\r\n".utf8) + attributes
            body += Data("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"file\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
            body += try file.next(Int(file.size)) + Data("\r\n--\(boundary)--\r\n".utf8)
            var request = CloudClient.request("POST", "\(uploadAPI)/files/" + (old.map { "\($0.id)/" } ?? "") + "content")
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            let size = file.size
            let answer = try check(try await cloud.send(request, .data(body), progress: { progress(min($0, size)) })).json
            stored = (answer["entries"] as? [[String: Any]])?.first?["sha1"] as? String
        }
        forget(path)
        return stored
    }

    private func uploadChunks(_ file: FileChunks, _ name: String, _ parent: Item, _ old: Item?, _ progress: @escaping @Sendable (Int64) -> Void) async throws {
        let start = try check(try await cloud.json("POST", "\(uploadAPI)/files/" + (old.map { "\($0.id)/" } ?? "") + "upload_sessions",
            old == nil ? ["folder_id": parent.id, "file_size": file.size, "file_name": name] : ["file_size": file.size, "file_name": name])).json
        guard let links = start["session_endpoints"] as? [String: Any], let partURL = links["upload_part"] as? String, let commitURL = links["commit"] as? String,
              let abortURL = links["abort"] as? String, let size = (start["part_size"] as? NSNumber)?.intValue, size > 0,
              // The token goes along, so these links must stay with Box.
              [partURL, commitURL, abortURL].allSatisfy({ Self.trusted(URL(string: $0)?.host, URL(string: uploadAPI)?.host) }) else { throw CloudClient.unexpected }
        do {
            var parts: [Any] = [], whole = Insecure.SHA1(), offset: Int64 = 0   // SHA-1 is what Box's API asks for
            while offset < file.size {
                let data = try file.next(size)
                guard !data.isEmpty else { throw RemoteError(reason: .local, message: "The file changed while it was being uploaded.") }
                whole.update(data: data)
                var request = CloudClient.request("PUT", partURL)
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                request.setValue("sha=" + Data(Insecure.SHA1.hash(data: data)).base64EncodedString(), forHTTPHeaderField: "Digest")
                request.setValue("bytes \(offset)-\(offset + Int64(data.count) - 1)/\(file.size)", forHTTPHeaderField: "Content-Range")
                let base = offset
                try await Intact.upload(name) {
                    let r = try await cloud.send(request, .data(data), progress: { progress(base + $0) })
                    if [400, 409, 412].contains(r.status) { return false }   // Box refuses a piece that doesn't match its digest
                    guard let part = try check(r).json["part"] else { throw CloudClient.unexpected }
                    parts.append(part)
                    return true
                }
                offset += Int64(data.count)
            }
            var request = CloudClient.request("POST", commitURL)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("sha=" + Data(whole.finalize()).base64EncodedString(), forHTTPHeaderField: "Digest")
            let body = try JSONSerialization.data(withJSONObject: ["parts": parts])
            for _ in 0..<60 {   // 202: Box is still putting the parts together
                let reply = try check(try await cloud.send(request, .data(body)))
                if reply.status != 202 { return }
                try await Task.sleep(for: .seconds(reply.header("Retry-After").flatMap(Double.init) ?? 1))
            }
            throw RemoteError(reason: .network, message: "Box is taking too long to finish the upload.")
        } catch { _ = try? await cloud.json("DELETE", abortURL); throw error }
    }
    private static func trusted(_ host: String?, _ own: String?) -> Bool { host != nil && (host == own || host!.hasSuffix(".box.com")) }

    private func find(_ path: String) async throws -> Item {
        let path = RemotePath.normalize(path)
        if let item = lock.withLock({ known[path] }) { return item }
        _ = try await list(RemotePath.parent(path))
        guard let item = lock.withLock({ known[path] }) else { throw RemoteError(reason: .refused, message: "The server refused: No such file or folder") }
        return item
    }
    private func forget(_ path: String) {
        let path = RemotePath.normalize(path)
        lock.withLock { for key in known.keys where key == path || key.hasPrefix(path + "/") { known[key] = nil } }
    }
    @discardableResult
    private func check(_ r: HTTPResponse) throws -> HTTPResponse {
        guard !(200..<300).contains(r.status) else { return r }
        if r.status == 401 { throw RemoteError(reason: .login, message: "Your sign-in has expired. Sign in again.") }
        let message = r.status == 409 ? "Something with that name already exists" : r.json["message"] as? String ?? "HTTP \(r.status)"
        throw RemoteError(reason: .refused, message: "The server refused: \(message)")
    }
}
