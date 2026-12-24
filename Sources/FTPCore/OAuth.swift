import CryptoKit
import Foundation

public enum CloudProvider: String, Codable, CaseIterable, Sendable {
    case googleDrive, dropbox, oneDrive, sharePoint, box

    var authorizeURL: String {
        switch self {
        case .googleDrive: "https://accounts.google.com/o/oauth2/v2/auth"
        case .dropbox: "https://www.dropbox.com/oauth2/authorize"
        case .oneDrive, .sharePoint: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize"
        case .box: "https://account.box.com/api/oauth2/authorize"
        }
    }
    var tokenURL: String {
        switch self {
        case .googleDrive: "https://oauth2.googleapis.com/token"
        case .dropbox: "https://api.dropboxapi.com/oauth2/token"
        case .oneDrive, .sharePoint: "https://login.microsoftonline.com/common/oauth2/v2.0/token"
        case .box: "https://api.box.com/oauth2/token"
        }
    }
    var extraParameters: [(String, String)] {
        switch self {
        case .googleDrive: [("scope", "https://www.googleapis.com/auth/drive"), ("access_type", "offline"), ("prompt", "consent")]
        case .dropbox: [("token_access_type", "offline")]
        case .oneDrive: [("scope", "Files.ReadWrite offline_access")]
        case .sharePoint: [("scope", "Files.ReadWrite.All Sites.Read.All offline_access")]
        case .box: []
        }
    }
}

/// The app registration made with the provider. Google also issues a "secret" for
/// desktop apps, which by its own documentation isn't confidential.
public struct OAuthClient: Sendable {
    public var id: String
    public var secret: String
    public init(id: String, secret: String = "") { self.id = id; self.secret = secret }
}

/// Holds one signed-in account and renews its access token when needed.
public actor OAuthAccount {
    public static let redirectPort: UInt16 = 53682
    public static let redirectURI = "http://localhost:53682/"

    nonisolated let proxy: SOCKSProxy?
    private let provider: CloudProvider
    private let client: OAuthClient
    private var refreshToken: String
    private let save: @Sendable (String) -> Void
    private let tokenURL: String
    private var access: (token: String, expires: Date)?
    private var renewal: Task<String, Error>?

    /// `save` is called whenever the provider replaces the refresh token.
    public init(provider: CloudProvider, client: OAuthClient, refreshToken: String, tokenURL: String? = nil, proxy: SOCKSProxy? = nil,
                save: @escaping @Sendable (String) -> Void) {
        self.provider = provider; self.proxy = proxy; self.client = client; self.refreshToken = refreshToken; self.save = save
        self.tokenURL = tokenURL ?? provider.tokenURL
    }

    func token(replacing stale: String? = nil) async throws -> String {
        if let access, access.expires > Date(), access.token != stale { return access.token }
        if let renewal { return try await renewal.value }
        let task = Task { try await renew() }
        renewal = task
        defer { renewal = nil }
        return try await task.value
    }

    private func renew() async throws -> String {
        let reply = try await Self.exchange(tokenURL, client, proxy, [("grant_type", "refresh_token"), ("refresh_token", refreshToken)])
        guard let token = reply["access_token"] as? String else { throw Self.signInAgain }
        access = (token, Date().addingTimeInterval((reply["expires_in"] as? Double ?? 3600) - 60))
        if let new = reply["refresh_token"] as? String, new != refreshToken { refreshToken = new; save(new) }
        return token
    }

    private static let signInAgain = RemoteError(reason: .login, message: "Your sign-in has expired. Sign in again.")

    private static func exchange(_ url: String, _ client: OAuthClient, _ proxy: SOCKSProxy?, _ items: [(String, String)]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = items + [("client_id", client.id)]
        if !client.secret.isEmpty { form.append(("client_secret", client.secret)) }
        let r = try await HTTPClient(proxy: proxy, onLog: nil).send(request, .data(Data(Percent.query(form).utf8)))
        guard r.status == 200 else {
            if r.json["error"] as? String == "invalid_grant" { throw signInAgain }
            let text = r.json["error_description"] as? String ?? r.json["error"] as? String ?? "HTTP \(r.status)"
            throw RemoteError(reason: .login, message: "Sign-in failed: \(text)")
        }
        return r.json
    }

    /// Signs in through the browser and returns a refresh token. Uses PKCE, so
    /// intercepting the redirect isn't enough to get in.
    public static func signIn(_ provider: CloudProvider, client: OAuthClient, tokenURL: String? = nil, proxy: SOCKSProxy? = nil,
                              open: @escaping @Sendable (URL) -> Void) async throws -> String {
        let verifier = random(), state = random()
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let listener = try RedirectListener(port: redirectPort, state: state)
        let query = Percent.query([("client_id", client.id), ("redirect_uri", redirectURI), ("response_type", "code"),
                                   ("state", state), ("code_challenge", challenge), ("code_challenge_method", "S256")]
                                  + provider.extraParameters)
        open(URL(string: provider.authorizeURL + "?" + query)!)
        let code = try await withTaskCancellationHandler { try await listener.wait() } onCancel: { listener.stop() }
        let reply = try await exchange(tokenURL ?? provider.tokenURL, client, proxy, [
            ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirectURI), ("code_verifier", verifier)])
        guard let refresh = reply["refresh_token"] as? String else {
            throw RemoteError(reason: .login, message: "The provider didn’t grant lasting access. Try signing in again.")
        }
        return refresh
    }

    private static func random() -> String {
        base64URL(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
    }
    private static func base64URL(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Waits on localhost for the browser to come back with the sign-in code.
private final class RedirectListener: @unchecked Sendable {
    private let fd: Int32
    private let state: String
    private let lock = NSLock()
    private var stopped = false

    init(port: UInt16, state: String) throws {
        self.state = state
        fd = socket(AF_INET, SOCK_STREAM, 0)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw RemoteError(reason: .local, message: "Port \(port) is in use, so the browser can’t report back. Close other sign-in windows and try again.")
        }
    }

    func stop() {
        lock.withLock { if !stopped { stopped = true; shutdown(fd, SHUT_RDWR); close(fd) } }
    }
    private var isStopped: Bool { lock.withLock { stopped } }

    func wait() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread { [self] in
                defer { stop() }
                let deadline = Date().addingTimeInterval(300)
                while !isStopped, Date() < deadline {
                    var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    guard poll(&poller, 1, 500) > 0, !isStopped else { continue }
                    let client = accept(fd, nil, nil)
                    guard client >= 0 else { continue }
                    if let result = handle(client) { return continuation.resume(with: result) }
                }
                continuation.resume(throwing: isStopped
                    ? RemoteError(reason: .cancelled, message: "Cancelled")
                    : RemoteError(reason: .login, message: "Sign-in timed out."))
            }
        }
    }

    /// nil for anything that isn't our redirect (favicon requests, stray visitors).
    private func handle(_ client: Int32) -> Result<String, Error>? {
        defer { close(client) }
        var timeout = timeval(tv_sec: 3, tv_usec: 0), on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        var request = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while request.count < 32_768, request.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = read(client, &buffer, buffer.count)
            if n <= 0 { break }
            request.append(contentsOf: buffer[..<n])
        }
        let target = String(decoding: request, as: UTF8.self).split(separator: " ").dropFirst().first ?? ""
        let items = URLComponents(string: String(target))?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        let ours = value("state") == state
        let text = !ours ? "Nothing to see here." : value("code") != nil ? "You’re signed in. You can close this window." : "Sign-in was declined. You can close this window."
        let page = "<!doctype html><meta charset=utf-8><title>Connection</title><body style='font:17px -apple-system;text-align:center;margin-top:20vh'>\(text)"
        let answer = Array("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)".utf8)
        _ = write(client, answer, answer.count)
        guard ours else { return nil }
        if let code = value("code") { return .success(code) }
        return .failure(RemoteError(reason: .login, message: "Sign-in was declined."))
    }
}

