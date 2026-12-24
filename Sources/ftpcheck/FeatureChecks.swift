import Foundation
import FTPCore

private func both(_ all: Bool...) -> Bool { all.allSatisfy { $0 } }

/// Watchtower, Edit in place, Safe Publish, Live Folder and search, on any kind of server. `disk`: where the server keeps `base`, to
/// change things behind the app's back; without it that's done through a second session, as another person would.
func exerciseFeatures(_ make: @escaping @Sendable () -> RemoteSession, base: String) async throws {
    let session = make(), other = make()
    _ = try await session.connect(); _ = try await other.connect()
    let pool = FastAdapt(limit: 3, learned: nil, make: make)
    defer { session.cancel(); other.cancel() }
    let fm = FileManager.default, tmp = fm.temporaryDirectory.appendingPathComponent("featurecheck-\(UUID().uuidString)")
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }
    let history = try History(folder: tmp.appendingPathComponent("history")); history.watched = ["p"]
    let root = RemotePath.join(base, "features"); try await session.makeDirectory(root)
    func later() async throws { try await Task.sleep(for: .milliseconds(1_200)) }   // servers keep dates in whole seconds
    func put(_ text: String, _ path: String, by s: RemoteSession? = nil) async throws {
        let u = tmp.appendingPathComponent(UUID().uuidString); try Data(text.utf8).write(to: u)
        try await (s ?? other).upload(u, to: path) { _ in }
    }
    func get(_ path: String) async throws -> String? {
        guard try await other.list(RemotePath.parent(path)).contains(where: { $0.name == (path as NSString).lastPathComponent }) else { return nil }
        let u = tmp.appendingPathComponent(UUID().uuidString); try await other.download(path, to: u) { _ in }
        return String(decoding: try Data(contentsOf: u), as: UTF8.self)
    }
    func names(_ path: String) async throws -> [String] { try await other.list(path).map(\.name).sorted() }
    func change(_ title: String, _ limit: Int64? = 1 << 20, _ body: (Recorder) async throws -> Void) async throws -> Change {
        let r = Recorder(session, history: history, place: "p", title: title, limit: limit); try await body(r); return try await r.finish()
    }
    func file(_ name: String, _ text: String) throws -> URL { let u = tmp.appendingPathComponent(UUID().uuidString + name); try Data(text.utf8).write(to: u); return u }

    print("  -- Watchtower")
    let site = root + "/site"
    try await other.makeDirectory(site); try await other.makeDirectory(site + "/js")
    try await put("home", site + "/index.html"); try await put("code", site + "/js/app.js"); try await put("ünï", site + "/naïve.txt")
    try await later()
    var w = Watch(server: UUID(), place: "p", folder: site, minutes: 60, readsAll: true)
    func look(all: Bool = true) async throws -> [String] {
        let s = try await Watchtower.scan(session, site, pool: pool, known: all ? [:] : w.baseline)
        return w.review(s, history.all(place: "p")).map { "\($0.what.rawValue) \($0.path.dropFirst(site.count + 1))" }.sorted()
    }
    w.begin(try await Watchtower.scan(session, site, pool: pool), history.all(place: "p"))
    try expect(w.files == 3, "watches 3 files")
    try expect(try await look().isEmpty, "nothing changed, nothing reported")
    try await put("c0de", site + "/js/app.js"); try await put("evil", site + "/js/shell.php"); try await other.delete(RemoteEntry(name: "naïve.txt", kind: .file), in: site)
    try expect(try await look() == ["added js/shell.php", "changed js/app.js", "removed naïve.txt"], "someone else's change of the same size, addition and removal are found")
    try expect(try await look().isEmpty && w.findings.count == 3, "they're reported once and stay listed")
    w = try JSONDecoder().decode(Watch.self, from: JSONEncoder().encode(w))
    try expect(w.findings.count == 3 && w.files == 3, "survives being saved")
    try await put("c0d3", site + "/js/app.js")
    try expect(try await look() == ["changed js/app.js"], "a further change to the same file is new")
    w.accept(w.findings.filter { $0.path.hasSuffix("app.js") }); try expect(w.findings.count == 2, "accepting one leaves the others")
    try await put("code", site + "/js/app.js"); try expect(try await look() == ["changed js/app.js"], "accepted contents are the new normal")
    w.accept(w.findings); try expect(try await look().isEmpty && w.findings.isEmpty, "accepting all leaves nothing")

    try await later()
    let mine = try await change("mine") { r in
        try await r.upload(try file("a", "mine"), to: site + "/js/app.js"); try await r.makeDirectory(site + "/new"); try await r.upload(try file("b", "b"), to: site + "/new/b.txt")
        try await r.rename(site + "/index.html", to: site + "/start.html"); try await r.delete(RemoteEntry(name: "shell.php", kind: .file), in: site + "/js")
    }
    try expect(try await look().isEmpty, "your own upload, folder, rename and deletion aren't reported")
    _ = try await Recorder.undo(mine, on: session, history: history, limit: 1 << 20)
    try expect(try await look().isEmpty, "nor is undoing them")
    _ = try await change("big", nil) { r in try await r.upload(try file("c", "permanent"), to: site + "/js/app.js"); try await r.delete(RemoteEntry(name: "shell.php", kind: .file), in: site + "/js") }
    try expect(try await look().isEmpty, "nor are changes made without undo")
    _ = try await change("rename") { try await $0.rename(site + "/index.html", to: site + "/moved.html") }
    try await later(); try await put("h0me", site + "/moved.html")
    try expect(try await look() == ["changed moved.html"], "a change to a file you had just renamed is still found")
    w.accept(w.findings)
    _ = try await change("own") { try await $0.upload(try file("d", "own text"), to: site + "/own.txt") }
    try await put("bad text", site + "/own.txt")
    try expect(try await look() == ["changed own.txt"], "so is one to a file you had just uploaded")
    w.accept(w.findings)
    try await later(); try await put("0wn text!", site + "/own.txt")
    try await later()
    try expect(try await look(all: false) == ["changed own.txt"], "the quick check finds changes of size or date")
    w.accept(w.findings)

    print("  -- Edit in place")
    let page = site + "/page.html"; try await put("<p>one</p>", page)
    let edits = tmp.appendingPathComponent("edits"); try fm.createDirectory(at: edits, withIntermediateDirectories: true)
    let entry = try await session.list(site).first { $0.name == "page.html" }!
    let editor = FileEditor(entry, in: site, folder: edits.appendingPathComponent("1")); try await editor.open(pool)
    try expect(try String(contentsOf: editor.local, encoding: .utf8) == "<p>one</p>", "opens the server's file")
    try expect(try await editor.saved() == nil, "nothing to send before it's saved")
    try Data("<p>two</p>".utf8).write(to: editor.local, options: .atomic)
    try expect(try await editor.saved() == nil, "waits until the file is left alone")
    let copy = try await editor.saved(); try expect(copy != nil, "then sends it, also when the app replaces the file")
    try expect(try await !editor.changedElsewhere(session), "nobody else changed it")
    _ = try await change("Edit") { try await $0.upload(copy!, to: page) }; try await editor.didSend(copy!, session)
    try expect(try await get(page) == "<p>two</p>", "the server has the new text")
    _ = try await editor.saved(); try expect(try await editor.saved() == nil, "and it's sent only once")
    try Data("<p>two</p>".utf8).write(to: editor.local, options: .atomic); _ = try await editor.saved()
    try expect(try await editor.saved() == nil, "saving without changes sends nothing")
    try await later(); try await put("<p>theirs</p>", page)
    try expect(try await editor.changedElsewhere(session), "notices someone else's version")
    try Data("unsent".utf8).write(to: editor.local)
    try expect(FileEditor.leftovers(in: edits).map(\.lastPathComponent) == ["page.html"], "unsent text is found again after a crash")
    await editor.close(); try expect(!fm.fileExists(atPath: editor.folder.path), "closing removes the copy")

    print("  -- Search")
    final class Hits: @unchecked Sendable { var all: [String] = [] }
    let hits = Hits()
    let sum = try await RemoteSearch.run(session, from: root, query: "APP js") { h, _ in hits.all += h.map(\.path) }
    try expect(hits.all == [site + "/js/app.js"] && sum.hits == 1 && !sum.isCut, "finds a file in a subfolder by parts of its name")
    let cut = try await RemoteSearch.run(session, from: root, query: ".", limit: 2) { _, _ in }
    try expect(cut.isCut && cut.hits == 2, "stops at the limit and says so")

    print("  -- Safe Publish")
    let mac = tmp.appendingPathComponent("publish"); try fm.createDirectory(at: mac.appendingPathComponent("css/deep"), withIntermediateDirectories: true); try fm.createDirectory(at: mac.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try Data("version 1".utf8).write(to: mac.appendingPathComponent("index.html")); try Data("body{}".utf8).write(to: mac.appendingPathComponent("css/deep/ä.css")); try Data("secret".utf8).write(to: mac.appendingPathComponent(".git/config"))
    let web = root + "/web"
    var plan = try await Publisher.plan(mac, to: web, on: session)
    try expect(!plan.replaces && plan.files.count == 2 && plan.skipped == [".git"], "plans a first version, without .git")
    try await Publisher.publish(plan, to: web, on: session, pool: pool, history: history, place: "p")
    try expect(try await both(get(web + "/index.html") == "version 1", get(web + "/css/deep/ä.css") == "body{}"), "first version is online")
    try await put("upload", web + "/visitor.txt"); try await later()
    var ww = Watch(server: UUID(), place: "p", folder: web, minutes: 1, readsAll: true)
    ww.begin(try await Watchtower.scan(session, web, pool: pool), history.all(place: "p"))
    func lookWeb() async throws -> [String] { ww.review(try await Watchtower.scan(session, web, pool: pool), history.all(place: "p")).map { "\($0.what.rawValue) \($0.path.dropFirst(web.count + 1))" }.sorted() }
    try Data("version 2".utf8).write(to: mac.appendingPathComponent("index.html"))
    plan = try await Publisher.plan(mac, to: web, on: session)
    try expect(plan.replaces && plan.leaving == ["visitor.txt"], "warns about what the new version doesn't have")
    let published = try await Publisher.publish(plan, to: web, on: session, pool: pool, history: history, place: "p")
    try expect(try await both(get(web + "/index.html") == "version 2", names(web) == ["css", "index.html"]), "the new version replaces the old one as a whole")
    try expect(try await Publisher.older(web, on: session).count == 1, "the old version is kept")
    try expect(try await lookWeb().isEmpty, "Watchtower knows it was you")
    try await later()
    let back = try await Recorder.undo(published, on: session, history: history, limit: 1 << 20)
    try expect(try await both(get(web + "/index.html") == "version 1", get(web + "/visitor.txt") == "upload"), "undo brings the old version back")
    try expect(try await lookWeb().isEmpty, "Watchtower knows that too, and checks the old files' contents")
    try await later()
    _ = try await Recorder.undo(back, on: session, history: history, limit: 1 << 20)
    try expect(try await get(web + "/index.html") == "version 2", "redo puts the new one online again")
    let blocked = FastAdapt(limit: 1, learned: nil, make: { let s = make(); return HalfWay(s) })
    do { try await Publisher.publish(plan, to: web, on: session, pool: blocked, history: history, place: "p"); try expect(false, "a damaged upload is published") }
    catch let e as RemoteError { try expect(e.message.contains("arrived differently"), "a damaged upload stops it: \(e.message)") }
    try expect(try await both(get(web + "/index.html") == "version 2", names(root).filter { $0.hasPrefix(".web.new") }.isEmpty), "the live version is untouched and the attempt cleaned up")
    try await expectError(.refused, "publishing over a whole server") { _ = try await Publisher.plan(mac, to: "/", on: session) }

    print("  -- Live Folder")
    let far = root + "/live", near = tmp.appendingPathComponent("live"), bin = tmp.appendingPathComponent("bin")
    try await other.makeDirectory(far); try await other.makeDirectory(far + "/both"); try fm.createDirectory(at: near.appendingPathComponent("here"), withIntermediateDirectories: true); try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    func write(_ p: String, _ t: String) throws { try Data(t.utf8).write(to: near.appendingPathComponent(p)) }
    func read(_ p: String) -> String? { try? String(contentsOf: near.appendingPathComponent(p), encoding: .utf8) }
    try await put("same", far + "/same.txt"); try write("same.txt", "same"); try await put("there", far + "/both/there.txt"); try write("here/mine.txt", "mine")
    try await put("AAAA", far + "/fight.txt"); try write("fight.txt", "BBBB"); try write(".DS_Store", "x")
    final class Kept: @unchecked Sendable { var folder: LiveFolder; init(_ f: LiveFolder) { folder = f } }
    let kept = Kept(LiveFolder(server: UUID(), place: "p", remote: far, local: near.path))
    func sync() -> LiveFolderSync {
        LiveFolderSync(kept.folder, session: session, pool: pool, change: { title, body in
            let r = Recorder(session, history: history, place: "p", title: title, limit: 1 << 20); do { try await body(r) } catch { _ = try? await r.finish(); throw error }; try await r.finish()
        }, trash: { try FileManager.default.moveItem(at: $0, to: bin.appendingPathComponent(UUID().uuidString)) }, save: { kept.folder = $0 })
    }
    var live = sync()
    func settle() async throws -> LiveFolderSync.Report { _ = try await live.cycle(); return try await live.cycle() }
    try expect(try await live.cycle().isUnsettled, "waits for files to be left alone")
    var r = try await live.cycle()
    try expect(r.conflicts == ["fight.txt"], "a first sync asks only about files that really differ")
    try expect(try await both(read("both/there.txt") == "there", get(far + "/here/mine.txt") == "mine"), "each side gets what it lacked")
    try expect(try await names(far) == ["both", "fight.txt", "here", "same.txt"], "Finder's notes aren't sent")
    try expect(read("fight.txt") == "BBBB", "neither version is touched while it's undecided")
    await live.resolve("fight.txt", .both); _ = try await settle(); _ = try await settle()
    try expect(try await both(read("fight.txt") == "AAAA", get(far + "/fight (this Mac).txt") == "BBBB"), "keeping both keeps both, on both sides")
    r = try await live.cycle(); try expect(try await both(!r.didSomething, !live.changedHere()), "then it's quiet")
    live = sync(); r = try await live.cycle(); try expect(!r.didSomething && r.conflicts.isEmpty && !r.isUnsettled, "also after starting again")

    try write("same.txt", "edited here"); try expect(try await live.changedHere(), "notices an edit"); _ = try await settle()
    try expect(try await get(far + "/same.txt") == "edited here", "sends an edit")
    try await later(); try await put("edited there", far + "/same.txt"); _ = try await live.cycle()
    try expect(read("same.txt") == "edited there", "receives an edit")
    try expect(try fm.contentsOfDirectory(at: bin, includingPropertiesForKeys: nil).contains { (try? String(contentsOf: $0, encoding: .utf8)) == "edited here" }, "the replaced file is in the Trash")
    try await later(); try await put("X", far + "/same.txt"); try write("same.txt", "YY"); r = try await settle()
    try expect(try await both(r.conflicts == ["same.txt"], read("same.txt") == "YY", get(far + "/same.txt") == "X"), "an edit on both sides is a conflict, and nothing is overwritten")
    await live.resolve("same.txt", .mine); _ = try await live.cycle(); try expect(try await get(far + "/same.txt") == "YY", "yours wins if you say so")

    try fm.removeItem(at: near.appendingPathComponent("here")); _ = try await live.cycle()
    try expect(try await !names(far).contains("here"), "deleting a folder here deletes it there")
    let gone = history.nextUndo(place: "p")!; _ = try await Recorder.undo(gone, on: session, history: history, limit: 1 << 20); _ = try await live.cycle()
    try expect(read("here/mine.txt") == "mine", "undoing that in Rewind brings it back on both sides")
    try await other.delete(RemoteEntry(name: "both", kind: .directory), in: far); _ = try await live.cycle()
    try expect(!fm.fileExists(atPath: near.appendingPathComponent("both").path), "deleting a folder there moves it to the Trash here")
    try await other.delete(RemoteEntry(name: "here", kind: .directory), in: far); try write("here/new.txt", "new"); _ = try await settle()
    try expect(try await get(far + "/here/new.txt") == "new", "a new file saves its folder from being deleted")

    for i in 0..<6 { try write("n\(i).txt", "\(i)") }; _ = try await settle()
    for n in try await other.list(far) { try await other.delete(n, in: far) }
    r = try await live.cycle(); try expect(r.deletionsToConfirm != nil && read("n3.txt") == "3", "an emptied server doesn't empty the Mac without asking")
    await live.allowDeletions(); _ = try await live.cycle(); try expect(read("n3.txt") == nil, "but does if you agree")
    try write("back.txt", "back"); _ = try await settle()
    let away = tmp.appendingPathComponent("away"); try fm.moveItem(at: near, to: away)
    try await expectError(.local, "a missing folder on this Mac") { _ = try await live.cycle() }
    try expect(try await names(far).contains("back.txt"), "which deletes nothing on the server")
    let outside = tmp.appendingPathComponent("outside"); try fm.createDirectory(at: outside, withIntermediateDirectories: true); try fm.moveItem(at: away, to: near)
    try fm.createSymbolicLink(at: near.appendingPathComponent("link"), withDestinationURL: outside); try await other.makeDirectory(far + "/link"); try await put("x", far + "/link/x.txt")
    _ = try await settle(); try expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty, "nothing is written through a link out of the folder")
    await pool.close(); await blocked.close()
    try await other.delete(RemoteEntry(name: "features", kind: .directory), in: base)
}

