import CryptoKit
import Foundation

/// One user action (an upload, a delete, a sync…) and what it takes to reverse it.
public struct Change: Codable, Identifiable, Sendable {
    public struct Mark: Codable, Equatable, Sendable {
        public var size: Int64?; public var modified: Date?
        init(size: Int64?, modified: Date?) { self.size = size; self.modified = modified }
        init(_ e: RemoteEntry) { size = e.size; modified = e.modified }
        func matches(_ other: Mark) -> Bool {
            if size != other.size { return false }
            guard let a = modified, let b = other.modified else { return true }
            return abs(a.timeIntervalSince(b)) <= 1
        }
    }
    public enum Step: Codable, Sendable {
        case created(path: String, folder: Bool, mark: Mark?)
        case replaced(path: String, backup: String, mark: Mark?)
        case deleted(path: String, folder: Bool, backup: String)
        case renamed(from: String, to: String)
    }
    public var id = UUID()
    public var date = Date()
    public var place: String          // which server
    public var title: String
    public var steps: [Step] = []
    public var undoOf: UUID?
    public var undone = false
    public var isRedo = false
    /// Why this can't be undone, if it can't.
    public var irreversible: String?
    /// Links inside deleted folders, which can't be recreated.
    public var lostLinks = 0
    /// How files that older changes made looked just before this change touched them, and after it renamed them.
    /// Undoing gives files new dates; with these, the older changes still recognise their own files.
    var before: [String: Mark]?, after: [String: Mark]?
    /// What else this change did, that undoing it doesn't need. Watchtower uses it to tell your changes from anyone else's.
    var also: [Step]?
    var finished: Date?
    /// What was uploaded, by fingerprint; only kept for places that are watched.
    var prints: [String: String]?
    public var canUndo: Bool { !undone && irreversible == nil && !steps.isEmpty }
}

/// The saved timeline. Old versions live on this Mac, never on the server.
public final class History: @unchecked Sendable {
    private let folder: URL
    private let lock = NSLock()
    private var changes: [Change] = []
    public var onChange: (@Sendable () -> Void)?
    /// Places where Watchtower needs to know exactly what you uploaded.
    public var watched: Set<String> { get { lock.withLock { watchedPlaces } } set { lock.withLock { watchedPlaces = newValue } } }
    private var watchedPlaces = Set<String>()

    public init(folder: URL) throws {
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? Data(contentsOf: index) {
            do { changes = try JSONDecoder().decode([Change].self, from: data) } catch {
                // Keep an unreadable timeline instead of overwriting it.
                try? FileManager.default.moveItem(at: index, to: folder.appendingPathComponent("index-damaged-\(Int(Date().timeIntervalSince1970)).json"))
            }
        }
    }
    private var index: URL { folder.appendingPathComponent("index.json") }

    /// Oldest first.
    public func all(place: String) -> [Change] { lock.withLock { changes.filter { $0.place == place } } }
    public func nextUndo(place: String) -> Change? { all(place: place).last { $0.undoOf == nil && !$0.undone && !$0.steps.isEmpty } }
    /// Only while nothing but redos has happened since the undo.
    public func nextRedo(place: String) -> Change? {
        guard let last = all(place: place).last(where: { !$0.undone && !$0.isRedo }), last.undoOf != nil, last.canUndo else { return nil }
        return last
    }

