import CryptoKit
import dnssd
import Foundation
import Network

public enum PeerRoute: String, Sendable {
    case sameNetwork, address, direct, tor, relayed
    public var name: String {
        switch self {
        case .sameNetwork: "same network"
        case .address: "known address"
        case .direct: "direct over the internet"
        case .tor: "through Tor"
        case .relayed: "passed through your shared storage"
        }
    }
}
/// A way to the other Mac that can carry several links.
public protocol PeerTunnel: AnyObject, Sendable {
    var route: PeerRoute { get }
    func open() async throws -> PeerLink
    func close()
}

// MARK: Ordinary connections

final class TCPLink: PeerLink, @unchecked Sendable {
    private let c: NWConnection
    init(_ c: NWConnection) { self.c = c }
    /// Connects, or fails within `seconds`.
    static func open(_ to: NWEndpoint, proxy: SOCKSProxy? = nil, seconds: Double) async throws -> TCPLink {
        let options = NWProtocolTCP.Options()
        options.noDelay = true; options.enableKeepalive = true; options.keepaliveIdle = 20; options.connectionTimeout = Int(seconds)
        let p = NWParameters(tls: nil, tcp: options)
        if let proxy {
            var config = ProxyConfiguration(socksv5Proxy: .hostPort(host: .init(proxy.host), port: .init(integerLiteral: UInt16(clamping: proxy.port))))
            config.allowFailover = false
            let context = NWParameters.PrivacyContext(description: "Connection Tor"); context.proxyConfigurations = [config]; p.setPrivacyContext(context)
        }
        let link = TCPLink(NWConnection(to: to, using: p))
        try await withDeadline(seconds, expire: { link.close() }) { try await link.start() }
        return link
    }
    func start() async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.stateUpdateHandler = { s in
                switch s {
                case .ready: if once.first() { k.resume() }
                case .failed, .cancelled: if once.first() { k.resume(throwing: RemoteError(reason: .network, message: "The other Mac can’t be reached.")) }
                default: break
                }
            }
            c.start(queue: .global(qos: .userInitiated))
        }
    }
    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            c.send(content: data, completion: .contentProcessed { $0 == nil ? k.resume() : k.resume(throwing: PeerProblem.gone) })
        }
    }
    func read() async throws -> Data {
        try await withCheckedThrowingContinuation { k in
            c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { d, _, _, _ in if let d, !d.isEmpty { k.resume(returning: d) } else { k.resume(throwing: PeerProblem.gone) } }
        }
    }
    func close() { c.cancel() }
}
final class Once: @unchecked Sendable {
    private let lock = NSLock(); private var used = false
    func first() -> Bool { lock.withLock { let f = !used; used = true; return f } }
}
private final class TCPTunnel: PeerTunnel, @unchecked Sendable {
    let route: PeerRoute, to: NWEndpoint, proxy: SOCKSProxy?
    init(_ to: NWEndpoint, _ route: PeerRoute, proxy: SOCKSProxy? = nil) { self.to = to; self.route = route; self.proxy = proxy }
    func open() async throws -> PeerLink { try await TCPLink.open(to, proxy: proxy, seconds: proxy == nil ? 5 : 60) }
    func close() {}
}
private final class RelayTunnel: PeerTunnel, @unchecked Sendable {
    let route = PeerRoute.relayed, box: Mailbox
    init(_ box: Mailbox) { self.box = box }
    func open() async throws -> PeerLink { try await box.open() }
    func close() {}
}

