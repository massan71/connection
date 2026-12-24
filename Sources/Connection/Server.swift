import Foundation
import FTPCore
import Security

enum ServerKind: String, Codable, CaseIterable, Identifiable {
    case sftp, ftp, webdav, s3, azure, googleDrive, dropbox, oneDrive, sharePoint, box, mac, evidence
    /// Those that can be set up in the connection form.
    static let addable = allCases.filter { $0 != .mac && $0 != .evidence }
    var id: Self { self }
    var name: String {
        switch self {
        case .sftp: "SFTP / SSH"
        case .ftp: "FTP / FTPS"
        case .webdav: "WebDAV"
        case .s3: "S3 storage"
        case .azure: "Azure Blob"
        case .googleDrive: "Google Drive"
        case .dropbox: "Dropbox"
        case .oneDrive: "OneDrive"
        case .sharePoint: "SharePoint"
        case .box: "Box"
        case .mac: "Paired Mac"
        case .evidence: "Evidence"
        }
    }
    var symbol: String {
        switch self {
        case .sftp: "terminal"
        case .ftp: "arrow.up.arrow.down"
        case .webdav: "globe"
        case .s3: "shippingbox"
        case .azure: "square.stack.3d.up"
        case .googleDrive: "triangle"
        case .dropbox: "drop"
        case .oneDrive: "cloud"
        case .sharePoint: "person.3"
        case .box: "archivebox"
        case .mac: "desktopcomputer"
        case .evidence: "checkmark.seal"
        }
    }
    var cloud: CloudProvider? {
        switch self {
        case .googleDrive: .googleDrive
        case .dropbox: .dropbox
        case .oneDrive: .oneDrive
        case .sharePoint: .sharePoint
        case .box: .box
        default: nil
        }
    }
}

enum S3Preset: String, Codable, CaseIterable, Identifiable {
    case amazon, r2, b2, wasabi, digitalOcean, other
    var id: Self { self }
    var name: String {
        switch self {
        case .amazon: "Amazon S3"
        case .r2: "Cloudflare R2"
        case .b2: "Backblaze B2"
        case .wasabi: "Wasabi"
        case .digitalOcean: "DigitalOcean Spaces"
        case .other: "Other (custom address)"
        }
    }
    var defaultRegion: String {
        switch self {
        case .amazon, .wasabi, .other: "us-east-1"
        case .r2: "auto"
        case .b2: "us-west-004"
        case .digitalOcean: "nyc3"
        }
    }
    /// `account` is only used by R2.
    func address(region: String, account: String) -> String? {
        switch self {
        case .amazon: "https://s3.\(region).amazonaws.com"
        case .r2: "https://\(account).r2.cloudflarestorage.com"
        case .b2: "https://s3.\(region).backblazeb2.com"
        case .wasabi: "https://s3.\(region).wasabisys.com"
        case .digitalOcean: "https://\(region).digitaloceanspaces.com"
        case .other: nil
        }
    }
}

enum Encryption: String, Codable { case off, on, antiTamper }

struct Server: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var kind = ServerKind.sftp
    var host = ""              // or the full address for WebDAV, "other" S3 and SharePoint
    var port: Int?
    var user = ""              // or access key / Azure account
    var security = Security.explicitTLS
    var allowUntrusted = false
    var identityFile = ""
    var preset = S3Preset.amazon
    var region = "us-east-1"
    var bucket = ""
    var startPath = ""
    var proxy: SOCKSProxy?
    var maxConnections = 8
    var learned: Int?          // what FastAdapt found works best
    var plainAccepted = false
    var encryption = Encryption.off
    var encryptedFolder = "/"
    var person = NSFullUserName()
    var inBookmarkBar: Bool?   // optional: connections saved by earlier versions don't have it

    var title: String { name.isEmpty ? (host.isEmpty ? kind.name : host) : name }
    var isBookmarked: Bool { inBookmarkBar ?? (kind != .evidence) }
    var defaultPort: Int { kind == .ftp ? security.defaultPort : 22 }
    var address: URL? {
        switch kind {
        case .webdav, .sharePoint: Self.url(host)
        case .s3: Self.url(preset.address(region: region, account: host) ?? host)
        default: nil
        }
    }
    private static func url(_ s: String) -> URL? {
        let s = s.trimmingCharacters(in: .whitespaces)
        guard let u = URL(string: s.contains("://") ? s : "https://" + s), u.host != nil, ["http", "https"].contains(u.scheme) else { return nil }
        return u
    }
    /// Would the password and files travel in the clear?
    var isPlain: Bool { kind == .ftp ? security == .none : address?.scheme == "http" }
    var isComplete: Bool {
        switch kind {
        case .sftp, .ftp: !host.isEmpty
        case .webdav, .sharePoint: address != nil
        case .s3: address != nil && !user.isEmpty && (preset != .r2 || !host.isEmpty)
        case .azure: !user.isEmpty
        default: true
        }
    }
    var place: String { id.uuidString + (encryption == .off ? "" : ":" + encryptedFolder) }
}

enum Keychain {
    enum Item: String { case password, vault, refresh, clientSecret, macKeys, macs }
    #if DEBUG
    /// Test copies keep their own secrets, so that they never touch the real keychain.
    private static let testFolder = ProcessInfo.processInfo.environment["CONNECTION_DATA_DIR"].map { URL(fileURLWithPath: $0).appendingPathComponent("secrets") }
    #endif
    private static func query(_ item: Item, _ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "Connection \(item.rawValue)", kSecAttrAccount: account]
    }
    static func get(_ item: Item, _ account: String) -> String? {
        #if DEBUG
        if let testFolder { return try? String(contentsOf: testFolder.appendingPathComponent("\(item.rawValue)-\(account)"), encoding: .utf8) }
        #endif
        var q = query(item, account), out: CFTypeRef?
        q[kSecReturnData] = true
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    @discardableResult
    static func set(_ item: Item, _ account: String, _ value: String?) -> Bool {
        #if DEBUG
        if let testFolder {
            let f = testFolder.appendingPathComponent("\(item.rawValue)-\(account)")
            try? FileManager.default.createDirectory(at: testFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard let value, !value.isEmpty else { try? FileManager.default.removeItem(at: f); return true }
            return (try? value.write(to: f, atomically: true, encoding: .utf8)) != nil
        }
        #endif
        let q = query(item, account)
        guard let value, !value.isEmpty else { SecItemDelete(q as CFDictionary); return true }
        let data = [kSecValueData: Data(value.utf8)]
        let status = SecItemUpdate(q as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound { return SecItemAdd(q.merging(data) { $1 } as CFDictionary, nil) == errSecSuccess }
        return status == errSecSuccess
    }
}

/// The app registrations each cloud provider requires.
enum CloudApps {
    static func group(_ p: CloudProvider) -> String {
        switch p {
        case .googleDrive: "google"
        case .dropbox: "dropbox"
        case .oneDrive, .sharePoint: "microsoft"
        case .box: "box"
        }
    }
    static func client(_ p: CloudProvider) -> OAuthClient? {
        let g = group(p)
        guard let id = UserDefaults.standard.string(forKey: "client.\(g)"), !id.isEmpty else { return nil }
        return OAuthClient(id: id, secret: Keychain.get(.clientSecret, g) ?? "")
    }
}
