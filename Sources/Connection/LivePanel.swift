import FTPCore
import SwiftUI

extension Server {
    var canWatch: Bool { kind != .mac && kind != .evidence }
    var canSync: Bool { canWatch && encryption != .antiTamper }
    /// Switching over needs folders that can be renamed in one go, and publishing encrypted files makes no sense.
    var canPublish: Bool { [.sftp, .ftp, .webdav].contains(kind) && encryption == .off }
}
extension AppModel {
    /// Opens the Live panel, unless it's open on either side already.
    func showLive(onlyIfFree: Bool = false) {
        guard left.panel != .live, right.panel != .live else { return }
        let sides = [active, other(active)]
        if let p = sides.first(where: { $0.panel == nil }) ?? (onlyIfFree ? nil : sides[0]) { p.show(.live) }
    }
    /// The server a folder can be published to now: the active side's if possible.
    var publishable: LiveServer? { [active, other(active)].compactMap(\.live).first { $0.server.canPublish } }
}

/// What keeps going by itself: files being edited, Live Folders and Watchtower.
struct LivePanel: View {
    @Environment(AppModel.self) private var app
    let pane: Pane
    var body: some View {
        let auto = app.auto!, l = pane.live
        PanelHeader(panel: .live, note: "") {
            Button("Live Folder", systemImage: "arrow.triangle.2.circlepath") { if let l { app.sheet = .liveFolder(l, pane.path) } }.buttonStyle(.soft(.cyan)).disabled(l?.server.canSync != true).help("Keep the folder shown here the same as one on this Mac")
            Button("Watch", systemImage: "eye") { if let l { app.sheet = .watch(l, pane.path) } }.buttonStyle(.filled(Panel.live.tone)).disabled(l?.server.canWatch != true).help("Get an alert when someone else changes the folder shown here")
        }
        if auto.edits.isEmpty, auto.folders.isEmpty, auto.watches.isEmpty {
            Text("Double-click a file on a server to edit it here. Open a folder on a server to watch it for changes, or to keep it the same as a folder on this Mac.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 24).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(auto.edits) { EditRow(x: $0) }
                    ForEach(auto.folders) { FolderRow(r: $0) }
                    ForEach(auto.watches) { WatchRow(w: $0) }
                }.padding(.horizontal, 10).padding(.bottom, 10)
            }
        }
    }
}

private struct Row<Buttons: View, More: View>: View {
    let symbol: String, tone: Tone, title: String, note: String
    var isBusy = false, isBad = false
    @ViewBuilder let buttons: Buttons
    @ViewBuilder let more: More
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Badge(symbol: symbol, tone: tone, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 5) { if isBusy { ProgressView().controlSize(.mini) }; Text(note).font(.caption).foregroundStyle(isBad ? AnyShapeStyle(Tone.red.ink) : AnyShapeStyle(.secondary)).lineLimit(2).help(note) }
                }.frame(maxWidth: .infinity, alignment: .leading)
                buttons
            }
            more
        }.controlSize(.small).font(.callout).padding(8).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

private struct EditRow: View {
    @Environment(AppModel.self) private var app
    let x: OpenEdit
    var body: some View {
        let (note, bad): (String, Bool) = switch x.state {
        case .open: ("Being edited. Each save is sent to \(x.live.server.title)", false)
        case .sending: ("Sending…", false)
        case .saved(let d): ("Sent to \(x.live.server.title) at \(d.formatted(date: .omitted, time: .shortened))", false)
        case .waiting: ("Not sent: it was changed on the server too", true)
        case .failed(let why): (why, true)
        }
        Row(symbol: "pencil", tone: bad ? .red : .gold, title: x.name, note: note, isBusy: x.state == .sending, isBad: bad) {
            if bad { Button("Send Now") { app.auto.sendNow(x) }.buttonStyle(.soft(.red)) }
            Button("Open") { app.auto.showAgain(x) }.buttonStyle(.soft(.gold))
            Button("Done") { Task { _ = await app.auto.finish(x) } }.buttonStyle(.soft(.gray)).disabled(x.state == .sending).help("Stop sending changes to this file")
        } more: {}
    }
}

