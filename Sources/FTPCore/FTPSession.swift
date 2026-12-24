import CCurl
import Foundation

public enum Security: String, Codable, CaseIterable, Sendable {
    case explicitTLS, implicitTLS, none
    public var defaultPort: Int { self == .implicitTLS ? 990 : 21 }
}

public struct Endpoint: Sendable {
    public var host: String
    public var port: Int
    public var user: String
    public var password: String
    public var security: Security
    public var allowUntrustedCertificate: Bool
    public var proxy: SOCKSProxy?

    public init(host: String, port: Int, user: String, password: String,
                security: Security, allowUntrustedCertificate: Bool = false) {
        self.host = host; self.port = port; self.user = user; self.password = password
        self.security = security; self.allowUntrustedCertificate = allowUntrustedCertificate
    }
}

/// One control connection. Calls run one at a time on a private queue; the
/// connection is opened on first use and reopened if the server dropped it.
public final class FTPSession: RemoteSession, @unchecked Sendable {
    private let endpoint: Endpoint
    private let onLog: (@Sendable (LogLine) -> Void)?
    private let queue = DispatchQueue(label: "connection.ftp-session")
    private let handle: UnsafeMutableRawPointer
    private var mlsdUnsupported = false
    private let lock = NSLock()
    private var cancelled = false

    private static let globalInit: Void = cc_global_init()

    public init(_ endpoint: Endpoint, onLog: (@Sendable (LogLine) -> Void)? = nil) {
        _ = Self.globalInit
        self.endpoint = endpoint
        self.onLog = onLog
        self.handle = cc_create()
    }

    deinit { cc_destroy(handle) }

    /// Permanently stops this session, aborting whatever is running.
    public func cancel() { lock.withLock { cancelled = true } }
    public var isCancelled: Bool { lock.withLock { cancelled } }

    // MARK: Operations

    /// Logs in and returns the starting directory.
    public func connect() async throws -> String {
        try await run {
            try self.perform(path: nil, configure: { $0.no_body = 1 })
            return cc_entry_path(self.handle).map { RemotePath.normalize(String(cString: $0)) } ?? "/"
        }
    }

    public func list(_ directory: String) async throws -> [RemoteEntry] {
        try await run {
            if !self.mlsdUnsupported {
                do {
                    return ListingParser.parseMLSD(
                        try self.perform(path: directory, isDirectory: true, listCommand: "MLSD"))
                } catch let e as CurlFailure where e.code == 19 && (500...504).contains(e.replyCode ?? 0) {
                    self.mlsdUnsupported = true
                }
            }
            return ListingParser.parseLIST(try self.perform(path: directory, isDirectory: true))
        }
    }

    public func makeDirectory(_ path: String) async throws { try await command(["MKD \(path)"]) }

    public func rename(_ from: String, to: String) async throws {
        try await command(["RNFR \(from)", "RNTO \(to)"])
    }

