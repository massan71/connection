import FTPCore
import SwiftUI
import UserNotifications

struct ConnectionApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) private var delegate
    @State private var app = AppModel()
    @AppStorage(BookmarkBar.setting) private var showsBookmarks = true
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Connection", id: "main") {
            MainView().environment(app).frame(minWidth: 900, minHeight: 600).onAppear { delegate.app = app; app.showWindow = { openWindow(id: "main") }; app.auto.start(); app.dropZone.update(); app.reopenLast() }
        }
        .defaultSize(width: 1180, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Connection…") { app.editing = Prefs.newServer }.keyboardShortcut("n")
                Button("Pair a Mac…") { app.isPairing = true }
                Button("New Folder…") { Task { await app.active.newFolder() } }.keyboardShortcut("n", modifiers: [.command, .shift]).disabled(!app.active.isOpen)
            }
            CommandGroup(replacing: .undoRedo) { UndoButtons(app: app) }
            CommandGroup(before: .toolbar) {
                Toggle("Show Bookmark Bar", isOn: $showsBookmarks).keyboardShortcut("b", modifiers: [.command, .shift])
                Divider()
                ForEach(Panel.allCases) { p in Toggle(p.name, isOn: Binding(get: { app.active.panel == p }, set: { app.active.show($0 ? p : nil) })).keyboardShortcut(p.key, modifiers: [.command, .option]) }
                Divider()
            }
            CommandGroup(after: .textEditing) { Button("Search Servers…") { app.sheet = .search }.keyboardShortcut("f") }
            CommandMenu("Go") {
                Button("Back") { Task { await app.active.goBack() } }.keyboardShortcut("[").disabled(!app.active.canGoBack)
                Button("Enclosing Folder") { Task { await app.active.go(RemotePath.parent(app.active.path)) } }.keyboardShortcut(.upArrow)
                    .disabled(!app.active.isOpen || app.active.path == "/")
                Button("Reload") { Task { await app.active.reload() } }.keyboardShortcut("r").disabled(!app.active.isOpen)
                Divider()
                Button("Copy to Other Side") { app.copy(app.active.selected, from: app.active, to: app.other(app.active)) }.keyboardShortcut(.return, modifiers: [.command])
                    .disabled(app.active.selected.isEmpty || !app.other(app.active).isOpen)
                Menu("Hand Over to") { ForEach(app.servers.filter { $0.kind == .mac }) { m in Button("\(m.title)…") { app.handingOver = HandoverRequest(items: app.active.selected, from: app.active, to: m) } } }
                    .disabled(app.active.selected.isEmpty || app.macs.peers.isEmpty)
                Button("Check a Handover Proof…") { app.macs.checkProof() }
                Button(app.compares ? "Stop Comparing" : "Compare Both Sides") { app.compares.toggle() }.keyboardShortcut("k")
                Button(app.active.showsHidden ? "Don’t Show Hidden Files" : "Show Hidden Files") { app.active.showsHidden.toggle() }.keyboardShortcut(".", modifiers: [.command, .shift])
            }
            CommandMenu("Server") { if let l = app.active.live { ServerActions(app: app, pane: app.active, l: l) } else { Text("Not connected") } }
        }
        WindowGroup("Terminal", for: UUID.self) { $id in
            if let id, let live = app.live[id] { TerminalWindow(live: live) } else { Gone(symbol: "terminal") }
        }
        .defaultSize(width: 760, height: 460)
        WindowGroup("Log", id: "log", for: UUID.self) { $id in
            if let id, let live = app.live[id] { LogView(live: live) } else { Gone(symbol: "text.alignleft") }
        }
        .defaultSize(width: 640, height: 420)
        Settings { SettingsView().environment(app) }
    }

    final class Delegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
        @MainActor var app: AppModel?
        func applicationDidFinishLaunching(_ n: Notification) { NSApp.setActivationPolicy(.regular); Prefs.applyAppearance(); NSApp.activate(); if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self } }
        nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .sound] }
        nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
            await MainActor.run { NSApp.activate(); app?.showWindow?(); app?.showLive() }
        }
        func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { (app?.live.isEmpty ?? true) && app?.macs.isReachable != true && app?.auto.isActive != true && app?.dropZone.isShown != true }
        /// Drives must be ejected before the app that feeds them goes away.
        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            guard let app else { return .terminateNow }
            guard !app.live.isEmpty else { app.macs.stop(); return .terminateNow }
            Task {
                if app.transfers.contains(where: { $0.state == .running }),
                   await Dialogs.choose("Quit while files are being transferred?", "Unfinished transfers stop.", ["Quit", "Cancel"]) != 0 { return NSApp.reply(toApplicationShouldTerminate: false) }
                app.transfers.forEach { $0.task?.cancel() }
                for l in app.live.values { await app.disconnect(l) }
                if app.live.isEmpty { app.macs.stop() }
                NSApp.reply(toApplicationShouldTerminate: app.live.isEmpty)
            }
            return .terminateLater
        }
    }
}

private struct UndoButtons: View {
    let app: AppModel
    var body: some View {
        let pane = app.active, _ = app.historyVersion
        // While typing, ⌘Z belongs to the text field.
        let typing = NSApp.keyWindow?.firstResponder is NSTextView
        let undo = app.history.nextUndo(place: pane.place), redo = app.history.nextRedo(place: pane.place)
        Button(undo.map { "Undo \($0.title)" } ?? "Undo") {
            if NSApp.keyWindow?.firstResponder is NSTextView { NSApp.sendAction(Selector(("undo:")), to: nil, from: nil) }
            else if let undo { Task { await app.undo(undo, in: pane) } }
        }.keyboardShortcut("z").disabled(!typing && (undo == nil || !pane.isOpen || pane.isBusy))
        Button(redo.map { "Redo \($0.title.replacingOccurrences(of: "Undo ", with: "", options: .anchored))" } ?? "Redo") {
            if NSApp.keyWindow?.firstResponder is NSTextView { NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) }
            else if let redo { Task { await app.undo(redo, in: pane) } }
        }.keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!typing && (redo == nil || !pane.isOpen || pane.isBusy))
    }
}

/// Windows macOS reopens for servers that aren't connected any more close themselves.
private struct Gone: View {
    @Environment(\.dismiss) private var dismiss
    let symbol: String
    var body: some View { ContentUnavailableView("Not connected", systemImage: symbol).onAppear { DispatchQueue.main.async { dismiss() } } }
}
