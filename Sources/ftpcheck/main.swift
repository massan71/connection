import Foundation
import FTPCore

AskpassServer.answerIfLaunchedBySSH()
setvbuf(stdout, nil, _IOLBF, 0)

struct Failure: Error, CustomStringConvertible { var description: String }
func expect(_ ok: Bool, _ what: String) throws {
    print(ok ? "  ok   \(what)" : "  FAIL \(what)")
    if !ok { throw Failure(description: what) }
}
func expectError(_ reason: RemoteError.Reason, _ what: String, _ body: () async throws -> Void) async throws {
    do { try await body() } catch let e as RemoteError {
        return try expect(e.reason == reason, "\(what) → \(e.message)")
    }
    try expect(false, "\(what): no error")
}

/// The same round trip for every kind of server. `base` must be an existing, empty folder.
func exercise(_ session: RemoteSession, base: String?) async throws {
    let home = try await session.connect()
    let root = base ?? home
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("connectioncheck-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let dir = RemotePath.join(root, "Prüfung & #1 100%")
    try await session.makeDirectory(dir)
    try await session.ensureDirectory(dir)
    try expect(try await session.list(dir).isEmpty, "new folder is empty")

    var big = Data(count: 5_000_003)
    big.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
    for (name, data) in [("big file.bin", big), ("empty.txt", Data()), ("naïve ?;+.txt", Data("hi".utf8))] {
        let source = tmp.appendingPathComponent("up"), back = tmp.appendingPathComponent("down-" + name)
        try data.write(to: source)
        let remote = RemotePath.join(dir, name)
        try await session.upload(source, to: remote) { _ in }
        try await session.download(remote, to: back) { _ in }
        try expect(try Data(contentsOf: back) == data, "round trip \(name) (\(data.count) bytes)")
    }
    var entries = try await session.list(dir)
    try expect(entries.count == 3 && entries.first { $0.name == "big file.bin" }?.size == 5_000_003, "listing names and sizes")
    if let date = entries.first?.modified { try expect(abs(date.timeIntervalSinceNow) < 86_400, "modification date is right") }

    try await session.rename(RemotePath.join(dir, "empty.txt"), to: RemotePath.join(dir, "moved.txt"))
    entries = try await session.list(dir)
    try expect(entries.contains { $0.name == "moved.txt" } && !entries.contains { $0.name == "empty.txt" }, "rename")

    let sub = RemotePath.join(dir, "sub")
    try await session.makeDirectory(sub)
    try "x".write(to: tmp.appendingPathComponent("x"), atomically: true, encoding: .utf8)
    try await session.upload(tmp.appendingPathComponent("x"), to: RemotePath.join(sub, "x")) { _ in }

    let missing = tmp.appendingPathComponent("missing")
    try await expectError(.refused, "missing file") {
        try await session.download(RemotePath.join(dir, "nope"), to: missing) { _ in }
    }
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: tmp.path).filter { $0.contains("missing") || $0.hasSuffix(".part") }
    try expect(leftovers.isEmpty, "failed download leaves nothing behind")

    let name = dir.split(separator: "/").last.map(String.init)!
    try await session.delete(RemoteEntry(name: name, kind: .directory), in: root)
    try expect(try await !session.list(root).contains { $0.name == name }, "recursive delete")
}

