import AppKit
import FTPCore
import Observation
import UniformTypeIdentifiers
import UserNotifications

/// A server's file that's open in another app.
@MainActor @Observable
final class OpenEdit: Identifiable {
    enum State: Equatable { case open, sending, saved(Date), waiting, failed(String) }
    let id = UUID()
    let editor: FileEditor, live: LiveServer, name: String
    var state = State.open
    @ObservationIgnored var retry = Date.distantPast
    @ObservationIgnored var task: Task<Void, Never>?
    init(_ e: FileEditor, _ l: LiveServer) { editor = e; live = l; name = e.local.lastPathComponent }
}

@MainActor @Observable
final class RunningFolder: Identifiable {
    enum State: Equatable { case starting, working, idle, off, problem(String) }
    var folder: LiveFolder
    var state = State.starting
    var report = LiveFolderSync.Report()
    var last: Date?
    @ObservationIgnored var sync: LiveFolderSync?
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored var isPoked = false
    var id: UUID { folder.id }
    init(_ f: LiveFolder) { folder = f; if !f.isOn { state = .off } }
    var needsYou: Int { report.conflicts.count + (report.deletionsToConfirm == nil ? 0 : 1) }
}

/// What keeps going by itself: files being edited, Live Folders and Watchtower.
@MainActor @Observable
final class Automation {
    private(set) var watches: [Watch] = []
    private(set) var folders: [RunningFolder] = []
    private(set) var edits: [OpenEdit] = []
    /// What each check is doing now, by watch.
    private(set) var checking: [UUID: String] = [:]
    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private let support: URL
    @ObservationIgnored private var quiet: [UUID: LiveServer] = [:]
    @ObservationIgnored private var opening: [UUID: Task<LiveServer, Error>] = [:]
    @ObservationIgnored private var retry: [UUID: Date] = [:]
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private let disk = DispatchQueue(label: "app.connection.automation", qos: .utility)

    var isActive: Bool { watches.contains { !$0.isPaused } || folders.contains { $0.folder.isOn } }
    /// Things that wait for a decision.
    var needsYou: Int { watches.reduce(0) { $0 + $1.findings.count } + folders.reduce(0) { $0 + $1.needsYou } + edits.filter { $0.state == .waiting }.count }

