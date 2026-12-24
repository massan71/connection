import CryptoKit
import Foundation

/// What a file, folder or link was like when it was looked at.
public struct Print: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case file, folder, link }
    public var kind: Kind, size: Int64?, modified: Date?, sha: String?
    init(_ e: RemoteEntry, sha: String? = nil) {
        kind = switch e.kind { case .file: .file; case .directory: .folder; case .symlink: .link }
        size = kind == .file ? e.size : nil; modified = kind == .file ? e.modified : nil; self.sha = sha
    }
    init(own m: Change.Mark?, sha: String? = nil) { kind = .file; size = m?.size; modified = m?.modified; self.sha = sha }
    fileprivate static let folder = Print(RemoteEntry(name: "", kind: .directory))
    fileprivate var mark: Change.Mark { .init(size: size, modified: modified) }
    fileprivate func isSame(as other: Print) -> Bool {
        guard kind == other.kind else { return false }
        if kind != .file { return true }
        if let sha, let theirs = other.sha { return sha == theirs }
        return mark.matches(other.mark)
    }
}

public struct Finding: Codable, Identifiable, Equatable, Sendable {
    public enum What: String, Codable, Sendable { case added, changed, removed, custody }
    public var path: String, what: What, was: Print?, now: Print?, seen: Date
    public var id: String { what.rawValue + path }
}

/// A folder on a server that's checked again and again against what it was like when watching began.
public struct Watch: Codable, Identifiable, Sendable {
    public var id = UUID()
    public var server: UUID, place: String, folder: String
    public var minutes: Int
    /// Read every file each time, rather than only those whose size or date changed.
    public var readsAll: Bool
    public var isPaused = false
    public private(set) var baseline: [String: Print] = [:]
    /// Changes made with this app that the baseline already includes.
    private var applied = Set<UUID>()
    private var accepted = Set<String>()
    public private(set) var findings: [Finding] = []
    /// Couldn't be read in the last check.
    public private(set) var unread: [String] = []
    public private(set) var checked: Date?
    /// Why the last attempt failed, if it did.
    public var problem: String?
    public var files: Int { baseline.filter { $0.value.kind == .file && inScope($0.key) }.count }

    public init(server: UUID, place: String, folder: String, minutes: Int, readsAll: Bool) {
        self.server = server; self.place = place; self.folder = RemotePath.normalize(folder); self.minutes = minutes; self.readsAll = readsAll
    }
    private func inScope(_ p: String) -> Bool { folder == "/" ? p != "/" : p.hasPrefix(folder + "/") }

    /// The starting point. Changes still under way are left for the first check.
    public mutating func begin(_ scan: Watchtower.Scan, _ changes: [Change]) {
        baseline = scan.prints; unread = scan.unread; checked = scan.began; findings = []; problem = nil
        applied = Set(changes.filter { Self.isSettled($0, scan.began) }.map(\.id))
    }

    private static func isSettled(_ c: Change, _ began: Date) -> Bool { c.finished.map { $0 < began } ?? (c.date < began.addingTimeInterval(-3_600)) }
    private enum Expected {
        case print(Print), own(Change.Mark?)
        var asPrint: Print { switch self { case .print(let p): p; case .own(let m): Print(own: m) } }
    }

    /// Compares a scan with the baseline plus your own changes since. Returns what wasn't known before.
    public mutating func review(_ scan: Watchtower.Scan, _ changes: [Change]) -> [Finding] {
        var expected = baseline.mapValues { Expected.print($0) }
        // Everything done with this app is replayed on what was there. Anything from the first unfinished change on waits for the next check.
        let fresh = changes.filter { !applied.contains($0.id) }, settled = Array(fresh.prefix { Self.isSettled($0, scan.began) })
        var waiting: [String] = []
        func below(_ p: String, _ top: String) -> Bool { p == top || p.hasPrefix(top + "/") }
        for (i, c) in fresh.enumerated() {
            for step in c.steps + (c.also ?? []) {
                guard i < settled.count else {
                    switch step {
                    case .created(let p, _, _), .replaced(let p, _, _), .deleted(let p, _, _): waiting.append(p)
                    case .renamed(let a, let b): waiting += [a, b]
                    }
                    continue
                }
                switch step {
                case .created(let p, true, _): expected[p] = .print(.folder)
                case .created(let p, false, let m), .replaced(let p, _, let m): expected[p] = c.prints?[p].map { .print(Print(own: m, sha: $0)) } ?? .own(m)
                case .deleted(let p, _, _): for k in expected.keys where below(k, p) { expected[k] = nil }
                case .renamed(let a, let b):
                    // Also keeps track of what's moved out of the watched folder, in case it's moved back.
                    let moved = expected.filter { below($0.key, a) }
                    for k in moved.keys { expected[k] = nil }
                    for (k, v) in moved { expected[b + k.dropFirst(a.count)] = v }
                }
            }
        }
        let unseen = scan.unread, seen = scan.prints
        var next: [String: Print] = [:], out: [Finding] = []
        for p in Set(expected.keys).union(seen.keys) {
            let e = expected[p], n = seen[p]
            guard inScope(p), !waiting.contains(where: { below(p, $0) }), !unseen.contains(where: { p.hasPrefix($0 + "/") }) else {
                if let e { next[p] = e.asPrint }
                continue
            }
            switch (e, n) {
            case (nil, let n?): out.append(Finding(path: p, what: .added, was: nil, now: n, seen: scan.began))
            case (let e?, nil): next[p] = e.asPrint; out.append(Finding(path: p, what: .removed, was: e.asPrint, now: nil, seen: scan.began))
            case (let e?, let n?):
                let good = switch e { case .print(let old): old.isSame(as: n); case .own(let m): n.kind == .file && m.map { $0.matches(n.mark) } == true }
                if good { var kept = n; if kept.sha == nil { kept.sha = e.asPrint.sha }; next[p] = kept }
                else { next[p] = e.asPrint; out.append(Finding(path: p, what: .changed, was: e.asPrint, now: n, seen: scan.began)) }
            case (nil, nil): break
            }
        }
        baseline = next; unread = unseen
        applied = applied.intersection(changes.map(\.id)).union(settled.map(\.id))
        return settle(out, scan.began)
    }

