import AppKit
import FTPCore
import Observation

@MainActor @Observable
final class Transfer: Identifiable {
    enum State: Equatable { case running, done, cancelled, failed(String) }
    let id = UUID()
    let title: String
    let symbol: String
    let tone: Tone
    var phase = "Looking…"
    var state = State.running
    var done: Int64 = 0
    var total: Int64 = 0
    var connections = 0
    var limit = 1
    var speeds: [Double] = []
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored private var last: (Date, Int64)?
    @ObservationIgnored private var finishedPhases: Int64 = 0
    init(_ title: String, _ symbol: String, _ tone: Tone) { self.title = title; self.symbol = symbol; self.tone = tone }

    var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
    var speed: Double { speeds.suffix(5).reduce(0, +) / Double(max(1, speeds.suffix(5).count)) }

    func update(_ p: TransferProgress) {
        connections = p.connections
        done = finishedPhases + p.bytes
        let now = Date()
        if let (t, b) = last, now.timeIntervalSince(t) >= 0.4 {
            speeds.append(max(0, Double(done - b) / now.timeIntervalSince(t)))
            if speeds.count > 60 { speeds.removeFirst() }
            last = (now, done)
        } else if last == nil { last = (now, done) }
    }
    func finishPhase(_ bytes: Int64) { finishedPhases += bytes; done = finishedPhases; last = nil }
}

@MainActor @Observable
final class AppModel {
    private(set) var servers: [Server] = []
    private(set) var live: [UUID: LiveServer] = [:]    // by server
    var transfers: [Transfer] = []
    var editing: Server?
    var compares = Prefs.bool(Prefs.compares, false)
    /// Goes up whenever a timeline changes, so views reread it.
    private(set) var historyVersion = 0
    let history: History
    @ObservationIgnored private(set) var macs: MacCenter!
    @ObservationIgnored private(set) var auto: Automation!
    @ObservationIgnored private(set) var dropZone: DropZone!
    /// Brings the main window back after it was closed.
    @ObservationIgnored var showWindow: (() -> Void)?
    var sheet: AppSheet?
    var isPairing = false
    var handingOver: HandoverRequest?
    let left: Pane, right: Pane
    var active: Pane
    private let file: URL
    @ObservationIgnored private var hasReopened = false
    static let macPlace = "mac"

    /// Most bytes Rewind keeps for one change.
    var undoLimit: Int64 { Int64(max(1, UserDefaults.standard.object(forKey: "undoLimitMB") as? Int ?? 500)) << 20 }