/// Finds Macs on the local network. What is announced is a fingerprint of public keys, not a name;
/// only while pairing does a Mac show its name.
public final class PeerBrowser: @unchecked Sendable {
    static let service = "_connection-mac._tcp", pairing = "_connection-pair._tcp"
    private let browser: NWBrowser
    public struct Found: Identifiable, Hashable, Sendable { public var name: String; let endpoint: NWEndpoint; public var id: String { name } }
    /// Macs that are ready to be paired right now.
    public init(excluding me: String, _ onChange: @escaping @Sendable ([Found]) -> Void) {
        browser = NWBrowser(for: .bonjour(type: Self.pairing, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { r, _ in
            onChange(r.compactMap { if case .service(let n, _, _, _) = $0.endpoint, n != me { Found(name: n, endpoint: $0.endpoint) } else { nil } }.sorted { $0.name < $1.name })
        }
        browser.start(queue: .main)
    }
    public func stop() { browser.cancel() }
    static func serviceName(_ fingerprint: String) -> String { String(SHA256.hash(data: Data("connection service \(fingerprint)".utf8)).hex.prefix(24)) }

    static func find(_ fingerprint: String, seconds: Double) async -> NWEndpoint? {
        let b = NWBrowser(for: .bonjour(type: service, domain: nil), using: .tcp), once = Once(), wanted = serviceName(fingerprint)
        defer { b.cancel() }
        return await withCheckedContinuation { c in
            b.browseResultsChangedHandler = { r, _ in
                for x in r { if case .service(let n, _, _, _) = x.endpoint, n == wanted, once.first() { return c.resume(returning: x.endpoint) } }
            }
            b.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { if once.first() { c.resume(returning: nil) } }
        }
    }
}

/// Asks the router to let packets through to a port (NAT-PMP, PCP or UPnP; whatever it supports). Ends with this object.
private final class RouterMapping: @unchecked Sendable {
    private var ref: DNSServiceRef?
    private let once = Once(); private var c: CheckedContinuation<NetAddress?, Never>?
    func ask(_ port: UInt16) async -> NetAddress? {
        await withCheckedContinuation { c in
            self.c = c
            let e = DNSServiceNATPortMappingCreate(&ref, 0, 0, DNSServiceProtocol(kDNSServiceProtocol_UDP), port.bigEndian, 0, 3_600, { _, _, _, error, address, _, _, external, _, context in
                let me = Unmanaged<RouterMapping>.fromOpaque(context!).takeUnretainedValue()
                me.finish(error == 0 && address != 0 && external != 0 ? NetAddress(ip: withUnsafeBytes(of: address) { Data($0) }, port: UInt16(bigEndian: external)) : nil)
            }, Unmanaged.passUnretained(self).toOpaque())
            if e == 0, let ref { DNSServiceSetDispatchQueue(ref, .main) } else { return finish(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.finish(nil) }
        }
    }
    private func finish(_ a: NetAddress?) { if once.first() { c?.resume(returning: a); c = nil } }
    func end() { DispatchQueue.main.async { if let r = self.ref { DNSServiceRefDeallocate(r); self.ref = nil } } }
}

/// A temporary onion address for this Mac, if a tor service runs here. Lasts as long as this object.
final class OnionAddress: @unchecked Sendable {
    let host: String
    private let fd: Int32
    private init(_ host: String, _ fd: Int32) { self.host = host; self.fd = fd }
    deinit { Darwin.close(fd) }
    static func create(for port: UInt16, control: [UInt16] = [9051, 9151]) async -> OnionAddress? {
        await withCheckedContinuation { c in DispatchQueue.global().async { c.resume(returning: control.lazy.compactMap { make(port, $0) }.first) } }
    }
    private static func make(_ port: UInt16, _ control: UInt16) -> OnionAddress? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in(), wait = timeval(tv_sec: 20, tv_usec: 0), one: Int32 = 1
        a.sin_family = sa_family_t(AF_INET); a.sin_port = control.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size)); setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        var made: OnionAddress?
        defer { if made == nil { Darwin.close(fd) } }
        guard withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 else { return nil }
        func say(_ s: String) -> [String]? {
            let d = Array((s + "\r\n").utf8)
            guard Darwin.send(fd, d, d.count, 0) == d.count else { return nil }
            var text = "", b = [UInt8](repeating: 0, count: 4096)
            while !text.components(separatedBy: "\r\n").dropLast().contains(where: { $0.count > 3 && Array($0)[3] == " " }) {
                let n = recv(fd, &b, b.count, 0)
                guard n > 0, text.count < 65_536 else { return nil }
                text += String(decoding: b[0..<n], as: UTF8.self)
            }
            return text.hasPrefix("250") ? text.components(separatedBy: "\r\n") : nil
        }
        guard let info = say("PROTOCOLINFO 1")?.first(where: { $0.contains("AUTH METHODS=") }) else { return nil }
        var login = "AUTHENTICATE"
        if !info.contains("METHODS=NULL"), let r = info.range(of: "COOKIEFILE=\"") {
            guard let end = info[r.upperBound...].firstIndex(of: "\""), let cookie = FileManager.default.contents(atPath: String(info[r.upperBound..<end])), cookie.count == 32 else { return nil }
            login += " " + cookie.hex
        }
        guard say(login) != nil, let id = say("ADD_ONION NEW:ED25519-V3 Flags=DiscardPK Port=80,127.0.0.1:\(port)")?.first(where: { $0.hasPrefix("250-ServiceID=") })?.dropFirst(14),
              id.count == 56, id.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber) }) else { return nil }
        made = OnionAddress(id + ".onion", fd)
        return made
    }
}

