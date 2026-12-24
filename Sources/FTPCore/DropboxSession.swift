import Foundation

public final class DropboxSession: LinkingSession, @unchecked Sendable {
    private let cloud: CloudClient
    private let api: String, content: String
    private let chunk: Int

    public init(_ account: OAuthAccount, api: String = "https://api.dropboxapi.com/2", content: String = "https://content.dropboxapi.com/2",
                chunk: Int = 32 << 20, onLog: (@Sendable (LogLine) -> Void)? = nil) {
        cloud = CloudClient(account, onLog: onLog)
        self.api = api; self.content = content; self.chunk = chunk
    }
    public func cancel() { cloud.http.cancel() }

    public func connect() async throws -> String { _ = try await list("/"); return "/" }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        // Dropbox calls the top folder "" rather than "/".
        var reply = try await call("files/list_folder", ["path": directory == "/" ? "" : directory])
        var entries: [RemoteEntry] = []
        while true {
            for item in reply["entries"] as? [[String: Any]] ?? [] {
                guard let name = item["name"] as? String, ListingParser.isSafe(name) else { continue }
                let folder = item[".tag"] as? String == "folder"
                entries.append(RemoteEntry(name: name, kind: folder ? .directory : .file, size: (item["size"] as? NSNumber)?.int64Value,
                                           modified: ISODate.parse(item["server_modified"] as? String)))
            }
            guard reply["has_more"] as? Bool == true, let cursor = reply["cursor"] as? String else { return entries }
            reply = try await call("files/list_folder/continue", ["cursor": cursor])
        }
    }

    public func makeDirectory(_ path: String) async throws { _ = try await call("files/create_folder_v2", ["path": path]) }
    public func rename(_ from: String, to: String) async throws {
        _ = try await call("files/move_v2", ["from_path": from, "to_path": to])
    }
    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        _ = try await call("files/delete_v2", ["path": RemotePath.join(directory, entry.name)])
    }

    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try Self.check(try await cloud.download(contentRequest("files/download", ["path": path]), to: local, progress: progress))
    }

    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await Intact.upload(path) {
            let want = try Checksum.dropbox(local)
            return Intact.matches(try await send(local, to: path, progress: progress).json["content_hash"] as? String, want)
        }
    }

    private func send(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws -> HTTPResponse {
        let commit: [String: Any] = ["path": path, "mode": "overwrite", "mute": true]
        let file = try FileChunks(local)
        func post(_ route: String, _ argument: [String: Any], _ data: Data, _ base: Int64) async throws -> HTTPResponse {
            let r = try await cloud.send(contentRequest(route, argument), .data(data), progress: { progress(base + $0) })
            return try Self.check(r)
        }
        if file.size <= Int64(chunk) {
            return try await post("files/upload", commit, try file.next(chunk), 0)
        }
        var data = try file.next(chunk)
        let start = try await post("files/upload_session/start", [:], data, 0)
        guard let id = start.json["session_id"] as? String else { throw CloudClient.unexpected }
        var offset = Int64(data.count)
        while true {
            data = try file.next(chunk)
            let cursor: [String: Any] = ["session_id": id, "offset": offset]
            if data.count < chunk {   // last piece
                return try await post("files/upload_session/finish", ["cursor": cursor, "commit": commit], data, offset)
            }
            _ = try await post("files/upload_session/append_v2", ["cursor": cursor], data, offset)
            offset += Int64(data.count)
        }
    }

    /// Dropbox's temporary links always last four hours.
    public let linkTimes = LinkTimes.fixed(4 * 3_600)
    public func link(_ path: String, seconds: Int) async throws -> URL {
        guard let url = (try await call("files/get_temporary_link", ["path": path])["link"] as? String).flatMap(URL.init(string:)) else { throw CloudClient.unexpected }
        return url
    }

    private func call(_ route: String, _ body: [String: Any]) async throws -> [String: Any] {
        try Self.check(try await cloud.json("POST", "\(api)/\(route)", body)).json
    }

    private func contentRequest(_ route: String, _ argument: [String: Any]) -> URLRequest {
        var request = CloudClient.request("POST", "\(content)/\(route)")
        let json = (try? JSONSerialization.data(withJSONObject: argument)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        // Headers must be ASCII, so everything else is written as \uXXXX.
        let ascii = json.utf16.map { $0 < 127 ? String(UnicodeScalar(UInt8($0))) : String(format: "\\u%04x", $0) }.joined()
        request.setValue(ascii, forHTTPHeaderField: "Dropbox-API-Arg")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        return request
    }

    @discardableResult
    private static func check(_ r: HTTPResponse) throws -> HTTPResponse {
        guard !(200..<300).contains(r.status) else { return r }
        let summary = r.json["error_summary"] as? String ?? String(decoding: r.body.prefix(200), as: UTF8.self)
        if r.status == 401 {
            throw RemoteError(reason: .login, message: summary.contains("missing_scope")
                ? "The Dropbox app lacks a permission. Turn on the files.metadata and files.content permissions in the Dropbox App Console, then sign in again."
                : "Your sign-in has expired. Sign in again.")
        }
        let message = summary.contains("not_found") ? "No such file or folder" : summary.contains("conflict") ? "Something with that name already exists"
            : summary.contains("insufficient_space") ? "Your Dropbox is full" : summary
        throw RemoteError(reason: .refused, message: "The server refused: \(message)")
    }
}