/// Every kind of change must be reversible, byte for byte, and redoable.
func exerciseUndo(_ session: RemoteSession, base: String?) async throws {
    let home = try await session.connect()
    let root = RemotePath.join(base ?? home, "undo test")
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("connectionundo-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let history = try History(folder: tmp.appendingPathComponent("history"))
    let limit: Int64 = 1 << 20
    func local(_ text: String) throws -> URL {
        let u = tmp.appendingPathComponent(UUID().uuidString); try text.write(to: u, atomically: true, encoding: .utf8); return u
    }
    func snapshot(_ dir: String) async throws -> [String: String] {
        var out: [String: String] = [:]
        for e in try await session.list(dir) {
            let p = RemotePath.join(dir, e.name)
            if e.kind == .directory { out[p] = "<folder>"; out.merge(try await snapshot(p)) { a, _ in a } } else {
                let u = tmp.appendingPathComponent(UUID().uuidString)
                try await session.download(p, to: u) { _ in }
                out[p] = try String(contentsOf: u, encoding: .utf8)
            }
        }
        return out
    }
    func recorder(_ title: String, _ limit: Int64? = 1 << 20) -> Recorder { Recorder(session, history: history, place: "t", title: title, limit: limit) }
    func p(_ s: String) -> String { root + "/" + s }

    try await session.makeDirectory(root)
    try await session.makeDirectory(p("site")); try await session.makeDirectory(p("site/css"))
    try await session.upload(try local("v1"), to: p("site/index.html")) { _ in }
    try await session.upload(try local("body{}"), to: p("site/css/a b.css")) { _ in }

    // Dates that differ by a second or more are what tells one version from another, so give them time to.
    func later() async throws { try await Task.sleep(for: .milliseconds(1_300)) }
    var states = [try await snapshot(root)]
    var r = recorder("upload"); try await r.upload(try local("version two"), to: p("site/index.html"))
    try await r.ensureDirectory(p("site/img")); try await r.upload(try local("png"), to: p("site/img/x.png")); try await r.finish()
    states.append(try await snapshot(root)); try await later()
    r = recorder("rename"); try await r.rename(p("site/index.html"), to: p("site/home.html")); try await r.finish()
    states.append(try await snapshot(root)); try await later()
    r = recorder("delete"); try await r.delete(RemoteEntry(name: "site", kind: .directory), in: root); try await r.finish()
    states.append(try await snapshot(root))
    try expect(states.last!.isEmpty, "everything deleted")

    // Looking back without changing anything must show exactly what was there.
    let chain = history.all(place: "t")
    for i in 0..<3 {
        for dir in ["", "/site"] {
            let now = (try? await session.list(root + dir)) ?? []
            let shown = history.past(now, directory: root + dir, undoing: chain[i...].reversed()).map(\.entry.name).sorted()
            let real = states[i].keys.filter { RemotePath.parent($0) == root + dir }.map { ($0 as NSString).lastPathComponent }.sorted()
            // Inside a folder that has since been deleted, the timeline shows only what changed itself.
            if dir.isEmpty || i == 3 { try expect(shown == real, "timeline preview of state \(i)\(dir): \(shown)") }
        }
    }
    for i in [2, 1, 0] {
        try await later()
        try await Recorder.undo(history.nextUndo(place: "t")!, on: session, history: history, limit: limit)
        try expect(try await snapshot(root) == states[i], "undo back to state \(i)")
    }
    try expect(history.nextUndo(place: "t") == nil, "nothing left to undo")
    for i in [1, 2, 3] {
        try await later()
        try await Recorder.undo(history.nextRedo(place: "t")!, on: session, history: history, limit: limit)
        try expect(try await snapshot(root) == states[i], "redo to state \(i)")
    }
    let reloaded = try History(folder: tmp.appendingPathComponent("history"))
    try await Recorder.undo(reloaded.nextUndo(place: "t")!, on: session, history: reloaded, limit: limit)
    try expect(try await snapshot(root) == states[2], "undo after relaunch")

    let h2 = try History(folder: tmp.appendingPathComponent("h2"))
    r = Recorder(session, history: h2, place: "t", title: "edit", limit: limit)
    try await r.upload(try local("mine"), to: p("site/home.html")); let mine = try await r.finish()
    try await session.upload(try local("someone else's work"), to: p("site/home.html")) { _ in }
    let before = try await snapshot(root)
    do { try await Recorder.undo(mine, on: session, history: h2, limit: limit); try expect(false, "conflict missed") }
    catch let c as UndoConflict { try expect(c.paths == [p("site/home.html")], "someone else's newer change is noticed") }
    try expect(try await snapshot(root) == before, "and left alone")
    // The same when the newer version has since been renamed or deleted here: undoing that must not make it pass for ours.
    for how in ["renamed", "deleted"] {
        let h = try History(folder: tmp.appendingPathComponent("h-" + how)), file = p("site/" + how + ".txt")
        r = Recorder(session, history: h, place: "t", title: "edit", limit: limit); try await r.upload(try local("mine"), to: file); try await r.finish()
        try await session.upload(try local("someone else's work"), to: file) { _ in }
        r = Recorder(session, history: h, place: "t", title: how, limit: limit)
        if how == "renamed" { try await r.rename(file, to: file + "2") } else { try await r.delete(RemoteEntry(name: how + ".txt", kind: .file), in: p("site")) }
        try await r.finish()
        try await Recorder.undo(h.nextUndo(place: "t")!, on: session, history: h, limit: limit)
        do { try await Recorder.undo(h.nextUndo(place: "t")!, on: session, history: h, limit: limit); try expect(false, "conflict missed after it was \(how)") }
        catch let c as UndoConflict { try expect(c.paths == [file], "still noticed after it was \(how) and brought back") }
        try await session.delete(RemoteEntry(name: how + ".txt", kind: .file), in: p("site"))
    }
    do { r = Recorder(session, history: h2, place: "t", title: "big", limit: 3); try await r.delete(RemoteEntry(name: "site", kind: .directory), in: root); try expect(false, "limit missed") }
    catch is TooLargeToUndo { try expect(try await snapshot(root) == before, "over the limit: asks before deleting") }
    try await session.delete(RemoteEntry(name: "undo test", kind: .directory), in: RemotePath.parent(root))
}

let args = Array(CommandLine.arguments.dropFirst())
do {
    switch args.first {
    case "sftp":   // port keyfile known_hosts base
        let endpoint = SSHEndpoint(host: "127.0.0.1", port: Int(args[1])!, user: NSUserName(), identityFile: args[2],
                                   extraOptions: ["UserKnownHostsFile=\(args[3])"])
        try await expectError(.certificate, "unknown host key declined") {
            _ = try await SFTPSession(endpoint, answer: { _ in "no" }).connect()
        }
        let asked = NSMutableArray()
        let session = SFTPSession(endpoint, answer: { q in asked.add(q); return q.contains("yes/no") ? "yes" : nil })
        try await exercise(session, base: args[4])
        try await exerciseUndo(session, base: args[4])
        try await exerciseFeatures({ SFTPSession(endpoint, answer: { _ in nil }) }, base: args[4])
        try expect(asked.count == 1, "asked once about the host key")
        var wrong = endpoint; wrong.identityFile = "/nonexistent"
        try await expectError(.login, "wrong key") { _ = try await SFTPSession(wrong, answer: { _ in nil }).connect() }
        session.cancel()
        try await expectError(.cancelled, "cancelled session") { _ = try await session.list("/") }
    case "ftp":   // port mode
        let mode = args[2]
        let security: Security = mode.hasPrefix("explicit") ? .explicitTLS : mode == "implicit" ? .implicitTLS : .none
        // The password also checks that special characters survive.
        var endpoint = Endpoint(host: "127.0.0.1", port: Int(args[1])!, user: "tester", password: "s3cret pä:ss@", security: security)
        if security != .none {
            try await expectError(.certificate, "self-signed certificate") { _ = try await FTPSession(endpoint).connect() }
            endpoint.allowUntrustedCertificate = true
        } else {
            var tls = endpoint; tls.security = .explicitTLS
            try await expectError(.tlsUnavailable, "TLS required but missing") { _ = try await FTPSession(tls).connect() }
        }
        let log = NSMutableString()
        let session = FTPSession(endpoint, onLog: { log.append($0.text + "\n") })
        try await exercise(session, base: nil)
        let undo = FTPSession(endpoint)
        try await exerciseUndo(undo, base: nil)
        if mode != "implicit" { let e = endpoint; try await exerciseFeatures({ FTPSession(e) }, base: try await undo.connect()) }
        try expect(!log.contains("s3cret") && log.contains("PASS •"), "password is hidden in the log")
        let lines = log.components(separatedBy: "\n")
        let logins = lines.indices.filter { lines[$0].hasPrefix("PASS •") }
        // curl drops the connection after a refused command, so the next call logs in again.
        let refusals = lines.filter { $0.hasPrefix("550") }.count
        for i in logins { print("       login after:", lines[max(0, i - 6)..<i].joined(separator: " | ")) }
        try expect(logins.count <= 1 + refusals, "connection is reused (\(logins.count) logins, \(refusals) refusals)")
        try await expectError(.local, "line break in a name") { try await session.makeDirectory("/a\r\nDELE x") }
        var wrong = endpoint; wrong.password = "no"
        try await expectError(.login, "wrong password") { _ = try await FTPSession(wrong).connect() }
        session.cancel()
        try await expectError(.cancelled, "cancelled session") { _ = try await session.list("/") }
    case "s3":   // port
        let endpoint = S3Endpoint(url: URL(string: "http://127.0.0.1:\(args[1])")!, region: "eu-test-1",
                                  accessKey: "AK", secretKey: "topsecret/+key")
        var wrong = endpoint; wrong.secretKey = "no"
        try await expectError(.login, "wrong secret") { _ = try await S3Session(wrong).connect() }
        for (label, part) in [("single upload", Int64(64 << 20)), ("multipart upload", 1_000_000)] {
            print("  -- \(label)")
            let session = S3Session(endpoint, partSize: part)
            try expect(try await session.connect() == "/", "starts at the bucket list")
            try expect(try await session.list("/").map(\.name) == ["box"], "lists buckets")
            try await exercise(session, base: "/box")
            try await exerciseUndo(session, base: "/box")
            try await exerciseLinks(session, base: "/box", expires: true)
            try await expectError(.refused, "bucket deletion") {
                try await session.delete(RemoteEntry(name: "box", kind: .directory), in: "/")
            }
            session.cancel()
            try await expectError(.cancelled, "cancelled session") { _ = try await session.list("/") }
        }
    case "cloud":   // port
        let base = "http://127.0.0.1:\(args[1])"
        final class Box: @unchecked Sendable { var token = "r0" }
        let box = Box()
        func account(_ p: CloudProvider) -> OAuthAccount {
            OAuthAccount(provider: p, client: OAuthClient(id: "c"), refreshToken: box.token, tokenURL: base + "/token") { box.token = $0 }
        }
        for small in [false, true] {
            print("  -- Dropbox, \(small ? "chunked" : "single") upload")
            try await exercise(DropboxSession(account(.dropbox), api: base + "/dbx", content: base + "/dbx", chunk: small ? 1_000_000 : 32 << 20), base: nil)
            try await exerciseLinks(DropboxSession(account(.dropbox), api: base + "/dbx", content: base + "/dbx"), base: "/", expires: false)
            print("  -- OneDrive, \(small ? "chunked" : "single") upload")
            try await exercise(OneDriveSession(account(.oneDrive), drive: base + "/od", chunk: small ? 327_680 : 32 * 327_680), base: nil)
        }
        for small in [false, true] {
            print("  -- Box, \(small ? "chunked" : "single") upload")
            let box = BoxSession(account(.box), api: base + "/box", uploadAPI: base + "/boxup", chunkedFrom: small ? 2_000_000 : 50_000_000)
            try await exercise(box, base: nil)
            try await exerciseUndo(box, base: nil)
        }
        print("  -- SharePoint")
        let point = SharePointSession(account(.sharePoint), site: URL(string: "https://contoso.sharepoint.com/sites/Team/SitePages/Home.aspx")!, graph: base + "/sp")
        try expect(try await point.list("/").map(\.name) == ["Documents"], "libraries of the site")
        try await exercise(point, base: "/Documents")
        try await exerciseUndo(point, base: "/Documents")
        try await expectError(.refused, "deleting a library") { try await point.delete(RemoteEntry(name: "Documents", kind: .directory), in: "/") }
        print("  -- Google Drive")
        let drive = GoogleDriveSession(account(.googleDrive), api: base + "/g", uploadAPI: base + "/gup")
        try await exercise(drive, base: nil)
        try await exerciseUndo(drive, base: nil)
        _ = try await URLSession.shared.data(from: URL(string: base + "/seed")!)
        try expect(try await drive.list("/").map(\.name) == ["Plan.docx", "twin.txt", "twin (2).txt", "a∕b"], "Docs, duplicate names, slashes")
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: out) }
        try await drive.download("/Plan.docx", to: out) { _ in }
        try expect(try String(contentsOf: out, encoding: .utf8).contains("wordprocessingml"), "Google Doc exported as Word")
        try await drive.rename("/Plan.docx", to: "/Budget.docx")
        try expect(try await drive.list("/").first?.name == "Budget.docx", "renaming a Google Doc")

        print("  -- Sign-in")
        let token = try await OAuthAccount.signIn(.dropbox, client: OAuthClient(id: "c"), tokenURL: base + "/token") { url in
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            func v(_ n: String) -> String { q.first { $0.name == n }!.value! }
            _ = Task {   // a stranger with the wrong state first, then the real browser
                _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:53682/?code=evil&state=guess")!)
                _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:53682/?code=code-\(v("code_challenge"))&state=\(v("state"))")!)
            }
        }
        try expect(token == "signed-in", "browser sign-in with PKCE; wrong state ignored")
        box.token = "revoked"
        try await expectError(.login, "revoked sign-in") { _ = try await DropboxSession(account(.dropbox), api: base + "/dbx").connect() }
    case "local":
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("connectionlocal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await exercise(LocalSession(useTrash: false), base: dir.path)
        try await exerciseUndo(LocalSession(useTrash: false), base: dir.path)
        try await exerciseFeatures({ LocalSession(useTrash: false) }, base: dir.path)
    case "webdav":   // port
        let url = URL(string: "http://127.0.0.1:\(args[1])/remote.php/my%20files/")!
        try await expectError(.login, "wrong password") { _ = try await WebDAVSession(WebDAVEndpoint(url: url, user: "tester", password: "no")).connect() }
        let session = WebDAVSession(WebDAVEndpoint(url: url, user: "tester", password: "s3cret pä:ss@"))
        try await exercise(session, base: nil)
        try await exerciseUndo(session, base: nil)
        try await exerciseFeatures({ WebDAVSession(WebDAVEndpoint(url: url, user: "tester", password: "s3cret pä:ss@")) }, base: "/")
    case "azure":   // port
        let url = URL(string: "http://127.0.0.1:\(args[1])")!, key = Data("azure test key".utf8).base64EncodedString()
        try await expectError(.login, "wrong key") { _ = try await AzureSession(AzureEndpoint(account: "acct", key: "bm8=", url: url)).connect() }
        let session = AzureSession(AzureEndpoint(account: "acct", key: key, url: url))
        try expect(try await session.list("/").map(\.name) == ["box"], "lists containers")
        try await exercise(session, base: "/box")
        try await exerciseUndo(session, base: "/box")
        try await exerciseLinks(session, base: "/box", expires: true)
        // A large file through FastAdapt, in pieces
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp); try? FileManager.default.removeItem(at: tmp.appendingPathExtension("2")) }
        var big = Data(count: 60_000_001); big.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        try big.write(to: tmp)
        let pool = FastAdapt(limit: 4, learned: nil, make: { AzureSession(AzureEndpoint(account: "acct", key: key, url: url)) })
        try await pool.run([FileJob(isUpload: true, remote: "/box/big", local: tmp, size: Int64(big.count))])
        try await pool.run([FileJob(isUpload: false, remote: "/box/big", local: tmp.appendingPathExtension("2"), size: Int64(big.count))])
        try expect(try Data(contentsOf: tmp.appendingPathExtension("2")) == big, "60 MB in pieces through FastAdapt")
    case "socks":   // socks-port ftp-port dav-port sftp-port key known base
        // "hidden.test" exists only for the proxy, so success proves both routing and private name lookup.
        let proxy = SOCKSProxy(host: "127.0.0.1", port: Int(args[1])!), dead = SOCKSProxy(host: "127.0.0.1", port: 9)
        func sessions(_ p: SOCKSProxy?, _ host: String) -> [(String, RemoteSession, String?)] {
            var f = Endpoint(host: host, port: Int(args[2])!, user: "tester", password: "s3cret pä:ss@", security: .none); f.proxy = p
            var d = WebDAVEndpoint(url: URL(string: "http://\(host):\(args[3])/remote.php/my%20files")!, user: "tester", password: "s3cret pä:ss@"); d.proxy = p
            var s = SSHEndpoint(host: host, port: Int(args[4])!, user: NSUserName(), identityFile: args[5], extraOptions: ["UserKnownHostsFile=\(args[6])"]); s.proxy = p
            return [("FTP", FTPSession(f), nil), ("WebDAV", WebDAVSession(d), nil), ("SFTP", SFTPSession(s, answer: { _ in "yes" }), args[7])]
        }
        for (name, session, base) in sessions(proxy, "hidden.test") { print("  -- \(name) through SOCKS"); try await exercise(session, base: base) }
        // WebDAV is left out: macOS never proxies localhost. Checked separately against a network address.
        for (name, session, _) in sessions(dead, "127.0.0.1") where name != "WebDAV" {
            try await expectError(.network, "\(name): proxy down, no direct connection") { _ = try await session.connect() }
        }
    case "vault":
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("connectionvault-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let disk = LocalSession(useTrash: false)
        let t = Date()
        let (keys, recovery) = try await EncryptedSession.create(on: disk, base: dir.path, password: "correct horse é")
        print(String(format: "       key derivation %.2fs, recovery key has %d groups", Date().timeIntervalSince(t), recovery.split(separator: "-").count))
        let vault = EncryptedSession(disk, base: dir.path, keys: keys)
        try await exercise(vault, base: nil)
        try await exerciseUndo(vault, base: nil)
        try await expectError(.refused, "encrypting twice") { _ = try await EncryptedSession.create(on: disk, base: dir.path, password: "x") }
        try await expectError(.login, "wrong password") { _ = try await EncryptedSession.unlock(on: disk, base: dir.path, secret: "wrong") }

        let secret = dir.appendingPathComponent("plain"), out = dir.appendingPathComponent("out")
        for size in [0, 1, 65_535, 65_536, 65_537, 131_072, 200_000] {
            let data = Data(repeating: 65, count: size); try data.write(to: secret)
            try await vault.upload(secret, to: "/Secret plan.txt") { _ in }
            try expect(try await vault.list("/").first?.size == Int64(size), "size shown for \(size) bytes")
            for (how, s) in [("password", "correct horse é"), ("recovery key", recovery.lowercased())] where size == 200_000 || how == "password" && size == 65_536 {
                let again = EncryptedSession(disk, base: dir.path, keys: try await EncryptedSession.unlock(on: disk, base: dir.path, secret: s))
                try? FileManager.default.removeItem(at: out)
                try await again.download("/Secret plan.txt", to: out) { _ in }
                try expect(try Data(contentsOf: out) == data, "opens with the \(how)")
            }
        }
        try FileManager.default.removeItem(at: secret); try FileManager.default.removeItem(at: out)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        try expect(names.count == 2 && !names.joined().contains("Secret"), "name is hidden on the server")
        let stored = dir.appendingPathComponent(names.first { $0.hasSuffix(".cnx") }!), good = try Data(contentsOf: stored)
        try expect(good.range(of: Data(repeating: 65, count: 8)) == nil, "contents are hidden on the server")
        let p = 65_536 + 16
        var flipped = good; flipped[100_000] ^= 1
        let swapped = good.prefix(36) + good[(36 + p)..<(36 + 2 * p)] + good[36..<(36 + p)] + good[(36 + 2 * p)...]
        for (what, bad) in [("one changed bit", flipped), ("cut off at a piece boundary", Data(good.prefix(36 + 2 * p))), ("pieces swapped", Data(swapped))] {
            try bad.write(to: stored)
            try await expectError(.refused, what) { try await vault.download("/Secret plan.txt", to: out) { _ in } }
            try expect(!FileManager.default.fileExists(atPath: out.path), "and nothing was written")
        }
    case "mount":   // kind port root [key known]: use the drive like any program would, then look at the server's own files
        let root = URL(fileURLWithPath: args[3])
        let session: RemoteSession = args[1] == "sftp"
            ? SFTPSession(SSHEndpoint(host: "127.0.0.1", port: Int(args[2])!, user: NSUserName(), identityFile: args[4], extraOptions: ["UserKnownHostsFile=\(args[5])"]), answer: { _ in "yes" })
            : FTPSession(Endpoint(host: "127.0.0.1", port: Int(args[2])!, user: "tester", password: "s3cret pä:ss@", security: .none))
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("connectionmount-\(UUID().uuidString)")
        let point = tmp.appendingPathComponent("drive")
        try FileManager.default.createDirectory(at: point, withIntermediateDirectories: true)
        let history = try History(folder: tmp.appendingPathComponent("history"))
        try "from the server".write(to: root.appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)
        var big = Data(count: 20_000_003); big.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        try big.write(to: root.appendingPathComponent("big.bin"))
        let server = try MountServer(.init(session: session, root: args[1] == "sftp" ? root.path : "/", name: "Test drive", history: history, place: "m", undoLimit: 1 << 30))
        let at = try await server.mount(at: point.path)
        func shell(_ command: String) async -> String {
            await withCheckedContinuation { c in DispatchQueue.global().async {
                let p = Process(), out = Pipe()
                p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", command]; p.currentDirectoryURL = URL(fileURLWithPath: at)
                p.standardOutput = out; p.standardError = out
                try? p.run(); let d = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
                c.resume(returning: String(decoding: d, as: UTF8.self))
            } }
        }
        func onServer(_ n: String) -> Data? { try? Data(contentsOf: root.appendingPathComponent(n)) }
        do {
            try expect(await shell("cat hello.txt") == "from the server", "read a file")
            try expect(await shell("ls").split(separator: "\n").sorted() == ["big.bin", "hello.txt"], "list the folder")
            let t = Date(); _ = await shell("cp big.bin '\(tmp.path)/copy'")
            try expect(try Data(contentsOf: tmp.appendingPathComponent("copy")) == big, String(format: "copy 20 MB off the drive (%.1fs)", Date().timeIntervalSince(t)))
            print("      ", await shell("mkdir 'New Folder' && cp '\(tmp.path)/copy' 'New Folder/bïg copy.bin' && echo saved > note.txt && echo done"), terminator: "")
            try expect(onServer("New Folder/bïg copy.bin") == big, "copy 20 MB onto the drive")
            try expect(onServer("note.txt") == Data("saved\n".utf8), "write a small file")
            _ = await shell("echo edited > hello.txt; mv note.txt renamed.txt; rm big.bin")
            try expect(onServer("hello.txt") == Data("edited\n".utf8), "overwrite")
            try expect(onServer("renamed.txt") != nil && onServer("note.txt") == nil, "rename")
            try expect(onServer("big.bin") == nil, "delete")
            _ = await shell("touch ._x .DS_Store")
            try expect(try !FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix("._") || $0 == ".DS_Store" }, "no Finder clutter on the server")
            for c in history.all(place: "m") { print("       Rewind:", c.title) }
            while let c = history.nextUndo(place: "m") { try await Recorder.undo(c, on: session, history: history, limit: 1 << 30) }
            try expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["big.bin", "hello.txt"] && onServer("big.bin") == big
                       && onServer("hello.txt") == Data("from the server".utf8), "Rewind reverses everything done on the drive")
        } catch { try? await server.unmount(force: true); throw error }
        do { try await server.unmount() } catch { print("       \(error.localizedDescription) forcing"); try await server.unmount(force: true) }
        try expect((try FileManager.default.contentsOfDirectory(atPath: point.path)).isEmpty, "eject")
        try? FileManager.default.removeItem(at: tmp)
    case "antitamper":
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("connectiontamper-\(UUID().uuidString)")
        let server = dir.appendingPathComponent("server"), copy = dir.appendingPathComponent("copy"), file = dir.appendingPathComponent("artifact"), out = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: server, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let disk = LocalSession(useTrash: false)
        let (keys, _) = try await EncryptedSession.create(on: disk, base: server.path, password: "pw", antiTamper: true)
        final class Seen: @unchecked Sendable { var heads = Set<String>() }
        let seen = Seen()
        func open(_ who: String, _ s: Seen) async throws -> AntiTamperSession {
            let k = try await EncryptedSession.unlock(on: disk, base: server.path, secret: "pw")
            try expect(k.isAntiTamper, "\(who): opens as an Anti-Tamper folder")
            let e = AntiTamperSession(EncryptedSession(disk, base: server.path, keys: k), log: CustodyLog(keys: k, person: who, remembered: s.heads) { s.heads = $0 })
            _ = try await e.connect(); return e
        }
        _ = keys
        let ana = try await open("Ana", seen)
        try await ana.makeDirectory("/case 7")
        for n in ["memory.dmp", "disk.img", "log.txt"] { try Data(n.utf8).write(to: file); try await ana.upload(file, to: "/case 7/" + n) { _ in } }
        try await expectError(.refused, "overwriting") { try await ana.upload(file, to: "/case 7/log.txt") { _ in } }
        try await expectError(.refused, "deleting") { try await ana.delete(RemoteEntry(name: "log.txt", kind: .file), in: "/case 7") }
        try await expectError(.refused, "renaming") { try await ana.rename("/case 7/log.txt", to: "/x") }
        try await ana.download("/case 7/disk.img", to: out) { _ in }
        try expect(try String(contentsOf: out, encoding: .utf8) == "disk.img", "retrieving a checked artifact")
        // Two responders at once: both histories must survive.
        let others = Seen(), ben = try await open("Ben", others)
        try Data("a".utf8).write(to: file); try await ana.upload(file, to: "/a") { _ in }
        try Data("b".utf8).write(to: file); try await ben.upload(file, to: "/b") { _ in }
        let clean = try await ana.verify()
        try expect(clean.isClean && clean.intact.count == 5, "two people at the same time: \(clean.intact.count) intact, log whole")
        for e in await ana.log.all { print("       \(e.by): \(e.action.rawValue) \(e.path) \(e.sha256?.prefix(12) ?? "") \(e.note ?? "")") }

        // Now the server turns hostile.
        func scenario(_ what: String, _ tamper: () throws -> Void, _ caught: (CustodyReport) -> Bool) async throws {
            try? FileManager.default.removeItem(at: copy); try FileManager.default.copyItem(at: server, to: copy)
            let heads = seen.heads
            try tamper()
            let r = try await (try await open("Ana", seen)).verify()
            try expect(caught(r), "caught: \(what) (missing \(r.missing), altered \(r.altered), unlogged \(r.unlogged), log: \(r.logProblems))")
            try FileManager.default.removeItem(at: server); try FileManager.default.moveItem(at: copy, to: server); seen.heads = heads
        }
        func inside(_ folder: URL) throws -> [URL] { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey]) }
        let folders = try inside(server).filter { $0.hasDirectoryPath }
        let logs = folders.max { (try! inside($0).count) < (try! inside($1).count) }!, items = folders.first { $0 != logs }!
        let stored = try inside(items)
        try await scenario("artifact deleted", { try FileManager.default.removeItem(at: stored[0]) }) { $0.missing.count == 1 }
        try await scenario("two artifacts swapped", {
            let a = try Data(contentsOf: stored[0]), b = try Data(contentsOf: stored[1]); try b.write(to: stored[0]); try a.write(to: stored[1])
        }) { $0.altered.count == 2 }
        let sorted = try inside(logs).sorted { (try! FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as! Date) < (try! FileManager.default.attributesOfItem(atPath: $1.path)[.modificationDate] as! Date) }
        try await scenario("log entry removed from the middle", { try FileManager.default.removeItem(at: sorted[1]) }) { !$0.logProblems.isEmpty }
        try await scenario("newest log entry removed", { try FileManager.default.removeItem(at: sorted.last!) }) { !$0.logProblems.isEmpty }
        let vaultFile = server.appendingPathComponent(EncryptedSession.vaultFile), text = try String(contentsOf: vaultFile, encoding: .utf8)
        try text.replacingOccurrences(of: "\"antiTamper\":true", with: "\"antiTamper\":false").write(to: vaultFile, atomically: true, encoding: .utf8)
        try await expectError(.login, "Anti-Tamper switched off by the server") { _ = try await EncryptedSession.unlock(on: disk, base: server.path, secret: "pw") }
    case "screen":
        func screen(_ s: String, _ c: Int = 10, _ r: Int = 4) -> TerminalScreen { let t = TerminalScreen(columns: c, rows: r); t.feed(Data(s.utf8)); return t }
        func rows(_ t: TerminalScreen) -> [String] { t.lines.map(t.text) }
        try expect(rows(screen("hello\r\nworld")) == ["hello", "world", "", ""], "plain text")
        try expect(rows(screen("0123456789ab")) == ["0123456789", "ab", "", ""], "wraps long lines")
        try expect(rows(screen("0123456789\r\nx")) == ["0123456789", "x", "", ""], "no extra line after an exact fit")
        var t = screen("1\r\n2\r\n3\r\n4\r\n5"); try expect(rows(t) == ["2", "3", "4", "5"] && t.history.map(t.text) == ["1"], "scrolls into history")
        try expect(rows(screen("abc\u{1B}[2;3Hx\u{1B}[1;2H\u{1B}[K")) == ["a", "  x", "", ""], "moves and erases")
        try expect(rows(screen("1\r\n2\r\n3\r\n4\u{1B}[2;3r\u{1B}[3;1H\nX")) == ["1", "3", "X", "4"], "scroll region")
        t = screen("shell\u{1B}[?1049h\u{1B}[HVIM\u{1B}[?1049l"); try expect(rows(t)[0] == "shell" && !t.isAlternate, "full-screen programs leave the shell as it was")
        t = screen("\u{1B}[1;31mR\u{1B}[38;5;200mP\u{1B}[38;2;1;2;3mT\u{1B}[0mN"); let l = t.lines[0]
        try expect(l[0].style.bold && l[0].style.foreground == 1 && l[1].style.foreground == 200 && l[2].style.foreground == 0x1010203 && l[3].style == .init(), "colours")
        t = screen("日本é e\u{301}🎉!"); try expect(rows(t)[0] == "日本é é🎉!" && t.x == 10 - 1, "wide characters, accents, emoji")
        t = screen("\u{1B}(0lqk\u{1B}(B"); try expect(rows(t)[0] == "┌─┐", "box drawing")
        t = TerminalScreen(columns: 10, rows: 4); var reply = ""; t.onReply = { reply += $0 }; t.feed(Data("ab\u{1B}[6n".utf8)); try expect(reply == "\u{1B}[1;3R", "reports the cursor")
        t = screen("one\r\ntwo\r\nthree"); t.resize(columns: 4, rows: 2); try expect(rows(t) == ["two", "thre"] && t.history.count == 1, "resize")
        for seed in 0..<300 {   // must survive any garbage
            var g = SystemRandomNumberGenerator(); let t = TerminalScreen(columns: 2 + seed % 30, rows: 1 + seed % 9)
            for _ in 0..<40 {
                let junk = (0..<60).map { _ -> UInt8 in [27, 91, 59, 63, 72, 74, 76, 77, 80, 64, 109, 114, 104, 98].randomElement(using: &g).flatMap { Bool.random() ? $0 : nil } ?? UInt8.random(in: 0...255) }
                t.feed(Data(junk)); if Bool.random() { t.resize(columns: .random(in: 1...40), rows: .random(in: 1...12)) }
            }
        }
        try expect(true, "survives 720,000 bytes of garbage")
    case "shell":   // port key known
        final class Out: @unchecked Sendable { let lock = NSLock(); let t = TerminalScreen(columns: 90, rows: 20); var code: Int32?
            var text: String { lock.withLock { t.lines.map(t.text).joined(separator: "\n") } } }
        let out = Out()
        let shell = try SSHShell(SSHEndpoint(host: "127.0.0.1", port: Int(args[1])!, user: NSUserName(), identityFile: args[2], extraOptions: ["UserKnownHostsFile=\(args[3])"]),
                                 directory: "/usr/share", columns: 90, rows: 20, answer: { _ in "yes" },
                                 onOutput: { d in out.lock.withLock { out.t.feed(d) } }, onExit: { out.code = $0 })
        func wait(_ what: String, _ ok: () -> Bool) async throws {
            for _ in 0..<100 { if ok() { return try expect(true, what) }; try await Task.sleep(for: .milliseconds(100)) }
            print(out.text); try expect(false, what)
        }
        shell.send(Data("echo in:$PWD; stty size; echo t:$TERM\r".utf8))
        try await wait("shell starts in the shown folder with the right size") { out.text.contains("in:/usr/share") && out.text.contains("20 90") && out.text.contains("t:xterm-256color") }
        shell.resize(columns: 70, rows: 15); try await Task.sleep(for: .milliseconds(300)); shell.send(Data("stty size\r".utf8))
        try await wait("resizing reaches the server") { out.text.contains("15 70") }
        shell.send(Data("exit 3\r".utf8)); try await wait("exit code") { out.code == 3 }
    case "proxyleak":   // url: does URLSession go direct when the proxy is down?
        var d = WebDAVEndpoint(url: URL(string: args[1])!, user: "", password: "")
        d.proxy = SOCKSProxy(host: "127.0.0.1", port: 9)
        do { _ = try await WebDAVSession(d).connect() } catch { print("       \(args[1]): \(error.localizedDescription)") }
    case "speed":   // label kind port key known base: compare 1 connection with the adaptive pool
        let kind = args[2]
        let make: @Sendable () -> RemoteSession = {
            kind == "sftp" ? SFTPSession(SSHEndpoint(host: "127.0.0.1", port: Int(args[3])!, user: NSUserName(), identityFile: args[4],
                                                     extraOptions: ["UserKnownHostsFile=\(args[5])"]), answer: { _ in "yes" })
                : FTPSession(Endpoint(host: "127.0.0.1", port: Int(args[3])!, user: "tester", password: "s3cret pä:ss@", security: .none))
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("connectionspeed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let bigSize = 100_000_000 + 7
        func file(_ name: String, _ size: Int) throws -> FileJob {
            var d = Data(count: size); d.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
            let u = tmp.appendingPathComponent(name); try d.write(to: u)
            return FileJob(isUpload: true, remote: args[6] + "/" + name, local: u, size: Int64(size))
        }
        let sets = [("300 small files", try (0..<300).map { try file("s\($0)", 20_000) }), ("one 100 MB file", [try file("big", bigSize)])]
        for (name, ups) in sets {
            for limit in [1, 8] {
                final class Peak: @unchecked Sendable { var n = 0; var learned = 0 }
                let peak = Peak()
                let pool = FastAdapt(limit: limit, learned: nil, make: make) { peak.learned = $0 }
                let downs = ups.map { FileJob(isUpload: false, remote: $0.remote, local: tmp.appendingPathComponent("d-" + $0.local.lastPathComponent), size: $0.size) }
                var seconds: [Double] = []
                for jobs in [ups, downs] {
                    let t = Date()
                    try await pool.run(jobs) { peak.n = max(peak.n, $0.connections) }
                    seconds.append(Date().timeIntervalSince(t))
                }
                for (u, d) in zip(ups, downs) {
                    guard try Data(contentsOf: u.local) == Data(contentsOf: d.local) else { throw Failure(description: "corrupt \(u.remote)") }
                    try FileManager.default.removeItem(at: d.local)
                }
                let mb = Double(ups.reduce(0) { $0 + $1.size }) / 1e6
                print(String(format: "  %@ %@, max %d: up %.1fs (%.1f MB/s), down %.1fs (%.1f MB/s), peak %d connections, learned %d, contents verified",
                             args[1], name, limit, seconds[0], mb / seconds[0], seconds[1], mb / seconds[1], peak.n, peak.learned))
                await pool.close()
            }
        }
    #if DEBUG || CHECKS
    case "peer": try await checkPeer(args[1])   // security files handover direct mailbox
    #endif
    case "parse":
        let now = ISO8601DateFormatter().date(from: "2026-01-10T00:00:00Z")!
        let e = ListingParser.parseLIST(Data("""
        total 3\r
        -rw-r--r--  1 bob staff  120 Dec 31 23:59 last year.txt\r
        lrwxrwxrwx  1 bob staff    4 Jan  2  2020 link -> /etc\r
        drwxr-xr-x+ 2 bob          0 Jan  2  2020  lead\r
        01-31-24  05:06PM       <DIR>          Win Dir\r
        12-01-2023  12:06AM            1234 win.txt\r
        -rw-r--r-- 1 b s 1 Jan 1 2020 ../../evil\r
        """.utf8), now: now)
        try expect(e.map(\.name) == ["last year.txt", "link", " lead", "Win Dir", "win.txt"], "LIST names; unsafe one dropped")
        try expect(e.map(\.kind) == [.file, .symlink, .directory, .directory, .file], "LIST kinds")
        try expect(e[0].modified == ISO8601DateFormatter().date(from: "2025-12-31T23:59:00Z"), "LIST year rollover")
        try expect(e[4].modified == ISO8601DateFormatter().date(from: "2023-12-01T00:06:00Z"), "Windows date")
    default: print("usage: ftpcheck sftp …"); exit(2)
    }
    print("PASS")
} catch { print("FAILED: \(error)"); exit(1) }
