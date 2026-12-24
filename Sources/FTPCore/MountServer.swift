import Foundation
import NetFS

/// Shows a folder of any connection as a drive in Finder. macOS already knows how to
/// mount WebDAV, so this runs a private WebDAV server that only this Mac can reach
/// and translates each request for the real server.
public final class MountServer: @unchecked Sendable {
    public struct Options: Sendable {
        public var session: RemoteSession
        public var root: String
        public var name: String
        public var history: History
        public var place: String
        public var undoLimit: Int64
        public var move: Recorder.Move?
        public init(session: RemoteSession, root: String, name: String, history: History, place: String, undoLimit: Int64, move: Recorder.Move? = nil) {
            self.session = session; self.root = root; self.name = name; self.history = history
            self.place = place; self.undoLimit = undoLimit; self.move = move
        }
    }
    private let o: Options
    private let listener: Int32
    private let port: UInt16
    // Other programs on this Mac could find the port, so every request must carry these.
    private let password = MountServer.random(), prefix: String
    private let volume: String
    private let scratch: URL
    private let state = State()
    public private(set) var mountPoint: String?

    public init(_ options: Options) throws {
        o = options
        volume = options.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        prefix = "/" + Self.random() + "/" + volume
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("connection-mount-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        listener = socket(AF_INET, SOCK_STREAM, 0)
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let fd = listener
        let ok = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && listen(fd, 32) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        guard ok else { throw LocalFile.error("Can’t start sharing the folder") }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { if errno == EINTR { continue }; return }
                guard let self else { close(client); return }
                Thread.detachNewThread { HTTPConnection(client).serve { await self.answer($0) } }
            }
        }
    }
    private static func random() -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<4).map { _ in String(g.next() as UInt64, radix: 36) }.joined()
    }

    /// Mounts under /Volumes, or exactly at `folder` if given. Returns where it ended up.
    public func mount(at folder: String? = nil) async throws -> String {
        var c = URLComponents()
        c.scheme = "http"; c.host = "127.0.0.1"; c.port = Int(port); c.path = prefix + "/"
        let url = c.url!
        let path: String = try await withCheckedThrowingContinuation { done in
            DispatchQueue.global().async { [password] in
                let open = NSMutableDictionary(dictionary: [kNAUIOptionKey: kNAUIOptionNoUI])
                let mount = NSMutableDictionary()
                if folder != nil { mount[kNetFSMountAtMountDirKey] = true }
                var points: Unmanaged<CFArray>?
                let status = NetFSMountURLSync(url as CFURL, folder.map { URL(fileURLWithPath: $0) as CFURL }, "connection" as CFString, password as CFString,
                                               open as CFMutableDictionary, mount as CFMutableDictionary, &points)
                if status == 0, let first = (points?.takeRetainedValue() as? [String])?.first { done.resume(returning: first) } else {
                    done.resume(throwing: RemoteError(reason: .local, message: "macOS couldn’t mount the folder (error \(status))."))
                }
            }
        }
        mountPoint = path
        return path
    }

    /// Fails while files on the drive are open, unless forced.
    public func unmount(force: Bool = false) async throws {
        if let point = mountPoint {
            let status: Int32 = await withCheckedContinuation { c in
                DispatchQueue.global().async { c.resume(returning: Darwin.unmount(point, force ? MNT_FORCE : 0) == 0 ? 0 : errno) }
            }
            // EINVAL or ENOENT: already ejected in Finder.
            guard [0, EINVAL, ENOENT].contains(status) else {
                throw RemoteError(reason: .local, message: "The drive is still in use. Close its files and try again.")
            }
            mountPoint = nil
        }
        shutdown(listener, SHUT_RDWR); close(listener)
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: Requests

    private actor State {
        private var listings: [String: (at: Date, entries: [RemoteEntry])] = [:]
        private var fresh: [String: Recorder] = [:]     // files created empty, about to be filled
        var hidden: [String: Data] = [:]                // Finder's own bookkeeping files

        func listing(_ p: String) -> [RemoteEntry]? { listings[p].flatMap { $0.at.timeIntervalSinceNow > -5 ? $0.entries : nil } }
        func keep(_ p: String, _ e: [RemoteEntry]) { listings[p] = (Date(), e) }
        func changed() { listings = [:] }
        func hide(_ p: String, _ d: Data?) { hidden[p] = d }
        func created(_ p: String, _ r: Recorder) { fresh[p] = r }
        func takeCreated(_ p: String) -> Recorder? { fresh.removeValue(forKey: p) }
    }

    /// ".DS_Store" and "._name" files never reach the server: they live here until the drive is ejected.
    private static func isBookkeeping(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name.hasPrefix("._") || [".DS_Store", ".Spotlight-V100", ".Trashes", ".fseventsd", ".TemporaryItems", ".metadata_never_index",
                                        ".localized", ".ql_disablethumbnails", ".ql_disablecache"].contains(name)
    }
    private func remote(_ p: String) -> String { RemotePath.normalize(o.root + "/" + p) }
    private func entries(_ directory: String) async throws -> [RemoteEntry] {
        if let known = await state.listing(directory) { return known }
        let list = try await o.session.list(remote(directory))
        await state.keep(directory, list)
        return list
    }
    private func entry(_ path: String) async throws -> RemoteEntry? {
        if path == "/" { return RemoteEntry(name: "", kind: .directory) }
        let name = (path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
        guard var e = try await entries(RemotePath.parent(path)).first(where: { $0.name.precomposedStringWithCanonicalMapping == name }) else { return nil }
        // A link's target is unknown until it is opened as a folder.
        if e.kind == .symlink { e.kind = (try? await entries(path)) != nil ? .directory : .file }
        return e
    }

    private func answer(_ r: HTTPConnection.Request) async -> HTTPConnection.Reply {
        defer { if let b = r.body { try? FileManager.default.removeItem(at: b) } }
        let auth = "Basic " + Data("connection:\(password)".utf8).base64EncodedString()
        guard r.headers["authorization"] == auth else {
            return .init(401, headers: ["WWW-Authenticate": "Basic realm=\"Connection\""])
        }
        guard let path = inside(r.path) else { return .init(404) }
        do { return try await perform(r, path) } catch let e as RemoteError {
            return .init(e.reason == .refused ? 403 : e.reason == .local ? 507 : 503)
        } catch { return .init(500) }
    }
    private func inside(_ raw: String) -> String? {
        guard let p = raw.removingPercentEncoding, p == prefix || p.hasPrefix(prefix + "/") else { return nil }
        let rest = RemotePath.normalize(String(p.dropFirst(prefix.count)))
        return rest.split(separator: "/").allSatisfy({ $0 != ".." && $0 != "." }) ? rest : nil
    }

    /// Every change made through Finder is one step in Rewind.
    private func change(_ title: String, _ body: (Recorder) async throws -> Void) async throws {
        func attempt(_ limit: Int64?) async throws {
            let r = Recorder(o.session, history: o.history, place: o.place, title: title, limit: limit, move: o.move)
            do { try await body(r) } catch { _ = try? await r.finish(); throw error }
            try await r.finish()
        }
        do { try await attempt(o.undoLimit) } catch is TooLargeToUndo {
            // Finder can't ask, but it did warn that this deletes immediately. Rewind marks it as permanent.
            try await attempt(nil)
        }
        await state.changed()
    }

    private func perform(_ r: HTTPConnection.Request, _ path: String) async throws -> HTTPConnection.Reply {
        let name = (path as NSString).lastPathComponent
        let bookkeeping = Self.isBookkeeping(path)
        switch r.method {
        case "OPTIONS":
            return .init(200, headers: ["DAV": "1, 2", "MS-Author-Via": "DAV", "Allow": "OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, MOVE, PROPFIND, PROPPATCH, LOCK, UNLOCK"])

        case "PROPFIND":
            if bookkeeping {
                guard let d = await state.hidden[path] else { return .init(404) }
                return multistatus([(path, RemoteEntry(name: name, kind: .file, size: Int64(d.count), modified: Date()))])
            }
            guard let own = try await entry(path) else { return .init(404) }
            var all = [(path, own)]
            if own.kind == .directory, r.headers["depth"] != "0" { all += try await entries(path).map { (RemotePath.join(path, $0.name), $0) } }
            return multistatus(all)

        case "GET", "HEAD":
            if bookkeeping {
                guard let d = await state.hidden[path] else { return .init(404) }
                return .init(200, body: d)
            }
            guard let e = try await entry(path) else { return .init(404) }
            guard e.kind != .directory else { return .init(405) }
            return try await content(path, e, r)

        case "PUT":
            guard let body = r.body else { return .init(400) }
            if bookkeeping { await state.hide(path, (try? Data(contentsOf: body)) ?? Data()); return .init(201) }
            let size = Int64((try? body.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            if let recorder = await state.takeCreated(path) {
                // Finder creates a file empty and then fills it: that is one change, not two.
                try await o.session.upload(body, to: remote(path)) { _ in }
                try await recorder.finish(); await state.changed()
                return .init(204)
            }
            let old = try await entry(path)
            if old == nil, size == 0 {
                let recorder = Recorder(o.session, history: o.history, place: o.place, title: "Add “\(name)” in Finder", limit: o.undoLimit, move: o.move)
                try await recorder.upload(body, to: remote(path)); try await recorder.finish()
                await state.changed(); await state.created(path, recorder)
                return .init(201)
            }
            try await change(old == nil ? "Add “\(name)” in Finder" : "Save “\(name)” in Finder") { try await $0.upload(body, to: self.remote(path)) }
            return .init(old == nil ? 201 : 204)

        case "MKCOL":
            if try await entry(path) != nil { return .init(405) }
            try await change("New folder “\(name)” in Finder") { try await $0.makeDirectory(self.remote(path)) }
            return .init(201)

        case "DELETE":
            if bookkeeping { await state.hide(path, nil); return .init(204) }
            guard path != "/", let e = try await o.session.list(remote(RemotePath.parent(path))).first(where: { $0.name == name }) else { return .init(404) }
            try await change("Delete “\(name)” in Finder") { try await $0.delete(e, in: self.remote(RemotePath.parent(path))) }
            return .init(204)

        case "MOVE":
            guard let raw = r.headers["destination"], let to = inside(URLComponents(string: raw)?.percentEncodedPath ?? raw), path != "/", to != "/" else { return .init(400) }
            if bookkeeping || Self.isBookkeeping(to) { await state.hide(to, await state.hidden[path]); await state.hide(path, nil); return .init(201) }
            guard try await entry(path) != nil else { return .init(404) }
            let target = try await entry(to)
            if target != nil, r.headers["overwrite"]?.uppercased() == "F" { return .init(412) }
            try await change("Rename “\(name)” in Finder") {
                if let target, path.lowercased() != to.lowercased() { try await $0.delete(target, in: self.remote(RemotePath.parent(to))) }
                try await $0.rename(self.remote(path), to: self.remote(to))
            }
            return .init(target == nil ? 201 : 204)

        case "LOCK":
            // One user, one Mac: there is nobody to lock out, but macOS won't write without it.
            let token = "opaquelocktoken:\(UUID().uuidString)"
            let xml = "<?xml version=\"1.0\"?><D:prop xmlns:D=\"DAV:\"><D:lockdiscovery><D:activelock><D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope><D:depth>0</D:depth><D:timeout>Second-600</D:timeout><D:locktoken><D:href>\(token)</D:href></D:locktoken></D:activelock></D:lockdiscovery></D:prop>"
            return .init(200, headers: ["Lock-Token": "<\(token)>", "Content-Type": "application/xml"], body: Data(xml.utf8))
        case "UNLOCK": return .init(204)
        case "PROPPATCH": return .init(207, headers: ["Content-Type": "application/xml"], body: Data("<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>\(href(path, false))</D:href><D:status>HTTP/1.1 200 OK</D:status></D:response></D:multistatus>".utf8))
        default: return .init(501)
        }
    }

    private func content(_ path: String, _ e: RemoteEntry, _ r: HTTPConnection.Request) async throws -> HTTPConnection.Reply {
        var headers = ["Accept-Ranges": "bytes", "Content-Type": "application/octet-stream", "ETag": tag(e)]
        if let d = e.modified { headers["Last-Modified"] = HTTPDate.string(d) }
        if r.method == "HEAD" { return .init(200, headers: headers, length: e.size ?? 0) }

        if let size = e.size, size > 4 << 20, let source = o.session as? SegmentedSession {
            // Passed on piece by piece, so large files start at once.
            var range: Range<Int64> = 0..<size
            if let wanted = Self.range(r.headers["range"], size) { range = wanted; headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)" }
            let piece = scratch.appendingPathComponent(UUID().uuidString), full = remote(path), all = range
            return .init(headers["Content-Range"] == nil ? 200 : 206, headers: headers, length: Int64(range.count)) { write in
                defer { try? FileManager.default.removeItem(at: piece) }
                var at = all.lowerBound
                while at < all.upperBound {
                    let next = at..<min(at + 4 << 20, all.upperBound)
                    let fd = open(piece.path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
                    guard fd >= 0 else { throw LocalFile.error("Can’t read the file") }
                    defer { close(fd) }
                    try await source.downloadSegment(full, next, into: fd) { _ in }
                    var data = Data(count: next.count)
                    let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(next.lowerBound)) }
                    guard n == next.count else { throw LocalFile.error("Can’t read the file") }
                    try write(data)
                    at = next.upperBound
                }
            }
        }
        let file = scratch.appendingPathComponent(UUID().uuidString)
        let job = FileJob(isUpload: false, remote: remote(path), local: file, size: e.size ?? 0)
        if let move = o.move { try await move([job]) } else { try await o.session.download(job.remote, to: file) { _ in } }
        let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        var range: Range<Int64> = 0..<size
        if let wanted = Self.range(r.headers["range"], size) { range = wanted; headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)" }
        let all = range
        return .init(headers["Content-Range"] == nil ? 200 : 206, headers: headers, length: Int64(range.count)) { write in
            defer { try? FileManager.default.removeItem(at: file) }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(all.lowerBound))
            var left = all.count
            while left > 0, let d = try handle.read(upToCount: min(left, 1 << 20)), !d.isEmpty { try write(d); left -= d.count }
        }
    }
    private static func range(_ header: String?, _ size: Int64) -> Range<Int64>? {
        guard let header, header.hasPrefix("bytes="), !header.contains(","), size > 0 else { return nil }
        let p = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard p.count == 2 else { return nil }
        if p[0].isEmpty { return Int64(p[1]).map { max(0, size - $0)..<size } }
        guard let a = Int64(p[0]), a < size else { return nil }
        let b = Int64(p[1]) ?? size - 1
        return b >= a ? a..<min(b, size - 1) + 1 : nil
    }
    private func tag(_ e: RemoteEntry) -> String { "\"\(e.size ?? 0)-\(Int(e.modified?.timeIntervalSince1970 ?? 0))\"" }
    private func href(_ path: String, _ folder: Bool) -> String {
        Percent.encode(prefix + (path == "/" ? "" : path), keepSlash: true) + (folder ? "/" : "")
    }
    private func multistatus(_ items: [(String, RemoteEntry)]) -> HTTPConnection.Reply {
        var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
        for (path, e) in items {
            let folder = e.kind == .directory, date = e.modified ?? Date(timeIntervalSince1970: 0)
            xml += "<D:response><D:href>\(href(path, folder))</D:href><D:propstat><D:prop><D:getlastmodified>\(HTTPDate.string(date))</D:getlastmodified><D:creationdate>\(date.ISO8601Format())</D:creationdate>"
            xml += folder ? "<D:resourcetype><D:collection/></D:resourcetype>" : "<D:resourcetype/><D:getcontentlength>\(e.size ?? 0)</D:getcontentlength><D:getetag>\(tag(e))</D:getetag>"
            xml += "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
        }
        return .init(207, headers: ["Content-Type": "application/xml; charset=utf-8"], body: Data((xml + "</D:multistatus>").utf8))
    }
}

/// Plain HTTP/1.1 over one socket, on its own thread.
final class HTTPConnection: @unchecked Sendable {
    struct Request: Sendable { var method: String; var path: String; var headers: [String: String]; var body: URL? }
    struct Reply: Sendable {
        typealias Write = (Data) throws -> Void
        var status: Int, headers: [String: String], length: Int64, stream: (@Sendable (Write) async throws -> Void)?
        init(_ status: Int, headers: [String: String] = [:], body: Data = Data()) {
            self.status = status; self.headers = headers; length = Int64(body.count); stream = body.isEmpty ? nil : { try $0(body) }
        }
        init(_ status: Int, headers: [String: String], length: Int64, stream: (@Sendable (Write) async throws -> Void)? = nil) {
            self.status = status; self.headers = headers; self.length = length; self.stream = stream
        }
    }
    private struct Closed: Error {}
    private let fd: Int32
    private var buffer = Data()
    init(_ fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4); setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, 4)
    }

    func serve(_ answer: @escaping @Sendable (Request) async -> Reply) {
        defer { close(fd) }
        while let request = try? read() {
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var ok = false
            Task {
                defer { done.signal() }
                let reply = await answer(request)
                var head = "HTTP/1.1 \(reply.status) \(HTTPURLResponse.localizedString(forStatusCode: reply.status))\r\n"
                for (k, v) in reply.headers { head += "\(k): \(v)\r\n" }
                if reply.status != 204 { head += "Content-Length: \(reply.length)\r\n" }
                do {
                    try self.write(Data((head + "\r\n").utf8))
                    if request.method != "HEAD" { try await reply.stream?({ try self.write($0) }) }
                    ok = true
                } catch {}   // cut off mid-file: closing tells macOS the read failed
            }
            done.wait()
            if !ok || request.headers["connection"]?.lowercased() == "close" { return }
        }
    }

    private func fill() throws {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 { buffer.append(contentsOf: chunk[..<n]); return }
            if n == 0 || errno != EINTR { throw Closed() }
        }
    }
    private func line() throws -> String {
        while true {
            if let end = buffer.range(of: Data("\r\n".utf8)) {
                let text = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                buffer = Data(buffer[end.upperBound...]); return text
            }
            guard buffer.count < 65_536 else { throw Closed() }
            try fill()
        }
    }
    private func read() throws -> Request {
        let start = try line().split(separator: " ").map(String.init)
        guard start.count == 3 else { throw Closed() }
        var headers: [String: String] = [:]
        while case let text = try line(), !text.isEmpty {
            guard let colon = text.firstIndex(of: ":") else { throw Closed() }
            headers[text[..<colon].lowercased()] = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["expect"]?.lowercased() == "100-continue" { try write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
        var body: URL?
        let chunked = headers["transfer-encoding"]?.lowercased().contains("chunked") == true, length = Int64(headers["content-length"] ?? "0") ?? 0
        if chunked || length > 0 || start[0] == "PUT" {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("connection-body-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            do {
                let out = try FileHandle(forWritingTo: file)
                defer { try? out.close() }
                if chunked {
                    while let n = Int64(try line().split(separator: ";").first ?? "", radix: 16), n >= 0 {
                        if n == 0 { while try !line().isEmpty {}; break }
                        try copy(n, out); _ = try line()
                    }
                } else { try copy(length, out) }
            } catch { try? FileManager.default.removeItem(at: file); throw error }
            body = file
        }
        // Some clients send the full address instead of just the path.
        var path = start[1]
        if path.hasPrefix("http") { path = URLComponents(string: path)?.percentEncodedPath ?? path }
        return Request(method: start[0], path: path, headers: headers, body: body)
    }
    private func copy(_ count: Int64, _ out: FileHandle) throws {
        var left = count
        while left > 0 {
            if buffer.isEmpty { try fill() }
            let part = buffer.prefix(Int(min(left, Int64(buffer.count))))
            try out.write(contentsOf: part)
            left -= Int64(part.count); buffer = Data(buffer.dropFirst(part.count))
        }
    }
    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress! + sent, bytes.count - sent)
                if n > 0 { sent += n } else if errno != EINTR { throw Closed() }
            }
        }
    }
}