    init() {
        let support = ProcessInfo.processInfo.environment["CONNECTION_DATA_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Connection")
        file = support.appendingPathComponent("servers.json")
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            history = try History(folder: support.appendingPathComponent("Rewind"))
        } catch { fatalError("Can’t use \(support.path): \(error.localizedDescription)") }
        left = Pane(); right = Pane(); active = left
        left.app = self; right.app = self
        if let data = try? Data(contentsOf: file) {
            do { servers = try JSONDecoder().decode([Server].self, from: data) } catch {
                try? FileManager.default.moveItem(at: file, to: support.appendingPathComponent("servers-damaged-\(Int(Date().timeIntervalSince1970)).json"))
            }
        }
        history.onChange = { [weak self] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.historyVersion += 1 } } }
        let h = history
        Task.detached(priority: .background) { h.prune() }
        left.openMac()
        macs = MacCenter(self, folder: support)
        auto = Automation(self, folder: support); dropZone = DropZone(self)
    }
    func other(_ p: Pane) -> Pane { p === left ? right : left }

    // MARK: Servers

    func save(_ s: Server) {
        auto.settingsChanged(s.id)
        if let i = servers.firstIndex(where: { $0.id == s.id }) { servers[i] = s } else { servers.append(s) }
        store()
    }
    func remove(_ s: Server) {
        if s.kind == .evidence { return Dialogs.show("Evidence stays", "This folder holds artifacts received from other Macs and can’t be removed here.") }
        Task { await confirmRemoval(s) }
    }
    private func confirmRemoval(_ s: Server) async {
        guard await Dialogs.choose(s.kind == .mac ? "Unpair “\(s.title)”?" : "Remove “\(s.title)”?", s.kind == .mac ? "That Mac loses access to this one at once. To connect again, both have to be paired again." : "Its saved password and settings are removed from this Mac. Nothing on the server changes.", [s.kind == .mac ? "Unpair" : "Remove", "Cancel"]) == 0, live[s.id] == nil else { return }
        auto.serverRemoved(s.id)
        servers.removeAll { $0.id == s.id }; store()
        if s.kind == .mac { macs.forget(s.host) }
        for i in [Keychain.Item.password, .vault, .refresh] { Keychain.set(i, s.id.uuidString, nil) }
    }
    func learned(_ n: Int, for id: UUID) { if let i = servers.firstIndex(where: { $0.id == id }), n > 0 { servers[i].learned = n; store() } }
    private func store() {
        do { try JSONEncoder().encode(servers).write(to: file, options: [.atomic, .completeFileProtection]) }
        catch { Dialogs.show("Couldn’t save your connections", error.localizedDescription) }
    }

    func connect(_ s: Server) async throws -> LiveServer? {
        if let l = live[s.id] { return l }
        let l = try await LiveServer.open(s, app: self)
        if let l { live[s.id] = l }
        return l
    }
    func disconnect(_ l: LiveServer) async {
        guard await auto.finishEdits(on: l) else { return }
        guard await l.close() else { return Dialogs.show("A drive is still in use", "Close files on the mounted drive, then disconnect again.") }
        live = live.filter { $0.value !== l }; auto.disconnected(l.server.id)
        for p in [left, right] where p.live === l { p.reset() }
    }

    /// Kept even while reopening is off, so that turning it on works from the next launch.
    fileprivate func remember(_ s: Server, on p: Pane) { UserDefaults.standard.set([p === left ? "left" : "right", s.id.uuidString], forKey: Prefs.lastConnection) }
    /// Opens the connection used last, once per launch, if that's wanted and it still exists.
    func reopenLast() {
        guard !hasReopened else { return }
        hasReopened = true
        guard Prefs.bool(Prefs.reopens, false), let last = UserDefaults.standard.stringArray(forKey: Prefs.lastConnection), last.count == 2, let s = servers.first(where: { $0.id.uuidString == last[1] }) else { return }
        Task { await (last[0] == "left" ? left : right).open(s) }
    }

    /// Shows a folder on a connected server (nil: this Mac), on the side where that server already is if possible.
    func show(_ l: LiveServer?, _ folder: String, select name: String? = nil) async {
        let p = [left, right].first { l == nil ? $0.isOpen && $0.live == nil : $0.live === l } ?? bookmarkPane
        active = p
        await p.visit(l, folder)
        if let name, p.entries.contains(where: { $0.name == name }) { p.selection = [name] }
    }

    /// Shows a site from the bookmark bar, without taking the place of this Mac's files where that can be avoided.
    func openBookmark(_ s: Server) {
        if let p = [left, right].first(where: { $0.live?.server.id == s.id }) { active = p; return }
        let p = bookmarkPane
        guard !p.isBusy else { return }
        active = p
        Task { await p.open(s) }
    }
    private var bookmarkPane: Pane { !active.isOpen || active.live != nil ? active : other(active) }
    var bookmarks: [Server] { servers.filter(\.isBookmarked) }
    func setBookmarked(_ s: Server, _ on: Bool) { if let i = servers.firstIndex(where: { $0.id == s.id }) { servers[i].inBookmarkBar = on; store() } }
    /// The bookmark `by` places further along, if there is one.
    func neighbour(_ s: Server, _ by: Int) -> Server? {
        let all = bookmarks
        guard let i = all.firstIndex(where: { $0.id == s.id }), all.indices.contains(i + by) else { return nil }
        return all[i + by]
    }
    func moveBookmark(_ s: Server, _ by: Int) {
        guard let n = neighbour(s, by), let a = servers.firstIndex(where: { $0.id == s.id }), let b = servers.firstIndex(where: { $0.id == n.id }) else { return }
        servers.swapAt(a, b); store()
    }

    // MARK: Changes

    /// Runs a change so that Rewind can reverse it, asking first when it is too big for that.
    func change(_ title: String, in spot: Spot, transfer: Transfer? = nil, _ body: (Recorder) async throws -> Void) async throws {
        func attempt(_ limit: Int64?) async throws {
            let r = Recorder(spot.session, history: history, place: spot.place, title: title, limit: limit, move: mover(spot.live, transfer))
            do { try await body(r) } catch { _ = try? await r.finish(); throw error }
            try await r.finish()
        }
        do { try await attempt(undoLimit) } catch let e as TooLargeToUndo {
            guard await Dialogs.choose("Continue without undo?", "This would replace or delete \(e.bytes.formatted(.byteCount(style: .file))), more than Rewind keeps for one change. You can raise the limit in Preferences.",
                                 ["Cancel", "Continue Without Undo"], critical: true) == 1 else { throw RemoteError(reason: .cancelled, message: "Cancelled") }
            try await attempt(nil)
        }
    }
    func mover(_ live: LiveServer?, _ transfer: Transfer?) -> Recorder.Move? {
        guard let pool = live?.pool else { return nil }
        return { jobs in
            let saving = jobs.first?.isUpload == false, bytes = jobs.reduce(0) { $0 + $1.size }
            await MainActor.run {
                transfer?.phase = saving ? "Keeping old versions…" : "Uploading"
                if saving { transfer?.total += bytes }
            }
            try await pool.run(jobs) { p in Task { @MainActor in transfer?.update(p) } }
            await MainActor.run { transfer?.finishPhase(bytes) }
        }
    }

    /// Lists a transfer and shows it, without closing a panel that's being used.
    func begin(_ t: Transfer, in p: Pane) {
        transfers.insert(t, at: 0)
        guard Prefs.bool(Prefs.opensTransfers, true), left.panel != .transfers, right.panel != .transfers else { return }
        if let free = [p, other(p)].first(where: { $0.panel == nil }) { free.show(.transfers) }
    }

    /// Leaves the result on show for a moment before clearing it away, if that's wanted. Failures always stay.
    func finished(_ t: Transfer) {
        guard Prefs.bool(Prefs.clearsFinished, false) else { return }
        Task { try? await Task.sleep(nanoseconds: 3_000_000_000); transfers.removeAll { $0 === t } }
    }

    /// Copies between any two places: Mac, server, or one server to another.
    func copy(_ entries: [RemoteEntry], from source: Pane, to target: Pane) {
        // Both ends are settled now, whatever the two sides show by the time it runs.
        guard let start = source.spot, let goal = target.spot, !entries.isEmpty else { return }
        guard !(start.place == goal.place && source.path == target.path) else { return }
        let from = source.path, into = target.path
        Task { await copy(entries, start, from, to: goal, into, showing: target) }
    }
    private func copy(_ entries: [RemoteEntry], _ start: Spot, _ from: String, to goal: Spot, _ into: String, showing target: Pane) async {
        let session = start.session, fromLive = start.live
        let existing = Set(target.entries.map(\.name)).intersection(entries.map(\.name))
        var entries = entries
        if !existing.isEmpty {
            if goal.live?.isAntiTamper == true {
                entries.removeAll { existing.contains($0.name) }
                Dialogs.show("\(existing.count) already stored", "Items in an Anti-Tamper folder can’t be replaced, so these are skipped: \(existing.sorted().prefix(5).joined(separator: ", ")).")
            } else {
                let names = existing.count == 1 ? "“\(existing.first!)”" : "\(existing.count) items"
                switch await Dialogs.choose("Replace \(names)?", "Already in “\(goal.title)”. Folders are merged. You can undo this with Rewind.", ["Replace", "Skip", "Cancel"]) {
                case 0: break
                case 1: entries.removeAll { existing.contains($0.name) }
                default: return
                }
            }
            if entries.isEmpty { return }
        }
        let title = entries.count == 1 ? "“\(entries[0].name)”" : "\(entries.count) items"
        let t = Transfer("\(title) to \(goal.title)", goal.live == nil ? "arrow.down" : "arrow.up", goal.live?.server.kind.tone ?? .teal)
        t.limit = max(fromLive?.server.maxConnections ?? 1, goal.live?.server.maxConnections ?? 1)
        begin(t, in: target)
        let items = entries
        t.task = Task {
            let staging = FileManager.default.temporaryDirectory.appendingPathComponent("connection-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: staging) }
            do {
                // 1. What is there to copy?
                var folders: [String] = [], files: [(path: String, size: Int64)] = [], links = 0
                var queue = items.map { ($0, $0.name) }
                while let (e, path) = queue.popLast() {
                    try Task.checkCancellation()
                    switch e.kind {
                    case .file: if e.name != ".DS_Store" { files.append((path, e.size ?? 0)) }
                    case .symlink: links += 1
                    case .directory:
                        folders.append(path)
                        queue += try await session.list(RemotePath.join(from, path)).map { ($0, path + "/" + $0.name) }
                    }
                }
                let bytes = files.reduce(0) { $0 + $1.size }
                t.total = bytes * (fromLive != nil && goal.live != nil ? 2 : 1)

                // 2. From a server: fetch everything first, so a failure leaves the target untouched.
                var jobs: [FileJob] = []
                if let pool = fromLive?.pool {
                    t.phase = "Downloading"
                    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    for f in folders { try FileManager.default.createDirectory(at: staging.appendingPathComponent(f), withIntermediateDirectories: true) }
                    try await pool.run(files.map { FileJob(isUpload: false, remote: RemotePath.join(from, $0.path), local: staging.appendingPathComponent($0.path), size: $0.size) }) { p in
                        Task { @MainActor in t.update(p) }
                    }
                    t.finishPhase(bytes)
                    jobs = files.map { FileJob(isUpload: true, remote: RemotePath.join(into, $0.path), local: staging.appendingPathComponent($0.path), size: $0.size) }
                } else {
                    jobs = files.map { FileJob(isUpload: true, remote: RemotePath.join(into, $0.path), local: URL(fileURLWithPath: RemotePath.join(from, $0.path)), size: $0.size) }
                }

                // 3. Put it in place.
                let sorted = folders.sorted()
                if let live = goal.live, live.isAntiTamper {
                    t.phase = "Storing and checking"
                    for f in sorted { try await live.session.ensureDirectory(RemotePath.join(into, f)) }
                    try await live.pool.run(jobs) { p in Task { @MainActor in t.update(p) } }
                } else {
                    try await change("Copy \(title)", in: goal, transfer: t) { r in
                        for f in sorted { try await r.ensureDirectory(RemotePath.join(into, f)) }
                        try await r.upload(jobs)
                    }
                }
                t.done = t.total; t.state = .done; t.connections = 0; finished(t)
                t.phase = links == 0 ? "Done" : "Done, \(links) link\(links == 1 ? "" : "s") skipped"
            } catch {
                let cancelled = (error as? RemoteError)?.reason == .cancelled || error is CancellationError
                t.state = cancelled ? .cancelled : .failed(error.localizedDescription); t.connections = 0
                t.phase = cancelled ? "Cancelled" : "Failed"
            }
            if target.place == goal.place, target.path == into { await target.reload() }
        }
    }

    // MARK: Publishing

    func publish(_ plan: Publisher.Plan, to folder: String, on l: LiveServer, removingOlder: Bool, showing pane: Pane) {
        let t = Transfer("Publish “\((folder as NSString).lastPathComponent)” to \(l.server.title)", "paperplane", .pink)
        t.limit = l.server.maxConnections; t.total = plan.bytes * 2
        begin(t, in: pane)
        t.task = Task {
            do {
                let session = l.factory.make()
                _ = try await session.connect()
                defer { session.cancel() }
                try await Publisher.publish(plan, to: folder, on: session, pool: l.pool, history: history, place: l.place) { phase, p in
                    Task { @MainActor in
                        guard t.state == .running else { return }
                        switch phase {
                        case .uploading: t.phase = "Uploading, out of sight"; t.update(p)
                        case .checking: t.phase = "Reading it back"; t.done = plan.bytes + p.bytes; t.connections = 0
                        case .switching: t.phase = "Switching over"; t.done = t.total
                        }
                    }
                }
                var note = "Online. Undo in Rewind brings the old version back"
                if removingOlder {
                    let old = try await Publisher.older(folder, on: session).dropFirst()
                    do { for e in old { try await session.delete(e, in: RemotePath.parent(folder)) } } catch { note = "Online, but an earlier version couldn’t be deleted" }
                }
                t.done = t.total; t.connections = 0; t.state = .done; t.phase = plan.replaces ? note : "Online"; finished(t)
            } catch {
                let cancelled = (error as? RemoteError)?.reason == .cancelled || error is CancellationError
                t.connections = 0; t.state = cancelled ? .cancelled : .failed(error.localizedDescription); t.phase = cancelled ? "Cancelled, nothing changed" : "Failed"
            }
            for p in [left, right] where p.live === l && !p.isBusy { await p.reload() }
        }
    }

    // MARK: Rewind

    func undo(_ c: Change, in pane: Pane) async {
        guard let spot = pane.spot else { return }
        await undo(c, at: spot, showing: pane)
    }
    private func undo(_ c: Change, at spot: Spot, showing pane: Pane) async {
        func attempt(force: Bool, limit: Int64?) async throws {
            try await Recorder.undo(c, on: spot.session, history: history, limit: limit, force: force, move: mover(spot.live, nil))
        }
        pane.isBusy = true
        defer { pane.isBusy = false }
        do {
            do { try await attempt(force: false, limit: undoLimit) } catch let e as UndoConflict {
                guard await Dialogs.choose("Someone changed this since", "\(e.localizedDescription).\n\nUndoing anyway replaces the newer version. That can itself be undone.", ["Cancel", "Undo Anyway"], critical: true) == 1 else { return }
                try await attempt(force: true, limit: undoLimit)
            }
        } catch is TooLargeToUndo { Dialogs.show("Too large to undo safely", "Reversing this would replace more than Rewind keeps for one change. Raise the limit in Preferences and try again.") }
        catch { pane.error = error.localizedDescription }
        if pane.place == spot.place { await pane.reload() }
    }
    /// Newest first: everything that has to be reversed to get back to before `c`.
    func rollback(to c: Change, in pane: Pane) async {
        guard let spot = pane.spot else { return }
        let list = pane.timeline.filter { $0.date >= c.date }.reversed()
        if let stuck = list.first(where: { $0.irreversible != nil }) { return Dialogs.show("Can’t go back that far", "“\(stuck.title)” was made without keeping old versions.") }
        guard await Dialogs.choose("Go back to before “\(c.title)”?", "\(list.count) change\(list.count == 1 ? "" : "s") on \(pane.title) will be reversed. You can redo \(list.count == 1 ? "it" : "them").", ["Go Back", "Cancel"]) == 0 else { return }
        for change in Array(list) {
            await undo(change, at: spot, showing: pane)
            if history.all(place: spot.place).first(where: { $0.id == change.id })?.undone != true { break }
        }
        pane.scrub = nil
    }
}