/// Requests that carry the account's token, renewing it once if it is refused.
final class CloudClient: @unchecked Sendable {
    let http: HTTPClient
    private let account: OAuthAccount
    init(_ account: OAuthAccount, onLog: (@Sendable (LogLine) -> Void)?) {
        self.account = account
        http = HTTPClient(proxy: account.proxy, onLog: onLog)
    }

    func json(_ method: String, _ url: String, _ body: [String: Any]? = nil) async throws -> HTTPResponse {
        var request = Self.request(method, url)
        guard let body else { return try await send(request) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await send(request, .data(try JSONSerialization.data(withJSONObject: body)))
    }
    func send(_ request: URLRequest, _ payload: HTTPClient.Payload = .none, progress: HTTPClient.Progress? = nil) async throws -> HTTPResponse {
        try await authorized(request) { try await self.http.send($0, payload, progress: progress) }
    }
    func download(_ request: URLRequest, to local: URL, progress: @escaping HTTPClient.Progress) async throws -> HTTPResponse {
        try await authorized(request) { try await self.http.download($0, to: local, progress: progress) }
    }
    static func request(_ method: String, _ url: String) -> URLRequest {
        var r = URLRequest(url: URL(string: url)!); r.httpMethod = method; return r
    }

    private func authorized(_ request: URLRequest, _ body: (URLRequest) async throws -> HTTPResponse) async throws -> HTTPResponse {
        var request = request
        var token = try await account.token()
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        var response = try await body(request)
        if response.status == 401 {
            token = try await account.token(replacing: token)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            response = try await body(request)
        }
        return response
    }

    /// Google and Microsoft report errors the same way.
    @discardableResult
    static func check(_ r: HTTPResponse) throws -> HTTPResponse {
        guard !(200..<300).contains(r.status) else { return r }
        let message = (r.json["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(r.status)"
        throw RemoteError(reason: r.status == 401 ? .login : .refused, message: "The server refused: \(message)")
    }
    static let unexpected = RemoteError(reason: .network, message: "The server sent an unexpected reply.")
}
