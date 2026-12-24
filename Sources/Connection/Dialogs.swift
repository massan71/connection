import AppKit

@MainActor
enum Dialogs {
    private static var isAsking = false
    private static var waiting: [CheckedContinuation<Void, Never>] = []

    /// Shows one question at a time. It runs from the run loop, not from the task that asks: a modal window opened
    /// inside a task would hold up everything else on the main actor, so transfers and lists would freeze until it's answered.
    private static func modal<T>(_ show: @escaping @MainActor () -> T) async -> T {
        while isAsking { await withCheckedContinuation { waiting.append($0) } }
        isAsking = true
        defer { isAsking = false; if !waiting.isEmpty { waiting.removeFirst().resume() } }
        if !NSApp.isActive { NSApp.requestUserAttention(.criticalRequest) }
        return await withCheckedContinuation { c in
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { c.resume(returning: show()) } }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
    private static func run(_ a: NSAlert) async -> NSApplication.ModalResponse {
        a.window.collectionBehavior.insert(.moveToActiveSpace)   // never left behind on another desktop
        return await modal { a.runModal() }
    }
    static func pick(_ panel: NSSavePanel) async -> URL? { await modal { panel.runModal() == .OK ? panel.url : nil } }

    /// Returns the index of the button pressed.
    static func choose(_ title: String, _ text: String, _ buttons: [String], critical: Bool = false) async -> Int {
        let a = NSAlert()
        a.messageText = title; a.informativeText = text
        if critical { a.alertStyle = .critical }
        buttons.forEach { a.addButton(withTitle: $0) }
        a.buttons.first { $0.title == "Cancel" }?.keyEquivalent = "\u{1B}"
        return await run(a).rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }
    static func show(_ title: String, _ text: String) { Task { _ = await choose(title, text, ["OK"]) } }

    static func ask(_ title: String, _ text: String = "", value: String = "", secure: Bool = false, button: String = "OK") async -> String? {
        let field = secure ? NSSecureTextField() : NSTextField()
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24); field.stringValue = value
        let a = NSAlert()
        a.messageText = title; a.informativeText = text; a.accessoryView = field
        a.addButton(withTitle: button); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        return await run(a) == .alertFirstButtonReturn ? field.stringValue : nil
    }

    /// A new password, typed twice.
    static func newPassword(_ title: String, _ text: String) async -> String? {
        var problem = ""
        while true {
            let a = NSAlert(), one = NSSecureTextField(), two = NSSecureTextField()
            one.placeholderString = "Password (12 characters or more)"; two.placeholderString = "Again"
            let stack = NSStackView(views: [one, two])
            stack.orientation = .vertical; stack.frame = NSRect(x: 0, y: 0, width: 300, height: 56)
            [one, two].forEach { $0.widthAnchor.constraint(equalToConstant: 300).isActive = true }
            a.messageText = title; a.informativeText = problem.isEmpty ? text : problem + "\n\n" + text; a.accessoryView = stack
            a.addButton(withTitle: "Encrypt"); a.addButton(withTitle: "Suggest a Strong Password"); a.addButton(withTitle: "Cancel")
            a.window.initialFirstResponder = one
            switch await run(a) {
            case .alertFirstButtonReturn:
                if one.stringValue.count < 12 { problem = "That password is too short." }
                else if one.stringValue != two.stringValue { problem = "The two passwords don’t match." }
                else { return one.stringValue }
            case .alertSecondButtonReturn:
                let letters = Array("abcdefghjkmnpqrstuvwxyz23456789")
                var g = SystemRandomNumberGenerator()
                let p = (0..<6).map { _ in String((0..<4).map { _ in letters.randomElement(using: &g)! }) }.joined(separator: "-")
                if await secret("Your new password", "Save it in your password manager now. It’s only shown here.", p) { return p }
            default: return nil
            }
        }
    }

    /// Shows something that must be written down. True once the user says it is.
    static func secret(_ title: String, _ text: String, _ value: String) async -> Bool {
        let field = NSTextField(wrappingLabelWithString: value)
        field.isSelectable = true; field.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 60)
        while true {
            let a = NSAlert()
            a.messageText = title; a.informativeText = text; a.accessoryView = field
            a.addButton(withTitle: "I’ve Saved It"); a.addButton(withTitle: "Copy"); a.addButton(withTitle: "Cancel")
            switch await run(a) {
            case .alertFirstButtonReturn: return true
            case .alertSecondButtonReturn:
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(value, forType: .string)
                // Asks clipboard managers not to keep it.
                NSPasteboard.general.setString("", forType: .init("org.nspasteboard.ConcealedType"))
            default: return false
            }
        }
    }
}

/// Answers ssh's questions: from the saved password where that fits, otherwise by asking.
final class SSHQuestions: @unchecked Sendable {
    private let server: String, saved: String?, usesKey: Bool, asks: Bool
    private let lock = NSLock()
    private var typed: String?
    /// `asks`: false for work in the background, where nobody may be there to answer.
    init(server: String, saved: String?, usesKey: Bool, asks: Bool = true) { self.server = server; self.saved = saved; self.usesKey = usesKey; self.asks = asks }

    func answer(_ question: String) -> String? {
        let q = question.lowercased()
        let wantsPassword = q.contains("password") && !q.contains("new password"), wantsPassphrase = q.contains("passphrase")
        let known = { [self] in wantsPassword || (wantsPassphrase && usesKey) ? lock.withLock { typed } ?? saved : nil }
        if let k = known() { return k }
        guard asks else { return nil }
        // ssh waits on this thread, never on the main one.
        let done = DispatchSemaphore(value: 0), reply = Reply()
        Task { @MainActor in
            if q.contains("yes/no") {
                reply.text = await Dialogs.choose("Connect to “\(server)” for the first time?", question.replacingOccurrences(of: "Are you sure you want to continue connecting (yes/no/[fingerprint])?", with: "")
                    + "\nIf you can, compare this fingerprint with one from the server’s administrator. It will be remembered.", ["Connect", "Cancel"]) == 0 ? "yes" : "no"
            } else {
                reply.text = await Dialogs.ask(server, question, secure: true)
                if let t = reply.text, wantsPassword || wantsPassphrase { lock.withLock { typed = t } }
            }
            done.signal()
        }
        done.wait()
        return reply.text
    }
    private final class Reply: @unchecked Sendable { var text: String? }
}
