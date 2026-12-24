import CryptoKit
import Foundation

public struct S3Endpoint: Sendable {
    public var url: URL            // e.g. https://s3.eu-central-1.amazonaws.com
    public var region: String
    public var accessKey: String
    public var secretKey: String
    public var proxy: SOCKSProxy?
    public var bucket: String      // empty: start at the list of buckets

    public init(url: URL, region: String, accessKey: String, secretKey: String, bucket: String = "") {
        self.url = url; self.region = region; self.accessKey = accessKey; self.secretKey = secretKey; self.bucket = bucket
    }
    public static func amazon(region: String) -> URL? { URL(string: "https://s3.\(region).amazonaws.com") }
}

/// Amazon S3 and compatible storage. Paths are "/bucket/key"; a folder is a key prefix.
public final class S3Session: SegmentedSession, LinkingSession, @unchecked Sendable {
    private let endpoint: S3Endpoint
    private let http: HTTPClient
    private let partSize: Int64

    public init(_ endpoint: S3Endpoint, partSize: Int64 = 64 << 20, onLog: (@Sendable (LogLine) -> Void)? = nil) {
        self.endpoint = endpoint
        self.partSize = partSize
        http = HTTPClient(followRedirects: false, proxy: endpoint.proxy, onLog: onLog)   // a redirect would invalidate the signature
    }
    public func cancel() { http.cancel() }