// MARK: Meeting

/// What the Macs tell each other in the mailbox before connecting directly.
struct MeetingNote: Codable { var secret: Data?; var places: [NetAddress]; var sent: Date?; var wantsOnion: Bool?; var onion: String? }

public struct PeerNetworkOptions: Sendable {
    /// Tells a Mac which public address its router uses. "" to do without.
    public var addressServer: String
    public var makeSocket: @Sendable () throws -> DatagramSocket = { try UDPSocket() }
    /// For tests: a simulated network's own address service, and no real addresses.
    public var simulated: (server: NetAddress, local: @Sendable (UInt16) -> [NetAddress])?
    public var searchesNetwork = true
    public var torProxy: @Sendable () async -> SOCKSProxy? = { nil }
    public var torControl: [UInt16] = [9051, 9151]
    public var onLog: @Sendable (LogLine) -> Void = { _ in }
    public init(addressServer: String = "") { self.addressServer = addressServer }

    /// Every address at which a socket might be reached.
    fileprivate func places(_ t: DirectTunnel, _ port: UInt16) async -> ([NetAddress], RouterMapping?) {
        if let s = simulated { return (s.local(port) + [await t.publicAddress(via: s.server)].compactMap { $0 }, nil) }
        let mapping = RouterMapping(), host = addressServer
        async let mapped = mapping.ask(port)
        async let seen: NetAddress? = {
            guard !host.isEmpty else { return nil }
            let p = host.split(separator: ":"), address = await Task.detached { STUN.resolve(String(p[0]), p.count > 1 ? UInt16(p[1]) ?? 3478 : 3478) }.value
            guard let address else { return nil }
            return await t.publicAddress(via: address)
        }()
        var out = UDPSocket.localAddresses(port: port)
        for a in await [mapped, seen] { if let a, !out.contains(a) { out.append(a) } }
        return (out, mapping)
    }
}