    /// An Anti-Tamper folder keeps its own log, so that's what is checked there.
    public mutating func review(_ r: CustodyReport, at date: Date) -> [Finding] {
        let all: [(Finding.What, [String])] = [(.removed, r.missing), (.changed, r.altered), (.added, r.unlogged), (.custody, r.logProblems)]
        unread = []
        return settle(all.flatMap { what, paths in paths.map { Finding(path: $0, what: what, was: nil, now: nil, seen: date) } }.filter { !accepted.contains($0.id) }, date)
    }
    private mutating func settle(_ now: [Finding], _ date: Date) -> [Finding] {
        let old = Dictionary(findings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var news: [Finding] = []
        findings = now.map { f in
            if let o = old[f.id], o.now.map({ a in f.now.map { a.isSame(as: $0) } ?? false }) ?? (f.now == nil) { var f = f; f.seen = o.seen; return f }
            news.append(f); return f
        }.sorted { $0.path < $1.path }
        checked = date; problem = nil
        return news
    }

    /// Takes the findings as they were seen as the new normal. What has changed since is found again.
    public mutating func accept(_ list: [Finding]) {
        for f in list {
            if f.was == nil && f.now == nil { accepted.insert(f.id) } else { baseline[f.path] = f.now }
            findings.removeAll { $0.id == f.id }
        }
    }
}

public enum Watchtower {
    public struct Scan: Sendable {
        public var began = Date(), prints: [String: Print] = [:], unread: [String] = [], read: Int64 = 0
    }

    /// Looks at everything in `folder` and fingerprints the files (SHA-256). With `known`, files with the same size and date as then aren't read again.
    public static func scan(_ session: RemoteSession, _ folder: String, pool: FastAdapt, known: [String: Print] = [:],
                            progress: @escaping @Sendable (_ done: Int, _ of: Int) -> Void = { _, _ in }) async throws -> Scan {
        var out = Scan(), folders = [folder], jobs: [(path: String, entry: RemoteEntry)] = []
        while let f = folders.popLast() {
            try Task.checkCancellation()
            let list: [RemoteEntry]
            do { list = try await session.list(f) } catch let e as RemoteError where e.reason == .refused && f != folder { out.unread.append(f); continue }
            for e in list {
                let p = RemotePath.join(f, e.name)
                out.prints[p] = Print(e)
                if e.kind == .directory { folders.append(p) }
                // Documents that a service converts while downloading have no size, and no two downloads are alike.
                guard e.kind == .file, e.size != nil else { continue }
                if let k = known[p], k.sha != nil, k.modified != nil, e.modified != nil, k.mark.matches(.init(e)) { out.prints[p]?.sha = k.sha } else { jobs.append((p, e)) }
            }
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("connection-watch-\(UUID().uuidString)")
        do { try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) } catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
        defer { try? FileManager.default.removeItem(at: tmp) }
        // A few at a time, so that a large folder doesn't fill the disk.
        var i = 0
        while i < jobs.count {
            progress(i, jobs.count)
            var batch: [FileJob] = [], bytes: Int64 = 0
            while i < jobs.count, batch.count < 64, batch.isEmpty || bytes + (jobs[i].entry.size ?? 0) <= 256 << 20 {
                batch.append(FileJob(isUpload: false, remote: jobs[i].path, local: tmp.appendingPathComponent(String(i)), size: jobs[i].entry.size ?? 0))
                bytes += jobs[i].entry.size ?? 0; i += 1
            }
            do { try await pool.run(batch) } catch let failed as TransferFailures {
                if let e = failed.items.first(where: { $0.error.reason != .refused })?.error { throw e }
                out.unread += failed.items.map(\.job.remote)
            }
            for j in batch where FileManager.default.fileExists(atPath: j.local.path) {
                out.prints[j.remote]?.sha = Checksum.hex(try Checksum.hash(j.local, SHA256()))
                try? FileManager.default.removeItem(at: j.local)
            }
            out.read += bytes
        }
        progress(jobs.count, jobs.count)
        return out
    }
}
