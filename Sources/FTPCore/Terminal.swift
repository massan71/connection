import CCurl
import Foundation

/// The screen of an xterm-style terminal: takes a program's output, keeps the picture.
public final class TerminalScreen {
    public struct Style: Equatable, Sendable {
        /// -1: default; 0–255: palette; 0x1000000 | RGB: exact colour.
        public var foreground = -1, background = -1
        public var bold = false, dim = false, italic = false, underline = false, inverse = false, strike = false
        public init() {}
    }
    public struct Cell: Equatable, Sendable {
        public var text: Character = " "
        public var style = Style()
        /// Second half of a double-width character.
        public var isTail = false
    }
    public private(set) var columns: Int, rows: Int
    public private(set) var lines: [[Cell]]
    public private(set) var history: [[Cell]] = []
    public private(set) var x = 0, y = 0
    public private(set) var showsCursor = true, title = ""
    /// Modes the keyboard side needs to know.
    public private(set) var applicationKeys = false, bracketedPaste = false
    public private(set) var isAlternate = false
    /// Answers the program asked for, to be sent back.
    public var onReply: (String) -> Void = { _ in }
    public var onBell: () -> Void = {}

    private var style = Style(), wrapPending = false, autowrap = true, insert = false, origin = false
    private var top = 0, bottom: Int
    private var saved = (x: 0, y: 0, style: Style()), main: (lines: [[Cell]], x: Int, y: Int, style: Style)?
    private var lineDrawing = [false, false], shift = 0
    private var tabs: Set<Int>
    private var lastPrinted: Character = " "
    private static let maxHistory = 10_000

    public init(columns: Int, rows: Int) {
        self.columns = max(2, columns); self.rows = max(1, rows); bottom = max(1, rows) - 1
        lines = Array(repeating: Array(repeating: Cell(), count: max(2, columns)), count: max(1, rows))
        tabs = Set(stride(from: 8, to: 1000, by: 8))
    }

    public func resize(columns c: Int, rows r: Int) {
        let c = max(2, c), r = max(1, r)
        guard c != columns || r != rows else { return }
        func fit(_ l: [Cell]) -> [Cell] { l.count >= c ? Array(l.prefix(c)) : l + Array(repeating: Cell(), count: c - l.count) }
        lines = lines.map(fit); if let old = main { main?.lines = old.lines.map(fit) }
        while lines.count > r {
            if y < lines.count - 1 { lines.removeLast() } else { let l = lines.removeFirst(); if !isAlternate { history.append(l) }; y -= 1 }
        }
        while lines.count < r {
            if !isAlternate, let l = history.popLast() { lines.insert(fit(l), at: 0); y += 1 } else { lines.append(Array(repeating: Cell(), count: c)) }
        }
        if var m = main {
            while m.lines.count > r { m.lines.removeFirst(); m.y = max(0, m.y - 1) }
            while m.lines.count < r { m.lines.append(Array(repeating: Cell(), count: c)) }
            main = m
        }
        columns = c; rows = r; top = 0; bottom = r - 1; x = min(x, c - 1); y = min(max(y, 0), r - 1); wrapPending = false
    }

    // MARK: Reading output

    private enum Mode { case ground, escape, csi, osc, oscEscape, string, stringEscape, charset(Int), hash }
    private var mode = Mode.ground, parameters = "", text = "", utf8: [UInt8] = [], need = 0

    public func feed(_ data: Data) { for b in data { byte(b) } }

    private func byte(_ b: UInt8) {
        if need > 0 {
            if b & 0xC0 == 0x80 {
                utf8.append(b); need -= 1
                if need == 0 { scalar(String(decoding: utf8, as: UTF8.self).unicodeScalars.first ?? "\u{FFFD}") }
                return
            }
            need = 0; scalar("\u{FFFD}")
        }
        switch b {
        case 0xC2...0xDF: utf8 = [b]; need = 1
        case 0xE0...0xEF: utf8 = [b]; need = 2
        case 0xF0...0xF4: utf8 = [b]; need = 3
        case 0x80...: scalar("\u{FFFD}")
        default: scalar(UnicodeScalar(b))
        }
    }

