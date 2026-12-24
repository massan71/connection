import Foundation

/// SFTP version 3 spoken over the system's `ssh`, which takes care of
/// encryption, keys and host verification.
public final class SFTPSession: SegmentedSession, @unchecked Sendable {
    private let endpoint: SSHEndpoint
    private let answer: AskpassServer.Answer
    private let onLog: (@Sendable (LogLine) -> Void)?
    private let queue = DispatchQueue(label: "connection.sftp-session")
    private let lock = NSLock()
    private var cancelled = false
    private var link: Link?
    private var nextID: UInt32 = 0
    private var ignored = Set<UInt32>()

    public init(_ endpoint: SSHEndpoint, answer: @escaping AskpassServer.Answer,
                onLog: (@Sendable (LogLine) -> Void)? = nil) {
        self.endpoint = endpoint; self.answer = answer; self.onLog = onLog
    }
    deinit { link?.stop() }

    public func cancel() {
        lock.withLock { cancelled = true; link?.stop() }
    }
    private var isCancelled: Bool { lock.withLock { cancelled } }

    // MARK: Operations

    public func connect() async throws -> String {
        try await run {
            var reply = try self.request(.realpath, "REALPATH .") { $0.put(".") }
            guard reply.type == .name, reply.body.u32() > 0 else { throw Self.malformed }
            return RemotePath.normalize(reply.body.string())
        }
    }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        try await run { try self.listNow(directory) }
    }

    public func makeDirectory(_ path: String) async throws {
        try await run { try self.simple(.mkdir, "MKDIR \(path)") { $0.put(path); $0.put(UInt32(0)) } }
    }

    public func rename(_ from: String, to: String) async throws {
        try await run { try self.simple(.rename, "RENAME \(from) → \(to)") { $0.put(from); $0.put(to) } }
    }

    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        try await run { try self.deleteNow(RemotePath.join(directory, entry.name), entry.kind == .directory) }
    }

    private static let chunk = 32_768
    private static let window = 128   // requests in flight, so latency doesn't limit speed

    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await run {
            try LocalFile.writeAtomically(to: local) { fd in
                try self.withHandle(path, flags: 1, "GET \(path)") { try self.pull($0, fd, from: 0, length: nil, progress) }
            }
        }
    }
    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await run {
            try LocalFile.read(local) { fd, _ in
                try self.withHandle(path, flags: 2 | 8 | 16, "PUT \(path)") { try self.push($0, fd, from: 0, length: nil, progress) }
            }
        }
    }

    // Large files are moved in pieces, over several connections at once.
    public func downloadSegment(_ path: String, _ range: Range<Int64>, into fd: Int32, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await run {
            try self.withHandle(path, flags: 1, "GET \(path) @\(range.lowerBound)") {
                try self.pull($0, fd, from: range.lowerBound, length: Int64(range.count), progress)
            }
        }
    }
    public func beginSegments(_ path: String) async throws -> String {
        try await run { try self.withHandle(path, flags: 2 | 8 | 16, "PUT \(path)") { _ in } }
        return ""
    }
    public func uploadSegment(_ local: URL, _ range: Range<Int64>, number: Int, to path: String, token: String,
                              progress: @escaping @Sendable (Int64) -> Void) async throws -> String {
        try await run {
            try LocalFile.read(local) { fd, _ in
                try self.withHandle(path, flags: 2, "PUT \(path) @\(range.lowerBound)") {
                    try self.push($0, fd, from: range.lowerBound, length: Int64(range.count), progress)
                }
            }
        }
        return ""
    }
    public func finishSegments(_ path: String, token: String, tags: [String]) async throws {}
    public func abortSegments(_ path: String, token: String) async {}

    private func pull(_ handle: Data, _ fd: Int32, from start: Int64, length: Int64?, _ progress: (Int64) -> Void) throws {
        var pending: [UInt32: (offset: UInt64, length: Int)] = [:]
        var offset = UInt64(start), done: Int64 = 0, end = false
        let stop = length.map { UInt64(start + $0) } ?? .max
        var window = 8   // grows quickly; small files don't ask for much past their end
        func ask(_ at: UInt64, _ length: Int) throws {
            pending[try send(.read) { $0.put(handle); $0.put(at); $0.put(UInt32(length)) }] = (at, length)
        }
        while true {
            while !end, offset < stop, pending.count < window {
                let n = Int(min(UInt64(Self.chunk), stop - offset))
                try ask(offset, n); offset += UInt64(n)
            }
            if pending.isEmpty { break }
            var reply = try receive()
            guard let part = pending.removeValue(forKey: reply.id) else { throw Self.malformed }
            if reply.type == .status { try Self.check(&reply, allowEOF: true); end = true; continue }
            guard reply.type == .data else { throw Self.malformed }
            let data = reply.body.data()
            guard !data.isEmpty, data.count <= part.length else { throw Self.malformed }
            let written = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, off_t(part.offset)) }
            guard written == data.count else { throw LocalFile.error("Can’t write the file") }
            done += Int64(data.count); progress(done)
            window = min(window + 2, Self.window)
            if data.count < part.length {   // short read: fetch the rest
                try ask(part.offset + UInt64(data.count), part.length - data.count)
            }
        }
        if let length, done != length { throw RemoteError(reason: .refused, message: "The file changed on the server while it was being downloaded.") }
    }

    private func push(_ handle: Data, _ fd: Int32, from start: Int64, length: Int64?, _ progress: (Int64) -> Void) throws {
        var pending: [UInt32: Int] = [:]
        var offset = start, done: Int64 = 0, end = false
        let stop = length.map { start + $0 } ?? .max
        var buffer = [UInt8](repeating: 0, count: Self.chunk)
        while true {
            while !end, offset < stop, pending.count < Self.window {
                let n = pread(fd, &buffer, Int(min(Int64(buffer.count), stop - offset)), offset)
                if n < 0 { if errno == EINTR { continue }; throw LocalFile.error("Can’t read the file") }
                if n == 0 { end = true; break }
                let id = try send(.write) { $0.put(handle); $0.put(UInt64(offset)); $0.put(Data(buffer[..<n])) }
                pending[id] = n; offset += Int64(n)
            }
            if pending.isEmpty { break }
            var reply = try receive()
            guard let n = pending.removeValue(forKey: reply.id) else { throw Self.malformed }
            try Self.check(&reply)
            done += Int64(n); progress(done)
        }
        if let length, done != length { throw RemoteError(reason: .local, message: "The file changed while it was being uploaded.") }
    }

    // MARK: Building blocks (on `queue`)

    private func listNow(_ directory: String) throws -> [RemoteEntry] {
        var opened = try request(.opendir, "LIST \(directory)") { $0.put(directory) }
        let handle = try Self.handle(&opened)
        defer { _ = try? request(.close) { $0.put(handle) } }
        var entries: [RemoteEntry] = []
        while true {
            var reply = try request(.readdir) { $0.put(handle) }
            if reply.type == .status { try Self.check(&reply, allowEOF: true); return entries }
            guard reply.type == .name else { throw Self.malformed }
            for _ in 0..<reply.body.u32() {
                let name = reply.body.string()
                _ = reply.body.data()   // "ls -l" text, unused
                let attributes = reply.body.attributes()
                guard !reply.body.failed else { throw Self.malformed }
                guard ListingParser.isSafe(name) else { continue }
                let kind: RemoteEntry.Kind = switch attributes.mode & 0o170000 {
                    case 0o040000: .directory
                    case 0o120000: .symlink
                    default: .file
                }
                entries.append(RemoteEntry(name: name, kind: kind, size: kind == .file ? attributes.size : nil,
                                           modified: attributes.modified))
            }
        }
    }

    private func deleteNow(_ path: String, _ isDirectory: Bool) throws {
        guard isDirectory else { return try simple(.remove, "REMOVE \(path)") { $0.put(path) } }
        for child in try listNow(path) {
            try deleteNow(RemotePath.join(path, child.name), child.kind == .directory)
        }
        try simple(.rmdir, "RMDIR \(path)") { $0.put(path) }
    }

    private func withHandle(_ path: String, flags: UInt32, _ log: String, _ body: (Data) throws -> Void) throws {
        var opened = try request(.open, log) { $0.put(path); $0.put(flags); $0.put(UInt32(0)) }
        let handle = try Self.handle(&opened)
        do {
            try body(handle)
            if flags == 1 {   // nothing can go wrong closing a file we only read, so don't wait for the answer
                ignored.insert(try send(.close) { $0.put(handle) }); return
            }
        } catch {
            // Replies may still be in flight, so this connection can't be reused.
            dropLink(); throw error
        }
        try simple(.close) { $0.put(handle) }
    }

    private func simple(_ type: PacketType, _ log: String? = nil, _ fill: (inout Writer) -> Void) throws {
        var reply = try request(type, log, fill)
        try Self.check(&reply)
    }

    private static func handle(_ reply: inout Reply) throws -> Data {
        if reply.type == .status { try check(&reply); throw malformed }
        guard reply.type == .handle else { throw malformed }
        return reply.body.data()
    }

    private static func check(_ reply: inout Reply, allowEOF: Bool = false) throws {
        guard reply.type == .status else { throw malformed }
        let code = reply.body.u32()
        if code == 0 || (code == 1 && allowEOF) { return }
        let text = reply.body.string()
        let fallback = [2: "No such file", 3: "Permission denied"][code] ?? "Error \(code)"
        throw RemoteError(reason: .refused, message: "The server refused: \(text.isEmpty ? fallback : text)")
    }
    private static let malformed = RemoteError(reason: .network, message: "The server sent an unexpected SFTP reply.")

    // MARK: Packets

    private enum PacketType: UInt8 {
        case initialize = 1, version, open, close, read, write
        case opendir = 11, readdir, remove, mkdir, rmdir, realpath
        case rename = 18
        case status = 101, handle, data, name, attrs
    }
    private struct Reply { var type: PacketType; var id: UInt32; var body: Reader }

    private struct Writer {
        var data = Data()
        mutating func put(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
        mutating func put(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) } }
        mutating func put(_ v: Data) { put(UInt32(v.count)); data.append(v) }
        mutating func put(_ v: String) { put(Data(v.utf8)) }
    }

    /// Bounds-checked: running off the end sets `failed` instead of trapping.
    private struct Reader {
        var bytes: [UInt8]; var at = 0; var failed = false
        mutating func take(_ n: Int) -> ArraySlice<UInt8> {
            guard n <= bytes.count - at else { failed = true; at = bytes.count; return [] }
            defer { at += n }
            return bytes[at..<at + n]
        }
        mutating func u32() -> UInt32 { take(4).reduce(0) { $0 << 8 | UInt32($1) } }
        mutating func u64() -> UInt64 { take(8).reduce(0) { $0 << 8 | UInt64($1) } }
        mutating func data() -> Data { Data(take(Int(u32()))) }
        mutating func string() -> String { String(decoding: data(), as: UTF8.self) }
        mutating func attributes() -> (size: Int64?, mode: UInt32, modified: Date?) {
            let flags = u32()
            let size = flags & 1 != 0 ? Int64(clamping: u64()) : nil
            if flags & 2 != 0 { _ = u64() }
            let mode = flags & 4 != 0 ? u32() : 0
            var modified: Date?
            if flags & 8 != 0 { _ = u32(); modified = Date(timeIntervalSince1970: Double(u32())) }
            if flags & 0x8000_0000 != 0 {
                for _ in 0..<u32() where !failed { _ = data(); _ = data() }
            }
            return (size, mode, modified)
        }
    }

    private func request(_ type: PacketType, _ log: String? = nil, _ fill: (inout Writer) -> Void) throws -> Reply {
        if let log { onLog?(LogLine(outgoing: true, text: log)) }
        let id = try send(type, fill)
        let reply = try receive()
        guard reply.id == id else { throw Self.malformed }
        return reply
    }

    @discardableResult
    private func send(_ type: PacketType, _ fill: (inout Writer) -> Void) throws -> UInt32 {
        let link = try liveLink()
        nextID &+= 1
        var body = Writer()
        body.put(nextID); fill(&body)
        try link.write(type.rawValue, body.data)
        return nextID
    }

    private func receive() throws -> Reply {
        guard let link else { throw Self.malformed }
        var packet = try link.readPacket()
        while ignored.remove(packet.body.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }) != nil { packet = try link.readPacket() }
        var body = Reader(bytes: packet.body)
        let id = body.u32()
        guard let type = PacketType(rawValue: packet.type), !body.failed else { throw Self.malformed }
        return Reply(type: type, id: id, body: body)
    }

    private func liveLink() throws -> Link {
        if let link, link.isAlive { return link }
        dropLink()
        let new = try Link(endpoint, answer: answer)
        try lock.withLock {
            guard !cancelled else { new.stop(); throw RemoteError(reason: .cancelled, message: "Cancelled") }
            link = new
        }
        onLog?(LogLine(outgoing: true, text: "ssh \(endpoint.user.isEmpty ? "" : endpoint.user + "@")\(endpoint.host) -s sftp"))
        var version = Writer(); version.put(UInt32(3))
        try new.write(PacketType.initialize.rawValue, version.data)
        guard try new.readPacket().type == PacketType.version.rawValue else { throw Self.malformed }
        onLog?(LogLine(outgoing: false, text: "SFTP ready"))
        return new
    }

    private func dropLink() {
        lock.withLock { link?.stop(); link = nil }
        ignored = []
    }

    private func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    if self.isCancelled { throw RemoteError(reason: .cancelled, message: "Cancelled") }
                    continuation.resume(returning: try body())
                } catch {
                    let final = self.isCancelled ? RemoteError(reason: .cancelled, message: "Cancelled") : error
                    if (error as? RemoteError)?.reason != .refused {
                        self.onLog?(LogLine(outgoing: false, text: error.localizedDescription))
                        self.dropLink()
                    }
                    continuation.resume(throwing: final)
                }
            }
        }
    }

    // MARK: The ssh process

    private final class Link: @unchecked Sendable {
        private let process = Process()
        private let input = Pipe(), output = Pipe(), errors = Pipe()
        private let askpass: AskpassServer
        private let lock = NSLock()
        private var errorText = Data()
        private let host: String

        init(_ endpoint: SSHEndpoint, answer: @escaping AskpassServer.Answer) throws {
            host = endpoint.host
            askpass = try AskpassServer(answer: answer)
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = endpoint.arguments(flags: ["-s", "-x", "-a"]) + ["sftp"]
            process.environment = askpass.environment
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            errors.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil; return }
                self?.lock.withLock { self?.errorText.append(data) }
            }
            do { try process.run() } catch {
                throw RemoteError(reason: .local, message: "Couldn’t start ssh: \(error.localizedDescription)")
            }
        }

        var isAlive: Bool { process.isRunning }

        func stop() {
            if process.isRunning { process.terminate() }
            askpass.stop()
        }

        func write(_ type: UInt8, _ body: Data) throws {
            var packet = [UInt8](withUnsafeBytes(of: UInt32(body.count + 1).bigEndian) { Array($0) })
            packet.append(type); packet.append(contentsOf: body)
            // Sent together before the next read: many tiny writes would each wait on the network.
            outgoing += packet
            if outgoing.count > 262_144 { try flush() }
        }
        private var outgoing: [UInt8] = []
        private func flush() throws {
            let packet = outgoing
            outgoing.removeAll(keepingCapacity: true)
            var sent = 0
            while sent < packet.count {
                let n = packet[sent...].withUnsafeBytes {
                    Darwin.write(input.fileHandleForWriting.fileDescriptor, $0.baseAddress, $0.count)
                }
                if n > 0 { sent += n } else if errno != EINTR { throw closed() }
            }
        }

        func readPacket() throws -> (type: UInt8, body: [UInt8]) {
            if !outgoing.isEmpty { try flush() }
            let length = try readExactly(4).reduce(0) { $0 << 8 | Int($1) }
            guard (1...1_048_576).contains(length) else { throw SFTPSession.malformed }
            let packet = try readExactly(length)
            return (packet[0], Array(packet.dropFirst()))
        }

        private func readExactly(_ count: Int) throws -> [UInt8] {
            var out = [UInt8](repeating: 0, count: count), got = 0
            while got < count {
                let n = out[got...].withUnsafeMutableBytes {
                    Darwin.read(output.fileHandleForReading.fileDescriptor, $0.baseAddress, $0.count)
                }
                if n > 0 { got += n } else if n == 0 || errno != EINTR { throw closed() }
            }
            return out
        }

        /// ssh went away; turn what it printed into an explanation.
        private func closed() -> RemoteError {
            stop()
            process.waitUntilExit()
            usleep(50_000)   // let the last of stderr arrive
            let text = String(decoding: lock.withLock { errorText }, as: UTF8.self)
            let last = text.split(whereSeparator: \.isNewline).last.map(String.init)
            if text.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
                return RemoteError(reason: .certificate, message: "The host key for \(host) has changed since you last connected. This can mean someone is intercepting the connection. If you know the server was reinstalled, remove its old entry from ~/.ssh/known_hosts.")
            }
            if text.contains("Host key verification failed") {
                return RemoteError(reason: .certificate, message: "The server’s host key wasn’t accepted.")
            }
            if text.contains("Permission denied") {
                return RemoteError(reason: .login, message: "The server rejected the user name, password or key.")
            }
            return RemoteError(reason: .network, message: last ?? "The connection to \(host) was closed.")
        }
    }
}