/// Finds the way to one paired Mac and keeps it open for all its connections.
public actor PeerConnector {
    public nonisolated let keys: PeerKeys
    public nonisolated let id: String
    nonisolated let find: @Sendable (String) -> Peer?
    private let mailbox: @Sendable (Peer) async throws -> Mailbox?
    private let options: PeerNetworkOptions
    private var tunnel: PeerTunnel?, searching: Task<PeerTunnel, Error>?, box: Mailbox?, mapping: RouterMapping?

    /// `peer` is asked every time, so changes and unpairing count at once.
    public init(_ id: String, keys: PeerKeys, options: PeerNetworkOptions, find: @escaping @Sendable (String) -> Peer?, mailbox: @escaping @Sendable (Peer) async throws -> Mailbox?) {
        self.id = id; self.keys = keys; self.find = find; self.options = options; self.mailbox = mailbox
    }
    nonisolated func patience(_ r: PeerRoute) -> Double { r == .relayed ? 180 : r == .tor ? 90 : 40 }

    func open() async throws -> (SecureChannel, PeerRoute) {
        if let t = tunnel {
            do { return (try await prove(t), t.route) } catch let e as RemoteError where e.reason == .network { t.close(); if tunnel === t { tunnel = nil } }
        }
        let task = searching ?? Task { try await search() }
        searching = task
        defer { searching = nil }
        let t = try await task.value
        tunnel = t
        return (try await prove(t), t.route)
    }
    private func prove(_ t: PeerTunnel) async throws -> SecureChannel {
        let link = try await t.open(), c = SecureChannel(link)
        do {
            try await withDeadline(patience(t.route), expire: { link.close() }) {
                try await link.write(PeerHost.sessionMark); try await c.prove(keys, isCaller: true, find: find, expected: id)
            }
            return c
        } catch { link.close(); throw error }
    }
    private func search() async throws -> PeerTunnel {
        guard let peer = find(id) else { throw PeerProblem.stranger }
        func note(_ s: String) { options.onLog(LogLine(outgoing: true, text: s)) }
        /// Only a route that leads nowhere is passed over. If someone else answers, everything stops here.
        func works(_ t: PeerTunnel) async throws -> Bool {
            do { try await prove(t).link.close(); return true } catch let e as RemoteError where e.reason == .network { t.close(); return false }
        }
        if let a = peer.address, let colon = a.lastIndex(of: ":"), let port = UInt16(a[a.index(after: colon)...]) {
            note("Trying \(a)…")
            let t = TCPTunnel(.hostPort(host: .init(String(a[..<colon])), port: .init(integerLiteral: port)), .address)
            if try await works(t) { return t }
        }
        if options.searchesNetwork {
            note("Looking on this network…")
            if let e = await PeerBrowser.find(id, seconds: 2.5) { let t = TCPTunnel(e, .sameNetwork); if try await works(t) { return t } }
        }
        await box?.close(); box = nil; mapping?.end(); mapping = nil
        guard let m = try await mailbox(peer) else {
            throw RemoteError(reason: .network, message: "“\(peer.identity.name)” isn’t on this network. To reach it over the internet, choose a meeting place for it.")
        }
        box = m
        note("Meeting through your shared storage…")
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }, socket = try options.makeSocket()
        let direct = DirectTunnel(socket, secret: secret, isCaller: true), (places, map) = await options.places(direct, socket.port), proxy = await options.torProxy()
        mapping = map
        let offer = try JSONEncoder().encode(MeetingNote(secret: secret, places: places, sent: Date(), wantsOnion: proxy != nil))
        guard let d = try await m.ask(offer, for: 60), let answer = try? JSONDecoder().decode(MeetingNote.self, from: d) else {
            direct.close()
            throw RemoteError(reason: .network, message: "“\(peer.identity.name)” didn’t answer. Check that Connection is open there and uses the same meeting place.")
        }
        note("Opening a direct link through both routers…")
        if (try? await direct.punch(to: answer.places)) != nil, try await works(direct) { return direct }
        direct.close(); mapping?.end(); mapping = nil
        if let onion = answer.onion, let proxy {
            note("The routers don’t allow it. Trying Tor…")
            let t = TCPTunnel(.hostPort(host: .init(onion), port: 80), .tor, proxy: proxy)
            if try await works(t) { return t }
        }
        note("The routers don’t allow a direct link. Passing encrypted data through your shared storage.")
        return RelayTunnel(m)
    }
    public func close() async { tunnel?.close(); tunnel = nil; searching?.cancel(); mapping?.end(); mapping = nil; await box?.close(); box = nil }
}

/// Lets paired Macs in, over every route.
public final class PeerHost: @unchecked Sendable {
    static let sessionMark = Data("CNXS".utf8), pairingMark = Data("CNXP".utf8)
    public typealias Confirm = @Sendable (_ other: PeerIdentity, _ digits: String) async -> Bool
    private let keys: PeerKeys, options: PeerNetworkOptions, server: PeerServer
    private let lock = NSLock()
    private var listener: NWListener?, announcer: NWListener?, boxes: [String: Mailbox] = [:], tunnels: [ObjectIdentifier: (DirectTunnel, RouterMapping?)] = [:]
    private var onion: OnionAddress?, pairing: (confirm: Confirm, done: @Sendable (Result<Peer, Error>) -> Void)?
    public private(set) var port: UInt16 = 0

    public init(keys: PeerKeys, options: PeerNetworkOptions, find: @escaping @Sendable (String) -> Peer?, receive: @escaping @Sendable (URL, Peer) async throws -> HandoverProof) {
        self.keys = keys; self.options = options
        server = PeerServer(keys: keys, find: find, onLog: options.onLog, receive: receive)
    }

