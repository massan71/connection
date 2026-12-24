import CryptoKit
import Foundation

public struct AzureEndpoint: Sendable {
    public var account: String
    public var key: String         // base64, as shown in the Azure portal
    public var container: String   // empty: start at the list of containers
    public var url: URL
    public var proxy: SOCKSProxy?
    public init(account: String, key: String, container: String = "", url: URL? = nil) {
        self.account = account; self.key = key; self.container = container
        self.url = url ?? URL(string: "https://\(Percent.encode(account)).blob.core.windows.net")!
    }
}

/// Azure Blob Storage. Paths are "/container/blob"; a folder is a name prefix,
/// plus an empty marker blob for folders created on purpose.
public final class AzureSession: SegmentedSession, LinkingSession, @unchecked Sendable {
    private let endpoint: AzureEndpoint
    private let key: SymmetricKey?
    private let http: HTTPClient

    public init(_ endpoint: AzureEndpoint, onLog: (@Sendable (LogLine) -> Void)? = nil) {
        self.endpoint = endpoint
        key = Data(base64Encoded: endpoint.key.trimmingCharacters(in: .whitespacesAndNewlines)).map { SymmetricKey(data: $0) }
        http = HTTPClient(followRedirects: false, proxy: endpoint.proxy, onLog: onLog)
    }
    public func cancel() { http.cancel() }