/// Where a change is made. Kept for as long as it takes, so that showing something else meanwhile can't redirect it.
struct Spot { let session: RemoteSession, place: String, live: LiveServer?, title: String }

/// One side of the window: this Mac or a server.
@MainActor @Observable
final class Pane: Identifiable {
    enum Where { case nowhere, mac, server(LiveServer) }
    @ObservationIgnored weak var app: AppModel!
    private(set) var location = Where.nowhere
    private(set) var path = "/"
    private(set) var entries: [RemoteEntry] = []
    var selection = Set<String>()
    var isBusy = false
    var error: String?
    /// Good news, shown for a moment.
    private(set) var notice: String?
    var showsHidden = Prefs.bool(Prefs.showsHidden, false)
    /// The point on the timeline being looked at; nil is now.
    var scrub: UUID?
    private(set) var panel: Panel?
    var panelHeight: CGFloat = 200
    @ObservationIgnored private let mac = LocalSession()
    @ObservationIgnored private var back: [String] = []
    @ObservationIgnored private var generation = 0

    var live: LiveServer? { if case .server(let l) = location { l } else { nil } }
    var isOpen: Bool { if case .nowhere = location { false } else { true } }
    var session: RemoteSession? { switch location { case .nowhere: nil; case .mac: mac; case .server(let l): l.session } }
    var place: String { live?.place ?? AppModel.macPlace }
    var title: String { switch location { case .nowhere: "Connections"; case .mac: "This Mac"; case .server(let l): l.server.title } }
    var spot: Spot? { session.map { Spot(session: $0, place: place, live: live, title: title) } }
    var canGoBack: Bool { !back.isEmpty }