private struct FolderRow: View {
    @Environment(AppModel.self) private var app
    let r: RunningFolder
    var body: some View {
        let auto = app.auto!, report = r.report
        let (note, bad): (String, Bool) = switch r.state {
        case .starting: ("Connecting…", false)
        case .working: ("Comparing…", false)
        case .off: ("Paused", false)
        case .problem(let why): (why, true)
        case .idle: (report.problems.first.map { $0 + (report.problems.count > 1 ? " And \(report.problems.count - 1) more." : "") } ?? (r.needsYou > 0 ? "Needs you" : "The same on both sides") + (r.last.map { ", checked at \($0.formatted(date: .omitted, time: .standard))" } ?? ""), false)
        }
        Row(symbol: "arrow.triangle.2.circlepath", tone: bad ? .red : .cyan, title: "\((r.folder.local as NSString).lastPathComponent) ↔ \(auto.name(r.folder.server))\(r.folder.remote)", note: note, isBusy: r.state == .working || r.state == .starting, isBad: bad) {
            Menu {
                Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: r.folder.local)) }
                Button("Check Now") { auto.syncNow(r) }.disabled(!r.folder.isOn)
                Button(r.folder.isOn ? "Pause" : "Go On") { auto.setOn(r, !r.folder.isOn) }
                Divider()
                Button("Stop Syncing…", role: .destructive) { Task { if await Dialogs.choose("Stop keeping these the same?", "Both folders stay as they are now.", ["Stop", "Cancel"]) == 0 { auto.remove(r) } } }
            } label: { Image(systemName: "ellipsis") }.menuStyle(.button).buttonStyle(RoundButton(tone: .cyan)).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
        } more: {
            if let n = report.deletionsToConfirm {
                HStack { Text("\(n) items disappeared at once, so nothing was deleted yet.").foregroundStyle(Tone.orange.ink).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Delete Them on the Other Side…") { Task { if await Dialogs.choose("Delete \(n) items on the other side too?", "On this Mac they go to the Trash. On the server, Rewind can bring them back.", ["Delete", "Cancel"], critical: true) == 0 { auto.confirmDeletions(r) } } }.buttonStyle(.soft(.red)) }.padding(.leading, 36)
            }
            ForEach(report.conflicts, id: \.self) { p in
                HStack {
                    Text(p).lineLimit(1).truncationMode(.middle); Text("changed on both sides").tag(.orange); Spacer(minLength: 4)
                    Button("Keep Mine") { auto.resolve(r, p, .mine) }.buttonStyle(.soft(.teal))
                    Button("Keep Server’s") { auto.resolve(r, p, .theirs) }.buttonStyle(.soft(.blue))
                    Button("Keep Both") { auto.resolve(r, p, .both) }.buttonStyle(.soft(.green))
                }.padding(.leading, 36)
            }
        }
    }
}