    private func scalar(_ s: UnicodeScalar) {
        let v = s.value
        switch mode {
        case .osc, .string:
            if v == 0x1B { if case .osc = mode { mode = .oscEscape } else { mode = .stringEscape } }
            else if v == 7 { if case .osc = mode { finishOSC() }; mode = .ground }
            else if text.utf8.count < 4096 { text.unicodeScalars.append(s) }
            return
        case .oscEscape: if v == 0x5C { finishOSC() }; mode = .ground; return
        case .stringEscape: mode = .ground; return
        default: break
        }
        if v < 32 || v == 127 { control(v); return }
        switch mode {
        case .ground: print(s)
        case .escape: escape(s)
        case .csi:
            if (0x40...0x7E).contains(v) { mode = .ground; csi(Character(s)) } else if parameters.count < 256 { parameters.unicodeScalars.append(s) }
        case .charset(let i): lineDrawing[i] = s == "0"; mode = .ground
        case .hash:
            if s == "8" { for r in 0..<rows { for c in 0..<columns { lines[r][c] = Cell(text: "E") } } }
            mode = .ground
        default: mode = .ground
        }
    }

    private func control(_ v: UInt32) {
        switch v {
        case 7: onBell()
        case 8: if x > 0 { x -= 1 }; wrapPending = false
        case 9: x = (x + 1..<columns).first { tabs.contains($0) } ?? columns - 1
        case 10, 11, 12: lineFeed()
        case 13: x = 0; wrapPending = false
        case 14: shift = 1
        case 15: shift = 0
        case 24, 26: mode = .ground
        case 27: mode = .escape
        default: break
        }
    }

    private func escape(_ s: UnicodeScalar) {
        mode = .ground
        switch s {
        case "[": mode = .csi; parameters = ""
        case "]": mode = .osc; text = ""
        case "P", "X", "^", "_": mode = .string; text = ""
        case "(": mode = .charset(0)
        case ")": mode = .charset(1)
        case "*", "+": mode = .charset(1)
        case "#": mode = .hash
        case "7": saved = (x, y, style)
        case "8": x = min(saved.x, columns - 1); y = min(saved.y, rows - 1); style = saved.style; wrapPending = false
        case "D": lineFeed()
        case "E": x = 0; lineFeed()
        case "H": tabs.insert(x)
        case "M": if y == top { scroll(-1) } else if y > 0 { y -= 1 }
        case "c":
            let old = history, c = columns, r = rows
            style = Style(); lines = Array(repeating: Array(repeating: Cell(), count: c), count: r); history = old
            x = 0; y = 0; top = 0; bottom = r - 1; main = nil; isAlternate = false; showsCursor = true; applicationKeys = false
            bracketedPaste = false; autowrap = true; insert = false; origin = false; lineDrawing = [false, false]; shift = 0; wrapPending = false
        default: break
        }
    }

    private func finishOSC() {
        let p = text.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
        if p.count == 2, p[0] == "0" || p[0] == "2" { title = String(p[1].prefix(200)) }
        // Clipboard access (OSC 52) is left out on purpose: a server shouldn't read or change it.
    }

    private static let drawing: [Character: Character] = [
        "`": "◆", "a": "▒", "f": "°", "g": "±", "j": "┘", "k": "┐", "l": "┌", "m": "└", "n": "┼", "o": "⎺", "p": "⎻", "q": "─", "r": "⎼", "s": "⎽",
        "t": "├", "u": "┤", "v": "┴", "w": "┬", "x": "│", "y": "≤", "z": "≥", "{": "π", "|": "≠", "}": "£", "~": "·"]