    init(_ app: AppModel, folder: URL) {
        self.app = app; support = folder
        for d in ["Watchtower", "Live Folders", "Editing"] { try? FileManager.default.createDirectory(at: folder.appendingPathComponent(d), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        watches = load("Watchtower"); folders = load("Live Folders").map { RunningFolder($0) }
        noteWatched()
    }
    func start() {
        guard clock == nil else { return }
        let left = FileEditor.leftovers(in: support.appendingPathComponent("Editing"))
        if !left.isEmpty {
            Task {
                if await Dialogs.choose("Some edits never reached the server", "Connection closed before these could be sent: \(left.map(\.lastPathComponent).joined(separator: ", ")). They’re still on this Mac.", ["Show in Finder", "Later"]) == 0 { NSWorkspace.shared.activateFileViewerSelecting(left) }
            }
        }
        folders.forEach(run)
        clock = Task { [weak self] in while !Task.isCancelled { self?.checkDue(); try? await Task.sleep(for: .seconds(20)) } }
    }

    // MARK: Files

    private func load<T: Decodable>(_ name: String) -> [T] {
        let all = (try? FileManager.default.contentsOfDirectory(at: support.appendingPathComponent(name), includingPropertiesForKeys: nil)) ?? []
        return all.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }.compactMap { u in (try? Data(contentsOf: u)).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
    }
    private func url(_ name: String, _ id: UUID) -> URL { support.appendingPathComponent(name).appendingPathComponent(id.uuidString + ".json") }
    private func store<T: Encodable & Sendable>(_ x: T, _ name: String, _ id: UUID) {
        let u = url(name, id)
        disk.async {
            do { try JSONEncoder().encode(x).write(to: u, options: .atomic) }
            catch { let m = error.localizedDescription; DispatchQueue.main.async { MainActor.assumeIsolated { Dialogs.show("Couldn’t save \(name)", m) } } }
        }
    }
    private func forget(_ name: String, _ id: UUID) { let u = url(name, id); disk.async { try? FileManager.default.removeItem(at: u) } }
    private func noteWatched() { app.history.watched = Set(watches.map(\.place)) }

    // MARK: Connections that nobody has to look at

    private func link(_ id: UUID) async throws -> LiveServer {
        if let l = app.live[id] ?? quiet[id] { return l }
        if let t = opening[id] { return try await t.value }
        guard let s = app.servers.first(where: { $0.id == id }) else { throw RemoteError(reason: .refused, message: "This connection was removed.") }
        let t = Task { try await LiveServer.background(s, app: app) }
        opening[id] = t
        defer { opening[id] = nil }
        let l = try await t.value
        quiet[id] = l
        return l
    }
    private func unlink(_ id: UUID) { if let l = quiet.removeValue(forKey: id) { Task { _ = await l.close() } } }
    private func unlinkIfUnused(_ id: UUID) { if !folders.contains(where: { $0.folder.server == id && $0.sync != nil }), !watches.contains(where: { $0.server == id && checking[$0.id] != nil }) { unlink(id) } }
    /// The connection's settings are about to change or it's being removed.
    func settingsChanged(_ id: UUID) {
        unlink(id)
        for f in folders where f.folder.server == id { f.sync = nil; f.isPoked = true }
        for w in watches where w.server == id { retry[w.id] = nil }
    }
    /// The user disconnected; what depends on that connection opens its own.
    func disconnected(_ id: UUID) { for f in folders where f.folder.server == id { f.sync = nil } }
    func serverRemoved(_ id: UUID) {
        unlink(id)
        watches.filter { $0.server == id }.forEach { stopWatching($0.id) }
        folders.filter { $0.folder.server == id }.forEach(remove)
    }
    func name(_ id: UUID) -> String { app.servers.first { $0.id == id }?.title ?? "Removed connection" }

    // MARK: Watchtower

    func watch(_ w: Watch) {
        watches.append(w); store(w, "Watchtower", w.id); noteWatched()
        Notices.ask(); check(w.id)
    }
    func stopWatching(_ id: UUID) { watches.removeAll { $0.id == id }; retry[id] = nil; forget("Watchtower", id); noteWatched() }
    func update(_ id: UUID, _ body: (inout Watch) -> Void) {
        guard let i = watches.firstIndex(where: { $0.id == id }) else { return }
        body(&watches[i]); store(watches[i], "Watchtower", id)
    }
    private func checkDue() {
        for w in watches where !w.isPaused && checking[w.id] == nil && (retry[w.id] ?? .distantPast) < Date() {
            if (w.checked ?? .distantPast).addingTimeInterval(Double(w.minutes) * 60) <= Date() { check(w.id) }
        }
    }
    func check(_ id: UUID) {
        guard checking[id] == nil, let w = watches.first(where: { $0.id == id }) else { return }
        checking[id] = "Connecting…"
        Task {
            do {
                let l = try await link(w.server), history = app.history
                guard l.place == w.place else { throw RemoteError(reason: .refused, message: "This connection now leads somewhere else. Stop watching and start again.") }
                let session = l.factory.make()
                defer { session.cancel() }
                _ = try await session.connect()
                checking[id] = "Looking…"
                var news: [Finding] = []
                if let a = session as? AntiTamperSession {
                    let r = try await a.verify(), now = Date()
                    update(id) { news = $0.review(r, at: now) }
                } else {
                    let scan = try await Watchtower.scan(session, w.folder, pool: l.pool, known: w.readsAll ? [:] : w.baseline) { done, all in
                        Task { @MainActor [weak self] in if self?.checking[id] != nil { self?.checking[id] = all == 0 ? "Comparing…" : "Reading \(done) of \(all) files…" } }
                    }
                    let changes = history.all(place: w.place)
                    update(id) { if $0.checked == nil { $0.begin(scan, changes) } else { news = $0.review(scan, changes) } }
                }
                retry[id] = nil
                if !news.isEmpty { alert(w, news) }
            } catch {
                retry[id] = Date().addingTimeInterval(300)
                let isNew = watches.first { $0.id == id }?.problem == nil
                update(id) { $0.problem = error.localizedDescription }
                if isNew { Notices.send("Watchtower couldn’t check “\(name(w.server))”", error.localizedDescription) }
            }
            checking[id] = nil; unlinkIfUnused(w.server)
        }
    }
    private func alert(_ w: Watch, _ news: [Finding]) {
        func count(_ f: Finding.What, _ word: String) -> String? { let n = news.filter { $0.what == f }.count; return n == 0 ? nil : "\(n) \(word)" }
        let what = [count(.added, "added"), count(.changed, "changed"), count(.removed, "removed"), count(.custody, "log problems")].compactMap { $0 }.joined(separator: ", ")
        Notices.send("Something changed on “\(name(w.server))”", "\(what), and not by you. First: \(news[0].path)")
        app.showLive(onlyIfFree: true)
    }

    // MARK: Live Folders

    /// Why these two can't be kept in step, if so.
    func objection(local: String, remote: String, _ l: LiveServer) -> String? {
        let mine = URL(fileURLWithPath: local).resolvingSymlinksInPath().path, home = NSHomeDirectory()
        func overlap(_ a: String, _ b: String) -> Bool { a == b || a.hasPrefix(b == "/" ? "/" : b + "/") || b.hasPrefix(a == "/" ? "/" : a + "/") }
        if mine == home || home.hasPrefix(mine == "/" ? "/" : mine + "/") { return "Choose a folder inside your home folder, not all of it." }
        if folders.contains(where: { overlap(URL(fileURLWithPath: $0.folder.local).resolvingSymlinksInPath().path, mine) }) { return "This overlaps with another Live Folder on this Mac." }
        if folders.contains(where: { $0.folder.place == l.place && overlap($0.folder.remote, remote) }) { return "This overlaps with another Live Folder on the server." }
        return nil
    }
    func add(_ f: LiveFolder) { let r = RunningFolder(f); folders.append(r); store(f, "Live Folders", f.id); run(r) }
    func remove(_ r: RunningFolder) { r.task?.cancel(); folders.removeAll { $0 === r }; r.sync = nil; forget("Live Folders", r.id); unlinkIfUnused(r.folder.server) }
    func setOn(_ r: RunningFolder, _ on: Bool) {
        r.folder.isOn = on; store(r.folder, "Live Folders", r.id)
        r.task?.cancel(); r.sync = nil
        if on { r.state = .starting; run(r) } else { r.state = .off; unlinkIfUnused(r.folder.server) }
    }
    func resolve(_ r: RunningFolder, _ path: String, _ c: LiveFolder.Choice) {
        r.report.conflicts.removeAll { $0 == path }
        Task { await r.sync?.resolve(path, c); r.isPoked = true }
    }
    func confirmDeletions(_ r: RunningFolder) { r.report.deletionsToConfirm = nil; Task { await r.sync?.allowDeletions(); r.isPoked = true } }
    func syncNow(_ r: RunningFolder) { r.isPoked = true }

    private func run(_ r: RunningFolder) {
        guard r.folder.isOn else { return }
        let previous = r.task
        r.task = Task { [weak self] in
            await previous?.value   // never two at once
            var nextThere = Date.distantPast, notBefore = Date.distantPast
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    if r.sync == nil { r.state = .starting; r.sync = try await self.prepare(r); nextThere = .distantPast }
                    if let sync = r.sync {
                        let changed = try await sync.changedHere()
                        if r.isPoked || Date() >= notBefore && (changed || r.report.isUnsettled || Date() >= nextThere) {
                            r.isPoked = false
                            let began = Date()
                            r.state = .working
                            let report = try await sync.cycle()
                            try Task.checkCancellation()
                            let old = r.needsYou
                            r.report = report; r.state = .idle; r.last = Date()
                            let took = Date().timeIntervalSince(began)
                            notBefore = Date().addingTimeInterval(max(2, took)); nextThere = Date().addingTimeInterval(max(30, took * 10))
                            if r.needsYou > old { Notices.send("Live Folder “\((r.folder.local as NSString).lastPathComponent)” needs you", report.deletionsToConfirm.map { "\($0) items disappeared at once. Should they be deleted on the other side too?" } ?? "“\(report.conflicts[0])” was changed both here and on the server.") }
                            if report.didSomething { await self.refresh(r) }
                        }
                    }
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    if Task.isCancelled || !r.folder.isOn { return }
                    r.sync = nil; self.unlink(r.folder.server)
                    r.state = .problem(error.localizedDescription)
                    if (error as? RemoteError)?.reason == .cancelled { r.folder.isOn = false; self.store(r.folder, "Live Folders", r.id); return }   // the user said no to a change
                    for _ in 0..<15 where !r.isPoked { try? await Task.sleep(for: .seconds(2)) }
                    r.isPoked = false
                }
            }
        }
    }
    private func prepare(_ r: RunningFolder) async throws -> LiveFolderSync {
        let l = try await link(r.folder.server)
        guard l.place == r.folder.place else { throw RemoteError(reason: .refused, message: "This connection now leads somewhere else. Remove this Live Folder and add it again.") }
        let session = l.factory.make()
        _ = try await session.connect()
        let spot = Spot(session: session, place: l.place, live: l, title: l.server.title)
        let app = app, id = r.id
        return LiveFolderSync(r.folder, session: session, pool: l.pool, change: { title, body in try await app.change(title, in: spot, body) }) { [weak self, weak r] f in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self, let r, self.folders.contains(where: { $0 === r }) else { return }
                let on = r.folder.isOn; r.folder = f; r.folder.isOn = on; self.store(r.folder, "Live Folders", id)
            } }
        }
    }
    private func refresh(_ r: RunningFolder) async {
        for p in [app.left, app.right] where p.isOpen && !p.isBusy && p.scrub == nil {
            let root = p.live == nil ? r.folder.local : p.place == r.folder.place ? r.folder.remote : nil
            if let root, p.path == root || p.path.hasPrefix(root == "/" ? "/" : root + "/") { await p.reload() }
        }
    }

    // MARK: Edit in place

    func edit(_ e: RemoteEntry, in pane: Pane) async {
        guard let l = pane.live, !l.isAntiTamper, e.kind == .file else { return }
        guard e.size != nil else { pane.error = "“\(e.name)” is an online document. Edit it in its own web app."; return }
        let path = RemotePath.join(pane.path, e.name)
        if let old = edits.first(where: { $0.live === l && $0.editor.remote == path }) { show(old.editor.local, in: pane); return }
        let editor = FileEditor(e, in: pane.path, folder: support.appendingPathComponent("Editing").appendingPathComponent(UUID().uuidString))
        pane.isBusy = true
        defer { pane.isBusy = false }
        do { try await editor.open(l.pool) } catch { pane.error = error.localizedDescription; return }
        guard app.live[l.server.id] === l else { await editor.close(); return }
        let x = OpenEdit(editor, l)
        edits.insert(x, at: 0)
        show(editor.local, in: pane)
        x.task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                if x.state == .waiting || x.state == .sending || Date() < x.retry { continue }
                do { if let copy = try await editor.saved() { await self.send(copy, x) } } catch { x.state = .failed(error.localizedDescription); x.retry = Date().addingTimeInterval(15) }
            }
        }
    }
    /// Programs and scripts are shown as text, never run.
    private func show(_ file: URL, in pane: Pane) {
        let type = UTType(filenameExtension: file.pathExtension) ?? .data, runs = ["command", "tool", "terminal", "workflow", "jar", "scpt", "applescript", "fileloc", "inetloc", "webloc", "mobileconfig", "pkg", "mpkg", "dmg", "app", "action", "service", "shortcut"]
        let risky = runs.contains(file.pathExtension.lowercased()) || type.conforms(to: .executable) || type.conforms(to: .script) || FileManager.default.isExecutableFile(atPath: file.path)
        // The usual app for a web page or a script is one that shows or runs it, so text goes to an editor.
        let isText = risky || type.conforms(to: .text) || TextEditors.names.contains(file.pathExtension.lowercased()) || file.pathExtension.isEmpty
        guard let editor = isText ? TextEditors.chosen : NSWorkspace.shared.urlForApplication(toOpen: file) ?? TextEditors.chosen else { pane.error = "No app was found to open “\(file.lastPathComponent)”."; return }
        let how = NSWorkspace.OpenConfiguration()
        if type.conforms(to: .html), Bundle(url: editor)?.bundleIdentifier == TextEditors.textEdit {   // otherwise TextEdit shows the page, and rewrites its code when saving
            how.createsNewApplicationInstance = true; how.arguments = ["-IgnoreHTML", "YES"]
        }
        NSWorkspace.shared.open([file], withApplicationAt: editor, configuration: how) { _, error in
            if let m = error?.localizedDescription { DispatchQueue.main.async { MainActor.assumeIsolated { pane.error = m } } }
        }
    }
    func showAgain(_ x: OpenEdit) { show(x.editor.local, in: app.active) }

    /// Returns whether the server has it now.
    @discardableResult
    private func send(_ copy: URL, _ x: OpenEdit) async -> Bool {
        x.state = .sending
        defer { try? FileManager.default.removeItem(at: copy) }
        let l = x.live, spot = Spot(session: l.session, place: l.place, live: l, title: l.server.title)
        do {
            if try await x.editor.changedElsewhere(l.session) {
                guard await Dialogs.choose("“\(x.name)” was changed on the server too", "Someone else saved or removed it on “\(l.server.title)” while you were editing. If you replace it, Rewind keeps their version.", ["Not Now", "Replace It"], critical: true) == 1 else { x.state = .waiting; return false }
            }
            let size = Int64((try? copy.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            try await app.change("Edit “\(x.name)”", in: spot) { try await $0.upload([FileJob(isUpload: true, remote: x.editor.remote, local: copy, size: size)]) }
            try await x.editor.didSend(copy, l.session)
            x.state = .saved(Date())
            for p in [app.left, app.right] where p.live === l && p.path == RemotePath.parent(x.editor.remote) && !p.isBusy { await p.reload() }
            return true
        } catch {
            if (error as? RemoteError)?.reason == .cancelled { x.state = .waiting; return false }
            x.state = .failed(error.localizedDescription); x.retry = Date().addingTimeInterval(15)
            return false
        }
    }
    func sendNow(_ x: OpenEdit) { Task { do { if let c = try await x.editor.unsent() { await send(c, x) } else { x.state = .open } } catch { x.state = .failed(error.localizedDescription) } } }

    /// Sends what's left and stops following the file. False if the user wants to go on.
    func finish(_ x: OpenEdit) async -> Bool {
        while x.state == .sending { try? await Task.sleep(for: .milliseconds(200)) }
        if let copy = try? await x.editor.unsent(), await !send(copy, x) {
            guard await Dialogs.choose("“\(x.name)” isn’t on the server yet", "Your last changes couldn’t be sent. If you stop now, they’re kept on this Mac and shown in Finder.", ["Keep Editing", "Stop Anyway"], critical: true) == 1 else { return false }
            NSWorkspace.shared.activateFileViewerSelecting([x.editor.local])
            x.task?.cancel(); edits.removeAll { $0 === x }
            return true
        }
        x.task?.cancel(); edits.removeAll { $0 === x }
        await x.editor.close()
        return true
    }
    func finishEdits(on l: LiveServer) async -> Bool {
        for x in edits where x.live === l { if await !finish(x) { return false } }
        return true
    }
}

/// Which app edits text and code.
@MainActor
enum TextEditors {
    static let setting = "textEditor", textEdit = "com.apple.TextEdit"
    static let names: Set<String> = ["conf", "cfg", "ini", "env", "htaccess", "lock", "toml", "yml", "yaml", "ts", "tsx", "jsx", "vue", "svelte", "scss", "sass", "less", "go", "rs", "sql", "twig", "liquid", "map"]
    private static let known = ["com.barebones.bbedit", "com.panic.Nova", "com.microsoft.VSCode", "com.sublimetext.4", "dev.zed.Zed", "com.coteditor.CotEditor", "com.macromates.TextMate", "com.todesktop.230313mzl4w4u92", "com.apple.dt.Xcode", textEdit]
    static var installed: [(id: String, name: String)] {
        known.compactMap { id in NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { (id, FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "")) } }
    }
    static var chosen: URL? {
        for id in [UserDefaults.standard.string(forKey: setting) ?? ""] + known where !id.isEmpty { if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return u } }
        return nil
    }
}

/// Messages from macOS, for when the window isn't in view.
@MainActor
enum Notices {
    private static var center: UNUserNotificationCenter? { Bundle.main.bundleIdentifier == nil ? nil : .current() }
    static func ask() { center?.requestAuthorization(options: [.alert, .sound]) { _, _ in } }
    static func send(_ title: String, _ text: String) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = text; c.sound = .default
        center?.add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
    }
}