private struct WatchRow: View {
    @Environment(AppModel.self) private var app
    let w: Watch
    var body: some View {
        let auto = app.auto!, busy = auto.checking[w.id], bad = !w.findings.isEmpty, server = app.live[w.server]
        let ago = w.checked.map { "checked " + $0.formatted(.relative(presentation: .named)) } ?? "not checked yet"
        let state = w.isPaused ? "Paused" : bad ? "\(w.findings.count) unexpected change\(w.findings.count == 1 ? "" : "s")" : w.checked == nil ? "Starting" : "Nothing unexpected"
        Row(symbol: bad ? "exclamationmark.triangle.fill" : "eye", tone: bad || w.problem != nil ? .red : .pink, title: "\(auto.name(w.server))\(w.folder)",
            note: busy ?? w.problem.map { "Couldn’t check (\(ago)): \($0)" } ?? "\(state), \(ago)" + (w.unread.isEmpty ? "" : ". \(w.unread.count) couldn’t be read"), isBusy: busy != nil, isBad: busy == nil && (bad || w.problem != nil)) {
            if bad { Button("All Fine…") { Task { if await Dialogs.choose("Accept all \(w.findings.count) changes?", "The folder as it was seen in the last check becomes the new normal.", ["Accept", "Cancel"]) == 0 { auto.update(w.id) { $0.accept($0.findings) } } } }.buttonStyle(.soft(.green)) }
            Button("Check Now") { auto.check(w.id) }.buttonStyle(.soft(.pink)).disabled(busy != nil)
            Menu {
                Picker("Check", selection: Binding(get: { w.minutes }, set: { n in auto.update(w.id) { $0.minutes = n } })) { ForEach(WatchSheet.times, id: \.0) { Text($0.1).tag($0.0) } }
                Toggle("Read Every File Each Time", isOn: Binding(get: { w.readsAll }, set: { on in auto.update(w.id) { $0.readsAll = on } }))
                Button(w.isPaused ? "Go On" : "Pause") { auto.update(w.id) { $0.isPaused.toggle() } }
                Divider()
                Button("Stop Watching…", role: .destructive) { Task { if await Dialogs.choose("Stop watching this folder?", "What it was like is forgotten. Nothing on the server changes.", ["Stop", "Cancel"]) == 0 { auto.stopWatching(w.id) } } }
            } label: { Image(systemName: "ellipsis") }.menuStyle(.button).buttonStyle(RoundButton(tone: .pink)).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
        } more: {
            ForEach(w.findings.prefix(200)) { f in
                HStack(spacing: 8) {
                    switch f.what {
                    case .added: Text("added").tag(.green)
                    case .changed: Text("changed").tag(.orange)
                    case .removed: Text("removed").tag(.red)
                    case .custody: Text("log").tag(.red)
                    }
                    Text(f.path.hasPrefix(w.folder == "/" ? "/" : w.folder + "/") ? String(f.path.dropFirst(w.folder == "/" ? 1 : w.folder.count + 1)) : f.path).lineLimit(1).truncationMode(.middle).help(detail(f))
                    Spacer(minLength: 4)
                    Text(f.seen.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary).fixedSize()
                    if f.what != .custody, f.what != .removed, let server { Button("Show") { Task { await app.show(server, RemotePath.parent(f.path), select: (f.path as NSString).lastPathComponent) } }.buttonStyle(.soft(.blue)) }
                    Button("Fine") { auto.update(w.id) { $0.accept([f]) } }.buttonStyle(.soft(.green)).help("This change is all right")
                }.padding(.leading, 36)
            }
            if w.findings.count > 200 { Text("And \(w.findings.count - 200) more").foregroundStyle(.secondary).padding(.leading, 36) }
        }
    }
    private func detail(_ f: Finding) -> String {
        func side(_ name: String, _ p: Print?) -> String? { p.map { p in "\(name): " + ([p.size?.formatted(.byteCount(style: .file)), p.modified?.formatted(date: .abbreviated, time: .standard), p.sha.map { "SHA-256 " + $0 }].compactMap { $0 }.joined(separator: ", ")) } }
        return [f.path, side("Before", f.was), side("Now", f.now)].compactMap { $0 }.joined(separator: "\n")
    }
}

// MARK: Sheets

enum AppSheet: Identifiable {
    case watch(LiveServer, String), liveFolder(LiveServer, String), publish, search
    var id: String { switch self { case .watch(_, let f): "w" + f; case .liveFolder(_, let f): "l" + f; case .publish: "p"; case .search: "s" } }
}
struct AppSheetView: View {
    let sheet: AppSheet
    var body: some View {
        switch sheet {
        case .watch(let l, let f): WatchSheet(l: l, folder: f)
        case .liveFolder(let l, let f): LiveFolderSheet(l: l, folder: f)
        case .publish: PublishSheet()
        case .search: SearchSheet()
        }
    }
}

