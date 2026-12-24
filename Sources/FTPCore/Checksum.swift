import CryptoKit
import Foundation

/// Uploads over HTTP have been seen to arrive damaged (a chunk sent twice, the rest shifted) without any error.
/// So every upload is compared with what the server really received, and sent again if it differs.
enum Intact {
    /// `body` returns false when the server's copy is damaged.
    static func upload(_ name: String, _ body: () async throws -> Bool) async throws {
        for _ in 0..<3 where try await body() { return }
        throw RemoteError(reason: .refused, message: "“\((name as NSString).lastPathComponent)” arrived damaged three times. Don’t rely on the copy on the server.")
    }
    /// nil: the service gave no checksum. A different size means the service edits files itself (SharePoint does, with Office files).
    static func matches(_ got: String?, _ want: String, size: Int64? = nil, sent: Int64 = 0) -> Bool {
        guard let got, got.lowercased() != want.lowercased() else { return true }
        return size != nil && size != sent
    }
}

enum Checksum {
    static func md5(_ payload: HTTPClient.Payload) throws -> Data? {
        switch payload {
        case .none: nil
        case .data(let d): Data(Insecure.MD5.hash(data: d))
        case .file(let url): try hash(url, Insecure.MD5())
        }
    }
    static func hash<H: HashFunction>(_ url: URL, _ function: H) throws -> Data {
        var h = function
        try pieces(url, 1 << 20) { h.update(data: $0) }
        return Data(h.finalize())
    }
    static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    /// Dropbox: the SHA-256 of the SHA-256s of every 4 MB.
    static func dropbox(_ url: URL) throws -> String {
        var h = SHA256()
        try pieces(url, 4 << 20) { h.update(data: Data(SHA256.hash(data: $0))) }
        return hex(Data(h.finalize()))
    }

    /// Microsoft's QuickXorHash: byte n is XORed in at bit 11n of a 160-bit ring, then the length into the last 8 bytes.
    static func quickXor(_ url: URL) throws -> String {
        var cells = [UInt8](repeating: 0, count: 160), n = 0   // the positions repeat every 160 bytes
        try pieces(url, 160 * 6_400) { piece in
            piece.withUnsafeBytes { p in cells.withUnsafeMutableBufferPointer { c in
                for i in 0..<p.count { c[i % 160] ^= p[i] }
            } }
            n += piece.count
        }
        var out = [UInt8](repeating: 0, count: 20)
        for (i, byte) in cells.enumerated() {
            let bit = i * 11 % 160, wide = UInt16(byte) << (bit % 8)
            out[bit / 8] ^= UInt8(wide & 0xFF); out[(bit / 8 + 1) % 20] ^= UInt8(wide >> 8)
        }
        for i in 0..<8 { out[12 + i] ^= UInt8(truncatingIfNeeded: n >> (8 * i)) }
        return Data(out).base64EncodedString()
    }

    /// Every piece but the last has exactly `size` bytes.
    private static func pieces(_ url: URL, _ size: Int, _ use: (Data) -> Void) throws {
        let file = try FileChunks(url)
        while true {
            let more = try autoreleasepool { let d = try file.next(size); if !d.isEmpty { use(d) }; return !d.isEmpty }
            if !more { return }
        }
    }
}