    public func connect() async throws -> String {
        guard key != nil else { throw RemoteError(reason: .login, message: "That isn’t a valid access key. Copy it again from “Access keys” in the Azure portal.") }
        let start = endpoint.container.isEmpty ? "/" : "/" + endpoint.container
        _ = try await list(start)
        return start
    }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        let (container, name) = split(directory)
        if container.isEmpty {
            var out: [RemoteEntry] = []
            try await pages("/", [("comp", "list")]) { page in
                out += page.all("Container").compactMap { c in
                    c.text("Name").map { RemoteEntry(name: $0, kind: .directory, modified: c.all("Last-Modified").first.flatMap { HTTPDate.parse($0.value) }) }
                }
            }
            return out
        }
        let prefix = name.isEmpty ? "" : name + "/"
        var found: [String: RemoteEntry] = [:]
        try await pages("/" + container, [("restype", "container"), ("comp", "list"), ("include", "metadata"), ("prefix", prefix), ("delimiter", "/")]) { page in
            for node in page.all("BlobPrefix") {
                let n = String((node.text("Name") ?? "").dropFirst(prefix.count).dropLast())
                if ListingParser.isSafe(n) { found[n] = RemoteEntry(name: n, kind: .directory) }
            }
            for node in page.all("Blob") {
                let n = String((node.text("Name") ?? "").dropFirst(prefix.count))
                guard ListingParser.isSafe(n), found[n]?.kind != .directory else { continue }
                if Self.isMarker(node) { found[n] = RemoteEntry(name: n, kind: .directory); continue }
                found[n] = RemoteEntry(name: n, kind: .file, size: node.all("Content-Length").first.flatMap { Int64($0.value) },
                                       modified: node.all("Last-Modified").first.flatMap { HTTPDate.parse($0.value) })
            }
        }
        return Array(found.values)
    }

    public func makeDirectory(_ path: String) async throws {
        try requireBlob(path, "Create containers in the Azure portal.")
        if try await list(RemotePath.parent(path)).contains(where: { $0.name == (path as NSString).lastPathComponent }) {
            throw RemoteError(reason: .refused, message: "Something with that name already exists.")
        }
        // The same marker Azure's own tools use for folders.
        _ = try await call("PUT", path, headers: ["x-ms-blob-type": "BlockBlob", "x-ms-meta-hdi_isfolder": "true"], payload: .data(Data()))
    }

    public func rename(_ from: String, to: String) async throws {
        try requireBlob(from, "Containers can’t be renamed."); try requireBlob(to, "Containers can’t be renamed.")
        let (container, name) = split(from)
        let all = try await names(container, under: name)
        guard !all.isEmpty else { throw RemoteError(reason: .refused, message: "The server refused: No such file or folder") }
        // Azure has no rename: copy everything first, and delete only once all copies exist.
        for n in all {
            let source = address("/\(container)/\(n)").absoluteString, target = to + n.dropFirst(name.count)
            var status = try await call("PUT", target, headers: ["x-ms-copy-source": source]).header("x-ms-copy-status")
            while status == "pending" {
                try await Task.sleep(for: .milliseconds(500))
                status = try await call("HEAD", target).header("x-ms-copy-status")
            }
            guard status == "success" else { throw RemoteError(reason: .refused, message: "Azure couldn’t copy “\(n)”. The original is unchanged.") }
        }
        for n in all.reversed() { _ = try await call("DELETE", "/\(container)/\(n)") }
    }

    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        let path = RemotePath.join(directory, entry.name)
        try requireBlob(path, "Containers can’t be deleted here. Use the Azure portal.")
        guard entry.kind == .directory else { _ = try await call("DELETE", path); return }
        let (container, name) = split(path)
        for n in try await names(container, under: name).reversed() { _ = try await call("DELETE", "/\(container)/\(n)") }
    }

    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try check(try await http.download(try signed("GET", path), to: local, progress: progress))
    }
    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try requireBlob(path, "Open a container first, then upload into it.")
        _ = try await call("PUT", path, headers: ["x-ms-blob-type": "BlockBlob"], payload: .file(local), progress: progress)
    }

    // MARK: Pieces

    public func downloadSegment(_ path: String, _ range: Range<Int64>, into fd: Int32, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let r = try await call("GET", path, headers: ["x-ms-range": "bytes=\(range.lowerBound)-\(range.upperBound - 1)"])
        guard r.status == 206, r.body.count == range.count else {
            throw RemoteError(reason: .refused, message: "The file changed on the server while it was being downloaded.")
        }
        let written = r.body.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, off_t(range.lowerBound)) }
        guard written == r.body.count else { throw LocalFile.error("Can’t write the file") }
        progress(Int64(range.count))
    }
    public func beginSegments(_ path: String) async throws -> String {
        try requireBlob(path, "Open a container first, then upload into it."); return ""
    }
    public func uploadSegment(_ local: URL, _ range: Range<Int64>, number: Int, to path: String, token: String,
                              progress: @escaping @Sendable (Int64) -> Void) async throws -> String {
        let file = try FileChunks(local)
        try file.handle.seek(toOffset: UInt64(range.lowerBound))
        let data = try file.next(range.count)
        guard data.count == range.count else { throw RemoteError(reason: .local, message: "The file changed while it was being uploaded.") }
        let id = Data(String(format: "%08d", number).utf8).base64EncodedString()
        _ = try await call("PUT", path, [("comp", "block"), ("blockid", id)], payload: .data(data), progress: progress)
        return id
    }
    public func finishSegments(_ path: String, token: String, tags: [String]) async throws {
        let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><BlockList>" + tags.map { "<Uncommitted>\($0)</Uncommitted>" }.joined() + "</BlockList>"
        _ = try await call("PUT", path, [("comp", "blocklist")], payload: .data(Data(xml.utf8)))
    }
    /// Azure throws away unfinished pieces by itself after a week.
    public func abortSegments(_ path: String, token: String) async {}

    // MARK: Links

    public let linkTimes = LinkTimes.upTo(30 * 86_400)
    public func link(_ path: String, seconds: Int) async throws -> URL {
        try requireBlob(path, "Only files can have a link.")
        guard let key else { throw RemoteError(reason: .login, message: "That isn’t a valid access key.") }
        let until = Date().addingTimeInterval(TimeInterval(seconds)).formatted(.iso8601), version = "2021-12-02"
        let secure = endpoint.url.scheme == "https" ? "https" : "https,http"
        // Reading this one blob, until then. The empty lines are options that aren't used.
        let text = ["r", "", until, "/blob/\(endpoint.account)\(path)", "", "", secure, version, "b", "", "", "", "", "", "", ""].joined(separator: "\n")
        let signature = Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key)).base64EncodedString()
        return address(path, [("sv", version), ("sr", "b"), ("sp", "r"), ("se", until), ("spr", secure), ("sig", signature)])
    }

    // MARK: Helpers

    private static func isMarker(_ blob: XMLNode) -> Bool { blob.all("hdi_isfolder").first?.value.lowercased() == "true" }
    private func split(_ path: String) -> (container: String, name: String) {
        let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        return (parts.first.map(String.init) ?? "", parts.count > 1 ? String(parts[1]) : "")
    }
    private func requireBlob(_ path: String, _ message: String) throws {
        if split(path).name.isEmpty { throw RemoteError(reason: .refused, message: message) }
    }

    /// The blob (or folder marker) itself and everything below it, parents before children.
    private func names(_ container: String, under name: String) async throws -> [String] {
        var out: [String] = []
        try await pages("/" + container, [("restype", "container"), ("comp", "list"), ("prefix", name)]) { page in
            out += page.all("Blob").compactMap { $0.text("Name") }.filter { $0 == name || $0.hasPrefix(name + "/") }
        }
        return out.sorted()
    }

    private func pages(_ path: String, _ query: [(String, String)], _ body: (XMLNode) -> Void) async throws {
        var marker = ""
        repeat {
            guard let page = XMLNode.parse(try await call("GET", path, query + (marker.isEmpty ? [] : [("marker", marker)])).body).all("EnumerationResults").first
            else { throw RemoteError(reason: .network, message: "The server sent an unexpected Azure reply.") }
            body(page)
            marker = page.text("NextMarker") ?? ""
        } while !marker.isEmpty
    }

    private func call(_ method: String, _ path: String, _ query: [(String, String)] = [], headers: [String: String] = [:],
                      payload: HTTPClient.Payload = .none, progress: HTTPClient.Progress? = nil) async throws -> HTTPResponse {
        var answer: HTTPResponse?
        try await Intact.upload(path) {
            // Azure refuses data that doesn't match its MD5.
            let r = try await http.send(try signed(method, path, query, headers, payload), payload, progress: progress)
            if r.status == 400, (r.header("x-ms-error-code") ?? XMLNode.parse(r.body).all("Error").first?.text("Code")) == "Md5Mismatch" { return false }
            answer = try check(r)
            return true
        }
        return answer!
    }

    private func address(_ path: String, _ query: [(String, String)] = []) -> URL {
        var url = URLComponents()
        url.scheme = endpoint.url.scheme; url.host = endpoint.url.host; url.port = endpoint.url.port
        url.percentEncodedPath = Percent.encode((endpoint.url.path == "/" ? "" : endpoint.url.path) + path, keepSlash: true)
        if !query.isEmpty { url.percentEncodedQuery = Percent.query(query) }
        return url.url!
    }

    /// Azure's "Shared Key" signature.
    private func signed(_ method: String, _ path: String, _ query: [(String, String)] = [], _ extra: [String: String] = [:],
                        _ payload: HTTPClient.Payload = .none) throws -> URLRequest {
        let url = address(path, query)
        var headers = extra
        headers["x-ms-date"] = HTTPDate.string(Date())
        headers["x-ms-version"] = "2021-12-02"
        var length: Int64 = 0, type = ""
        switch payload {
        case .none: break
        case .data(let d): length = Int64(d.count); type = "application/octet-stream"
        case .file(let u): length = try FileChunks(u).size; type = "application/octet-stream"
        }
        let md5 = try Checksum.md5(payload)?.base64EncodedString() ?? ""
        let resource = "/\(endpoint.account)\(url.path(percentEncoded: true))"
            + query.sorted { $0.0 < $1.0 }.map { "\n\($0.0):\($0.1)" }.joined()
        let text = [method, "", "", length == 0 ? "" : String(length), md5, type, "", "", "", "", "", ""].joined(separator: "\n") + "\n"
            + headers.keys.sorted().map { "\($0):\(headers[$0]!)\n" }.joined() + resource
        guard let key else { throw RemoteError(reason: .login, message: "That isn’t a valid access key.") }
        let signature = Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key)).base64EncodedString()
        var r = URLRequest(url: url)
        r.httpMethod = method
        for (name, value) in headers { r.setValue(value, forHTTPHeaderField: name) }
        if !type.isEmpty { r.setValue(type, forHTTPHeaderField: "Content-Type") }
        if !md5.isEmpty { r.setValue(md5, forHTTPHeaderField: "Content-MD5") }
        r.setValue("SharedKey \(endpoint.account):\(signature)", forHTTPHeaderField: "Authorization")
        return r
    }

    @discardableResult
    private func check(_ r: HTTPResponse) throws -> HTTPResponse {
        if (200..<300).contains(r.status) { return r }
        let error = XMLNode.parse(r.body).all("Error").first
        let code = error?.text("Code") ?? r.header("x-ms-error-code") ?? ""
        if code == "AuthenticationFailed" || r.status == 401 {
            throw RemoteError(reason: .login, message: "The server rejected the account name or access key.")
        }
        let message = error?.text("Message")?.split(separator: "\n").first.map(String.init)
        throw RemoteError(reason: .refused, message: "The server refused: \(message ?? (code.isEmpty ? "HTTP \(r.status)" : code))")
    }
}