private struct SheetFooter: View {
    let name: String, tone: Tone, isReady: Bool, action: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.soft(.gray)); Button(name, action: action).keyboardShortcut(.defaultAction).buttonStyle(.filled(tone)).disabled(!isReady) }.padding(.horizontal, 20).padding(.bottom, 16)
    }
}
private func chooseFolder(_ start: String) async -> String? {
    let o = NSOpenPanel(); o.canChooseDirectories = true; o.canChooseFiles = false; o.canCreateDirectories = true
    if !start.isEmpty { o.directoryURL = URL(fileURLWithPath: start) }
    return await Dialogs.pick(o)?.path
}

struct WatchSheet: View {
    static let times = [(15, "Every 15 minutes"), (60, "Every hour"), (360, "Every 6 hours"), (1_440, "Every day")]
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let l: LiveServer, folder: String
    @State private var minutes = 60
    @State private var readsAll = true
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(title: "Watch “\(folder)”", subtitle: "Watchtower on \(l.server.title)", symbol: "eye", tone: .pink)
            VStack(alignment: .leading, spacing: 12) {
                Text(l.isAntiTamper ? "Every item is checked against the custody log, and you’re told if anything doesn’t fit." : "Connection notes a fingerprint of every file now, and tells you when something is added, changed or removed that you didn’t do here.").fixedSize(horizontal: false, vertical: true)
                Picker("Check", selection: $minutes) { ForEach(Self.times, id: \.0) { Text($0.1).tag($0.0) } }.fixedSize()
                if !l.isAntiTamper {
                    Toggle("Read every file each time", isOn: $readsAll)
                    Text(readsAll ? "Finds every change, but downloads the whole folder for each check." : "Only reads files whose size or date changed. Quicker, but someone who forges both can hide a change.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text("Checks happen while Connection is open, also with its window closed.").font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 20)
            SheetFooter(name: "Start Watching", tone: .pink, isReady: true) {
                app.auto.watch(Watch(server: l.server.id, place: l.place, folder: l.isAntiTamper ? "/" : folder, minutes: minutes, readsAll: readsAll))
                app.showLive(); dismiss()
            }
        }.frame(width: 440)
    }
}

private struct LiveFolderSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let l: LiveServer, folder: String
    @State private var local = ""
    var body: some View {
        let no = local.isEmpty ? nil : app.auto.objection(local: local, remote: folder, l)
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(title: "Make a Live Folder", subtitle: "\(l.server.title), \(folder)", symbol: "arrow.triangle.2.circlepath", tone: .cyan)
            VStack(alignment: .leading, spacing: 12) {
                Text("A folder on this Mac and this one on the server are kept the same, in both directions.").fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("On this Mac:")
                    Text(local.isEmpty ? "No folder chosen" : (local as NSString).abbreviatingWithTildeInPath).foregroundStyle(local.isEmpty ? .secondary : .primary).lineLimit(1).truncationMode(.middle)
                    Button("Choose…") { Task { if let f = await chooseFolder(local) { local = f } } }.buttonStyle(.soft(.cyan)).controlSize(.small)
                }
                if let no { Label(no, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Tone.orange.ink) }
                Text("What’s only on one side is copied to the other. If a file was changed on both, you’re asked first. What’s deleted on one side goes too: into the Trash on this Mac, or into Rewind for the server.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(.horizontal, 20)
            SheetFooter(name: "Start Syncing", tone: .cyan, isReady: !local.isEmpty && no == nil) {
                Notices.ask(); app.auto.add(LiveFolder(server: l.server.id, place: l.place, remote: folder, local: local)); app.showLive(); dismiss()
            }
        }.frame(width: 460).onAppear { if let m = [app.left, app.right].first(where: { $0.isOpen && $0.live == nil }), app.auto.objection(local: m.path, remote: folder, l) == nil { local = m.path } }
    }
}

