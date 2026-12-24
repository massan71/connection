import Foundation

public struct RemoteEntry: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable { case file, directory, symlink }
    public var name: String
    public var kind: Kind
    public var size: Int64?
    public var modified: Date?
    public var id: String { name }

    public init(name: String, kind: Kind, size: Int64? = nil, modified: Date? = nil) {
        self.name = name; self.kind = kind; self.size = size; self.modified = modified
    }
}

public enum ListingParser {
    /// Names come from the server and end up in local paths, so anything that
    /// could step outside the target folder is dropped.
    static func isSafe(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
            && !name.unicodeScalars.contains { $0.value < 32 }
    }

    static func lines(_ data: Data) -> [String] {
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        return text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n").map(String.init)
    }

    // MARK: MLSD (machine-readable)

    public static func parseMLSD(_ data: Data) -> [RemoteEntry] {
        lines(data).compactMap { line in
            guard let space = line.firstIndex(of: " ") else { return nil }
            let name = String(line[line.index(after: space)...])
            var facts: [String: String] = [:]
            for fact in line[..<space].split(separator: ";") {
                let pair = fact.split(separator: "=", maxSplits: 1)
                if pair.count == 2 { facts[pair[0].lowercased()] = String(pair[1]) }
            }
            let type = facts["type"]?.lowercased() ?? "file"
            guard type != "cdir", type != "pdir", isSafe(name) else { return nil }
            let kind: RemoteEntry.Kind = type == "dir" ? .directory : type.contains("link") ? .symlink : .file
            let date = facts["modify"].flatMap { formatter("yyyyMMddHHmmss").date(from: String($0.prefix(14))) }
            return RemoteEntry(name: name, kind: kind,
                               size: kind == .file ? facts["size"].flatMap { Int64($0) } : nil, modified: date)
        }
    }

    // MARK: LIST (ls -l or Windows style)

    public static func parseLIST(_ data: Data, now: Date = Date()) -> [RemoteEntry] {
        lines(data).compactMap { unix($0, now: now) ?? dos($0) }
    }

    private static func unix(_ line: String, now: Date) -> RemoteEntry? {
        let pattern = #/^([-bcdlps])[-rwxsStTlL]{9}[+@.]?\s+\d+\s+\S+\s+(?:\S+\s+)?(\d+)\s+([A-Za-z]{3})\s+(\d{1,2})\s+(\d{4}|\d{1,2}:\d{2})\s(.+)$/#
        guard let m = line.wholeMatch(of: pattern) else { return nil }
        var name = String(m.6)
        let kind: RemoteEntry.Kind = m.1 == "d" ? .directory : m.1 == "l" ? .symlink : .file
        if kind == .symlink, let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
        guard isSafe(name) else { return nil }

        var date: Date?
        if m.5.contains(":") {
            // No year given: it is the most recent such date.
            let year = utc.component(.year, from: now)
            let f = formatter("yyyy MMM d H:mm")
            date = f.date(from: "\(year) \(m.3) \(m.4) \(m.5)")
            if date == nil || date! > now.addingTimeInterval(86_400) {
                date = f.date(from: "\(year - 1) \(m.3) \(m.4) \(m.5)")
            }
        } else {
            date = formatter("yyyy MMM d").date(from: "\(m.5) \(m.3) \(m.4)")
        }
        return RemoteEntry(name: name, kind: kind, size: kind == .file ? Int64(m.2) : nil, modified: date)
    }

    private static func dos(_ line: String) -> RemoteEntry? {
        let pattern = #/^(\d{2}-\d{2}-)(\d{2}|\d{4})\s+(\d{1,2}:\d{2}\s?[AP]M)\s+(<DIR>|\d+)\s+(.+)$/#
        guard let m = line.wholeMatch(of: pattern) else { return nil }
        let name = String(m.5)
        guard isSafe(name) else { return nil }
        let year = m.2.count == 2 ? (Int(m.2)! < 70 ? "20" : "19") + m.2 : String(m.2)
        let time = m.3.replacingOccurrences(of: " ", with: "")
        let isDir = m.4 == "<DIR>"
        return RemoteEntry(name: name, kind: isDir ? .directory : .file, size: isDir ? nil : Int64(m.4),
                           modified: formatter("MM-dd-yyyy hh:mma").date(from: "\(m.1)\(year) \(time)"))
    }

    private static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c
    }()

    private static func formatter(_ format: String) -> DateFormatter {
        let key = "connection.\(format)"
        if let cached = Thread.current.threadDictionary[key] as? DateFormatter { return cached }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = format
        Thread.current.threadDictionary[key] = f
        return f
    }
}
