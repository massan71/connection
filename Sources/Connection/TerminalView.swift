import AppKit
import FTPCore
import SwiftUI

struct TerminalWindow: View {
    let live: LiveServer
    @State private var title = ""
    var body: some View {
        TerminalRepresentable(live: live, title: $title).navigationTitle(title.isEmpty ? live.server.title : title).navigationSubtitle(live.server.host)
            .background(Color(nsColor: TerminalNSView.paper))
    }
}
private struct TerminalRepresentable: NSViewRepresentable {
    let live: LiveServer
    @Binding var title: String
    func makeNSView(context: Context) -> TerminalNSView {
        let v = TerminalNSView()
        v.start(live.factory); v.onTitle = { t in DispatchQueue.main.async { title = t } }
        return v
    }
    func updateNSView(_ v: TerminalNSView, context: Context) {}
    static func dismantleNSView(_ v: TerminalNSView, coordinator: ()) { v.shell?.stop() }
}

final class TerminalNSView: NSView, NSTextInputClient {
    static let paper = NSColor(srgbRed: 0.09, green: 0.10, blue: 0.13, alpha: 1), ink = NSColor(white: 0.9, alpha: 1)
    private static let palette: [NSColor] = {
        let base = [0x2E3440, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xD8DEE9, 0x6B7385, 0xFF7A85, 0xB5E890, 0xFFD68A, 0x82C4FF, 0xDE9BF2, 0x7FD6E0, 0xFFFFFF].map(rgb)
        let steps = [0, 95, 135, 175, 215, 255]
        let cube = (0..<216).map { rgb(steps[$0 / 36] << 16 | steps[$0 / 6 % 6] << 8 | steps[$0 % 6]) }
        return base + cube + (0..<24).map { let v = 8 + $0 * 10; return rgb(v << 16 | v << 8 | v) }
    }()
    private static func rgb(_ v: Int) -> NSColor { NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1) }

    private let screen = TerminalScreen(columns: 80, rows: 24)
    private(set) var shell: SSHShell?
    private var factory: SessionFactory?
    var onTitle: (String) -> Void = { _ in }
    private let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular), bold = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .bold)
    private lazy var cell = CGSize(width: ("M" as NSString).size(withAttributes: [.font: font]).width, height: ceil(font.ascender - font.descender + font.leading) + 2)
    private var scrollBack = 0, scrollRest: CGFloat = 0
    private var selection: (from: (row: Int, column: Int), to: (row: Int, column: Int))?   // rows count from the top of history
    private var marked = "", ended = false, drawPending = false
    private let inset: CGFloat = 6

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() { window?.makeFirstResponder(self) }

    func start(_ f: SessionFactory) { factory = f }
    private func launch() {
        guard shell == nil, !ended, let f = factory else { return }
        screen.onReply = { [weak self] in self?.shell?.send(Data($0.utf8)) }
        screen.onBell = { NSSound.beep() }
        do {
            shell = try SSHShell(f.ssh, columns: screen.columns, rows: screen.rows, answer: { [questions = f.questions] in questions.answer($0) },
                                 onOutput: { [weak self] d in DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(d) } } },
                                 onExit: { [weak self] c in DispatchQueue.main.async { MainActor.assumeIsolated { self?.finished(c) } } })
        } catch { received(Data(error.localizedDescription.utf8)) }
    }
    private func received(_ d: Data) {
        let before = screen.history.count
        screen.feed(d)
        if scrollBack > 0 { scrollBack = min(scrollBack + max(0, screen.history.count - before), screen.history.count) }   // stay on what's being read
        onTitle(screen.title); redraw()
    }
    private func finished(_ code: Int32) { ended = true; shell = nil; received(Data("\r\n\u{1B}[0;2m[Session ended]\u{1B}[0m\r\n".utf8)) }
    private func redraw() {
        guard !drawPending else { return }
        drawPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { [weak self] in self?.drawPending = false; self?.needsDisplay = true }
    }
    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        guard s.width > 60, s.height > 40 else { return }
        screen.resize(columns: Int((s.width - inset * 2) / cell.width), rows: Int((s.height - inset * 2) / cell.height))
        shell?.resize(columns: screen.columns, rows: screen.rows); launch(); needsDisplay = true
    }

    private func line(_ row: Int) -> [TerminalScreen.Cell] { row < screen.history.count ? screen.history[row] : screen.lines[min(row - screen.history.count, screen.rows - 1)] }
    private var firstRow: Int { screen.history.count - min(scrollBack, screen.history.count) }
    private func colour(_ v: Int, _ fallback: NSColor) -> NSColor { v < 0 ? fallback : v < 256 ? Self.palette[v] : Self.rgb(v & 0xFFFFFF) }

    override func draw(_ dirty: NSRect) {
        Self.paper.setFill(); bounds.fill()
        for r in 0..<screen.rows {
            let row = firstRow + r, cells = line(row), y = inset + CGFloat(r) * cell.height
            var c = 0
            while c < min(cells.count, screen.columns) {
                let style = cells[c].style, chosen = isSelected(row, c)
                var end = c + 1
                // Plain text is drawn in runs; anything else cell by cell, so columns always line up.
                let simple = cells[c].text.isASCII
                while simple, end < min(cells.count, screen.columns), cells[end].style == style, cells[end].text.isASCII, !cells[end].isTail, isSelected(row, end) == chosen { end += 1 }
                if !simple, end < cells.count, cells[end].isTail { end += 1 }
                var front = colour(style.bold && (0..<8).contains(style.foreground) ? style.foreground + 8 : style.foreground, Self.ink), rear = colour(style.background, Self.paper)
                if style.inverse { swap(&front, &rear) }
                if chosen { rear = .selectedTextBackgroundColor }
                if style.dim { front = front.withAlphaComponent(0.6) }
                let rect = NSRect(x: inset + CGFloat(c) * cell.width, y: y, width: CGFloat(end - c) * cell.width, height: cell.height)
                if rear != Self.paper { rear.setFill(); rect.fill() }
                let text = String(cells[c..<end].filter { !$0.isTail }.map(\.text))
                if text.contains(where: { $0 != " " }) || style.underline {
                    var a: [NSAttributedString.Key: Any] = [.font: style.bold ? bold : font, .foregroundColor: front]
                    if style.underline { a[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                    if style.strike { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                    if style.italic { a[.obliqueness] = 0.15 }
                    (text as NSString).draw(at: rect.origin, withAttributes: a)
                }
                c = end
            }
        }
        if screen.showsCursor, scrollBack == 0, !ended {
            let r = NSRect(x: inset + CGFloat(screen.x) * cell.width, y: inset + CGFloat(screen.y) * cell.height, width: cell.width, height: cell.height)
            Self.ink.withAlphaComponent(0.6).set()
            if window?.firstResponder === self && window?.isKeyWindow == true { r.fill(using: .sourceOver) } else { r.frame() }
            if !marked.isEmpty { (marked as NSString).draw(at: r.origin, withAttributes: [.font: font, .foregroundColor: Self.ink, .backgroundColor: NSColor.darkGray, .underlineStyle: 1]) }
        }
    }

    // MARK: Keyboard

    private func send(_ s: String) { scrollBack = 0; selection = nil; shell?.send(Data(s.utf8)); needsDisplay = true }
    override func keyDown(with e: NSEvent) {
        let ss3 = screen.applicationKeys ? "\u{1B}O" : "\u{1B}["
        if e.modifierFlags.contains(.control), !e.modifierFlags.contains(.command), let c = e.charactersIgnoringModifiers?.lowercased().unicodeScalars.first {
            switch c {
            case "a"..."z": return send(String(UnicodeScalar(c.value - 96)!))
            case " ", "@", "2": return send("\0")
            case "[": return send("\u{1B}")
            case "\\": return send("\u{1C}")
            case "]": return send("\u{1D}")
            default: break
            }
        }
        switch e.specialKey {
        case .upArrow?: send(ss3 + "A"); case .downArrow?: send(ss3 + "B")
        case .rightArrow?: send(e.modifierFlags.contains(.option) ? "\u{1B}f" : ss3 + "C")
        case .leftArrow?: send(e.modifierFlags.contains(.option) ? "\u{1B}b" : ss3 + "D")
        case .home?: send(ss3 + "H"); case .end?: send(ss3 + "F")
        case .pageUp?: send("\u{1B}[5~"); case .pageDown?: send("\u{1B}[6~"); case .deleteForward?: send("\u{1B}[3~")
        case .carriageReturn?, .enter?: marked.isEmpty ? send("\r") : interpretKeyEvents([e])
        case .delete?: marked.isEmpty ? send(e.modifierFlags.contains(.option) ? "\u{1B}\u{7F}" : "\u{7F}") : interpretKeyEvents([e])
        case .tab?: send("\t"); case .backTab?: send("\u{1B}[Z")
        case .f1?: send("\u{1B}OP"); case .f2?: send("\u{1B}OQ"); case .f3?: send("\u{1B}OR"); case .f4?: send("\u{1B}OS")
        case .f5?: send("\u{1B}[15~"); case .f10?: send("\u{1B}[21~")
        default: if e.keyCode == 53, marked.isEmpty { send("\u{1B}") } else { interpretKeyEvents([e]) }
        }
    }
    func insertText(_ s: Any, replacementRange: NSRange) { marked = ""; send((s as? NSAttributedString)?.string ?? s as? String ?? "") }
    func setMarkedText(_ s: Any, selectedRange: NSRange, replacementRange: NSRange) { marked = (s as? NSAttributedString)?.string ?? s as? String ?? ""; needsDisplay = true }
    func unmarkText() { marked = ""; needsDisplay = true }
    func hasMarkedText() -> Bool { !marked.isEmpty }
    func markedRange() -> NSRange { marked.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: marked.utf16.count) }
    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func attributedSubstring(forProposedRange r: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for p: NSPoint) -> Int { 0 }
    func firstRect(forCharacterRange r: NSRange, actualRange: NSRangePointer?) -> NSRect {
        window?.convertToScreen(convert(NSRect(x: inset + CGFloat(screen.x) * cell.width, y: inset + CGFloat(screen.y) * cell.height, width: 1, height: cell.height), to: nil)) ?? .zero
    }
    override func doCommand(by selector: Selector) {}

    // MARK: Mouse, copy and paste

    private func position(_ e: NSEvent) -> (row: Int, column: Int) {
        let p = convert(e.locationInWindow, from: nil)
        return (firstRow + min(max(Int((p.y - inset) / cell.height), 0), screen.rows - 1), min(max(Int(((p.x - inset) / cell.width).rounded()), 0), screen.columns))
    }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); let p = position(e); selection = (p, p); needsDisplay = true }
    override func mouseDragged(with e: NSEvent) { selection?.to = position(e); needsDisplay = true }
    override func mouseUp(with e: NSEvent) { if let s = selection, s.from == s.to { selection = nil; needsDisplay = true } }
    private func isSelected(_ row: Int, _ c: Int) -> Bool {
        guard let s = selection else { return false }
        let (a, b) = s.from <= s.to ? (s.from, s.to) : (s.to, s.from)
        return (row, c) >= a && (row, c) < b
    }
    override func scrollWheel(with e: NSEvent) {
        guard !screen.isAlternate else { return }
        scrollRest += e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / cell.height : e.scrollingDeltaY * 3
        let n = Int(scrollRest); scrollRest -= CGFloat(n)
        if n != 0 { scrollBack = min(max(0, scrollBack + n), screen.history.count); needsDisplay = true }
    }
    @objc func copy(_ sender: Any?) {
        guard let s = selection else { return }
        let (a, b) = s.from <= s.to ? (s.from, s.to) : (s.to, s.from)
        let text = (a.row...b.row).map { r -> String in
            let l = line(r), from = r == a.row ? a.column : 0, to = r == b.row ? b.column : l.count
            return from < min(to, l.count) ? screen.text(Array(l[from..<min(to, l.count)])) : ""
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }
    @objc func paste(_ sender: Any?) {
        guard var s = NSPasteboard.general.string(forType: .string) else { return }
        // Pasted text must not be able to end the paste early and run as commands.
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 || "\n\t\r".unicodeScalars.contains($0) })).replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        if !screen.bracketedPaste, s.contains("\r") {
            Task { if await Dialogs.choose("Paste several lines?", "Each line may run as a command right away.", ["Paste", "Cancel"]) == 0 { send(s) } }
            return
        }
        send(screen.bracketedPaste ? "\u{1B}[200~\(s)\u{1B}[201~" : s)
    }
}