private struct PublishSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var live: LiveServer?
    @State private var local = ""
    @State private var remote = ""
    @State private var plan: Publisher.Plan?
    @State private var older = 0
    @State private var removesOlder = false
    @State private var isLooking = false
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(title: "Publish a Folder", subtitle: live.map { "To \($0.server.title)" } ?? "", symbol: "paperplane.fill", tone: .pink)
            VStack(alignment: .leading, spacing: 12) {
                Text("Everything is uploaded out of sight and read back first. Then it takes the place of the live folder in a moment.").fixedSize(horizontal: false, vertical: true)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow { Text("This folder:").gridColumnAlignment(.trailing); HStack { Text((local as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle); Button("Choose…") { Task { if let f = await chooseFolder(local) { local = f; plan = nil } } }.buttonStyle(.soft(.pink)).controlSize(.small) } }
                    GridRow { Text("Becomes:"); TextField("Folder on the server", text: $remote).labelsHidden().onChange(of: remote) { plan = nil; error = nil } }
                }.disabled(isLooking)
                if let plan {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("\(plan.files.count) files, \(plan.bytes.formatted(.byteCount(style: .file)))", systemImage: "doc.on.doc")
                        if !plan.skipped.isEmpty { Label("Left out: \(short(plan.skipped))", systemImage: "minus.circle").foregroundStyle(.secondary) }
                        if !plan.replaces { Label("“\(RemotePath.normalize(remote))” doesn’t exist yet and will be created.", systemImage: "plus.circle") }
                        if !plan.leaving.isEmpty { Label("Going offline, as this folder doesn’t have them: \(short(plan.leaving))", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Tone.orange.ink) }
                        if plan.replaces { Text("The old version stays on the server under a hidden name, so Undo can bring it back.").font(.caption).foregroundStyle(.secondary) }
                        if older > 0 { Toggle("Delete earlier versions, keeping only the one replaced now (\(older) there)", isOn: $removesOlder) }
                    }.font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Tone.red.ink).fixedSize(horizontal: false, vertical: true) }
                if isLooking { HStack { ProgressView().controlSize(.small); Text("Comparing with what’s online…").foregroundStyle(.secondary) } }
            }.padding(.horizontal, 20)
            SheetFooter(name: plan == nil ? "Continue" : "Publish", tone: .pink, isReady: live != nil && !local.isEmpty && !remote.isEmpty && !isLooking) {
                if let plan, let live { app.publish(plan, to: RemotePath.normalize(remote), on: live, removingOlder: removesOlder, showing: app.active); dismiss() } else { look() }
            }
        }.frame(width: 500).onAppear {
            live = app.publishable
            if let m = [app.left, app.right].first(where: { $0.isOpen && $0.live == nil }) { local = m.path }
            if let p = [app.active, app.other(app.active)].first(where: { $0.live != nil && $0.live === live }) { remote = p.path }
        }
    }
    private func short(_ l: [String]) -> String { l.prefix(4).joined(separator: ", ") + (l.count > 4 ? " and \(l.count - 4) more" : "") }
    private func look() {
        guard let live else { return }
        let from = local, to = RemotePath.normalize(remote)
        isLooking = true; error = nil
        Task {
            do {
                let p = try await Publisher.plan(URL(fileURLWithPath: from), to: to, on: live.session), n = try await Publisher.older(to, on: live.session).count
                if from == local, to == RemotePath.normalize(remote) { plan = p; older = n }
            } catch { self.error = error.localizedDescription }
            isLooking = false
        }
    }
}

private struct SearchSheet: View {
    private struct Found: Identifiable { let id = UUID(); let live: LiveServer?, hit: RemoteSearch.Hit }
    private enum Scope: Hashable { case everywhere, here }
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var scope = Scope.everywhere
    @State private var results: [Found] = []
    @State private var chosen: UUID?
    @State private var folders: [String: Int] = [:]
    @State private var problems: [String] = []
    @State private var hasSearched = false
    @State private var task: Task<Void, Never>?
    @FocusState private var typing: Bool

