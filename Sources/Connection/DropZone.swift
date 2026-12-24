import AppKit
import FTPCore

/// The icon in the menu bar: files dropped on it go to one chosen folder on a server.
@MainActor
final class DropZone: NSObject, NSMenuDelegate, NSWindowDelegate {
    static let setting = "showsDropZone", server = "dropZoneServer", folder = "dropZoneFolder"
    private unowned let app: AppModel
    private var item: NSStatusItem?
    private var isOver = false
    init(_ app: AppModel) { self.app = app; super.init() }

    var target: Server? { UserDefaults.standard.string(forKey: Self.server).flatMap { id in app.servers.first { $0.id.uuidString == id } } }
    var isShown: Bool { item != nil }

    func update() {
        guard Prefs.bool(Self.setting, false) else { if let item { NSStatusBar.system.removeStatusItem(item) }; item = nil; return }
        guard item == nil else { return }
        let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength), menu = NSMenu()
        menu.delegate = self; i.menu = menu; item = i
        i.button?.window?.registerForDraggedTypes([.fileURL]); i.button?.window?.delegate = self
        draw()
    }
    /// Redraws itself whenever a transfer starts or ends.
    private func draw() {
        guard item != nil else { return }
        let running = withObservationTracking { app.transfers.contains { $0.state == .running } } onChange: { DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.draw() } } }
        item?.button?.image = NSImage(systemSymbolName: isOver ? "tray.and.arrow.down.fill" : running ? "arrow.up.circle.fill" : "arrow.up.arrow.down.circle", accessibilityDescription: "Connection")
        item?.button?.toolTip = target.map { "Drop files here to send them to “\($0.title)”" } ?? "Connection"
    }

    // MARK: Dropping

    @objc func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { guard target != nil else { return [] }; isOver = true; draw(); return .copy }
    @objc func draggingExited(_ s: NSDraggingInfo?) { isOver = false; draw() }
    @objc func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        isOver = false; draw()
        let urls = s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        Task { await send(urls) }
        return true
    }
    func send(_ urls: [URL]) async {
        guard let s = target else { return Dialogs.show("Where should they go?", "Choose a server for the menu bar icon in Preferences > Transfers.") }
        do {
            guard let l = try await app.connect(s) else { return }
            let goal = Pane(); goal.app = app
            let folder = UserDefaults.standard.string(forKey: Self.folder) ?? ""
            await goal.visit(l, folder.isEmpty ? l.home : RemotePath.normalize(folder))
            if let e = goal.error { throw RemoteError(reason: .refused, message: e) }
            for (folder, urls) in Dictionary(grouping: urls, by: { $0.standardizedFileURL.deletingLastPathComponent().path }) {
                let source = Pane(); source.app = app
                await source.visit(nil, folder)
                let names = Set(urls.map(\.lastPathComponent))
                app.copy(source.entries.filter { names.contains($0.name) }, from: source, to: goal)
            }
        } catch { Dialogs.show("Couldn’t send to “\(s.title)”", error.localizedDescription) }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector? = nil) { let i = NSMenuItem(title: title, action: action, keyEquivalent: ""); i.target = self; menu.addItem(i) }
        add(target.map { "Drop Files Here to Send Them to “\($0.title)”" } ?? "Choose a Server in Preferences > Transfers")
        if target != nil { add("Send Files…", #selector(choose)) }
        let running = app.transfers.filter { $0.state == .running }
        if !running.isEmpty { menu.addItem(.separator()); running.prefix(5).forEach { add("\($0.title): \(Int($0.fraction * 100))%") } }
        if !app.auto.watches.isEmpty {
            menu.addItem(.separator())
            for w in app.auto.watches { add("\(app.auto.name(w.server)): " + (w.findings.isEmpty ? w.problem != nil ? "couldn’t be checked" : "nothing unexpected" : "\(w.findings.count) unexpected change\(w.findings.count == 1 ? "" : "s")"), #selector(open)) }
        }
        menu.addItem(.separator())
        add("Open Connection", #selector(open))
        let quit = NSMenuItem(title: "Quit Connection", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""); menu.addItem(quit)
    }
    @objc private func open() { NSApp.activate(); app.showWindow?() }
    @objc private func choose() {
        NSApp.activate()
        let o = NSOpenPanel(); o.allowsMultipleSelection = true; o.canChooseDirectories = true; o.prompt = "Send"
        Task { if await Dialogs.pick(o) != nil { await send(o.urls) } }
    }
}