    /// Deletes an entry, and a folder's contents first. Links are removed, never followed.
    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        let path = RemotePath.join(directory, entry.name)
        guard entry.kind == .directory else { return try await command(["DELE \(path)"]) }
        for child in try await list(path) { try await delete(child, in: path) }
        try await command(["RMD \(path)"])
    }

    public func download(_ path: String, to local: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await run {
            try LocalFile.writeAtomically(to: local) { fd in
                _ = try self.perform(path: path, progress: progress, configure: { $0.download_fd = fd })
            }
        }
    }

    public func upload(_ local: URL, to path: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await run {
            try LocalFile.read(local) { fd, size in
                _ = try self.perform(path: path, progress: progress, configure: {
                    $0.upload_fd = fd
                    $0.upload_size = size
                })
            }
        }
    }

    // MARK: Plumbing

    private func command(_ commands: [String]) async throws {
        // A line break in a file name would otherwise smuggle in a second command.
        guard !commands.contains(where: { $0.unicodeScalars.contains { $0.value < 32 } }) else {
            throw RemoteError(reason: .local, message: "Names can’t contain line breaks or control characters.")
        }
        try await run { _ = try self.perform(path: nil, quotes: commands, configure: { $0.no_body = 1 }) }
    }

    private func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try body()) }
                catch let failure as CurlFailure { continuation.resume(throwing: self.describe(failure)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private struct CurlFailure: Error { var code: Int32; var detail: String; var replyCode: Int?; var reply: String? }

    private final class Call {
        let session: FTPSession
        let progress: (@Sendable (Int64) -> Void)?
        var data = Data()
        var errorReply: String?
        init(_ s: FTPSession, _ p: (@Sendable (Int64) -> Void)?) { session = s; progress = p }
    }

    @discardableResult
    private func perform(path: String?, isDirectory: Bool = false, listCommand: String? = nil, quotes: [String] = [],
                         progress: (@Sendable (Int64) -> Void)? = nil,
                         configure: (inout cc_request) -> Void = { _ in }) throws -> Data {
        let call = Call(self, progress)
        var request = cc_request()
        request.require_tls = endpoint.security == .explicitTLS ? 1 : 0
        request.allow_untrusted = endpoint.allowUntrustedCertificate ? 1 : 0
        request.download_fd = -1
        request.upload_fd = -1
        request.context = Unmanaged.passUnretained(call).toOpaque()
        request.on_data = { context, bytes, length in
            guard let bytes else { return }
            Unmanaged<Call>.fromOpaque(context!).takeUnretainedValue()
                .data.append(UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: length)
        }
        request.on_progress = { context, done in
            let call = Unmanaged<Call>.fromOpaque(context!).takeUnretainedValue()
            call.progress?(done)
            return call.session.isCancelled ? 1 : 0
        }
        request.on_log = { context, outgoing, bytes, length in
            guard let bytes else { return }
            let call = Unmanaged<Call>.fromOpaque(context!).takeUnretainedValue()
            let raw = String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self)
            for line in raw.split(whereSeparator: \.isNewline) {
                var text = String(line)
                if outgoing != 0 {
                    if text.uppercased().hasPrefix("PASS ") { text = "PASS ••••••" }
                } else if let first = text.first, first == "4" || first == "5", Int(text.prefix(3)) != nil {
                    call.errorReply = text
                }
                call.session.onLog?(LogLine(outgoing: outgoing != 0, text: text))
            }
        }
        configure(&request)

        var error = [CChar](repeating: 0, count: Int(CC_ERROR_SIZE))
        let cQuotes = quotes.map { strdup($0) }
        defer { cQuotes.forEach { free($0) } }
        let anonymous = endpoint.user.isEmpty
        let code = url(path, isDirectory: isDirectory).withCString { url in
            (anonymous ? "anonymous" : endpoint.user).withCString { user in
                (anonymous ? "anonymous@" : endpoint.password).withCString { password in
                    cQuotes.map { UnsafePointer($0) }.withUnsafeBufferPointer { quoteList in
                        withOptionalCString(listCommand) { listCommand in withOptionalCString(endpoint.proxy.map { "socks5h://\($0.host):\($0.port)" }) { proxy in
                            request.proxy = proxy
                            request.url = url
                            request.user = user
                            request.password = password
                            request.list_command = listCommand
                            request.quotes = quoteList.baseAddress
                            request.quote_count = Int32(quoteList.count)
                            return withExtendedLifetime(call) { cc_perform(handle, &request, &error) }
                        } }
                    }
                }
            }
        }
        guard code == 0 else {
            throw CurlFailure(code: code, detail: String(cString: error),
                              replyCode: call.errorReply.flatMap { Int($0.prefix(3)) },
                              reply: call.errorReply.map { String($0.dropFirst(4)) })
        }
        return call.data
    }

    private func withOptionalCString<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        if let s { return s.withCString { body($0) } }
        return body(nil)
    }

    private func url(_ path: String?, isDirectory: Bool) -> String {
        let scheme = endpoint.security == .implicitTLS ? "ftps" : "ftp"
        let host = endpoint.host.contains(":") ? "[\(endpoint.host)]" : endpoint.host
        let base = "\(scheme)://\(host):\(endpoint.port)/"
        guard let path else { return base }
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        allowed.insert("/")
        let rest = path.drop { $0 == "/" }.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        // "%2F" makes the path absolute rather than relative to the login folder.
        return base + "%2F" + rest + (isDirectory && !rest.isEmpty && !rest.hasSuffix("/") ? "/" : "")
    }

    private func describe(_ f: CurlFailure) -> RemoteError {
        let detail = f.detail.isEmpty ? String(cString: cc_strerror(f.code)) : f.detail
        let host = endpoint.host
        switch f.code {
        case 42: return RemoteError(reason: .cancelled, message: "Cancelled")
        case 6: return RemoteError(reason: .network, message: "Can’t find a server named “\(host)”.")
        case 5, 97: return RemoteError(reason: .network, message: "Can’t connect through the proxy. Check that Tor or your SOCKS proxy is running.")
        case 7 where endpoint.proxy != nil: return RemoteError(reason: .network, message: "Can’t connect through the proxy. Check that Tor or your SOCKS proxy is running.")
        case 7: return RemoteError(reason: .network, message: "Can’t reach \(host) on port \(endpoint.port).")
        case 28: return RemoteError(reason: .network, message: "\(host) took too long to respond.")
        case 67: return RemoteError(reason: .login, message: "The server rejected the user name or password.")
        case 60: return RemoteError(reason: .certificate, message: "The server’s certificate isn’t trusted, so its identity can’t be confirmed. If you know this server, you can allow untrusted certificates in its settings.")
        case 64: return RemoteError(reason: .tlsUnavailable, message: "The server doesn’t offer encryption. To connect anyway, choose “None” under Encryption; your password and files will be sent in the clear.")
        case 23: return RemoteError(reason: .local, message: "Couldn’t write the file. The disk may be full.")
        case 9, 19, 21, 25, 78:
            return RemoteError(reason: .refused, message: f.reply.map { "The server refused: \($0)" } ?? detail)
        default: return RemoteError(reason: .network, message: f.reply.map { "\(detail) (\($0))" } ?? detail)
        }
    }
}
