import CryptoKit
import Foundation

public struct WebDAVEndpoint: Sendable {
    public var url: URL        // the folder to start in, e.g. https://cloud.example.com/remote.php/dav/files/anna
    public var user: String
    public var password: String
    public var allowUntrustedCertificate: Bool
    public var proxy: SOCKSProxy?
    public init(url: URL, user: String, password: String, allowUntrustedCertificate: Bool = false) {
        self.url = url; self.user = user; self.password = password; self.allowUntrustedCertificate = allowUntrustedCertificate
    }
}

/// WebDAV. "/" is the folder the connection's address points to.
public final class WebDAVSession: RemoteSession, @unchecked Sendable {
    private let endpoint: WebDAVEndpoint
    private let http: HTTPClient
    private let base: String   // decoded path of the address, without a final slash

    public init(_ endpoint: WebDAVEndpoint, onLog: (@Sendable (LogLine) -> Void)? = nil) {
        self.endpoint = endpoint
        http = HTTPClient(allowUntrusted: endpoint.allowUntrustedCertificate, proxy: endpoint.proxy, onLog: onLog)
        let path = RemotePath.normalize(endpoint.url.path)
        base = path == "/" ? "" : path
    }
    public func cancel() { http.cancel() }

    public func connect() async throws -> String { _ = try await list("/"); return "/" }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        var r = request("PROPFIND", directory, folder: true)
        r.setValue("1", forHTTPHeaderField: "Depth")
        r.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let body = #"<?xml version="1.0" encoding="utf-8"?><propfind xmlns="DAV:"><prop><resourcetype/><getcontentlength/><getlastmodified/></prop></propfind>"#
        let response = try check(try await http.send(r, .data(Data(body.utf8))))
        guard response.status == 207 else { throw RemoteError(reason: .refused, message: "This address isn’t a WebDAV folder.") }
        let own = RemotePath.normalize(base + directory)
        return XMLNode.parse(response.body).all("response").compactMap { node in
            guard let href = node.text("href")?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            // Either a full address or just a path. Taken apart by hand: some servers leave characters unescaped.
            var path = href
            if let scheme = path.range(of: "://") {
                path = String(path[scheme.upperBound...]); path = path.firstIndex(of: "/").map { String(path[$0...]) } ?? "/"
            }
            path = RemotePath.normalize(path.removingPercentEncoding ?? path)
            guard path != own, RemotePath.parent(path) == own else { return nil }
            let name = (path as NSString).lastPathComponent
            guard ListingParser.isSafe(name) else { return nil }
            let folder = !node.all("collection").isEmpty
            return RemoteEntry(name: name, kind: folder ? .directory : .file,
                               size: folder ? nil : node.all("getcontentlength").first.flatMap { Int64($0.value) },
                               modified: node.all("getlastmodified").first.flatMap { HTTPDate.parse($0.value) })
        }
    }

    public func makeDirectory(_ path: String) async throws {
        try check(try await http.send(request("MKCOL", path, folder: true)), exists: 405)
    }

    public func rename(_ from: String, to: String) async throws {
        var r = request("MOVE", from)
        r.setValue(address(to).absoluteString, forHTTPHeaderField: "Destination")
        r.setValue("F", forHTTPHeaderField: "Overwrite")
        try whole(try check(try await http.send(r), exists: 412))
    }

    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        try whole(try check(try await http.send(request("DELETE", RemotePath.join(directory, entry.name), folder: entry.kind == .directory))))
    }

    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try check(try await http.download(request("GET", path), to: local, progress: progress))
    }

    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        var put = request("PUT", path)
        put.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let r = put
        try await Intact.upload(path) {
            let sent = try Checksum.hash(local, SHA256())
            try check(try await http.send(r, .file(local), progress: progress))
            // WebDAV has no standard checksum, so the file is read back.
            let (answer, stored) = try await http.fingerprint(request("GET", path))
            try check(answer)
            return stored == sent
        }
    }

    // MARK: Helpers

    private func address(_ path: String, folder: Bool = false) -> URL {
        var url = URLComponents()
        url.scheme = endpoint.url.scheme; url.host = endpoint.url.host; url.port = endpoint.url.port
        url.percentEncodedPath = Percent.encode(RemotePath.normalize(base + path) + (folder && base + path != "/" ? "/" : ""), keepSlash: true)
        return url.url!
    }
    private func request(_ method: String, _ path: String, folder: Bool = false) -> URLRequest {
        var r = URLRequest(url: address(path, folder: folder))
        r.httpMethod = method
        if !endpoint.user.isEmpty {
            let pair = Data("\(endpoint.user):\(endpoint.password)".utf8).base64EncodedString()
            r.setValue("Basic \(pair)", forHTTPHeaderField: "Authorization")
        }
        return r
    }

    @discardableResult
    private func check(_ r: HTTPResponse, exists: Int? = nil) throws -> HTTPResponse {
        if (200..<300).contains(r.status) { return r }
        if r.status == 401 { throw RemoteError(reason: .login, message: "The server rejected the user name or password.") }
        let text = r.status == exists ? "Something with that name already exists" : [403: "Permission denied", 404: "No such file or folder",
            409: "The folder it belongs in doesn’t exist", 423: "It’s locked by someone else", 507: "The server is full"][r.status] ?? "HTTP \(r.status)"
        throw RemoteError(reason: .refused, message: "The server refused: \(text)")
    }
    /// 207 on a delete or move means some of the items inside failed.
    private func whole(_ r: HTTPResponse) throws {
        if r.status == 207 { throw RemoteError(reason: .refused, message: "The server could only do this for some of the items.") }
    }
}
