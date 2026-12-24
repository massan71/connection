import CryptoKit
import Darwin
import Foundation

/// An IPv6 address, or an IPv4 one in its "mapped" form, and a port.
public struct NetAddress: Hashable, Codable, Sendable, CustomStringConvertible {
    public var ip: Data, port: UInt16
    public init(ip: Data, port: UInt16) { self.ip = ip.count == 4 ? Data(repeating: 0, count: 10) + [0xFF, 0xFF] + ip : ip; self.port = port }
    public init(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8, _ port: UInt16) { self.init(ip: Data([a, b, c, d]), port: port) }
    public var isIPv4: Bool { ip.prefix(12) == Data(repeating: 0, count: 10) + [0xFF, 0xFF] }
    public var description: String {
        isIPv4 ? ip.suffix(4).map(String.init).joined(separator: ".") + ":\(port)" : "[" + stride(from: 0, to: 16, by: 2).map { String(Int(ip[ip.startIndex + $0]) << 8 | Int(ip[ip.startIndex + $0 + 1]), radix: 16) }.joined(separator: ":") + "]:\(port)"
    }
}

/// Sends and receives single packets. Replaced by a simulated network in tests.
public protocol DatagramSocket: AnyObject, Sendable {
    var port: UInt16 { get }
    func send(_ data: Data, to: NetAddress)
    func start(_ queue: DispatchQueue, _ onReceive: @escaping (Data, NetAddress) -> Void)
    func close()
}

public final class UDPSocket: DatagramSocket, @unchecked Sendable {
    private let fd: Int32
    private var source: DispatchSourceRead?
    public let port: UInt16
    public init() throws {
        let fd = socket(AF_INET6, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw LocalFile.error("Can’t open a network socket") }
        var off: Int32 = 0, size: Int32 = 4 << 20
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, 4)
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, 4); setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, 4)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK); _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var a = sockaddr_in6(), n = socklen_t(MemoryLayout<sockaddr_in6>.size)
        a.sin6_len = UInt8(n); a.sin6_family = sa_family_t(AF_INET6)
        let ok = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, n) == 0 && getsockname(fd, $0, &n) == 0 } }
        guard ok else { Darwin.close(fd); throw LocalFile.error("Can’t open a network socket") }
        self.fd = fd; port = UInt16(bigEndian: a.sin6_port)
    }
    public func send(_ data: Data, to: NetAddress) {
        var a = sockaddr_in6()
        a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); a.sin6_family = sa_family_t(AF_INET6); a.sin6_port = to.port.bigEndian
        withUnsafeMutableBytes(of: &a.sin6_addr) { _ = to.ip.copyBytes(to: $0) }
        _ = data.withUnsafeBytes { b in withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, b.baseAddress, b.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } } }
    }
    public func start(_ queue: DispatchQueue, _ onReceive: @escaping (Data, NetAddress) -> Void) {
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue), fd = fd
        var buffer = [UInt8](repeating: 0, count: 2048)
        s.setEventHandler {
            for _ in 0..<512 {
                var a = sockaddr_in6(), n = socklen_t(MemoryLayout<sockaddr_in6>.size)
                let got = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &n) } }
                guard got > 0 else { return }
                onReceive(Data(buffer[0..<got]), NetAddress(ip: withUnsafeBytes(of: a.sin6_addr) { Data($0) }, port: UInt16(bigEndian: a.sin6_port)))
            }
        }
        s.setCancelHandler { Darwin.close(fd) }
        source = s; s.resume()
    }
    public func close() { if let s = source { s.cancel(); source = nil } else { Darwin.close(fd) } }

    /// This Mac's own addresses that another Mac might reach.
    static func localAddresses(port: UInt16) -> [NetAddress] {
        var list: UnsafeMutablePointer<ifaddrs>?, out: [NetAddress] = []
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var at = list
        while let i = at {
            defer { at = i.pointee.ifa_next }
            guard let a = i.pointee.ifa_addr, i.pointee.ifa_flags & UInt32(IFF_UP) != 0, i.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            if a.pointee.sa_family == sa_family_t(AF_INET) {
                let ip = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Data($0) } }
                if ip.prefix(2) != Data([169, 254]) { out.append(NetAddress(ip: ip, port: port)) }
            } else if a.pointee.sa_family == sa_family_t(AF_INET6) {
                let ip = a.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Data($0) } }
                if ip[0] & 0xE0 == 0x20 { out.append(NetAddress(ip: ip, port: port)) }   // global addresses only
            }
        }
        return Array(out.prefix(12))
    }
}