    func save(_ change: Change) throws {
        try lock.withLock {
            if let i = changes.firstIndex(where: { $0.id == change.id }) { changes[i] = change } else { changes.append(change) }
            try write()
        }
        onChange?()
    }
    func markUndone(_ id: UUID) throws {
        try lock.withLock {
            if let i = changes.firstIndex(where: { $0.id == id }) { changes[i].undone = true }
            try write()
        }
        onChange?()
    }
    /// Files whose later alteration would matter, because a change that can still be undone made them.
    func marked(place: String) -> Set<String> {
        var out = Set<String>()
        for c in all(place: place) where !c.undone {
            for step in c.steps {
                switch step { case .created(let p, false, _), .replaced(let p, _, _): out.insert(p); default: break }
            }
            c.after.map { out.formUnion($0.keys) }
        }
        return out
    }
    /// After `undone` was reversed: the last older change to touch each file learns its new date, if the file was still as that change left it.
    func refresh(_ files: [String: (old: Change.Mark, new: Change.Mark)], olderThan undone: Change) throws {
        guard !files.isEmpty else { return }
        try lock.withLock {
            guard let end = changes.firstIndex(where: { $0.id == undone.id }) else { return }
            var left = files
            for i in changes[..<end].indices.reversed() where changes[i].place == undone.place && !changes[i].undone && !left.isEmpty {
                var seen = Set((changes[i].before ?? [:]).keys)
                func renewed(_ path: String, _ mark: Change.Mark?) -> Change.Mark? {
                    seen.insert(path)
                    guard let f = left[path], let mark, mark.matches(f.old) else { return mark }
                    return f.new
                }
                for s in changes[i].steps.indices {
                    switch changes[i].steps[s] {
                    case .created(let p, false, let m): changes[i].steps[s] = .created(path: p, folder: false, mark: renewed(p, m))
                    case .replaced(let p, let b, let m): changes[i].steps[s] = .replaced(path: p, backup: b, mark: renewed(p, m))
                    default: break
                    }
                }
                for (p, m) in changes[i].after ?? [:] { changes[i].after?[p] = renewed(p, m) }
                left = left.filter { !seen.contains($0.key) }
            }
            try write()
        }
    }
    func discard(_ id: UUID) {
        lock.withLock { changes.removeAll { $0.id == id }; try? write() }
        try? FileManager.default.removeItem(at: backups(id))
        onChange?()
    }
    func backups(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString) }

    /// Drops the oldest changes past the age or total size limit.
    public func prune(olderThan age: TimeInterval = 30 * 86_400, maxBytes: Int64 = 5 << 30) {
        let list = lock.withLock { changes }
        var total: Int64 = 0
        for change in list.reversed() {
            total += Self.size(backups(change.id))
            if change.date.timeIntervalSinceNow < -age || total > maxBytes { discard(change.id) }
        }
    }
    public func clear() { for c in lock.withLock({ changes }) { discard(c.id) } }

    private func write() throws { try JSONEncoder().encode(changes).write(to: index, options: .atomic) }
    private static func size(_ url: URL) -> Int64 {
        let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        return (files?.allObjects as? [URL] ?? []).reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

/// Thrown before anything is touched, so the user can decide.
public struct TooLargeToUndo: Error, Sendable { public var bytes: Int64 }
public struct UndoConflict: LocalizedError, Sendable {
    public var paths: [String]
    public var errorDescription: String? {
        "Changed since then: \(paths.prefix(3).joined(separator: ", "))\(paths.count > 3 ? " and \(paths.count - 3) more" : "")"
    }
}

/// Makes changes on a server while recording how to reverse them. The old
/// version is always safely on disk, and in the timeline, before it is touched.
public final class Recorder: @unchecked Sendable {
    private let session: RemoteSession
    private let history: History
    private let limit: Int64?
    public typealias Move = @Sendable ([FileJob]) async throws -> Void
    private let move: Move
    private var change: Change
    private var listings: [String: [RemoteEntry]] = [:]
    private var backupNumber = 0
    private lazy var marked = history.marked(place: change.place)

    /// `limit`: most bytes to save for one change; nil skips backups, making the change permanent.
    /// `move` transfers a batch of files, normally over several connections, and throws if any failed.
    public init(_ session: RemoteSession, history: History, place: String, title: String, limit: Int64?, undoOf: UUID? = nil,
                move: Move? = nil) {
        self.session = session; self.history = history; self.limit = limit
        self.move = move ?? { jobs in
            for job in jobs {
                if job.isUpload { try await session.upload(job.local, to: job.remote) { _ in } }
                else { try await session.download(job.remote, to: job.local) { _ in } }
            }
        }
        change = Change(place: place, title: title, undoOf: undoOf)
        if limit == nil { change.irreversible = "No old version was kept" }
    }
    public var id: UUID { change.id }
    func prints(_ all: [String: String]) { change.prints = (change.prints ?? [:]).merging(all) { $1 } }
    func also(_ step: Change.Step) { change.also = (change.also ?? []) + [step] }

    private func entries(_ directory: String) async throws -> [RemoteEntry] {
        if let known = listings[directory] { return known }
        let fresh = try await session.list(directory)
        listings[directory] = fresh
        return fresh
    }
    private func entry(_ path: String) async throws -> RemoteEntry? {
        let name = (path as NSString).lastPathComponent
        return try await entries(RemotePath.parent(path)).first { $0.name == name }
    }
    private func note(_ path: String, _ new: RemoteEntry?) {
        let name = (path as NSString).lastPathComponent
        listings[RemotePath.parent(path)]?.removeAll { $0.name == name }
        if let new { listings[RemotePath.parent(path)]?.append(new) }
    }

    private static func relative(_ path: String, to parent: String) -> String? { path == parent ? "" : path.hasPrefix(parent + "/") ? String(path.dropFirst(parent.count)) : nil }
    /// Notes how the files at or below `path` look that older changes made, before they're touched.
    private func remember(_ path: String) async {
        for p in marked where Self.relative(p, to: path) != nil && change.before?[p] == nil {
            if let m = await mark(p) { change.before = change.before ?? [:]; change.before?[p] = m }
        }
    }

    /// Records the step first; takes it back if the server refused, since then nothing happened.
    private func perform(_ step: Change.Step, _ body: () async throws -> Void) async throws {
        change.steps.append(step)
        try history.save(change)
        do { try await body() } catch let error as RemoteError where error.reason == .refused {
            change.steps.removeLast()
            try history.save(change)
            throw error
        }
    }

    public func upload(_ local: URL, to path: String) async throws {
        let size = (try? local.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        try await upload([FileJob(isUpload: true, remote: path, local: local, size: size ?? 0)])
    }

    /// Saves every file about to be replaced, records all steps, then sends everything.
    public func upload(_ jobs: [FileJob]) async throws {
        var steps: [Change.Step] = [], backups: [FileJob] = []
        var bytes = saved
        for job in jobs {
            guard let old = try await entry(job.remote) else {
                steps.append(.created(path: job.remote, folder: false, mark: nil)); continue
            }
            guard old.kind != .directory else { throw RemoteError(reason: .refused, message: "“\(old.name)” is a folder there, not a file.") }
            guard limit != nil else { also(.replaced(path: job.remote, backup: "", mark: nil)); continue }
            if marked.contains(job.remote), change.before?[job.remote] == nil { change.before = change.before ?? [:]; change.before?[job.remote] = .init(old) }
            let name = newBackupName()
            bytes += old.size ?? 0
            backups.append(FileJob(isUpload: false, remote: job.remote, local: try backupURL(name), size: old.size ?? 0))
            steps.append(.replaced(path: job.remote, backup: name, mark: nil))
        }
        if let limit, bytes > limit { throw TooLargeToUndo(bytes: bytes) }
        if !backups.isEmpty { try await move(backups) }
        saved = bytes
        if history.watched.contains(change.place) {
            var all: [String: String] = [:]
            for job in jobs { all[job.remote] = Checksum.hex(try Checksum.hash(job.local, SHA256())) }
            prints(all)
        }
        // From here on a failure may leave a mix of old and new files; the recorded steps cover both.
        change.steps += steps
        try history.save(change)
        for job in jobs { note(job.remote, RemoteEntry(name: (job.remote as NSString).lastPathComponent, kind: .file)) }
        try await move(jobs)
    }

    public func makeDirectory(_ path: String) async throws {
        try await perform(.created(path: path, folder: true, mark: nil)) { try await session.makeDirectory(path) }
        note(path, RemoteEntry(name: (path as NSString).lastPathComponent, kind: .directory))
        listings[path] = []
    }
    public func ensureDirectory(_ path: String) async throws {
        if let old = try await entry(path) {
            if old.kind == .file { throw RemoteError(reason: .refused, message: "“\(old.name)” is a file there, not a folder.") }
            return
        }
        try await makeDirectory(path)
    }

    /// Never replaces anything.
    public func rename(_ from: String, to: String) async throws {
        listings[RemotePath.parent(to)] = nil
        let old = try await entry(from), target = try await entry(to)
        if let target, target.name != old?.name || RemotePath.parent(from) != RemotePath.parent(to) {
            throw RemoteError(reason: .refused, message: "“\(target.name)” already exists.")
        }
        await remember(from)
        for (p, m) in change.before ?? [:] { if let rest = Self.relative(p, to: from) { change.after = change.after ?? [:]; change.after?[to + rest] = m } }
        try await perform(.renamed(from: from, to: to)) { try await session.rename(from, to: to) }
        listings = [:]
    }

    public func delete(_ entry: RemoteEntry, in directory: String) async throws {
        let path = RemotePath.join(directory, entry.name)
        guard limit != nil else {
            also(.deleted(path: path, folder: entry.kind == .directory, backup: ""))
            try history.save(change)
            try await session.delete(entry, in: directory)
            return note(path, nil)
        }
        if entry.kind == .symlink {
            change.lostLinks += 1
            also(.deleted(path: path, folder: false, backup: ""))
            try history.save(change)
            try await session.delete(entry, in: directory)
            return note(path, nil)
        }
        await remember(path)
        let backup: String
        if entry.kind == .directory {
            try await check(path)
            backup = newBackupName()
            var files: [FileJob] = []
            try await planTree(path, to: backupURL(backup), &files)
            try await move(files)
        } else { backup = try await save(path, entry) }
        // A folder delete can fail halfway, so its step stays recorded either way.
        change.steps.append(.deleted(path: path, folder: entry.kind == .directory, backup: backup))
        try history.save(change)
        try await session.delete(entry, in: directory)
        note(path, nil)
        listings = listings.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
    }

    /// Remembers how things look now, so undo can tell if someone changed them later.
    @discardableResult
    public func finish() async throws -> Change {
        listings = [:]
        for i in change.steps.indices { change.steps[i] = await marked(change.steps[i]) }
        if let more = change.also { change.also = []; for step in more { change.also?.append(await marked(step)) } }
        for p in (change.after ?? [:]).keys { change.after?[p] = await mark(p) }
        change.finished = Date()
        if change.steps.isEmpty && change.irreversible == nil && change.lostLinks == 0 { history.discard(change.id) } else { try history.save(change) }
        return change
    }
    private func marked(_ step: Change.Step) async -> Change.Step {
        switch step {
        case .created(let path, false, _): .created(path: path, folder: false, mark: await mark(path))
        case .replaced(let path, let backup, _): .replaced(path: path, backup: backup, mark: await mark(path))
        default: step
        }
    }
    private func mark(_ path: String) async -> Change.Mark? {
        (try? await entry(path)).flatMap { $0 }.map { Change.Mark($0) }
    }

    // MARK: Saving old versions

    private var saved: Int64 = 0
    private func newBackupName() -> String { backupNumber += 1; return String(backupNumber) }
    private func backupURL(_ name: String) throws -> URL {
        let folder = history.backups(change.id)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
        return folder.appendingPathComponent(name)
    }
    private func save(_ path: String, _ entry: RemoteEntry) async throws -> String {
        if let limit, saved + (entry.size ?? 0) > limit { throw TooLargeToUndo(bytes: saved + (entry.size ?? 0)) }
        let name = newBackupName()
        try await move([FileJob(isUpload: false, remote: path, local: try backupURL(name), size: entry.size ?? 0)])
        saved += entry.size ?? 0
        return name
    }
    private func check(_ path: String) async throws {
        var bytes = saved, folders = [path]
        while let folder = folders.popLast() {
            for e in try await entries(folder) {
                bytes += e.size ?? 0
                if e.kind == .directory { folders.append(RemotePath.join(folder, e.name)) }
            }
        }
        if let limit, bytes > limit { throw TooLargeToUndo(bytes: bytes) }
        saved = bytes
    }
    private func planTree(_ path: String, to local: URL, _ files: inout [FileJob]) async throws {
        do { try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false) }
        catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
        for e in try await entries(path) {
            let from = RemotePath.join(path, e.name), to = local.appendingPathComponent(e.name)
            switch e.kind {
            case .directory: try await planTree(from, to: to, &files)
            case .file: files.append(FileJob(isUpload: false, remote: from, local: to, size: e.size ?? 0))
            case .symlink: change.lostLinks += 1
            }
        }
    }

    // MARK: Undo

    /// Reverses `target`. The reversal is recorded like any other change, which is what makes redo work.
    /// Checks everything first and throws `UndoConflict` before touching anything, unless `force` is set.
    @discardableResult
    public static func undo(_ target: Change, on session: RemoteSession, history: History, limit: Int64?, force: Bool = false,
                            move: Move? = nil) async throws -> Change {
        guard target.canUndo else { throw RemoteError(reason: .refused, message: target.irreversible ?? "This can’t be undone.") }
        let title = target.undoOf == nil ? "Undo \(target.title)" : target.title.replacingOccurrences(of: "Undo ", with: "", options: .anchored)
        let r = Recorder(session, history: history, place: target.place, title: title, limit: limit,
                         undoOf: target.undoOf == nil ? target.id : nil, move: move)
        r.change.isRedo = target.undoOf != nil
        let steps = Array(target.steps.reversed())
        if !force {
            let conflicts = await r.conflicts(steps)
            guard conflicts.isEmpty else { throw UndoConflict(paths: conflicts) }
        }
        // A renamed file may have been edited by someone else since; then what comes back isn't what older changes knew.
        var edited = Set<String>()
        for case .renamed(let from, let to) in steps {
            for p in (target.before ?? [:]).keys {
                guard let rest = relative(p, to: from) else { continue }
                if let then = target.after?[to + rest], let now = await r.mark(to + rest), then.matches(now) { continue }
                edited.insert(p)
            }
        }
        let backups = history.backups(target.id)
        do {
            var uploads: [FileJob] = []   // sent together, over several connections
            for step in steps {
                switch step {
                case .created(let path, let folder, _):
                    guard let e = try await r.entry(path) else { continue }
                    // Anything still inside was put there later by someone else, so the folder stays.
                    if folder, try await !r.entries(path).isEmpty { continue }
                    try await r.delete(e, in: RemotePath.parent(path))
                case .replaced(let path, let backup, _):
                    uploads.append(Self.job(backups.appendingPathComponent(backup), path))
                case .deleted(let path, let folder, let backup):
                    let source = backups.appendingPathComponent(backup)
                    if folder { try await r.restore(source, to: path, &uploads) } else { uploads.append(Self.job(source, path)) }
                case .renamed(let from, let to):
                    if !uploads.isEmpty { try await r.upload(uploads); uploads = [] }
                    try await r.rename(to, to: from)
                }
            }
            if !uploads.isEmpty { try await r.upload(uploads) }
        } catch { _ = try? await r.finish(); throw error }
        let result = try await r.finish()
        var renewed: [String: (old: Change.Mark, new: Change.Mark)] = [:]
        for (p, old) in target.before ?? [:] where !edited.contains(p) {
            if let new = await r.mark(p), new.size == old.size { renewed[p] = (old, new) }
        }
        try history.refresh(renewed, olderThan: target)
        try history.markUndone(target.id)
        return result
    }

    private static func job(_ local: URL, _ path: String) -> FileJob {
        FileJob(isUpload: true, remote: path, local: local, size: Int64((try? local.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
    }
    private func restore(_ local: URL, to path: String, _ uploads: inout [FileJob]) async throws {
        try await ensureDirectory(path)
        for url in try FileManager.default.contentsOfDirectory(at: local, includingPropertiesForKeys: [.isDirectoryKey]) {
            let to = RemotePath.join(path, url.lastPathComponent)
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { try await restore(url, to: to, &uploads) }
            else { uploads.append(Self.job(url, to)) }
        }
    }

    private func conflicts(_ steps: [Change.Step]) async -> [String] {
        func now(_ path: String) async -> RemoteEntry? { (try? await entry(path)).flatMap { $0 } }
        func same(_ mark: Change.Mark?, _ e: RemoteEntry?) -> Bool {
            guard let mark, let e else { return mark == nil && e == nil }
            return mark.matches(.init(e))
        }
        var found: [String] = [], vacated = Set<String>()   // names that an earlier step of this undo frees again
        for step in steps {
            switch step {
            case .created(let path, false, let mark), .replaced(let path, _, let mark):
                let e = await now(path)
                if case .created = step, e == nil { continue }   // already gone: nothing to do
                if !same(mark, e) { found.append(path) }
            case .deleted(let path, _, _): if await now(path) != nil { found.append(path) }
            case .renamed(let from, let to):
                if await now(to) == nil { found.append(to) } else if await now(from) != nil, from.lowercased() != to.lowercased(), !vacated.contains(from) { found.append(from) }
                vacated.insert(to)
            default: break
            }
        }
        return found
    }
}

extension History {
    public enum Ghost: Sendable { case unchanged, removedSince, differentSince }
    public struct PastEntry: Identifiable, Sendable {
        public var entry: RemoteEntry
        /// How it compares with today.
        public var ghost: Ghost
        public var id: String { entry.name }
    }

    /// What `directory` looked like before `undoing` (newest first), worked out from the timeline alone.
    public func past(_ now: [RemoteEntry], directory: String, undoing: [Change]) -> [PastEntry] {
        var all = Dictionary(now.map { ($0.name, PastEntry(entry: $0, ghost: .unchanged)) }, uniquingKeysWith: { a, _ in a })
        // The folder itself may have had another name back then.
        var dir = RemotePath.normalize(directory)
        func name(_ path: String) -> String? { RemotePath.parent(path) == dir && path != dir ? (path as NSString).lastPathComponent : nil }
        for change in undoing where change.irreversible == nil {
            for step in change.steps.reversed() {
                switch step {
                case .created(let path, _, _): if let n = name(path) { all[n] = nil }
                case .replaced(let path, let backup, _):
                    if let n = name(path) {
                        let size = (try? backups(change.id).appendingPathComponent(backup).resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                        all[n] = PastEntry(entry: RemoteEntry(name: n, kind: .file, size: size, modified: nil), ghost: .differentSince)
                    }
                case .deleted(let path, let folder, let backup):
                    let url = backups(change.id).appendingPathComponent(backup)
                    if let n = name(path) {
                        let size = folder ? nil : (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                        all[n] = PastEntry(entry: RemoteEntry(name: n, kind: folder ? .directory : .file, size: size, modified: nil), ghost: .removedSince)
                    }
                case .renamed(let from, let to):
                    if dir == to || dir.hasPrefix(to + "/") { dir = from + dir.dropFirst(to.count) }
                    if let n = name(to), var e = all.removeValue(forKey: n) {
                        if let old = name(from) { e.entry.name = old; e.ghost = .differentSince; all[old] = e }
                    } else if let old = name(from) {
                        all[old] = PastEntry(entry: RemoteEntry(name: old, kind: .file), ghost: .removedSince)
                    }
                }
            }
        }
        return Array(all.values)
    }
}