/// A server that loses the end of what it's sent.
private final class HalfWay: RemoteSession, @unchecked Sendable {
    let inner: RemoteSession
    init(_ s: RemoteSession) { inner = s }
    func connect() async throws -> String { try await inner.connect() }
    func list(_ d: String) async throws -> [RemoteEntry] { try await inner.list(d) }
    func makeDirectory(_ p: String) async throws { try await inner.makeDirectory(p) }
    func rename(_ a: String, to b: String) async throws { try await inner.rename(a, to: b) }
    func delete(_ e: RemoteEntry, in d: String) async throws { try await inner.delete(e, in: d) }
    func download(_ p: String, to l: URL, progress: @escaping @Sendable (Int64) -> Void) async throws { try await inner.download(p, to: l, progress: progress) }
    func upload(_ l: URL, to p: String, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let short = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); defer { try? FileManager.default.removeItem(at: short) }
        try Data(contentsOf: l).dropLast().write(to: short); try await inner.upload(short, to: p, progress: progress)
    }
    func cancel() { inner.cancel() }
}

/// A link must work without signing in, only for its own file, and only for its time.
func exerciseLinks(_ session: LinkingSession, base: String, expires: Bool) async throws {
    _ = try await session.connect()
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString); defer { try? FileManager.default.removeItem(at: tmp) }
    try Data("shared".utf8).write(to: tmp)
    let path = RemotePath.join(base, "tëst & file +1.txt"); try await session.upload(tmp, to: path) { _ in }; try await session.upload(tmp, to: RemotePath.join(base, "other.txt")) { _ in }
    func fetch(_ u: URL) async throws -> (Int, String) { let (d, r) = try await URLSession(configuration: .ephemeral).data(from: u); return ((r as! HTTPURLResponse).statusCode, String(decoding: d, as: UTF8.self)) }
    let url = try await session.link(path, seconds: 60), got = try await fetch(url)
    try expect(got == (200, "shared"), "anyone with the link can download the file")
    if expires {
        let forged = URL(string: url.absoluteString.replacingOccurrences(of: "t%C3%ABst%20%26%20file%20%2B1.txt", with: "other.txt"))!
        try expect(forged != url, "(another file's address)")
        try expect(try await fetch(forged).0 == 403, "it doesn't open another file")
        let short = try await session.link(path, seconds: 1); try await Task.sleep(for: .seconds(3))
        try expect(try await fetch(short).0 == 403, "and it stops working")
    }
    for n in ["tëst & file +1.txt", "other.txt"] { try await session.delete(RemoteEntry(name: n, kind: .file), in: base) }
}
