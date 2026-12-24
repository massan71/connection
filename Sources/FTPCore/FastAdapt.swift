import Foundation

public struct FileJob: Sendable {
    public var isUpload: Bool
    public var remote: String
    public var local: URL
    public var size: Int64
    public init(isUpload: Bool, remote: String, local: URL, size: Int64) {
        self.isUpload = isUpload; self.remote = remote; self.local = local; self.size = size
    }
}

/// A server on which one file can be moved in independent pieces.
public protocol SegmentedSession: RemoteSession {
    func downloadSegment(_ path: String, _ range: Range<Int64>, into fd: Int32, progress: @escaping @Sendable (Int64) -> Void) async throws
    func beginSegments(_ path: String) async throws -> String
    func uploadSegment(_ local: URL, _ range: Range<Int64>, number: Int, to path: String, token: String,
                       progress: @escaping @Sendable (Int64) -> Void) async throws -> String
    func finishSegments(_ path: String, token: String, tags: [String]) async throws
    func abortSegments(_ path: String, token: String) async
}

public struct TransferProgress: Sendable {
    public var bytes: Int64
    public var files: Int
    public var connections: Int
    public init(bytes: Int64, files: Int, connections: Int) { self.bytes = bytes; self.files = files; self.connections = connections }
}

public struct TransferFailures: LocalizedError, Sendable {
    public var items: [(job: FileJob, error: RemoteError)]
    public var errorDescription: String? {
        let first = items[0].error.message
        return items.count == 1 ? first : "\(items.count) files failed. First: \(first)"
    }
}