    static func width(_ s: UnicodeScalar) -> Int {
        let v = s.value
        if v < 0x300 { return 1 }
        switch s.properties.generalCategory { case .nonspacingMark, .enclosingMark, .format: return 0; default: break }
        if (0x1100...0x115F).contains(v) || (0x2E80...0x303E).contains(v) || (0x3041...0xA4CF).contains(v) || (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v)
            || (0xFE30...0xFE6F).contains(v) || (0xFF00...0xFF60).contains(v) || (0xFFE0...0xFFE6).contains(v) || (0x20000...0x3FFFD).contains(v)
            || s.properties.isEmojiPresentation { return 2 }
        return 1
    }

    private func print(_ s: UnicodeScalar) {
        let w = Self.width(s)
        if w == 0 {   // accents join the character before
            var cx = wrapPending ? x : x - 1
            if cx > 0, lines[y][cx].isTail { cx -= 1 }
            if cx >= 0 { var t = String(lines[y][cx].text); t.unicodeScalars.append(s); if t.count == 1 { lines[y][cx].text = Character(t) } }
            return
        }
        var ch = Character(s)
        if lineDrawing[shift], let d = Self.drawing[ch] { ch = d }
        put(ch, w)
    }
    private func put(_ ch: Character, _ w: Int) {
        if wrapPending || x + w > columns { if autowrap { x = 0; lineFeed() } else { x = columns - w } }
        if insert { lines[y].insert(contentsOf: Array(repeating: Cell(), count: w), at: x); lines[y].removeLast(w) }
        // Overwriting half of a wide character clears its other half.
        if lines[y][x].isTail, x > 0 { lines[y][x - 1].text = " " }
        if x + w < columns, lines[y][x + w].isTail { lines[y][x + w] = Cell() }
        lines[y][x] = Cell(text: ch, style: style)
        if w == 2 { lines[y][x + 1] = Cell(text: " ", style: style, isTail: true) }
        lastPrinted = ch
        if x + w >= columns { x = columns - 1; wrapPending = true } else { x += w; wrapPending = false }
    }

    private var blank: Cell { var c = Cell(); c.style.background = style.background; return c }
    private func lineFeed() {
        wrapPending = false
        if y == bottom { scroll(1) } else if y < rows - 1 { y += 1 }
    }
    private func scroll(_ n: Int, from start: Int? = nil) {
        let first = start ?? top
        guard first <= bottom else { return }
        let empty = Array(repeating: blank, count: columns)
        for _ in 0..<min(abs(n), bottom - first + 1) {
            if n > 0 {
                let gone = lines.remove(at: first)
                lines.insert(empty, at: bottom)
                if first == 0, start == nil, !isAlternate {
                    history.append(gone)
                    if history.count > Self.maxHistory + 500 { history.removeFirst(500) }
                }
            } else { lines.remove(at: bottom); lines.insert(empty, at: first) }
        }
    }
    private func erase(_ row: Int, _ range: Range<Int>) { for c in range.clamped(to: 0..<columns) { lines[row][c] = blank } }