/// Asks a STUN server under which address the outside world sees a socket.
enum STUN {
    static func question(_ id: Data) -> Data { Data([0, 1, 0, 0, 0x21, 0x12, 0xA4, 0x42]) + id }
    static func answer(_ d: Data, _ id: Data) -> NetAddress? {
        let d = Data(d)
        guard d.count >= 20, d[0] == 1, d[1] == 1, d[8..<20] == id else { return nil }
        var at = 20
        while at + 4 <= d.count {
            let type = Int(d[at]) << 8 | Int(d[at + 1]), n = Int(d[at + 2]) << 8 | Int(d[at + 3])
            guard at + 4 + n <= d.count else { return nil }
            if type == 0x20, n == 8, d[at + 5] == 1 {
                let mask: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
                return NetAddress(ip: Data((0..<4).map { d[at + 8 + $0] ^ mask[$0] }), port: (UInt16(d[at + 6]) << 8 | UInt16(d[at + 7])) ^ 0x2112)
            }
            at += 4 + (n + 3) & ~3
        }
        return nil
    }
    static func resolve(_ host: String, _ port: UInt16) -> NetAddress? {
        var hints = addrinfo(), r: UnsafeMutablePointer<addrinfo>?
        hints.ai_family = AF_INET; hints.ai_socktype = SOCK_DGRAM
        guard getaddrinfo(host, nil, &hints, &r) == 0, let a = r?.pointee.ai_addr else { return nil }
        defer { freeaddrinfo(r) }
        return NetAddress(ip: a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Data($0) } }, port: port)
    }
}

/// A direct link through both Macs' routers.
///
/// Routers let packets in only from where packets went out. So both Macs send to each other at the same
/// moment, which opens both routers. Over the resulting path this runs its own reliable streams:
/// numbered packets, selective acknowledgements, retransmission and speed control.
///
/// Every packet carries an authentication code, so outsiders can't disturb it. Secrecy comes from the channel on top.
public final class DirectTunnel: PeerTunnel, @unchecked Sendable {
    private enum Kind: UInt8 { case probe, heard, data, end, ack, alive }
    private static let payload = 1_180, window = 4_096
    public let route = PeerRoute.direct
    private let queue = DispatchQueue(label: "connection.direct", qos: .userInitiated)
    private let socket: DatagramSocket, key: SymmetricKey, isCaller: Bool
    private let onStream: @Sendable (PeerLink) -> Void
    private var places: [NetAddress] = [], chosen: NetAddress?, timer: DispatchSourceTimer?
    private var waiting: CheckedContinuation<Void, Error>?
    private var streams: [UInt32: Stream] = [:], lastStream: UInt32 = 0
    private var lastHeard = 0.0, lastAlive = 0.0, lastProbe = 0.0, closed = false
    private var questions: [Data: (NetAddress) -> Void] = [:]

