import CryptoKit
import Foundation

/// A folder on this Mac and one on a server that are kept the same.
public struct LiveFolder: Codable, Identifiable, Sendable {
    /// How both sides were when they last agreed. Whatever differs from this has changed since, and shows on which side.
    public struct Pair: Codable, Sendable { var isFolder: Bool; var local: Stamp? = nil; var remote: Change.Mark? = nil }
    public enum Choice: String, Codable, Sendable { case mine, theirs, both }
    public var id = UUID()
    public var server: UUID, place: String, remote: String, local: String
    public var isOn = true
    public internal(set) var base: [String: Pair] = [:]
    public init(server: UUID, place: String, remote: String, local: String) { self.server = server; self.place = place; self.remote = RemotePath.normalize(remote); self.local = local }
}

/// What has to be done to make both sides the same again. Paths are relative to the two folders.
struct SyncPlan {
    struct Local { var isFolder: Bool, stamp: Stamp? }
    struct Remote { var path: String, isFolder: Bool, mark: Change.Mark, size: Int64? }
    var makeLocal: [String] = [], makeRemote: [String] = [], upload: [String] = [], download: [String] = []
    var trashLocal: [String] = [], deleteRemote: [String] = [], keepBoth: [String] = []
    var conflicts: [String] = [], mismatched: [String] = []
    /// Already the same: only to be written down.
    var adopt: [String] = [], forget: [String] = []
    var isEmpty: Bool { makeLocal.isEmpty && makeRemote.isEmpty && upload.isEmpty && download.isEmpty && trashLocal.isEmpty && deleteRemote.isEmpty && keepBoth.isEmpty }

    /// `skip`: paths, with everything below them, to leave alone for now.
    init(base: [String: LiveFolder.Pair], local: [String: Local], remote: [String: Remote], skip: Set<String>, choices: [String: LiveFolder.Choice]) {
        func parents(_ p: String) -> [String] { var out: [String] = [], q = p[...]; while let i = q.lastIndex(of: "/") { q = q[..<i]; out.append(String(q)) }; return out }
        var kept = Set<String>()     // folders that something still needs
        for s in skip { kept.formUnion(parents(s)); kept.insert(s) }
        var blocked = skip, goneThere: [String] = [], goneHere: [String] = []
        for p in Set(base.keys).union(local.keys).union(remote.keys).sorted() {
            let above = parents(p)
            if blocked.contains(p) || above.contains(where: blocked.contains) { continue }
            let l = local[p], r = remote[p], b = base[p]
            switch (l, r) {
            case (nil, nil): forget.append(p)
            case (let l?, let r?):
                if l.isFolder != r.isFolder { mismatched.append(p); blocked.insert(p); kept.formUnion(above); continue }
                if l.isFolder { if b == nil { adopt.append(p) }; continue }
                let here = b == nil || b!.isFolder || b!.local != l.stamp, there = b == nil || b!.isFolder || b!.remote.map { !$0.matches(r.mark) } ?? true
                switch (here, there) {
                case (false, false): break
                case (true, false): upload.append(p)
                case (false, true): download.append(p)
                case (true, true):
                    switch choices[p] { case .mine: upload.append(p); case .theirs: download.append(p); case .both: keepBoth.append(p); case nil: conflicts.append(p) }
                }
                kept.formUnion(above)
            case (let l?, nil):
                // Gone there: follow, unless it's new or was edited here since. An edit always wins over a deletion.
                if l.isFolder { if b?.isFolder == true { goneThere.append(p) } else { makeRemote.append(p) } }
                else if let b, !b.isFolder, b.local == l.stamp { trashLocal.append(p) } else { upload.append(p); kept.formUnion(above) }
            case (nil, let r?):
                if r.isFolder { if b?.isFolder == true { goneHere.append(p) } else { makeLocal.append(p) } }
                else if let b, !b.isFolder, b.remote?.matches(r.mark) == true { deleteRemote.append(p) } else { download.append(p); kept.formUnion(above) }
            }
        }
        for p in makeRemote + makeLocal { kept.formUnion(parents(p)) }
        // Contents first, folders after; and a folder only goes if everything in it does.
        for p in goneThere.reversed() { if kept.contains(p) { makeRemote.append(p) } else { trashLocal.append(p) } }
        for p in goneHere.reversed() { if kept.contains(p) { makeLocal.append(p) } else { deleteRemote.append(p) } }
        makeRemote.sort(); makeLocal.sort()
    }
}