    public func connect() async throws -> String {
        let start = endpoint.bucket.isEmpty ? "/" : "/" + endpoint.bucket
        _ = try await list(start)
        return start
    }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        let (bucket, key) = split(directory)
        guard !bucket.isEmpty else {
            let xml = XMLNode.parse(try await call("GET", "/").body)
            return xml.all("Bucket").compactMap { b in
                b.text("Name").map { RemoteEntry(name: $0, kind: .directory, modified: ISODate.parse(b.text("CreationDate"))) }
            }
        }
        let prefix = key.isEmpty ? "" : key + "/"
        var entries: [RemoteEntry] = []
        var seen = Set<String>()
        try await pages(bucket, prefix: prefix, delimiter: "/") { page in
            for node in page.children(at: "CommonPrefixes") {
                let name = Self.decode(node.text("Prefix")).dropFirst(prefix.count).dropLast()
                if ListingParser.isSafe(String(name)), seen.insert(String(name)).inserted {
                    entries.append(RemoteEntry(name: String(name), kind: .directory))
                }
            }
            for node in page.children(at: "Contents") {
                let name = String(Self.decode(node.text("Key")).dropFirst(prefix.count))
                // A folder and an object may share a name; the folder wins.
                if ListingParser.isSafe(name), seen.insert(name).inserted {
                    entries.append(RemoteEntry(name: name, kind: .file, size: node.text("Size").flatMap { Int64($0) },
                                               modified: ISODate.parse(node.text("LastModified"))))
                }
            }
        }
        return entries
    }

    public func makeDirectory(_ path: String) async throws {
        try requireKey(path, "Create buckets in your storage provider’s console.")
        _ = try await call("PUT", path + "/", payload: .data(Data()))
    }

    public func rename(_ from: String, to: String) async throws {
        try requireKey(from, "Buckets can’t be renamed."); try requireKey(to, "Buckets can’t be renamed.")
        let (bucket, key) = split(from)
        let inside = try await keys(bucket, prefix: key + "/")
        // S3 has no rename: copy everything first, and delete only once all copies exist.
        let moves = inside.isEmpty ? [(from, to)]
            : inside.map { ("/\(bucket)/\($0)", to + "/" + $0.dropFirst(key.count + 1)) }
        for (source, target) in moves {
            let r = try await call("PUT", target, headers: ["x-amz-copy-source": Percent.encode(source, keepSlash: true)])
            try Self.checkBody(r)
        }
        for (source, _) in moves { _ = try await call("DELETE", source) }
    }

    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        let path = RemotePath.join(directory, entry.name)
        try requireKey(path, "Buckets can’t be deleted here. Use your storage provider’s console.")
        guard entry.kind == .directory else { _ = try await call("DELETE", path); return }
        let (bucket, key) = split(path)
        for k in try await keys(bucket, prefix: key + "/") { _ = try await call("DELETE", "/\(bucket)/\(k)") }
    }

    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let request = signed("GET", path)
        try Self.check(try await http.download(request, to: local, progress: progress))
    }

    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try requireKey(path, "Open a bucket first, then upload into it.")
        let file = try FileChunks(local)
        if file.size <= partSize {
            _ = try await call("PUT", path, payload: .file(local), progress: progress)
            return
        }
        let id = try await beginSegments(path)
        do {
            let size = max(partSize, file.size / 9_000 + 1)   // at most 10,000 parts
            var tags: [String] = [], done: Int64 = 0
            while done < file.size {
                let base = done, end = min(done + size, file.size)
                tags.append(try await uploadSegment(local, done..<end, number: tags.count + 1, to: path, token: id) { progress(base + $0) })
                done = end
            }
            try await finishSegments(path, token: id, tags: tags)
        } catch { await abortSegments(path, token: id); throw error }
    }

    // MARK: Pieces, sent over several connections at once

    public func downloadSegment(_ path: String, _ range: Range<Int64>, into fd: Int32, progress: @escaping @Sendable (Int64) -> Void) async throws {
        var request = signed("GET", path)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        let r = try await http.send(request)
        try Self.check(r)
        guard r.status == 206, r.body.count == range.count else {
            throw RemoteError(reason: .refused, message: "The file changed on the server while it was being downloaded.")
        }
        let written = r.body.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, off_t(range.lowerBound)) }
        guard written == r.body.count else { throw LocalFile.error("Can’t write the file") }
        progress(Int64(range.count))
    }
    public func beginSegments(_ path: String) async throws -> String {
        try requireKey(path, "Open a bucket first, then upload into it.")
        let start = try await call("POST", path, query: [("uploads", "")])
        guard let id = XMLNode.parse(start.body).all("UploadId").first?.value else { throw Self.unexpected }
        return id
    }
    public func uploadSegment(_ local: URL, _ range: Range<Int64>, number: Int, to path: String, token: String,
                              progress: @escaping @Sendable (Int64) -> Void) async throws -> String {
        let file = try FileChunks(local)
        try file.handle.seek(toOffset: UInt64(range.lowerBound))
        let data = try file.next(range.count)
        guard data.count == range.count else { throw RemoteError(reason: .local, message: "The file changed while it was being uploaded.") }
        let r = try await call("PUT", path, query: [("partNumber", String(number)), ("uploadId", token)], payload: .data(data), progress: progress)
        guard let tag = r.header("ETag") else { throw Self.unexpected }
        return tag
    }
    public func finishSegments(_ path: String, token: String, tags: [String]) async throws {
        let xml = tags.enumerated().map {
            "<Part><PartNumber>\($0.offset + 1)</PartNumber><ETag>\($0.element.replacingOccurrences(of: "\"", with: "&quot;"))</ETag></Part>"
        }.joined()
        try Self.checkBody(try await call("POST", path, query: [("uploadId", token)],
                                          payload: .data(Data("<CompleteMultipartUpload>\(xml)</CompleteMultipartUpload>".utf8))))
    }
    /// Unfinished parts are billed until removed. This session may be cancelled, so use a new client.
    public func abortSegments(_ path: String, token: String) async {
        _ = try? await HTTPClient(followRedirects: false, proxy: endpoint.proxy, onLog: nil).send(signed("DELETE", path, query: [("uploadId", token)]))
    }

    // MARK: Helpers

    private func split(_ path: String) -> (bucket: String, key: String) {
        let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        return (parts.first.map(String.init) ?? "", parts.count > 1 ? String(parts[1]) : "")
    }

    private func requireKey(_ path: String, _ message: String) throws {
        if split(path).key.isEmpty { throw RemoteError(reason: .refused, message: message) }
    }

    private func keys(_ bucket: String, prefix: String) async throws -> [String] {
        var keys: [String] = []
        try await pages(bucket, prefix: prefix, delimiter: nil) { page in
            keys += page.children(at: "Contents").map { Self.decode($0.text("Key")) }.filter { $0.hasPrefix(prefix) }
        }
        return keys
    }

    private func pages(_ bucket: String, prefix: String, delimiter: String?, _ body: (XMLNode) -> Void) async throws {
        var token: String?
        repeat {
            var query = [("encoding-type", "url"), ("list-type", "2"), ("prefix", prefix)]
            if let delimiter { query.append(("delimiter", delimiter)) }
            if let token { query.append(("continuation-token", token)) }
            guard let page = XMLNode.parse(try await call("GET", "/" + bucket, query: query).body).all("ListBucketResult").first
            else { throw Self.unexpected }
            body(page)
            token = page.text("IsTruncated") == "true" ? page.text("NextContinuationToken") : nil
        } while token != nil
    }

    private static func decode(_ s: String?) -> String {
        let s = (s ?? "").replacingOccurrences(of: "+", with: " ")
        return s.removingPercentEncoding ?? s
    }

    private func call(_ method: String, _ path: String, query: [(String, String)] = [], headers: [String: String] = [:],
                      payload: HTTPClient.Payload = .none, progress: HTTPClient.Progress? = nil) async throws -> HTTPResponse {
        var answer: HTTPResponse?
        try await Intact.upload(path) {
            var headers = headers
            headers["content-md5"] = try Checksum.md5(payload)?.base64EncodedString()   // S3 refuses data that doesn't match
            let r = try await http.send(signed(method, path, query: query, headers: headers), payload, progress: progress)
            if r.status == 400, XMLNode.parse(r.body).all("Error").first?.text("Code") == "BadDigest" { return false }
            try Self.check(r)
            answer = r
            return true
        }
        return answer!
    }

    /// AWS Signature Version 4.
    private func signed(_ method: String, _ path: String, query: [(String, String)] = [],
                        headers extra: [String: String] = [:], now: Date = Date()) -> URLRequest {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stamp = f.string(from: now), day = String(stamp.prefix(8))

        let encodedPath = Percent.encode(path, keepSlash: true)
        let encodedQuery = query.map { (Percent.encode($0.0), Percent.encode($0.1)) }.sorted { $0 < $1 }
            .map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        var url = URLComponents()
        url.scheme = endpoint.url.scheme; url.host = endpoint.url.host; url.port = endpoint.url.port
        url.percentEncodedPath = encodedPath
        if !encodedQuery.isEmpty { url.percentEncodedQuery = encodedQuery }

        var headers = extra
        headers["host"] = (endpoint.url.host ?? "") + (endpoint.url.port.map { ":\($0)" } ?? "")
        headers["x-amz-date"] = stamp
        headers["x-amz-content-sha256"] = "UNSIGNED-PAYLOAD"
        let names = headers.keys.sorted()
        let canonical = [method, encodedPath, encodedQuery,
                         names.map { "\($0):\(headers[$0]!)\n" }.joined(), names.joined(separator: ";"), "UNSIGNED-PAYLOAD"]
            .joined(separator: "\n")
        let scope = "\(day)/\(endpoint.region)/s3/aws4_request"
        let toSign = "AWS4-HMAC-SHA256\n\(stamp)\n\(scope)\n" + Self.hex(SHA256.hash(data: Data(canonical.utf8)))
        let key = signature(toSign, day: day)

        var request = URLRequest(url: url.url!)
        request.httpMethod = method
        for (name, value) in headers where name != "host" { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("AWS4-HMAC-SHA256 Credential=\(endpoint.accessKey)/\(scope), SignedHeaders=\(names.joined(separator: ";")), Signature=\(Self.hex(key))",
                         forHTTPHeaderField: "Authorization")
        return request
    }

    // MARK: Links

    public let linkTimes = LinkTimes.upTo(7 * 86_400)   // the most S3 allows
    public func link(_ path: String, seconds: Int) async throws -> URL {
        try requireKey(path, "Only files can have a link.")
        return presigned(path, seconds: seconds, now: Date())
    }
    func presigned(_ path: String, seconds: Int, now: Date) -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stamp = f.string(from: now), scope = "\(stamp.prefix(8))/\(endpoint.region)/s3/aws4_request"
        let query = Percent.query([("X-Amz-Algorithm", "AWS4-HMAC-SHA256"), ("X-Amz-Credential", "\(endpoint.accessKey)/\(scope)"), ("X-Amz-Date", stamp),
                                   ("X-Amz-Expires", String(seconds)), ("X-Amz-SignedHeaders", "host")])   // already in the order that's signed
        let encoded = Percent.encode(path, keepSlash: true), host = (endpoint.url.host ?? "") + (endpoint.url.port.map { ":\($0)" } ?? "")
        let canonical = ["GET", encoded, query, "host:\(host)\n", "host", "UNSIGNED-PAYLOAD"].joined(separator: "\n")
        let toSign = "AWS4-HMAC-SHA256\n\(stamp)\n\(scope)\n" + Self.hex(SHA256.hash(data: Data(canonical.utf8)))
        return URL(string: "\(endpoint.url.scheme ?? "https")://\(host)\(encoded)?\(query)&X-Amz-Signature=\(Self.hex(signature(toSign, day: String(stamp.prefix(8)))))")!
    }
    private func signature(_ toSign: String, day: String) -> Data {
        var key = Data("AWS4\(endpoint.secretKey)".utf8)
        for piece in [day, endpoint.region, "s3", "aws4_request", toSign] { key = Data(HMAC<SHA256>.authenticationCode(for: Data(piece.utf8), using: SymmetricKey(data: key))) }
        return key
    }
    private static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static let unexpected = RemoteError(reason: .network, message: "The server sent an unexpected S3 reply.")

    /// Copy and "complete upload" can answer 200 and still carry an error.
    private static func checkBody(_ r: HTTPResponse) throws {
        let xml = XMLNode.parse(r.body)
        if let e = xml.all("Error").first { throw RemoteError(reason: .refused, message: "The server refused: \(e.text("Message") ?? "unknown error")") }
    }

    private static func check(_ r: HTTPResponse) throws {
        guard !(200..<300).contains(r.status) else { return }
        let error = XMLNode.parse(r.body).all("Error").first
        let code = error?.text("Code") ?? ""
        if ["InvalidAccessKeyId", "SignatureDoesNotMatch", "InvalidToken"].contains(code) {
            throw RemoteError(reason: .login, message: "The server rejected the access key or secret key.")
        }
        if (300..<400).contains(r.status) || code == "AuthorizationHeaderMalformed" {
            let region = r.header("x-amz-bucket-region") ?? error?.text("Region")
            throw RemoteError(reason: .refused, message: region.map { "This bucket is in the region “\($0)”. Change the region in the connection’s settings." }
                ?? "This bucket is in another region. Check the connection’s settings.")
        }
        throw RemoteError(reason: .refused, message: "The server refused: \(error?.text("Message") ?? "HTTP \(r.status)")")
    }
}

/// Just enough XML for S3 replies.
final class XMLNode: NSObject, XMLParserDelegate {
    let name: String
    var value = ""
    var nodes: [XMLNode] = []
    private var stack: [XMLNode] = []
    init(_ name: String) { self.name = name }

    static func parse(_ data: Data) -> XMLNode {
        let root = XMLNode("")
        root.stack = [root]
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true   // so "D:href" and "href" read the same
        parser.delegate = root
        parser.parse()
        root.stack = []
        return root
    }
    func children(at name: String) -> [XMLNode] { nodes.filter { $0.name == name } }
    func text(_ name: String) -> String? { nodes.first { $0.name == name }?.value }
    func all(_ name: String) -> [XMLNode] { nodes.flatMap { ($0.name == name ? [$0] : []) + $0.all(name) } }

    func parser(_ p: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        let node = XMLNode(name); stack.last?.nodes.append(node); stack.append(node)
    }
    func parser(_ p: XMLParser, foundCharacters s: String) { stack.last?.value += s }
    func parser(_ p: XMLParser, didEndElement: String, namespaceURI: String?, qualifiedName: String?) { stack.removeLast() }
}
