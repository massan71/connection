import Foundation

/// Finds files by name, looking through every folder below a starting point.
public enum RemoteSearch {
    public struct Hit: Sendable, Identifiable {
        public var folder: String, entry: RemoteEntry
        public var id: String { path }
        public var path: String { RemotePath.join(folder, entry.name) }
    }
    public struct Summary: Sendable {
        public var folders = 0, hits = 0
        /// Folders the server wouldn't show.
        public var unread: [String] = []
        public var isCut = false
    }
    /// Every word has to be in the name; case and accents don't matter.
    public static func matches(_ name: String, _ query: String) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        return !words.isEmpty && words.allSatisfy { name.localizedStandardContains($0) }
    }
    /// Links aren't followed, so it can't go around in circles.
    public static func run(_ session: RemoteSession, from root: String, query: String, limit: Int = 2_000,
                           found: @Sendable ([Hit], Summary) async -> Void) async throws -> Summary {
        var out = Summary(), queue = [root], next = 0
        while next < queue.count {
            try Task.checkCancellation()
            let folder = queue[next]; next += 1
            let list: [RemoteEntry]
            do { list = try await session.list(folder) } catch let e as RemoteError where e.reason == .refused && folder != root { out.unread.append(folder); continue }
            out.folders += 1
            var hits = list.filter { matches($0.name, query) }.map { Hit(folder: folder, entry: $0) }
            if out.hits + hits.count > limit { hits = Array(hits.prefix(limit - out.hits)); out.isCut = true }
            out.hits += hits.count
            await found(hits, out)
            if out.isCut { break }
            queue += list.filter { $0.kind == .directory }.map { RemotePath.join(folder, $0.name) }
        }
        return out
    }
}