/// Moves files to and from one server over as many connections as actually help.
///
/// It starts with one, adds more while total speed keeps rising, drops back when
/// it doesn't, and treats a refused extra login as the server's limit.
public actor FastAdapt {
    private static let segmentThreshold: Int64 = 48 << 20
    private static let segmentSize: Int64 = 16 << 20
    private static let window = 1.0            // seconds per speed measurement
    private static let fileCredit = 65_536.0   // a small file costs round trips, not bytes

    private let make: @Sendable () -> RemoteSession
    private let onLearn: @Sendable (Int) -> Void
    private var limit: Int
    private var learned: Int?

    private var batches: [Batch] = []
    private var turn = 0
    private var idle: [RemoteSession] = []
    private var workers = 0, connected = 0
    private var target = 1
    private var serverLimit = Int.max
    private var controller: Task<Void, Never>?
    private let moved = Counter()

    /// `learned`: what worked best last time. `onLearn` reports a new best.
    public init(limit: Int, learned: Int?, make: @escaping @Sendable () -> RemoteSession, onLearn: @escaping @Sendable (Int) -> Void = { _ in }) {
        self.limit = max(1, limit); self.learned = learned; self.make = make; self.onLearn = onLearn
    }

    public func setLimit(_ n: Int) { limit = max(1, n); target = min(target, limit) }
    public func close() { idle.forEach { $0.cancel() }; idle = [] }
    private var ceiling: Int { min(limit, serverLimit) }

    /// Returns when every file is done. Throws `TransferFailures` if some failed; the others still complete.
    public func run(_ jobs: [FileJob], progress: @escaping @Sendable (TransferProgress) -> Void = { _ in }) async throws {
        guard !jobs.isEmpty else { return }
        let batch = Batch(jobs.map { Unit(job: $0) }, progress)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { c in
                batch.continuation = c
                batches.append(batch)
                if workers == 0 { target = 1 }
                staff()
                if controller == nil { controller = Task { await self.control() } }
            }
        } onCancel: { Task { await self.cancel(batch) } }
    }

    // MARK: Work

    private final class Unit {
        let job: FileJob
        var tries = 0
        var split: Split?
        var index = 0
        init(job: FileJob) { self.job = job }
    }
    /// One large file being moved in pieces.
    private final class Split {
        var ranges: [Range<Int64>] = []
        var token = "", tags: [String] = []
        var left = 0, failed = false
        var part: URL?, fd: Int32 = -1
    }
    private final class Batch {
        var pending: [Unit]
        var active = 0, files = 0, cancelled = false
        var sessions: [ObjectIdentifier: RemoteSession] = [:]
        var failures: [(job: FileJob, error: RemoteError)] = []
        var continuation: CheckedContinuation<Void, Error>?
        let bytes = Counter()
        let progress: @Sendable (TransferProgress) -> Void
        init(_ units: [Unit], _ p: @escaping @Sendable (TransferProgress) -> Void) { pending = units.reversed(); progress = p }
    }
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n: Int64 = 0
        var value: Int64 { lock.withLock { n } }
        func add(_ d: Int64) { lock.withLock { n += d } }
    }

    private var waiting: Int { batches.reduce(0) { $0 + $1.pending.count } }

    /// Batches take turns, so a small transfer isn't stuck behind a huge one.
    private func next() -> (Batch, Unit)? {
        for i in batches.indices {
            let batch = batches[(turn + i) % batches.count]
            if let unit = batch.pending.popLast() {
                turn = (turn + i + 1) % batches.count
                batch.active += 1
                return (batch, unit)
            }
        }
        return nil
    }

    private func staff() {
        // The first connection goes alone, so a password or host key is asked for only once.
        let wanted = connected == 0 ? 1 : min(target, ceiling)
        while workers < wanted, workers - connected < max(1, waiting), waiting > 0 {
            workers += 1
            Task { await self.work() }
        }
    }

    private func work() async {
        var session: RemoteSession?
        var counted = false
        defer {
            workers -= 1
            if counted { connected -= 1 }
            if let session { if idle.count < 4 { idle.append(session) } else { session.cancel() } }
            if waiting > 0 { staff() }
        }
        while workers <= min(target, ceiling) || !counted, let (batch, unit) = next() {
            if session == nil {
                if let ready = idle.popLast() { session = ready } else {
                    let new = make()
                    batch.sessions[ObjectIdentifier(new)] = new
                    do { _ = try await new.connect() } catch {
                        batch.sessions[ObjectIdentifier(new)] = nil
                        new.cancel()
                        let error = Self.wrap(error)
                        batch.active -= 1
                        if batch.cancelled { settle(batch); return }
                        if workers == 1, error.reason == .network, unit.tries == 0 {
                            // Perhaps the server is still closing earlier connections: give it a moment, once.
                            unit.tries = 1
                            batch.pending.append(unit)
                            try? await Task.sleep(for: .seconds(1.5))
                            continue
                        }
                        if workers > 1 {   // others are fine: that's the server's connection limit
                            serverLimit = max(1, workers - 1)
                            batch.pending.append(unit)
                        } else {
                            batch.failures += ([unit] + batch.pending).filter { $0.index == 0 }.map { ($0.job, error) }
                            batch.pending = []
                            settle(batch)
                        }
                        return
                    }
                    batch.sessions[ObjectIdentifier(new)] = nil
                    session = new
                }
            }
            if !counted {
                counted = true; connected += 1
                if connected == 1 { target = max(target, min(learned ?? 2, ceiling)) }
                staff()
            }
            if await !perform(unit, batch, session!) { session!.cancel(); session = nil }
        }
    }

    /// false: this connection is no longer usable.
    private func perform(_ unit: Unit, _ batch: Batch, _ session: RemoteSession) async -> Bool {
        let key = ObjectIdentifier(session)
        batch.sessions[key] = session
        let seen = Counter(), bytes = batch.bytes, moved = moved
        let report: @Sendable (Int64) -> Void = { done in
            let d = done - seen.value
            seen.add(d); bytes.add(d); moved.add(d)
        }
        var usable = true
        do {
            if batch.cancelled { throw RemoteError(reason: .cancelled, message: "Cancelled") }
            if unit.split != nil {
                try await piece(unit, session, report)
            } else if unit.job.size >= Self.segmentThreshold, limit > 1, let session = session as? SegmentedSession {
                try await split(unit, batch, session)
            } else if unit.job.isUpload {
                try await session.upload(unit.job.local, to: unit.job.remote, progress: report)
            } else {
                try await session.download(unit.job.remote, to: unit.job.local, progress: report)
            }
            if unit.split == nil || (unit.split!.left == 0 && !unit.split!.failed) { batch.files += 1; moved.add(Int64(Self.fileCredit)) }
        } catch {
            let error = Self.wrap(error)
            bytes.add(-seen.value)
            usable = error.reason == .refused || error.reason == .local
            unit.tries += 1
            if error.reason == .network, unit.tries < 3, !batch.cancelled, unit.split?.failed != true {
                batch.pending.append(unit)
            } else {
                if let split = unit.split {
                    if !split.failed { split.failed = true; batch.failures.append((unit.job, error)) }
                    batch.pending.removeAll { $0.split === split }
                    // Other pieces may still be writing; the last one out cleans up.
                    split.left = batch.pending.filter { $0.split === split }.count
                    if split.fd >= 0 { Darwin.close(split.fd); split.fd = -1 }
                    if let part = split.part { unlink(part.path) }
                    if unit.job.isUpload, let s = session as? SegmentedSession { await s.abortSegments(unit.job.remote, token: split.token) }
                } else { batch.failures.append((unit.job, error)) }
            }
        }
        batch.sessions[key] = nil
        batch.active -= 1
        settle(batch)
        return usable
    }

    private func split(_ unit: Unit, _ batch: Batch, _ session: SegmentedSession) async throws {
        let split = Split(), job = unit.job
        let size = max(Self.segmentSize, job.size / 5_000 + 1)   // S3 allows 10,000 pieces
        split.ranges = stride(from: 0, to: job.size, by: Int64.Stride(size)).map { $0..<min($0 + size, job.size) }
        split.left = split.ranges.count
        split.tags = Array(repeating: "", count: split.ranges.count)
        if job.isUpload { split.token = try await session.beginSegments(job.remote) } else {
            let part = job.local.deletingLastPathComponent().appendingPathComponent(".connection-\(UUID().uuidString).part")
            split.fd = open(part.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
            guard split.fd >= 0 else { throw LocalFile.error("Can’t write to \(part.deletingLastPathComponent().path)") }
            split.part = part
        }
        unit.split = split
        batch.pending += split.ranges.indices.reversed().map { i in
            let piece = Unit(job: job); piece.split = split; piece.index = i; return piece
        }
        staff()
    }

    private func piece(_ unit: Unit, _ session: RemoteSession, _ report: @escaping @Sendable (Int64) -> Void) async throws {
        guard let split = unit.split, let session = session as? SegmentedSession else { return }
        let job = unit.job, range = split.ranges[unit.index]
        if split.failed { return }
        if job.isUpload {
            split.tags[unit.index] = try await session.uploadSegment(job.local, range, number: unit.index + 1, to: job.remote, token: split.token, progress: report)
        } else {
            // A private descriptor, so a failure elsewhere can't close it under us.
            let fd = dup(split.fd)
            guard fd >= 0 else { throw LocalFile.error("Can’t write the file") }
            defer { Darwin.close(fd) }
            try await session.downloadSegment(job.remote, range, into: fd, progress: report)
        }
        if split.failed { return }
        split.left -= 1
        guard split.left == 0 else { return }
        if job.isUpload { try await session.finishSegments(job.remote, token: split.token, tags: split.tags) }
        else if let part = split.part {
            Darwin.close(split.fd); split.fd = -1
            do { try FileManager.default.moveItem(at: part, to: job.local) }
            catch { throw RemoteError(reason: .local, message: error.localizedDescription) }
        }
    }

    private func settle(_ batch: Batch) {
        guard batch.active == 0, batch.pending.isEmpty, let done = batch.continuation else { return }
        batch.continuation = nil
        batches.removeAll { $0 === batch }
        batch.progress(TransferProgress(bytes: batch.bytes.value, files: batch.files, connections: connected))
        if batch.cancelled { done.resume(throwing: RemoteError(reason: .cancelled, message: "Cancelled")) }
        else if batch.failures.isEmpty { done.resume() }
        else { done.resume(throwing: TransferFailures(items: batch.failures)) }
    }

    private func cancel(_ batch: Batch) {
        batch.cancelled = true
        for unit in batch.pending { if let s = unit.split, !s.failed {
            s.failed = true
            if s.fd >= 0 { Darwin.close(s.fd); s.fd = -1 }
            if let part = s.part { unlink(part.path) }
        } }
        batch.pending = []
        batch.sessions.values.forEach { $0.cancel() }
        settle(batch)
    }

    private static func wrap(_ error: Error) -> RemoteError {
        error as? RemoteError ?? RemoteError(reason: error is CancellationError ? .cancelled : .network, message: error.localizedDescription)
    }

    // MARK: Finding the best number of connections

    private func control() async {
        var bestRate = 0.0, best = 0, trying = true
        var started = Date(), base = moved.value, size = 0, settledAt = Date()
        while !batches.isEmpty {
            try? await Task.sleep(for: .milliseconds(200))
            for b in batches { b.progress(TransferProgress(bytes: b.bytes.value, files: b.files, connections: connected)) }

            // Only measure while the number of connections holds still, and all have work.
            if connected != size || waiting == 0 { size = connected; started = Date(); base = moved.value; continue }
            let seconds = Date().timeIntervalSince(started)
            guard size > 0, seconds >= Self.window, workers == connected else { continue }
            let rate = Double(moved.value - base) / seconds
            started = Date(); base = moved.value

            if trying {
                if rate > bestRate * 1.1 {
                    bestRate = rate; best = size
                    if size < ceiling { target = min(size * 2, ceiling); staff() } else { trying = false }
                } else { trying = false; target = max(1, best) }
                if !trying { settledAt = Date(); learned = best; onLearn(best) }
            } else if Date().timeIntervalSince(settledAt) > 30, size < ceiling {
                // Conditions change; now and then see whether one more helps.
                trying = true; bestRate = rate; best = size; target = size + 1; staff()
            }
        }
        controller = nil
    }
}
