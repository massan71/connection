import CryptoKit
import Foundation
import Network

struct HTTPResponse {
    var status: Int
    var headers: HTTPURLResponse
    var body: Data
    func header(_ name: String) -> String? { headers.value(forHTTPHeaderField: name) }
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
}

/// One URLSession per remote session, so cancelling stops only its own requests.
final class HTTPClient: @unchecked Sendable {
    typealias Progress = @Sendable (Int64) -> Void
    enum Payload { case none, data(Data), file(URL) }

    private let session: URLSession
    private let onLog: (@Sendable (LogLine) -> Void)?
    private let followRedirects: Bool
    private let lock = NSLock()
    private var cancelled = false

    private let allowUntrusted: Bool

    init(followRedirects: Bool = true, allowUntrusted: Bool = false, proxy: SOCKSProxy? = nil, onLog: (@Sendable (LogLine) -> Void)?) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.httpShouldSetCookies = false
        if let proxy, let port = NWEndpoint.Port(rawValue: UInt16(clamping: proxy.port)) {
            var route = ProxyConfiguration(socksv5Proxy: .hostPort(host: NWEndpoint.Host(proxy.host), port: port))
            route.allowFailover = false
            config.proxyConfigurations = [route]
        }
        session = URLSession(configuration: config)
        self.followRedirects = followRedirects
        self.allowUntrusted = allowUntrusted
        self.onLog = onLog
    }
    deinit { session.finishTasksAndInvalidate() }

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() {
        lock.withLock { cancelled = true }
        session.getAllTasks { $0.forEach { $0.cancel() } }
    }

    func send(_ request: URLRequest, _ payload: Payload = .none, progress: Progress? = nil) async throws -> HTTPResponse {
        try await attempt(request) { delegate in
            switch payload {
            case .none: try await self.session.data(for: request, delegate: delegate)
            case .data(let data): try await self.session.upload(for: request, from: data, delegate: delegate)
            case .file(let url): try await self.session.upload(for: request, fromFile: url, delegate: delegate)
            }
        } sent: { progress?($0) } received: { _ in }
    }

    /// On a 2xx answer the body is moved to `local`; otherwise it comes back in the response.
    func download(_ request: URLRequest, to local: URL, progress: @escaping Progress) async throws -> HTTPResponse {
        try await attempt(request) { delegate in
            let (file, response) = try await self.session.download(for: request, delegate: delegate)
            defer { try? FileManager.default.removeItem(at: file) }
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                try LocalFile.place(file, at: local)
                return (Data(), response)
            }
            return (try Data(contentsOf: file), response)
        } sent: { _ in } received: { progress($0) }
    }

    /// The SHA-256 of what the server sends, without keeping it.
    func fingerprint(_ request: URLRequest) async throws -> (HTTPResponse, Data) {
        var digest = Data()
        let r = try await attempt(request) { delegate in
            let (bytes, response) = try await self.session.bytes(for: request, delegate: delegate)
            var h = SHA256(), buffer: [UInt8] = []; buffer.reserveCapacity(1 << 16)
            for try await b in bytes {
                buffer.append(b)
                if buffer.count == 1 << 16 { h.update(data: buffer); buffer.removeAll(keepingCapacity: true) }
            }
            h.update(data: buffer); digest = Data(h.finalize())
            return (Data(), response)
        } sent: { _ in } received: { _ in }
        return (r, digest)
    }

    private func attempt(_ request: URLRequest, _ body: (Watcher) async throws -> (Data, URLResponse),
                         sent: @escaping Progress, received: @escaping Progress) async throws -> HTTPResponse {
        // The query can hold signed or one-time links, so only the path is logged.
        onLog?(LogLine(outgoing: true, text: "\(request.httpMethod ?? "GET") \(request.url?.host ?? "")\(request.url?.path ?? "")"))
        var tries = 0
        while true {
            if isCancelled { throw RemoteError(reason: .cancelled, message: "Cancelled") }
            do {
                let (data, response) = try await body(Watcher(client: self, sent: sent, received: received))
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                onLog?(LogLine(outgoing: false, text: "\(http.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))"))
                if [429, 503].contains(http.statusCode), tries < 3 {
                    tries += 1
                    let wait = min(http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? pow(2, Double(tries)), 30)
                    try await Task.sleep(for: .seconds(wait))
                    continue
                }
                return HTTPResponse(status: http.statusCode, headers: http, body: data)
            } catch let error as RemoteError { throw error } catch {
                if isCancelled { throw RemoteError(reason: .cancelled, message: "Cancelled") }
                onLog?(LogLine(outgoing: false, text: error.localizedDescription))
                if let e = error as? URLError, [.serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                                               .serverCertificateNotYetValid].contains(e.code) {
                    throw RemoteError(reason: .certificate, message: "The server’s certificate isn’t trusted, so its identity can’t be confirmed.")
                }
                throw RemoteError(reason: .network, message: error.localizedDescription)
            }
        }
    }

    private final class Watcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let client: HTTPClient, sent: Progress, received: Progress
        var observation: NSKeyValueObservation?
        init(client: HTTPClient, sent: @escaping Progress, received: @escaping Progress) {
            self.client = client; self.sent = sent; self.received = received
        }
        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            if client.isCancelled { task.cancel() }
            let received = received
            observation = task.observe(\.countOfBytesReceived) { task, _ in received(task.countOfBytesReceived) }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) { sent(totalBytesSent) }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
            -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            if client.allowUntrusted, let trust = challenge.protectionSpace.serverTrust { return (.useCredential, URLCredential(trust: trust)) }
            return (.performDefaultHandling, nil)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard client.followRedirects else { return nil }
            var request = request
            if request.url?.host != task.originalRequest?.url?.host {   // never hand the token to another host
                request.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            return request
        }
    }
}

enum Percent {
    private static let unreserved = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~".utf8)
    static func encode(_ s: String, keepSlash: Bool = false) -> String {
        s.utf8.map { unreserved.contains($0) || (keepSlash && $0 == 0x2F) ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined()
    }
    static func query(_ items: [(String, String)]) -> String {
        items.map { encode($0.0) + "=" + encode($0.1) }.joined(separator: "&")
    }
}

enum ISODate {
    static func parse(_ s: String?) -> Date? {
        guard let s else { return nil }
        return (try? Date(s, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(s, strategy: .iso8601))
    }
}

enum HTTPDate {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()
    static func parse(_ s: String) -> Date? { formatter.date(from: s) }
    static func string(_ d: Date) -> String { formatter.string(from: d) }
}

/// Reads a file piece by piece for chunked uploads.
struct FileChunks {
    let handle: FileHandle
    let size: Int64
    init(_ url: URL) throws {
        do {
            handle = try FileHandle(forReadingFrom: url)
            size = Int64(try handle.seekToEnd())
            try handle.seek(toOffset: 0)
        } catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
    }
    func next(_ count: Int) throws -> Data {
        do { return try handle.read(upToCount: count) ?? Data() }
        catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
    }
}