    /// Starts answering on this network. With `announce`, paired Macs find it by itself.
    public func start(announce: Bool = true, port wanted: UInt16 = 0) async throws {
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true; tcp.enableKeepalive = true; tcp.keepaliveIdle = 20
        let l = try NWListener(using: NWParameters(tls: nil, tcp: tcp), on: wanted == 0 ? .any : .init(integerLiteral: wanted)), once = Once()
        if announce { l.service = .init(name: PeerBrowser.serviceName(keys.identity.fingerprint), type: PeerBrowser.service) }
        l.newConnectionHandler = { [weak self] c in Task { await self?.arrived(c) } }
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            l.stateUpdateHandler = { s in
                switch s {
                case .ready: if once.first() { k.resume() }
                case .failed(let e): if once.first() { k.resume(throwing: RemoteError(reason: .network, message: e.localizedDescription)) }
                default: break
                }
            }
            l.start(queue: .global(qos: .userInitiated))
        }
        lock.withLock { listener = l; port = l.port?.rawValue ?? 0 }
    }
    public func stop() {
        let (l, a, b, t) = lock.withLock { () -> (NWListener?, NWListener?, [Mailbox], [(DirectTunnel, RouterMapping?)]) in
            defer { listener = nil; announcer = nil; boxes = [:]; tunnels = [:]; onion = nil }
            return (listener, announcer, Array(boxes.values), Array(tunnels.values))
        }
        l?.cancel(); a?.cancel(); t.forEach { $0.0.close(); $0.1?.end() }; server.closeAll()
        Task { for x in b { await x.close() } }
    }
    private func arrived(_ c: NWConnection) async {
        let link = TCPLink(c)
        do {
            try await withDeadline(10, expire: { link.close() }) { try await link.start() }
            await welcome(link, patience: 40)
        } catch { link.close() }
    }
    private func welcome(_ link: PeerLink, patience: Double) async {
        do {
            // The first four bytes say what the caller wants.
            let first = try await withDeadline(patience, expire: { link.close() }) { () -> Data in var d = try await link.read(); while d.count < 4 { d += try await link.read() }; return d }
            let rest = Pushback(link, Data(first.dropFirst(4)))
            if first.prefix(4) == Self.sessionMark { return await server.serve(rest, patience: patience) }
            guard first.prefix(4) == Self.pairingMark, let p = lock.withLock({ () -> (confirm: Confirm, done: @Sendable (Result<Peer, Error>) -> Void)? in defer { pairing = nil }; return pairing }) else { return link.close() }
            do { p.done(.success(try await PeerPairing.run(rest, keys, isCaller: false, confirm: p.confirm))) } catch { p.done(.failure(error)) }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            link.close()
        } catch { link.close() }
    }

    // MARK: Over the internet

    /// Watches a meeting place for one paired Mac.
    public func watch(_ peer: Peer, _ box: Mailbox?) async {
        let old = lock.withLock { () -> Mailbox? in defer { boxes[peer.id] = box }; return boxes[peer.id] }
        await old?.close()
        guard let box else { return }
        await box.listen(onOffer: { [weak self] id, d in Task { await self?.offered(id, d, box) } }, onStream: { [weak self] l in Task { await self?.welcome(l, patience: 180) } })
    }
    public func unwatch(_ id: String) async { await lock.withLock { boxes.removeValue(forKey: id) }?.close() }
    private func offered(_ id: String, _ d: Data, _ box: Mailbox) async {
        guard let offer = try? JSONDecoder().decode(MeetingNote.self, from: d), let secret = offer.secret, secret.count == 32, let sent = offer.sent, abs(sent.timeIntervalSinceNow) < 600,
              let socket = try? options.makeSocket() else { return }
        let t = DirectTunnel(socket, secret: secret, isCaller: false) { [weak self] l in Task { await self?.welcome(l, patience: 40) } }
        let (places, map) = await options.places(t, socket.port)
        var note = MeetingNote(places: places)
        if offer.wantsOnion == true, port != 0 {
            if lock.withLock({ onion }) == nil { let o = await OnionAddress.create(for: port, control: options.torControl); lock.withLock { onion = o } }
            note.onion = lock.withLock { onion?.host }
        }
        lock.withLock { tunnels[ObjectIdentifier(t)] = (t, map) }
        do {
            // Sends first, so that this router is open by the time the other Mac tries.
            async let through: Void = t.punch(to: offer.places, for: 40)
            try await box.answer(id, JSONEncoder().encode(note))
            try await through
        } catch { t.close(); map?.end(); lock.withLock { tunnels[ObjectIdentifier(t)] = nil } }
    }

    // MARK: Pairing

    /// Waits for one Mac that wants to pair. Shows this Mac's name on the network meanwhile, unless an invitation is used.
    public func acceptPairing(named name: String?, confirm: @escaping Confirm, done: @escaping @Sendable (Result<Peer, Error>) -> Void) {
        let l = lock.withLock { () -> NWListener? in pairing = (confirm, done); defer { announcer = nil }; return announcer }
        l?.cancel()
        guard let name, let l = try? NWListener(using: .tcp) else { return }
        l.service = .init(name: name, type: PeerBrowser.pairing)
        l.newConnectionHandler = { [weak self] c in Task { await self?.arrived(c) } }
        l.start(queue: .global())
        lock.withLock { announcer = l }
    }
    public func stopPairing() { lock.withLock { () -> NWListener? in pairing = nil; defer { announcer = nil }; return announcer }?.cancel() }
    /// Waits in a meeting place for the Mac that was given `invitation`.
    public func acceptPairing(_ invitation: PeerInvitation, _ make: @escaping Mailbox.Opener, folder: String) async -> Mailbox {
        let box = invitation.mailbox(make, folder, isFirst: true)
        await box.listen(onStream: { [weak self] l in Task { await self?.welcome(l, patience: 180) } })
        return box
    }

    public static func pair(with found: PeerBrowser.Found, keys: PeerKeys, confirm: @escaping Confirm) async throws -> Peer {
        try await pair(TCPLink.open(found.endpoint, seconds: 8), keys, confirm)
    }
    public static func pair(with invitation: PeerInvitation, _ make: @escaping Mailbox.Opener, folder: String, keys: PeerKeys, confirm: @escaping Confirm) async throws -> Peer {
        let box = invitation.mailbox(make, folder, isFirst: false)
        do { let p = try await pair(box.open(), keys, confirm); await box.close(); return p } catch { await box.close(); throw error }
    }
    static func pair(_ link: PeerLink, _ keys: PeerKeys, _ confirm: @escaping Confirm) async throws -> Peer {
        defer { link.close() }
        return try await withDeadline(600, expire: { link.close() }) { try await link.write(pairingMark); return try await PeerPairing.run(link, keys, isCaller: true, confirm: confirm) }
    }
}