/// Keeps one `LiveFolder` in step. Call `cycle` again and again.
public actor LiveFolderSync {
    public struct Report: Sendable {
        public var sent = 0, received = 0, removedThere = 0, removedHere = 0
        /// Changed on both sides since they last agreed.
        public var conflicts: [String] = []
        /// Left alone, and why.
        public var problems: [String] = []
        /// Set when so much disappeared at once that it may be a mistake; nothing was deleted.
        public var deletionsToConfirm: Int?
        /// Something is still being written, so look again soon.
        public var isUnsettled = false
        public init() {}
        public var didSomething: Bool { sent + received + removedThere + removedHere > 0 }
    }
    /// Makes changes on the server in a way that Rewind can undo.
    public typealias Changer = @Sendable (_ title: String, _ body: @Sendable (Recorder) async throws -> Void) async throws -> Void

    private let session: RemoteSession, pool: FastAdapt, change: Changer
    private let trash: @Sendable (URL) throws -> Void, save: @Sendable (LiveFolder) -> Void
    private var folder: LiveFolder
    private var before: [String: SyncPlan.Local]?
    private var choices: [String: LiveFolder.Choice] = [:], allowsDeletions = false
    private let root: URL

    public init(_ folder: LiveFolder, session: RemoteSession, pool: FastAdapt, change: @escaping Changer,
                trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }, save: @escaping @Sendable (LiveFolder) -> Void) {
        self.folder = folder; self.session = session; self.pool = pool; self.change = change; self.trash = trash; self.save = save
        root = URL(fileURLWithPath: folder.local, isDirectory: true)
    }
    public func resolve(_ path: String, _ choice: LiveFolder.Choice) { choices[path] = choice }
    public func allowDeletions() { allowsDeletions = true }

    /// Has anything on this Mac changed since the last round? Cheap, so it can be asked often.
    public func changedHere() throws -> Bool {
        let here = try look().items
        guard let before, before.count == here.count else { return true }
        return here.contains { p, l in before[p].map { $0.isFolder != l.isFolder || $0.stamp != l.stamp } ?? true }
    }

    // MARK: Looking

    /// Never synced: Finder's notes, version control, and files that apps are in the middle of saving.
    private static func isIgnored(_ n: String) -> Bool { [".DS_Store", ".git", "Icon\r"].contains(n) || n.hasPrefix(".connection-") || n.contains(".sb-") || n.hasPrefix("~$") }
    private static func matters(_ n: String) -> Bool { n == ".git" }   // ignored, but its folder mustn't be deleted

    private func look() throws -> (items: [String: SyncPlan.Local], skip: Set<String>) {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isFolder), isFolder.boolValue else { throw RemoteError(reason: .local, message: "“\(folder.local)” isn’t there. Is its disk connected?") }
        var out: [String: SyncPlan.Local] = [:], skip = Set<String>(), queue = [""]
        while let f = queue.popLast() {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(f).path) } catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
            for n in names {
                let p = f.isEmpty ? n : f + "/" + n
                if Self.isIgnored(n) { if Self.matters(n) { skip.insert(p) }; continue }
                var s = stat()
                guard lstat(root.appendingPathComponent(p).path, &s) == 0 else { continue }
                switch s.st_mode & S_IFMT {
                case S_IFDIR: out[p] = .init(isFolder: true, stamp: nil); queue.append(p)
                case S_IFREG: if let stamp = Stamp(root.appendingPathComponent(p)) { out[p] = .init(isFolder: false, stamp: stamp) }
                default: skip.insert(p)
                }
            }
        }
        return (out, skip)
    }
    private func lookThere() async throws -> (items: [String: SyncPlan.Remote], skip: Set<String>, problems: [String]) {
        var out: [String: SyncPlan.Remote] = [:], skip = Set<String>(), problems: [String] = [], queue = [("", folder.remote)]
        while let (f, full) = queue.popLast() {
            try Task.checkCancellation()
            let list: [RemoteEntry]
            do { list = try await session.list(full) } catch let e as RemoteError where e.reason == .refused && !f.isEmpty {
                skip.insert(f); problems.append("“\(f)” can’t be read on the server."); continue
            }
            // Most Macs see “A” and “a” as the same name, so one would replace the other.
            let twins = Dictionary(grouping: list, by: { $0.name.lowercased() }).filter { $0.value.count > 1 }
            for e in list {
                let p = f.isEmpty ? e.name : f + "/" + e.name, there = RemotePath.join(full, e.name)
                if Self.isIgnored(e.name) { if Self.matters(e.name) { skip.insert(p) }; continue }
                if twins[e.name.lowercased()] != nil { skip.insert(p); problems.append("“\(p)”: another item there has the same name in capital or small letters."); continue }
                switch e.kind {
                case .symlink: skip.insert(p)
                case .directory: out[p] = .init(path: there, isFolder: true, mark: .init(e), size: nil); queue.append((p, there))
                case .file:
                    if e.size == nil { skip.insert(p); problems.append("“\(p)” is an online document without a file of its own.") }
                    else { out[p] = .init(path: there, isFolder: false, mark: .init(e), size: e.size) }
                }
            }
        }
        return (out, skip, problems)
    }

    // MARK: One round

    public func cycle() async throws -> Report {
        var report = Report()
        let (here, skipHere) = try look(), earlier = before
        before = here
        var skip = skipHere
        // Something that's still changing waits until it has been the same twice.
        for (p, l) in here where !l.isFolder && folder.base[p]?.local != l.stamp && earlier?[p]?.stamp != l.stamp { skip.insert(p); report.isUnsettled = true }
        let (there, skipThere, problems) = try await lookThere()
        skip.formUnion(skipThere); report.problems = problems
        var plan = SyncPlan(base: folder.base, local: here, remote: there, skip: skip, choices: choices)
        report.problems += plan.mismatched.map { "“\($0)” is a file on one side and a folder on the other." }

        // Both sides new or changed, yet possibly identical: a first sync, or one that was interrupted.
        let tmp = root.appendingPathComponent(".connection-sync-\(UUID().uuidString)")   // on the same disk, so that files can be moved into place
        defer { try? FileManager.default.removeItem(at: tmp) }
        func makeTmp() throws { if !FileManager.default.fileExists(atPath: tmp.path) { do { try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) } catch { throw RemoteError(reason: .local, message: error.localizedDescription) } } }
        let alike = plan.conflicts.filter { there[$0]!.size == here[$0]!.stamp!.size }
        if !alike.isEmpty {
            try makeTmp()
            for (i, p) in alike.enumerated() {
                let copy = tmp.appendingPathComponent("same-\(i)")
                try await fetch([FileJob(isUpload: false, remote: there[p]!.path, local: copy, size: there[p]!.size ?? 0)])
                if try Checksum.hash(copy, SHA256()) == Checksum.hash(root.appendingPathComponent(p), SHA256()), Stamp(root.appendingPathComponent(p)) == here[p]!.stamp { plan.adopt.append(p); plan.conflicts.removeAll { $0 == p } }
                try? FileManager.default.removeItem(at: copy)
            }
        }
        report.conflicts = plan.conflicts
        for p in plan.adopt { folder.base[p] = .init(isFolder: here[p]!.isFolder, local: here[p]!.stamp, remote: there[p]!.isFolder ? nil : there[p]!.mark) }
        for p in plan.forget { folder.base[p] = nil }

        // An emptied folder or a half-mounted disk must not empty the other side too.
        let going = plan.trashLocal.count + plan.deleteRemote.count
        if !allowsDeletions, going >= 3, going * 4 > folder.base.count { report.deletionsToConfirm = going; plan.trashLocal = []; plan.deleteRemote = [] }
        allowsDeletions = false
        if !plan.adopt.isEmpty || !plan.forget.isEmpty { save(folder) }
        guard !plan.isEmpty else { return report }

        // Files that stay as two: this Mac's gets a new name, and is sent under it next time.
        for p in plan.keepBoth {
            let u = root.appendingPathComponent(p), ext = u.pathExtension, stem = u.deletingPathExtension().lastPathComponent
            var n = 1, to: URL
            repeat { to = u.deletingLastPathComponent().appendingPathComponent(stem + (n == 1 ? " (this Mac)" : " (this Mac \(n))") + (ext.isEmpty ? "" : "." + ext)); n += 1 } while FileManager.default.fileExists(atPath: to.path)
            do { try FileManager.default.moveItem(at: u, to: to) } catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
            choices[p] = nil; report.isUnsettled = true
        }
        for p in plan.makeLocal { try inPlace(p); do { try FileManager.default.createDirectory(at: root.appendingPathComponent(p), withIntermediateDirectories: true) } catch { throw RemoteError(reason: .local, message: error.localizedDescription) }; folder.base[p] = .init(isFolder: true) }

        var failure: Error?
        // 1. From the server
        let wanted = plan.download + plan.keepBoth
        if !wanted.isEmpty {
            try makeTmp()
            let jobs = wanted.enumerated().map { i, p in FileJob(isUpload: false, remote: there[p]!.path, local: tmp.appendingPathComponent(String(i)), size: there[p]!.size ?? 0) }
            do { try await fetch(jobs) } catch { failure = error }
            for (i, p) in wanted.enumerated() where FileManager.default.fileExists(atPath: jobs[i].local.path) {
                let to = root.appendingPathComponent(p), known = plan.keepBoth.contains(p) ? nil : here[p]?.stamp
                guard Stamp(to) == known, known != nil || !FileManager.default.fileExists(atPath: to.path) else { report.isUnsettled = true; continue }   // edited meanwhile: next round decides
                do {
                    try inPlace(p)
                    if known != nil { try trash(to) }
                    try FileManager.default.moveItem(at: jobs[i].local, to: to)
                } catch { failure = failure ?? error; continue }
                folder.base[p] = .init(isFolder: false, local: Stamp(to), remote: there[p]!.mark); choices[p] = nil; report.received += 1
            }
            save(folder)
        }

        // 2. To the server, as one change that Rewind can undo
        if !(plan.makeRemote.isEmpty && plan.upload.isEmpty && plan.deleteRemote.isEmpty) {
            var paths = there.mapValues(\.path)
            func remote(_ p: String) -> String {
                if let known = paths[p] { return known }
                let u = p as NSString, up = u.deletingLastPathComponent
                let made = RemotePath.join(up.isEmpty ? folder.remote : remote(up), u.lastPathComponent.precomposedStringWithCanonicalMapping)
                paths[p] = made
                return made
            }
            let folders = plan.makeRemote.map { ($0, remote($0)) }
            let uploads = plan.upload.map { p in (p, FileJob(isUpload: true, remote: remote(p), local: root.appendingPathComponent(p), size: here[p]!.stamp!.size)) }
            let deletions = plan.deleteRemote.map { p in there[p]! }
            let n = folders.count + uploads.count + deletions.count, only = plan.upload.first ?? plan.deleteRemote.first ?? plan.makeRemote[0]
            do {
                try await change(n == 1 ? "Live Folder: “\((only as NSString).lastPathComponent)”" : "Live Folder: \(n) items") { r in
                    for (_, f) in folders { try await r.ensureDirectory(f) }
                    if !uploads.isEmpty { try await r.upload(uploads.map(\.1)) }
                    for d in deletions { try await r.delete(RemoteEntry(name: (d.path as NSString).lastPathComponent, kind: d.isFolder ? .directory : .file, size: d.size, modified: d.mark.modified), in: RemotePath.parent(d.path)) }
                }
                for (p, _) in folders { folder.base[p] = .init(isFolder: true) }
                for p in plan.deleteRemote { folder.base[p] = nil }
                report.removedThere = deletions.count
                var lists: [String: [String: RemoteEntry]] = [:]
                for (p, job) in uploads {
                    let up = RemotePath.parent(job.remote)
                    if lists[up] == nil { lists[up] = Dictionary(try await session.list(up).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a }) }
                    // A size that doesn't fit means the file changed on one side just now; the next round looks again.
                    if let e = lists[up]?[(job.remote as NSString).lastPathComponent], e.size == job.size { folder.base[p] = .init(isFolder: false, local: here[p]!.stamp, remote: .init(e)); choices[p] = nil }
                    report.sent += 1
                }
            } catch { failure = failure ?? error }
            save(folder)
        }

        // 3. What was deleted on the server goes to the Trash here
        for p in plan.trashLocal {
            let u = root.appendingPathComponent(p)
            if here[p]!.isFolder {
                guard let left = try? FileManager.default.contentsOfDirectory(atPath: u.path), left.allSatisfy(Self.isIgnored) else { report.isUnsettled = true; continue }
            } else if Stamp(u) != here[p]!.stamp { report.isUnsettled = true; continue }
            do { try inPlace(p); try trash(u); folder.base[p] = nil; report.removedHere += 1 } catch { failure = failure ?? error }
        }
        save(folder)
        if let failure { throw failure }
        return report
    }

    private func fetch(_ jobs: [FileJob]) async throws { try await pool.run(jobs) }
    /// Nothing is written through a link that leads out of the folder.
    private func inPlace(_ p: String) throws {
        var u = root
        for part in p.split(separator: "/").dropLast() {
            u.appendPathComponent(String(part))
            var s = stat()
            if lstat(u.path, &s) == 0, s.st_mode & S_IFMT != S_IFDIR { throw RemoteError(reason: .local, message: "“\(u.lastPathComponent)” isn’t a folder any more.") }
        }
    }
}