    var body: some View {
        let pane = app.active, all = app.live.values.sorted { $0.server.title < $1.server.title }
        VStack(spacing: 0) {
            SheetHeader(title: "Search", subtitle: scope == .here ? "In \(pane.path) on \(pane.title)" : all.isEmpty ? "No server is connected" : "On \(all.map(\.server.title).joined(separator: ", "))", symbol: "magnifyingglass", tone: .violet)
            HStack {
                TextField("Search", text: $text, prompt: Text("Part of a name")).textFieldStyle(.roundedBorder).labelsHidden().focused($typing).onSubmit(search)
                Picker("Where", selection: $scope) { Text("All connected servers").tag(Scope.everywhere); if pane.isOpen { Text("This folder").tag(Scope.here) } }.labelsHidden().fixedSize()
                if task == nil { Button("Search", action: search).buttonStyle(.filled(.violet)).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || scope == .everywhere && all.isEmpty) }
                else { Button("Stop") { task?.cancel() }.buttonStyle(.soft(.red)) }
            }.padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            List(selection: $chosen) {
                ForEach(results) { f in
                    HStack(spacing: 8) {
                        FileSymbol(row: Pane.Row(entry: f.hit.entry), folder: f.live?.server.kind.tone ?? .teal)
                        VStack(alignment: .leading, spacing: 1) { Text(f.hit.entry.name).lineLimit(1).truncationMode(.middle); Text("\(f.live?.server.title ?? "This Mac"), \(f.hit.folder)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                        Spacer(minLength: 4)
                        Text(f.hit.entry.size?.formatted(.byteCount(style: .file)) ?? "").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            .contextMenu(forSelectionType: UUID.self) { ids in Button("Show") { show(ids.first) } } primaryAction: { show($0.first) }
            .overlay { if hasSearched, results.isEmpty, task == nil { ContentUnavailableView("Nothing found", systemImage: "magnifyingglass", description: Text("Names are searched, not what’s in the files.")) } }
            Divider()
            HStack {
                if task != nil { ProgressView().controlSize(.small) }
                Text(status).font(.callout).foregroundStyle(problems.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(Tone.orange.ink)).lineLimit(2).help(problems.joined(separator: "\n"))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.soft(.gray))
                Button("Show") { show(chosen) }.buttonStyle(.filled(.violet)).disabled(chosen == nil)
            }.padding(12)
        }.frame(width: 640, height: 460).onAppear { typing = true }.onDisappear { task?.cancel() }
    }
    private var status: String {
        guard hasSearched else { return "Looks through all folders below the one each server starts in." }
        let n = folders.values.reduce(0, +)
        return "\(results.count) found in \(n) folder\(n == 1 ? "" : "s")" + (problems.first.map { ". " + $0 } ?? "")
    }
    private func show(_ id: UUID?) {
        guard let f = results.first(where: { $0.id == id }) else { return }
        dismiss(); Task { await app.show(f.live, f.hit.folder, select: f.hit.entry.name) }
    }
    private func search() {
        let query = text, pane = app.active
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let places: [(LiveServer?, String)] = scope == .here ? [(pane.live, pane.path)] : app.live.values.map { ($0, $0.home) }
        task?.cancel(); results = []; folders = [:]; problems = []; hasSearched = true
        let mine = Task {
            await withTaskGroup(of: Void.self) { g in for (l, root) in places { g.addTask { await one(l, root, query) } } }
        }
        task = mine
        Task { await mine.value; if task == mine { task = nil } }
    }
    /// Each server gets its own connection, so that browsing isn't held up.
    private func one(_ l: LiveServer?, _ root: String, _ query: String) async {
        let session: RemoteSession = l?.factory.make() ?? LocalSession(), name = l?.server.title ?? "This Mac"
        defer { session.cancel() }
        do {
            _ = try await session.connect()
            let sum = try await RemoteSearch.run(session, from: root, query: query) { hits, so in
                await MainActor.run { if !Task.isCancelled { results += hits.map { Found(live: l, hit: $0) }; folders[name + root] = so.folders } }
            }
            if sum.isCut { problems.append("Stopped at \(sum.hits) results on \(name).") }
            if !sum.unread.isEmpty { problems.append("\(sum.unread.count) folder\(sum.unread.count == 1 ? "" : "s") on \(name) couldn’t be opened.") }
        } catch { if !Task.isCancelled { problems.append("\(name): \(error.localizedDescription)") } }
    }
}