/// A one-time text that brings two Macs together in a meeting place. It only helps them find each other:
/// the digits both show still have to match, so someone who intercepts it can't get in unnoticed.
public struct PeerInvitation: Sendable {
    public let text: String
    private let secret: Data
    private static let letters = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    public init() {
        let s = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let t = Self.write(s); self.init(t)!
    }
    public init?(_ typed: String) {
        let clean = typed.uppercased().filter { Self.letters.contains($0) }
        guard clean.count == 24, typed.uppercased().allSatisfy({ Self.letters.contains($0) || $0 == "-" || $0.isWhitespace }) else { return nil }
        secret = Data(clean.utf8)
        text = stride(from: 0, to: 24, by: 4).map { String(Array(clean)[$0..<$0 + 4]) }.joined(separator: "-")
    }
    private static func write(_ d: Data) -> String { String(d.map { letters[Int($0) & 31] }) + String(SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }.prefix(8).map { letters[Int($0) & 31] }) }
    func mailbox(_ make: @escaping Mailbox.Opener, _ folder: String, isFirst: Bool) -> Mailbox { Mailbox(make, folder: folder, key: SymmetricKey(data: secret), isFirst: isFirst, idlePause: 1) }
}
extension Peer {
    /// The mailbox these two Macs share in a folder.
    public func mailbox(_ make: @escaping Mailbox.Opener, folder: String, me: PeerIdentity, idlePause: Double = 8) -> Mailbox {
        Mailbox(make, folder: folder, key: derived("mailbox"), isFirst: me.fingerprint < id, idlePause: idlePause)
    }
}

/// Bytes already read are read again first.
private final class Pushback: PeerLink, @unchecked Sendable {
    private let link: PeerLink; private var first: Data
    init(_ link: PeerLink, _ first: Data) { self.link = link; self.first = first }
    func write(_ d: Data) async throws { try await link.write(d) }
    func read() async throws -> Data { if !first.isEmpty { defer { first = Data() }; return first }; return try await link.read() }
    func close() { link.close() }
}