    /// Changes that are in effect, oldest first.
    var timeline: [Change] {
        _ = app.historyVersion
        return app.history.all(place: place).filter { !$0.undone && ($0.undoOf == nil) }
    }
    struct Row: Identifiable { var entry: RemoteEntry; var ghost = History.Ghost.unchanged; var id: String { entry.name } }
    var rows: [Row] {
        var list = entries.map { Row(entry: $0) }
        let t = timeline
        if let scrub, let i = t.firstIndex(where: { $0.id == scrub }) {
            list = app.history.past(entries, directory: path, undoing: t[i...].reversed()).map { Row(entry: $0.entry, ghost: $0.ghost) }
        }
        return showsHidden ? list : list.filter { !$0.entry.name.hasPrefix(".") }
    }
    var selected: [RemoteEntry] { scrub == nil ? entries.filter { selection.contains($0.name) } : [] }

    func toggle(_ p: Panel) { show(panel == p ? nil : p) }
    func show(_ p: Panel?) {
        panel = p
        if p != .rewind { scrub = nil }   // the way back to now is in that panel
    }

    func say(_ text: String) { notice = text; Task { try? await Task.sleep(for: .seconds(6)); if notice == text { notice = nil } } }

    /// Goes straight to a folder on a connected server, or on this Mac.
    func visit(_ l: LiveServer?, _ folder: String) async {
        let isSame = isOpen && live === l
        if !isSame { location = l.map { .server($0) } ?? .mac; back = []; entries = []; path = folder; scrub = nil }
        await go(folder, remember: isSame)
    }
    /// A link to a file that stops working by itself, put on the clipboard.
    func copyLink(_ e: RemoteEntry, seconds: Int) async {
        guard let s = session as? LinkingSession else { return }
        do {
            let url = try await s.link(RemotePath.join(path, e.name), seconds: seconds)
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url.absoluteString, forType: .string)
            say("Link copied. Anyone who has it can download “\(e.name)” until \(Date().addingTimeInterval(Double(seconds)).formatted(date: .abbreviated, time: .shortened)).")
        } catch { self.error = error.localizedDescription }
    }

    func openMac() { location = .mac; back = []; Task { await go(Prefs.firstFolder, remember: false) } }
    func open(_ s: Server) async {
        isBusy = true; error = nil
        defer { isBusy = false }
        do {
            guard let l = try await app.connect(s) else { return }
            location = .server(l); back = []; entries = []; scrub = nil; app.active = self
            app.remember(s, on: self)
            await go(l.home, remember: false)
        } catch { self.error = error.localizedDescription }
    }
    func reset() { location = .nowhere; entries = []; back = []; selection = []; error = nil; scrub = nil }

    func go(_ to: String, remember: Bool = true) async {
        guard let session else { return }
        generation += 1
        let mine = generation, old = path
        isBusy = true; error = nil
        do {
            let list = try await session.list(to)
            guard mine == generation else { return }
            if remember, old != to { back.append(old) }
            path = to; entries = list; selection = []; if old != to { scrub = nil }
        } catch { if mine == generation { self.error = error.localizedDescription } }
        if mine == generation { isBusy = false }
    }
    func reload() async {
        let keep = selection
        await go(path, remember: false)
        selection = keep.intersection(entries.map(\.name))
    }
    func goBack() async { if let p = back.popLast() { await go(p, remember: false) } }
    func activate(_ e: RemoteEntry) async {
        let full = RemotePath.join(path, e.name)
        switch e.kind {
        case .directory, .symlink: await go(full)
        case .file:
            if live == nil { NSWorkspace.shared.open(URL(fileURLWithPath: full)) }
            else if live?.isAntiTamper != true, UserDefaults.standard.string(forKey: Prefs.doubleClick) != "copy" { await app.auto.edit(e, in: self) }
            else if app.other(self).isOpen { app.copy([e], from: self, to: app.other(self)) }
        }
    }

    private func run(_ title: String, _ body: (Recorder) async throws -> Void) async {
        guard let spot else { return }
        isBusy = true; error = nil
        var message: String?
        do { try await app.change(title, in: spot, body) }
        catch let e as RemoteError where e.reason == .cancelled {} catch { message = error.localizedDescription }
        await reload()
        if let message { error = message }
    }
    func newFolder() async {
        let path = path, before = spot?.place
        guard let name = await Dialogs.ask("New folder", value: "New Folder", button: "Create"), valid(name), place == before else { return }
        if let live, live.isAntiTamper {
            do { try await live.session.makeDirectory(RemotePath.join(path, name)); await reload() } catch { self.error = error.localizedDescription }
            return
        }
        await run("New folder “\(name)”") { try await $0.makeDirectory(RemotePath.join(path, name)) }
    }
    func rename(_ e: RemoteEntry) async {
        let path = path, before = place
        guard let name = await Dialogs.ask("Rename “\(e.name)”", value: e.name, button: "Rename"), name != e.name, valid(name), place == before else { return }
        await run("Rename “\(e.name)” to “\(name)”") { try await $0.rename(RemotePath.join(path, e.name), to: RemotePath.join(path, name)) }
    }
    func delete(_ list: [RemoteEntry]) async {
        guard !list.isEmpty else { return }
        let path = path, before = place
        let what = list.count == 1 ? "“\(list[0].name)”" : "\(list.count) items"
        guard await Dialogs.choose("Delete \(what)?", live == nil ? "They move to the Trash." : "Removed from \(title). You can undo this with Rewind.", ["Delete", "Cancel"]) == 0, place == before else { return }
        await run("Delete \(what)") { r in for e in list { try await r.delete(e, in: path) } }
    }
    private func valid(_ name: String) -> Bool {
        let ok = !name.isEmpty && name != "." && name != ".." && !name.contains("/")
        if !ok { error = "That name can’t be used." }
        return ok
    }
}
