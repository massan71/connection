import Foundation

/// ssh has no terminal here, so it asks its questions (password, key passphrase,
/// unknown host key, one-time code) by running SSH_ASKPASS. That program is this
/// same executable, which relays the question over a private socket.
public final class AskpassServer: @unchecked Sendable {
    public typealias Answer = @Sendable (String) -> String?
    static let variable = "CONNECTION_ASKPASS_SOCKET"

    private let folder: URL
    private let path: String
    private let listener: Int32

    public init(answer: @escaping Answer) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sk-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        path = folder.appendingPathComponent("s").path
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        guard Self.withAddress(path, { bind(listener, $0, $1) }) == 0, listen(listener, 4) == 0 else {
            throw LocalFile.error("Can’t prepare the SSH password prompt")
        }
        let fd = listener
        Thread.detachNewThread {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { if errno == EINTR { continue }; return }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                let question = String(decoding: Self.readAll(client), as: UTF8.self)
                // First byte says whether there is an answer at all.
                let reply = answer(question).map { "+" + $0 } ?? "-"
                Self.writeAll(client, Data(reply.utf8))
                close(client)
            }
        }
    }

    deinit { stop() }
    private let lock = NSLock()
    private var stopped = false
    public func stop() {
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            shutdown(listener, SHUT_RDWR)
            close(listener)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    public var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["SSH_ASKPASS"] = Bundle.main.executablePath ?? CommandLine.arguments[0]
        env["SSH_ASKPASS_REQUIRE"] = "force"
        env[Self.variable] = path
        return env
    }

    /// Call first thing in main(): when ssh launched us, answer it and exit.
    public static func answerIfLaunchedBySSH() {
        guard let path = ProcessInfo.processInfo.environment[variable] else { return }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard withAddress(path, { Darwin.connect(fd, $0, $1) }) == 0 else { exit(1) }
        writeAll(fd, Data(CommandLine.arguments.dropFirst().joined(separator: " ").utf8))
        shutdown(fd, SHUT_WR)
        let reply = readAll(fd)
        guard reply.first == UInt8(ascii: "+") else { exit(1) }
        writeAll(1, reply.dropFirst() + Data("\n".utf8))
        exit(0)
    }

    private static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { errno = ENAMETOOLONG; return -1 }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
    private static func readAll(_ fd: Int32) -> Data {
        var out = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 { out.append(contentsOf: buffer[..<n]) } else if n < 0 && errno == EINTR { continue } else { return out }
        }
    }
    private static func writeAll(_ fd: Int32, _ data: Data) {
        let bytes = [UInt8](data); var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n > 0 { sent += n } else if errno != EINTR { return }
        }
    }
}

public struct SSHEndpoint: Sendable {
    public var host: String
    public var port: Int
    public var user: String
    /// nil: use the agent, ~/.ssh/config and default keys.
    public var identityFile: String?
    /// Skip keys and go straight to the password.
    public var passwordOnly: Bool
    public var extraOptions: [String]
    public var proxy: SOCKSProxy?

    public init(host: String, port: Int = 22, user: String, identityFile: String? = nil,
                passwordOnly: Bool = false, extraOptions: [String] = []) {
        self.host = host; self.port = port; self.user = user
        self.identityFile = identityFile; self.passwordOnly = passwordOnly; self.extraOptions = extraOptions
    }

    /// Arguments up to and including the host.
    public func arguments(flags: [String]) -> [String] {
        var args = flags
        // Port 22 is left out so a Port line in ~/.ssh/config still applies.
        if port != 22 { args += ["-p", String(port)] }
        if !user.isEmpty { args += ["-l", user] }
        if let identityFile, !identityFile.isEmpty { args += ["-i", identityFile, "-o", "IdentitiesOnly=yes"] }
        if passwordOnly { args += ["-o", "PreferredAuthentications=password,keyboard-interactive"] }
        if let proxy { args += ["-o", "ProxyCommand=/usr/bin/nc -X 5 -x \(proxy.host):\(proxy.port) %h %p"] }
        for option in ["ConnectTimeout=20", "ServerAliveInterval=30", "StrictHostKeyChecking=ask",
                       "NumberOfPasswordPrompts=1"] + extraOptions { args += ["-o", option] }
        return args + ["--", host]
    }
}
