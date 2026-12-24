import CryptoKit
import Foundation

/// Puts a whole folder online at once: it's uploaded next to the live one under a hidden name, read back and compared, and only then takes its place.
public enum Publisher {
    public struct Plan: Sendable {
        public var folders: [String] = [], files: [(path: String, local: URL, size: Int64)] = []
        /// On the server now, but not in the folder being published. They leave with the old version.
        public var leaving: [String] = []
        /// Links, .git and .DS_Store.
        public var skipped: [String] = []
        /// Is there something to replace?
        public var replaces = false
        public var bytes: Int64 { files.reduce(0) { $0 + $1.size } }
    }
    public enum Phase: Sendable { case uploading, checking, switching }

    public static func plan(_ local: URL, to live: String, on session: RemoteSession) async throws -> Plan {
        let live = RemotePath.normalize(live), name = (live as NSString).lastPathComponent
        guard live != "/" else { throw RemoteError(reason: .refused, message: "The top folder of a server can’t be switched. Choose the folder your website is in.") }
        var plan = Plan(), queue = [""]
        let mac = LocalSession()
        while let f = queue.popLast() {
            for e in try await mac.list(f.isEmpty ? local.path : local.appendingPathComponent(f).path) {
                let p = f.isEmpty ? e.name : f + "/" + e.name
                if e.name == ".DS_Store" { continue }
                if e.kind == .symlink || e.name == ".git" { plan.skipped.append(p); continue }
                if e.kind == .directory { plan.folders.append(p); queue.append(p) } else { plan.files.append((p, local.appendingPathComponent(p), e.size ?? 0)) }
            }
        }
        plan.folders.sort()
        guard !plan.files.isEmpty else { throw RemoteError(reason: .local, message: "There are no files in “\(local.lastPathComponent)”.") }
        guard let old = try await session.list(RemotePath.parent(live)).first(where: { $0.name == name }) else { return plan }
        guard old.kind != .file else { throw RemoteError(reason: .refused, message: "“\(name)” is a file on the server, not a folder.") }
        plan.replaces = true
        let mine = Set(plan.files.map(\.path)).union(plan.folders)
        queue = [""]
        while let f = queue.popLast() {
            for e in try await session.list(f.isEmpty ? live : live + "/" + f) {
                let p = f.isEmpty ? e.name : f + "/" + e.name
                if !mine.contains(p) { plan.leaving.append(p) } else if e.kind == .directory { queue.append(p) }
            }
        }
        plan.leaving.sort()
        return plan
    }

    /// The live folder isn't touched unless everything arrived intact. The switch is recorded in Rewind, so undoing it brings the old version back.
    @discardableResult
    public static func publish(_ plan: Plan, to live: String, on session: RemoteSession, pool: FastAdapt, history: History, place: String,
                               progress: @escaping @Sendable (Phase, TransferProgress) -> Void = { _, _ in }) async throws -> Change {
        let live = RemotePath.normalize(live), name = (live as NSString).lastPathComponent, parent = RemotePath.parent(live), now = stamp(Date())
        let staging = RemotePath.join(parent, ".\(name).new-\(now)"), before = RemotePath.join(parent, ".\(name).before-\(now)")
        guard ListingParser.isSafe(name) else { throw RemoteError(reason: .refused, message: "That folder’s name can’t be used.") }
        var want: [String: String] = [:]
        do {
            try await session.makeDirectory(staging)
            for f in plan.folders { try await session.makeDirectory(staging + "/" + f) }
            for f in plan.files { want[f.path] = Checksum.hex(try Checksum.hash(f.local, SHA256())) }
            try await pool.run(plan.files.map { FileJob(isUpload: true, remote: staging + "/" + $0.path, local: $0.local, size: $0.size) }) { progress(.uploading, $0) }
            // Every file is read back: what counts is what the server really has.
            let total = plan.files.count, bytes = plan.bytes
            let got = try await Watchtower.scan(session, staging, pool: pool) { done, _ in progress(.checking, TransferProgress(bytes: bytes * Int64(done) / Int64(max(1, total)), files: done, connections: 0)) }
            let files = got.prints.filter { $0.value.kind == .file }
            let bad = plan.files.filter { files[staging + "/" + $0.path]?.sha != want[$0.path] }.map(\.path)
            guard bad.isEmpty, files.count == plan.files.count else {
                throw RemoteError(reason: .refused, message: "\(bad.first.map { "“\($0)” arrived differently" + (bad.count > 1 ? ", and \(bad.count - 1) more" : "") } ?? "The server has files that weren’t sent"). The live folder wasn’t touched.")
            }
            try Task.checkCancellation()
        } catch {
            await remove(staging, session)
            throw error
        }
        progress(.switching, TransferProgress(bytes: plan.bytes, files: plan.files.count, connections: 0))
        let r = Recorder(session, history: history, place: place, title: "Publish “\(name)”", limit: .max)
        // From here on it isn't stopped halfway: an unfinished switch would leave the site offline.
        return try await Task { [want] in
            if plan.replaces {
                do { try await r.rename(live, to: before) } catch { _ = try? await r.finish(); await remove(staging, session); throw error }
            }
            do { try await r.rename(staging, to: live) } catch {
                if plan.replaces {
                    do { try await r.rename(before, to: live) } catch {
                        _ = try? await r.finish()
                        throw RemoteError(reason: .refused, message: "The switch stopped halfway: “\(name)” is offline. Its old version is in “\(before)” and the new one in “\(staging)”. Rename one of them to “\(name)”.")
                    }
                }
                _ = try? await r.finish(); await remove(staging, session)
                throw error
            }
            for f in plan.folders { r.also(.created(path: live + "/" + f, folder: true, mark: nil)) }
            for f in plan.files { r.also(.created(path: live + "/" + f.path, folder: false, mark: nil)) }
            r.prints(Dictionary(uniqueKeysWithValues: want.map { (live + "/" + $0, $1) }))
            return try await r.finish()
        }.value
    }

    /// Versions this app set aside for `live`, newest first.
    public static func older(_ live: String, on session: RemoteSession) async throws -> [RemoteEntry] {
        let live = RemotePath.normalize(live), prefix = ".\((live as NSString).lastPathComponent).before-"
        return try await session.list(RemotePath.parent(live)).filter { $0.kind != .file && $0.name.hasPrefix(prefix) && date($0.name.dropFirst(prefix.count)) != nil }.sorted { $0.name > $1.name }
    }

    private static func remove(_ path: String, _ session: RemoteSession) async {
        // Also after a cancellation, which would otherwise stop the clean-up too.
        await Task { try? await session.delete(RemoteEntry(name: (path as NSString).lastPathComponent, kind: .directory), in: RemotePath.parent(path)) }.value
    }
    private static func formatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMdd-HHmmssSSS"
        return f
    }
    private static func stamp(_ d: Date) -> String { formatter().string(from: d) }
    static func date(_ s: Substring) -> Date? { formatter().date(from: String(s)) }
}