    private func csi(_ f: Character) {
        let marker = parameters.first.flatMap { "?>=!".contains($0) ? $0 : nil }
        let suffix = parameters.last.flatMap { " $\"'".contains($0) ? $0 : nil }
        let body = parameters.dropFirst(marker == nil ? 0 : 1).dropLast(suffix == nil ? 0 : 1)
        let p = body.split(separator: ";", omittingEmptySubsequences: false).map { min(Int($0.split(separator: ":").first ?? "") ?? 0, 100_000) }
        func n(_ i: Int = 0) -> Int { i < p.count && p[i] > 0 ? p[i] : 1 }
        if marker == "?" { if f == "h" || f == "l" { p.forEach { setMode($0, f == "h") } }; return }
        if marker == ">" { if f == "c" { onReply("\u{1B}[>0;10;0c") }; return }
        if marker != nil || suffix != nil { return }
        if !"mhlrc".contains(f) { wrapPending = false }
        switch f {
        case "A": y = max(y >= top ? top : 0, y - n())
        case "B", "e": y = min(y <= bottom ? bottom : rows - 1, y + n())
        case "C", "a": x = min(columns - 1, x + n())
        case "D": x = max(0, x - n())
        case "E": y = min(bottom, y + n()); x = 0
        case "F": y = max(top, y - n()); x = 0
        case "G", "`": x = min(columns, n()) - 1
        case "d": y = min(rows, n()) - 1
        case "H", "f": y = min(origin ? bottom : rows - 1, n() - 1 + (origin ? top : 0)); x = min(columns, n(1)) - 1
        case "J":
            switch p.first ?? 0 {
            case 0: erase(y, x..<columns); for r in y + 1..<max(rows, y + 1) { erase(r, 0..<columns) }
            case 1: for r in 0..<y { erase(r, 0..<columns) }; erase(y, 0..<x + 1)
            case 3: history = []
            default: for r in 0..<rows { erase(r, 0..<columns) }
            }
        case "K":
            switch p.first ?? 0 { case 0: erase(y, x..<columns); case 1: erase(y, 0..<x + 1); default: erase(y, 0..<columns) }
        case "L": if (top...bottom).contains(y) { scroll(-n(), from: y); x = 0 }
        case "M": if (top...bottom).contains(y) { scroll(n(), from: y); x = 0 }
        case "P": let k = min(n(), columns - x); lines[y].removeSubrange(x..<x + k); lines[y] += Array(repeating: blank, count: k)
        case "@": let k = min(n(), columns - x); lines[y].insert(contentsOf: Array(repeating: blank, count: k), at: x); lines[y].removeLast(k)
        case "X": erase(y, x..<min(columns, x + n()))
        case "S": scroll(n())
        case "T": scroll(-n())
        case "b": for _ in 0..<min(n(), columns * rows) { put(lastPrinted, 1) }
        case "I": for _ in 0..<min(n(), columns) { control(9) }
        case "Z": for _ in 0..<min(n(), columns) { x = tabs.filter { $0 < x }.max() ?? 0 }
        case "g": if p.first == 3 { tabs = [] } else { tabs.remove(x) }
        case "m": setStyle(body)
        case "r":
            let t = n() - 1, b = p.count > 1 && p[1] > 0 ? min(p[1], rows) - 1 : rows - 1
            if t < b { top = t; bottom = b; x = 0; y = origin ? t : 0; wrapPending = false }
        case "s": saved = (x, y, style)
        case "u": x = min(saved.x, columns - 1); y = min(saved.y, rows - 1)
        case "h", "l": if p.contains(4) { insert = f == "h" }
        case "n": if p.first == 6 { onReply("\u{1B}[\(y + 1);\(x + 1)R") } else if p.first == 5 { onReply("\u{1B}[0n") }
        case "c": onReply("\u{1B}[?62;22c")
        default: break
        }
    }

    private func setMode(_ m: Int, _ on: Bool) {
        switch m {
        case 1: applicationKeys = on
        case 6: origin = on; x = 0; y = on ? top : 0
        case 7: autowrap = on
        case 25: showsCursor = on
        case 2004: bracketedPaste = on
        case 47, 1047, 1049:
            if on, !isAlternate {
                main = (lines, x, y, style); isAlternate = true
                lines = Array(repeating: Array(repeating: Cell(), count: columns), count: rows)
            } else if !on, isAlternate, let m = main {
                (lines, x, y, style) = (m.lines, min(m.x, columns - 1), min(m.y, rows - 1), m.style); main = nil; isAlternate = false
            }
            top = 0; bottom = rows - 1; wrapPending = false
        default: break
        }
    }