    /// `secret`: random, known only to the two Macs. `onStream`: a stream the other side opened.
    public init(_ socket: DatagramSocket, secret: Data, isCaller: Bool, onStream: @escaping @Sendable (PeerLink) -> Void = { $0.close() }) {
        self.socket = socket; self.isCaller = isCaller; self.onStream = onStream
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), info: Data("connection direct".utf8), outputByteCount: 32)
        socket.start(queue) { [weak self] d, a in self?.received(d, a) }
    }
    private static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// How the outside sees this socket, or nil after about two seconds.
    public func publicAddress(via server: NetAddress) async -> NetAddress? {
        await withCheckedContinuation { c in
            queue.async {
                let id = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }.prefix(12), once = Data(id)
                var done = false
                func finish(_ a: NetAddress?) { if !done { done = true; self.questions[once] = nil; c.resume(returning: a) } }
                self.questions[once] = { finish($0) }
                for t in 0..<4 { self.queue.asyncAfter(deadline: .now() + 0.5 * Double(t)) { if t == 3 { finish(nil) } else if !done { self.socket.send(STUN.question(once), to: server) } } }
            }
        }
    }

    /// Returns once packets pass in both directions; throws if no way through opens in time.
    public func punch(to places: [NetAddress], for seconds: Double = 8) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.closed, self.waiting == nil else { return c.resume(throwing: PeerProblem.gone) }
                if self.chosen != nil { return c.resume() }
                self.places = Array(places.prefix(24)); self.waiting = c; self.lastHeard = Self.now
                let t = DispatchSource.makeTimerSource(queue: self.queue)
                t.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2)); t.setEventHandler { [weak self] in self?.tick() }
                self.timer = t; t.resume()
                self.queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
                    guard let self, self.chosen == nil else { return }
                    self.shut()
                }
            }
        }
    }
    public func open() async throws -> PeerLink {
        try await withCheckedThrowingContinuation { c in
            queue.async {
                guard !self.closed, self.chosen != nil else { return c.resume(throwing: PeerProblem.gone) }
                self.lastStream += 1
                let s = Stream(self, self.lastStream); self.streams[s.id] = s; c.resume(returning: s)
            }
        }
    }
    public func close() { queue.async { self.shut() } }
    private func shut() {
        guard !closed else { return }
        closed = true; timer?.cancel(); timer = nil; socket.close()
        waiting?.resume(throwing: RemoteError(reason: .network, message: "The routers didn’t allow a direct link.")); waiting = nil
        let all = streams.values; streams = [:]; all.forEach { $0.fail() }
    }

    private func code(_ d: Data, fromCaller: Bool) -> Data { Data(HMAC<SHA256>.authenticationCode(for: Data([fromCaller ? 1 : 0]) + d, using: key)).prefix(12) }
    private func send(_ k: Kind, _ stream: UInt32 = 0, _ n: UInt32 = 0, _ body: Data = Data(), to: NetAddress? = nil) {
        guard let to = to ?? chosen else { return }
        var d = Data(capacity: body.count + 24)
        d.append(0x80 | k.rawValue); d.append(stream.bytes); d.append(n.bytes); d.append(body)
        d.append(code(d, fromCaller: isCaller)); socket.send(d, to: to)
    }
    private func choose(_ a: NetAddress) {
        guard chosen == nil else { return }
        chosen = a; lastHeard = Self.now; waiting?.resume(); waiting = nil
    }
    private func received(_ d: Data, _ from: NetAddress) {
        guard !closed else { return }
        if d.first == 1, d.count >= 20 { let id = Data(d[8..<20]); if let a = STUN.answer(d, id) { questions[id]?(a) }; return }
        guard d.count >= 21, let first = d.first, first & 0x80 != 0, let k = Kind(rawValue: first & 0x7F),
              HMAC<SHA256>.isValidCode(d.suffix(12), of: Data([isCaller ? 0 : 1]) + d.dropLast(12), key) else { return }
        lastHeard = Self.now
        let id = d[1..<5].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, n = d[5..<9].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, body = d[9..<(d.count - 12)]
        switch k {
        case .probe: send(.heard, to: from)
        case .heard: if isCaller { choose(from); for _ in 0..<3 { send(.alive) } }
        case .alive: if !isCaller { choose(from) }
        case .data, .end:
            if !isCaller { choose(from) }
            if streams[id] == nil {
                guard !isCaller, id > lastStream, id < lastStream + 1_000, streams.count < 64 else { if k == .data || isCaller { sendGone(id, n) }; return }
                // Earlier streams whose first packets are still on their way stay welcome.
                for i in (lastStream + 1)...id { let s = Stream(self, i); streams[i] = s; onStream(s) }
                lastStream = id
            }
            streams[id]?.arrived(n, Data(body), isEnd: k == .end)
        case .ack: streams[id]?.acknowledged(n, Data(body))
        }
    }
    /// A late packet for a finished stream: confirm it, so the other side stops repeating it.
    private func sendGone(_ id: UInt32, _ n: UInt32) { send(.ack, id, n &+ 1, UInt32(Self.window).bytes) }
    private func tick() {
        let now = Self.now
        if chosen == nil {
            if now - lastProbe > 0.15 { lastProbe = now; places.forEach { send(.probe, to: $0) } }
            return
        }
        if now - lastHeard > 40 { return shut() }
        if now - lastAlive > 10 { lastAlive = now; send(.alive); send(.probe, to: chosen) }
        streams.values.forEach { $0.tick(now) }
    }

    // MARK: One reliable stream. Everything runs on the tunnel's queue.

    private final class Stream: PeerLink, @unchecked Sendable {
        struct Packet { var body: Data; var isEnd: Bool; var sentAt = 0.0; var tries = 0; var acked = false; var lost = false }
        let id: UInt32
        private let tunnel: DirectTunnel
        // Sending
        private var pending: [Data] = [], pendingBytes = 0, offset = 0, ending = false
        private var flight: [Packet] = [], base: UInt32 = 0, inFlight = 0, lostCount = 0
        private var pace = 32.0, threshold = Double.infinity, room: UInt32 = UInt32(DirectTunnel.window)
        private var rtt = 0.0, swing = 0.0, patience = 1.0, recovering = 0.0, quickest = Double.infinity, lastTimeout = 0.0, progressAt = DirectTunnel.now
        private var writers: [CheckedContinuation<Void, Error>] = []
        // Receiving
        private var expected: UInt32 = 0, early: [UInt32: (Data, Bool)] = [:], ready = Data(), ended = false, failed = false
        private var reader: CheckedContinuation<Data, Error>?
        private var owesAck = false, toldFull = false

        init(_ t: DirectTunnel, _ id: UInt32) { tunnel = t; self.id = id }

        func write(_ data: Data) async throws {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                tunnel.queue.async {
                    guard !self.failed, !self.ending else { return c.resume(throwing: PeerProblem.gone) }
                    self.pending.append(data); self.pendingBytes += data.count; self.pump()
                    if self.pendingBytes > 4 << 20 { self.writers.append(c) } else { c.resume() }
                }
            }
        }
        func read() async throws -> Data {
            try await withCheckedThrowingContinuation { c in
                tunnel.queue.async {
                    if !self.ready.isEmpty {
                        let d = self.ready; self.ready = Data(); c.resume(returning: d)
                        if self.toldFull { self.toldFull = false; self.sendAck() }
                    } else if self.ended || self.failed { c.resume(throwing: PeerProblem.gone) }
                    else { self.reader = c }
                }
            }
        }
        func close() { tunnel.queue.async { guard !self.ending, !self.failed else { return }; self.ending = true; self.pump(); self.reader?.resume(throwing: PeerProblem.gone); self.reader = nil; self.leaveIfDone() } }
        func fail() {
            guard !failed else { return }
            failed = true; flight = []; pending = []
            reader?.resume(throwing: PeerProblem.gone); reader = nil
            writers.forEach { $0.resume(throwing: PeerProblem.gone) }; writers = []
            tunnel.streams[id] = nil
        }
        private var endSent: Bool { flight.last?.isEnd == true }
        private var endDone = false
        private func leaveIfDone() { if ending, endDone { failed = true; tunnel.streams[id] = nil } }

        private func transmit(_ i: Int, _ now: Double) {
            flight[i].sentAt = now; flight[i].tries += 1; inFlight += 1
            tunnel.send(flight[i].isEnd ? .end : .data, id, base &+ UInt32(i), flight[i].body)
        }
        private func pump() {
            let now = DirectTunnel.now
            var burst = 64
            if lostCount > 0 {
                for i in flight.indices where flight[i].lost {
                    guard inFlight < Int(pace), burst > 0 else { return }
                    flight[i].lost = false; lostCount -= 1; burst -= 1; transmit(i, now)
                }
            }
            while inFlight < Int(pace), burst > 0, flight.count < Int(room), !endSent, !endDone {
                var body = Data()
                while body.count < DirectTunnel.payload, let first = pending.first {
                    let n = min(DirectTunnel.payload - body.count, first.count - offset)
                    body.append(first[(first.startIndex + offset)..<(first.startIndex + offset + n)]); offset += n
                    if offset == first.count { pending.removeFirst(); offset = 0 }
                }
                if body.isEmpty { guard ending else { break } }
                pendingBytes -= body.count
                if flight.isEmpty { progressAt = now }
                flight.append(Packet(body: body, isEnd: body.isEmpty)); burst -= 1; transmit(flight.count - 1, now)
            }
            if pendingBytes <= 2 << 20, !writers.isEmpty { let w = writers; writers = []; w.forEach { $0.resume() } }
        }
        func acknowledged(_ upTo: UInt32, _ d: Data) {
            guard d.count >= 4, !flight.isEmpty else { return }
            let now = DirectTunnel.now, count = Int(upTo &- base)
            func u32(_ at: Int) -> UInt32 { d[(d.startIndex + at)..<(d.startIndex + at + 4)].reduce(0) { $0 << 8 | UInt32($1) } }
            room = min(u32(0), 16_384)
            var fresh = 0, highest = -1
            func ack(_ i: Int) {
                guard !flight[i].acked else { return }
                flight[i].acked = true; fresh += 1; highest = max(highest, i)
                if flight[i].lost { flight[i].lost = false; lostCount -= 1 } else { inFlight -= 1 }
                if flight[i].tries == 1 {
                    let r = now - flight[i].sentAt
                    if rtt == 0 { rtt = r; swing = r / 2 } else { swing = 0.75 * swing + 0.25 * abs(rtt - r); rtt = 0.875 * rtt + 0.125 * r }
                    patience = max(0.2, rtt + 4 * swing); quickest = min(quickest, r)
                }
            }
            if count > 0, count <= flight.count { for i in 0..<count { ack(i) } }
            var at = 4
            while at + 8 <= d.count {
                let a = Int(u32(at) &- base), b = Int(u32(at + 4) &- base)
                if a >= 0, b <= flight.count, a < b { for i in a..<b { ack(i) } }
                at += 8
            }
            if fresh > 0 {
                progressAt = now
                // Answers taking much longer than they could: packets are queueing somewhere, so stop doubling.
                if pace < threshold, rtt > quickest * 1.5 + 0.004 { threshold = pace }
                if now > recovering || rtt < quickest * 1.25 { pace += pace < threshold ? Double(fresh) : Double(fresh) * max(1 / pace, 0.01) }
                pace = min(pace, Double(DirectTunnel.window))
            }
            // Packets clearly overtaken by later ones are lost.
            if highest > 3 {
                var lost = 0
                for i in 0..<(highest - 3) where !flight[i].acked && !flight[i].lost && now - flight[i].sentAt > max(rtt * 0.9, 0.001) {
                    flight[i].lost = true; lostCount += 1; inFlight -= 1; lost += 1
                }
                // A few losses without growing delay are the line's own (radio, mostly), not a sign of being too fast.
                if lost > 0, now > recovering, rtt > quickest * 1.25 + 0.002 || lost > 4 && lost * 12 > inFlight + lost { threshold = max(16, pace * 0.8); pace = threshold; recovering = now + rtt }
            }
            if count > 0, count <= flight.count {
                if flight[count - 1].isEnd { endDone = true }
                flight.removeFirst(count); base = upTo
            }
            pump(); leaveIfDone()
        }
        func tick(_ now: Double) {
            guard let first = flight.firstIndex(where: { !$0.acked }) else { return pump() }
            if now - progressAt > 30 { return fail() }
            // Nothing was confirmed for too long: take everything still on its way as lost, and start gently again.
            if now - max(progressAt, lastTimeout, lostCount == 0 ? flight[first].sentAt : 0) > patience {
                for i in flight.indices where !flight[i].acked && !flight[i].lost { flight[i].lost = true; lostCount += 1; inFlight -= 1 }
                threshold = max(32, pace * 0.7); pace = 16; recovering = now + rtt; patience = min(patience * 2, 4); lastTimeout = now
            }
            pump()
        }

        func arrived(_ n: UInt32, _ body: Data, isEnd: Bool) {
            let ahead = Int(n &- expected)
            if ahead < 1 << 20, n >= expected, !ended, early.count < DirectTunnel.window * 2 {
                early[n] = (body, isEnd)
                while let (d, last) = early.removeValue(forKey: expected) {
                    expected &+= 1
                    if last { ended = true; early = [:]; break }
                    if !ending { ready.append(d) }
                }
                if let c = reader, !ready.isEmpty || ended {
                    reader = nil
                    if ready.isEmpty { c.resume(throwing: PeerProblem.gone) } else { let d = ready; ready = Data(); c.resume(returning: d) }
                }
            }
            if !owesAck { owesAck = true; tunnel.queue.async { self.owesAck = false; self.sendAck() } }   // one for everything that just came in
        }
        private func sendAck() {
            let left = max(0, DirectTunnel.window - early.count - ready.count / DirectTunnel.payload)
            if left < DirectTunnel.window / 2 { toldFull = true }
            var d = UInt32(left).bytes
            if !early.isEmpty {
                var ranges = 0, start: UInt32?, last: UInt32 = 0
                for n in early.keys.sorted() {
                    if let s = start, n != last &+ 1 { d.append(s.bytes); d.append((last &+ 1).bytes); start = n; ranges += 1; if ranges == 100 { break } }
                    if start == nil { start = n }
                    last = n
                }
                if let s = start, ranges < 100 { d.append(s.bytes); d.append((last &+ 1).bytes) }
            }
            tunnel.send(.ack, id, expected, d)
        }
    }
}
private extension HMAC where H == SHA256 {
    /// Compares shortened codes in constant time.
    static func isValidCode(_ code: Data, of d: Data, _ key: SymmetricKey) -> Bool {
        zip(code, authenticationCode(for: d, using: key)).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