    private func setStyle(_ body: Substring) {
        var p = body.split(separator: ";", omittingEmptySubsequences: false).flatMap { part -> [Int] in
            let s = part.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
            // "38:2::r:g:b" has an extra empty field compared with "38;2;r;g;b".
            if s.count == 6, s[0] == 38 || s[0] == 48, s[1] == 2 { return [s[0], 2, s[3], s[4], s[5]] }
            if s.count == 2, s[0] == 4 { return [s[1] == 0 ? 24 : 4] }
            return s
        }[...]
        while let c = p.popFirst() {
            switch c {
            case 0: style = Style()
            case 1: style.bold = true
            case 2: style.dim = true
            case 3: style.italic = true
            case 4, 21: style.underline = true
            case 7: style.inverse = true
            case 9: style.strike = true
            case 22: style.bold = false; style.dim = false
            case 23: style.italic = false
            case 24: style.underline = false
            case 27: style.inverse = false
            case 29: style.strike = false
            case 30...37: style.foreground = c - 30
            case 40...47: style.background = c - 40
            case 90...97: style.foreground = c - 82
            case 100...107: style.background = c - 92
            case 39: style.foreground = -1
            case 49: style.background = -1
            case 38, 48:
                var colour = -1
                if let kind = p.popFirst() {
                    if kind == 5, let v = p.popFirst() { colour = v & 255 }
                    else if kind == 2, p.count >= 3 { let r = p.removeFirst() & 255, g = p.removeFirst() & 255, b = p.removeFirst() & 255; colour = 0x1000000 | r << 16 | g << 8 | b }
                }
                if c == 38 { style.foreground = colour } else { style.background = colour }
            default: break
            }
        }
    }
    public func text(_ line: [Cell]) -> String {
        var s = String(line.filter { !$0.isTail }.map(\.text))
        while s.last == " " { s.removeLast() }
        return s
    }
}

/// `ssh` running on a terminal of its own.
public final class SSHShell: @unchecked Sendable {
    private let fd: Int32, pid: Int32
    private let askpass: AskpassServer
    private let lock = NSLock()
    private var ended = false
    private let output = DispatchQueue(label: "connection.terminal-input")

    /// `onOutput` and `onExit` are called on a background thread.
    public init(_ endpoint: SSHEndpoint, directory: String? = nil, columns: Int, rows: Int, answer: @escaping AskpassServer.Answer,
                onOutput: @escaping @Sendable (Data) -> Void, onExit: @escaping @Sendable (Int32) -> Void) throws {
        askpass = try AskpassServer(answer: answer)
        var arguments = ["ssh"] + endpoint.arguments(flags: ["-t"])
        if let directory {   // start in the folder shown in the browser
            arguments.append("cd '\(directory.replacingOccurrences(of: "'", with: "'\\''"))' 2>/dev/null; exec \"$SHELL\" -l")
        }
        var environment = askpass.environment
        environment["TERM"] = "xterm-256color"
        let argv = arguments.map { strdup($0) } + [nil], envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var child: Int32 = 0
        let master = cc_spawn_pty("/usr/bin/ssh", argv, envp, Int32(columns), Int32(rows), &child)
        guard master >= 0 else { throw LocalFile.error("Can’t open a terminal") }
        fd = master; pid = child
        Thread.detachNewThread { [self] in
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = read(master, &buffer, buffer.count)
                if n > 0 { onOutput(Data(buffer[..<n])) } else if n < 0 && errno == EINTR { continue } else { break }
            }
            var status: Int32 = 0
            while waitpid(child, &status, 0) < 0 && errno == EINTR {}
            lock.withLock { ended = true }
            output.sync { _ = close(master) }
            askpass.stop()
            onExit(status & 0x7F == 0 ? (status >> 8) & 0xFF : -1)
        }
    }
    public func send(_ data: Data) {
        output.async { [self] in
            let bytes = [UInt8](data); var sent = 0
            while sent < bytes.count, !lock.withLock({ ended }) {
                let n = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if n > 0 { sent += n } else if errno != EINTR { return }
            }
        }
    }
    public func resize(columns: Int, rows: Int) { lock.withLock { if !ended { cc_resize_pty(fd, Int32(columns), Int32(rows)) } } }
    public func stop() { lock.withLock { if !ended { kill(pid, SIGHUP) } } }
}
