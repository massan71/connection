import FTPCore
import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @Environment(AppModel.self) private var app
    @AppStorage(BookmarkBar.setting) private var showsBookmarks = true
    var body: some View {
        @Bindable var app = app
        VStack(spacing: 0) {
            IconBar()
            if showsBookmarks, !app.servers.isEmpty { BookmarkBar() }
            HSplitView {
                PaneView(pane: app.left).frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                PaneView(pane: app.right).frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            }
            if app.compares, app.left.isOpen, app.right.isOpen { CompareBar() }
        }
        .sheet(item: $app.editing) { s in if s.kind == .mac { MacEditor(server: s) } else { ServerEditor(server: s) } }
        .sheet(item: $app.sheet) { AppSheetView(sheet: $0) }
        .sheet(isPresented: $app.isPairing) { PairingSheet() }
        .sheet(item: $app.handingOver) { HandoverSheet(request: $0) }
    }
}

/// The main actions, as a row of icons.
private struct IconBar: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        @Bindable var app = app
        HStack(spacing: 2) {
            item("New", "plus.circle", .green, "New connection") { app.editing = Prefs.newServer }
            item("Pair a Mac", "link.circle", .pink, "Connect two Macs directly") { app.isPairing = true }
            Divider().frame(height: 36).padding(.horizontal, 6)
            item("Copy Left", "arrow.left.circle", app.left.tone, "Copy the right side’s selection to the left") { app.copy(app.right.selected, from: app.right, to: app.left) }.disabled(app.right.selected.isEmpty || !app.left.isOpen)
            item("Copy Right", "arrow.right.circle", app.right.tone, "Copy the left side’s selection to the right") { app.copy(app.left.selected, from: app.left, to: app.right) }.disabled(app.left.selected.isEmpty || !app.right.isOpen)
            item("Compare", "rectangle.split.2x1", .orange, "Highlight what differs between the two sides", isOn: app.compares) { app.compares.toggle() }
            Divider().frame(height: 36).padding(.horizontal, 6)
            item("New Folder", "folder.badge.plus", .blue, "New folder on the \(app.active === app.left ? "left" : "right")") { Task { await app.active.newFolder() } }.disabled(!app.active.isOpen || app.active.scrub != nil)
            item("Publish", "paperplane", .pink, "Put a whole folder online at once") { app.sheet = .publish }.disabled(app.publishable == nil)
            item("Search", "magnifyingglass.circle", .violet, "Find files on every connected server") { app.sheet = .search }
            Spacer(minLength: 0)
            SettingsLink { IconLabel(name: "Preferences", symbol: "gearshape", tone: .gray) }.buttonStyle(.icon()).help("Preferences")
        }.padding(.horizontal, 10).padding(.vertical, 5).background(.bar)
        Divider()
    }
    private func item(_ name: String, _ symbol: String, _ tone: Tone, _ help: String, isOn: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { IconLabel(name: name, symbol: symbol, tone: tone, isOn: isOn) }.buttonStyle(.icon(isOn: isOn)).help(help).accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Saved sites, one click away.
struct BookmarkBar: View {
    static let setting = "showsBookmarkBar"
    @Environment(AppModel.self) private var app
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if app.bookmarks.isEmpty { Text("Right-click a connection to show it here").foregroundStyle(.secondary).padding(.horizontal, 8) }
                ForEach(app.bookmarks) { s in item(s) }
            }.font(.callout).padding(.horizontal, 8)
        }.frame(height: 36)
        Divider()
    }
    private func item(_ s: Server) -> some View {
        let l = app.live[s.id]
        return Button { app.openBookmark(s) } label: {
            HStack(spacing: 5) {
                Badge(symbol: s.kind.symbol, tone: s.kind.tone, size: 18)
                Text(s.title).lineLimit(1).frame(maxWidth: 160).fixedSize()
                if l != nil { Circle().fill(.green).frame(width: 6, height: 6).accessibilityLabel("Connected") }
            }
        }
        .buttonStyle(BookmarkButton(tone: s.kind.tone, on: l != nil)).help("Open \(s.title) (\(s.kind.name))")
        .contextMenu {
            Button("Open on the Left") { Task { await app.left.open(s) } }.disabled(app.left.isBusy)
            Button("Open on the Right") { Task { await app.right.open(s) } }.disabled(app.right.isBusy)
            if let l { Button("Disconnect") { Task { await app.disconnect(l) } } }
            Divider()
            Button("Move Left") { app.moveBookmark(s, -1) }.disabled(app.neighbour(s, -1) == nil)
            Button("Move Right") { app.moveBookmark(s, 1) }.disabled(app.neighbour(s, 1) == nil)
            Divider()
            if s.kind != .evidence { Button("Edit…") { app.editing = s }.disabled(l != nil && s.kind != .mac) }
            Button("Hide from Bookmark Bar") { app.setBookmarked(s, false) }
        }
    }
}

private struct BookmarkButton: ButtonStyle {
    let tone: Tone, on: Bool
    func makeBody(configuration c: Configuration) -> some View { Pill(configuration: c, tone: tone, on: on) }
    private struct Pill: View {
        let configuration: ButtonStyleConfiguration, tone: Tone, on: Bool
        @State private var hovers = false
        var body: some View {
            configuration.label.padding(.leading, 5).padding(.trailing, 9).frame(height: 26)
                .background(tone.ink.opacity(configuration.isPressed ? 0.25 : hovers ? 0.17 : on ? 0.12 : 0), in: Capsule()).contentShape(Capsule()).onHover { hovers = $0 }
        }
    }
}

enum Difference {
    case same, onlyHere, different, folder
    var color: Color { switch self { case .same, .folder: .clear; case .onlyHere: Tone.green.ink; case .different: Tone.orange.ink } }
    var symbol: String? { switch self { case .same, .folder: nil; case .onlyHere: "plus.circle.fill"; case .different: "circle.lefthalf.filled" } }
    var label: String { switch self { case .same: "Same size"; case .folder: "Folder on both sides"; case .onlyHere: "Only on this side"; case .different: "Different size" } }
}
extension AppModel {
    /// What the other side has, by name. Looking each one up in the list instead takes minutes for large folders.
    func twins(of p: Pane) -> [String: RemoteEntry] { Dictionary(other(p).entries.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a }) }
    func difference(_ e: RemoteEntry, _ twins: [String: RemoteEntry]) -> Difference {
        guard let twin = twins[e.name] else { return .onlyHere }
        if e.kind != .file || twin.kind != .file { return e.kind == twin.kind ? .folder : .different }
        return e.size == twin.size ? .same : .different
    }
    func differing(in p: Pane) -> [RemoteEntry] {
        let twins = twins(of: p)
        return p.entries.filter { !$0.name.hasPrefix(".") && [.onlyHere, .different].contains(difference($0, twins)) }
    }
}

private struct CompareBar: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let left = app.differing(in: app.left), right = app.differing(in: app.right)
        Divider()
        HStack {
            Button { app.copy(right, from: app.right, to: app.left) } label: { Label("Bring \(right.count) here", systemImage: "arrow.left") }.buttonStyle(.filled(app.left.tone)).disabled(right.isEmpty)
            Spacer()
            Group {
                if left.isEmpty && right.isEmpty { Label { Text("Both sides match") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(Tone.green.ink) } }
                else { HStack(spacing: 14) { ForEach([Difference.onlyHere, .different], id: \.self) { d in Label { Text(d == .onlyHere ? "only on one side" : "different size") } icon: { Image(systemName: d.symbol!).foregroundStyle(d.color) } } } }
            }.foregroundStyle(.secondary).font(.callout)
                .help("Compares names and sizes in the two folders shown. Folders’ contents and files of equal size aren’t examined further.")
            Spacer()
            Button { app.copy(left, from: app.left, to: app.right) } label: { Label("Send \(left.count) there", systemImage: "arrow.right") }.buttonStyle(.filled(app.right.tone)).disabled(left.isEmpty)
        }.padding(.horizontal, 12).padding(.vertical, 7)
    }
}

// MARK: One side

struct PaneView: View {
    @Environment(AppModel.self) private var app
    @Bindable var pane: Pane
    @State private var isTarget = false

    var body: some View {
        VStack(spacing: 0) {
            // The side that menus and shortcuts act on has the stronger line.
            pane.tone.color.opacity(app.active === pane ? 1 : 0.25).frame(height: 3).accessibilityHidden(true)
            VStack(spacing: 0) { PaneHeader(pane: pane) }.background(LinearGradient(colors: [pane.tone.ink.opacity(0.16), pane.tone.ink.opacity(0.05)], startPoint: .top, endPoint: .bottom))
            Divider()
            if let error = pane.error {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Tone.orange.ink)
                    Text(error).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button { pane.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Dismiss")
                }.font(.callout).padding(10).background(.orange.opacity(0.1))
            }
            if let n = pane.notice {
                HStack(alignment: .top) { Image(systemName: "checkmark.circle.fill").foregroundStyle(Tone.green.ink); Text(n).frame(maxWidth: .infinity, alignment: .leading) }.font(.callout).padding(10).background(Tone.green.ink.opacity(0.1))
            }
            if pane.isOpen { FileTable(pane: pane) } else { ServerGrid(pane: pane) }
            PanelArea(pane: pane)
        }
        .overlay { if isTarget { RoundedRectangle(cornerRadius: 6).strokeBorder(pane.tone.ink, lineWidth: 3).padding(2).allowsHitTesting(false) } }
        .onDrop(of: [DragItem.type, .fileURL], isTargeted: $isTarget) { drop($0) }
        .simultaneousGesture(TapGesture().onEnded { app.active = pane })
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard pane.isOpen, pane.scrub == nil else { return false }
        app.active = pane
        let ours = providers.filter { $0.hasItemConformingToTypeIdentifier(DragItem.type.identifier) }
        if !ours.isEmpty {
            Task {
                var names = Set<String>(), fromLeft = false
                for p in ours {
                    if let d = await p.data(DragItem.type), let item = try? JSONDecoder().decode(DragItem.self, from: d) { names.insert(item.name); fromLeft = item.fromLeft }
                }
                let source = fromLeft ? app.left : app.right
                if source !== pane { app.copy(source.entries.filter { names.contains($0.name) }, from: source, to: pane) }
            }
            return true
        }
        Task {
            var folders: [String: [String]] = [:]
            for p in providers {
                if let d = await p.data(.fileURL), let url = URL(dataRepresentation: d, relativeTo: nil)?.standardizedFileURL {
                    folders[url.deletingLastPathComponent().path, default: []].append(url.lastPathComponent)
                }
            }
            for (folder, names) in folders {   // from Finder
                let source = Pane()
                source.app = app; source.openMac()
                await source.go(folder, remember: false)
                app.copy(source.entries.filter { names.contains($0.name) }, from: source, to: pane)
            }
        }
        return true
    }
}
extension NSItemProvider {
    func data(_ type: UTType) async -> Data? {
        await withCheckedContinuation { c in _ = loadDataRepresentation(forTypeIdentifier: type.identifier) { d, _ in c.resume(returning: d) } }
    }
}
struct DragItem: Codable {
    static let type = UTType(exportedAs: "app.connection.item")
    var fromLeft: Bool, name: String
}

private struct PaneHeader: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow
    let pane: Pane

    var body: some View {
        HStack(spacing: 6) {
            Badge(symbol: pane.symbol, tone: pane.tone, size: 24)
            Menu {
                Button("This Mac", systemImage: "laptopcomputer") { pane.openMac() }
                Button("All Connections", systemImage: "square.grid.2x2") { pane.reset() }
                Divider()
                ForEach(app.servers) { s in Button(s.title, systemImage: s.kind.symbol) { Task { await pane.open(s) } } }
            } label: {
                Text(pane.title).font(.headline)
            }.menuStyle(.borderlessButton).fixedSize()
            if let l = pane.live {
                if l.server.kind == .mac { SecurityBadge(live: l) }
                if l.isAntiTamper { Image(systemName: "checkmark.seal.fill").foregroundStyle(Tone.green.ink).help("Anti-Tamper: items can’t be changed or deleted, and every one is logged") }
                else if l.factory.keys != nil { Image(systemName: "lock.fill").foregroundStyle(Tone.green.ink).help("Encrypted on this Mac before upload") }
                if l.server.proxy != nil { Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(Tone.purple.ink).help("Routed through Tor or a SOCKS proxy") }
                if l.server.isPlain { Image(systemName: "lock.open").foregroundStyle(Tone.orange.ink).help("This connection isn’t encrypted") }
            }
            Spacer(minLength: 4)
            if pane.isOpen {
                if pane.isBusy { ProgressView().controlSize(.small) }
                Button { Task { await pane.goBack() } } label: { Image(systemName: "chevron.left") }.disabled(!pane.canGoBack).help("Back")
                Button { Task { await pane.go(RemotePath.parent(pane.path)) } } label: { Image(systemName: "chevron.up") }.disabled(pane.path == "/").help("Enclosing folder")
                Button { Task { await pane.reload() } } label: { Image(systemName: "arrow.clockwise") }.help("Reload")
                if let l = pane.live { serverMenu(l) }
            } else if pane.isBusy { ProgressView().controlSize(.small); Text("Connecting…").foregroundStyle(.secondary) }
        }.buttonStyle(RoundButton(tone: pane.tone)).padding(.horizontal, 10).frame(height: 40)
        if pane.isOpen { crumbs }
    }

    private var crumbs: some View {
        let parts = pane.path.split(separator: "/").map(String.init)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                Button("/") { Task { await pane.go("/") } }
                ForEach(parts.indices, id: \.self) { i in
                    if i > 0 { Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary) }
                    Button(parts[i]) { Task { await pane.go("/" + parts[...i].joined(separator: "/")) } }.fontWeight(i == parts.count - 1 ? .medium : .regular)
                }
            }.buttonStyle(.plain).font(.callout).padding(.horizontal, 12).padding(.bottom, 6)
        }.defaultScrollAnchor(.trailing).fixedSize(horizontal: false, vertical: true)
    }

    private func serverMenu(_ l: LiveServer) -> some View {
        Menu {
            ServerActions(app: app, pane: pane, l: l)
        } label: { Image(systemName: "ellipsis") }.menuStyle(.button).buttonStyle(RoundButton(tone: pane.tone)).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
    }
}

private struct FileTable: View {
    @Environment(AppModel.self) private var app
    @Bindable var pane: Pane
    @State private var order = [KeyPathComparator(\Pane.Row.sortName)]

    var body: some View {
        // Folders first, then by the chosen column.
        let rows = pane.rows.sorted(using: order), sorted = rows.filter(\.isFolder) + rows.filter { !$0.isFolder }
        let twins = app.compares && pane.scrub == nil && app.other(pane).isOpen ? app.twins(of: pane) : nil
        Table(of: Pane.Row.self, selection: $pane.selection, sortOrder: $order) {
            TableColumn("Name", value: \.sortName) { row in
                let d = twins.map { app.difference(row.entry, $0) } ?? .same
                HStack(spacing: 6) {
                    FileSymbol(row: row, folder: pane.tone)
                    Text(row.entry.name).lineLimit(1).truncationMode(.middle).italic(row.ghost != .unchanged)
                    if row.ghost == .removedSince { Text("since removed").tag(.red) } else if row.ghost == .differentSince { Text("since changed").tag(.orange) }
                    if let s = d.symbol { Spacer(minLength: 0); Image(systemName: s).foregroundStyle(d.color).help(d.label).accessibilityLabel(d.label) }
                }
            }.width(min: 160, ideal: 260)
            TableColumn("Size", value: \.sortSize) { row in
                Text(row.entry.size?.formatted(.byteCount(style: .file)) ?? "–").monospacedDigit().foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .trailing)
            }.width(min: 60, ideal: 76)
            TableColumn("Modified", value: \.sortDate) { row in
                Text(row.entry.modified?.formatted(date: .abbreviated, time: .shortened) ?? "–").foregroundStyle(.secondary).lineLimit(1)
            }.width(min: 80, ideal: 140)
        } rows: { ForEach(sorted) { row in TableRow(row).itemProvider { provider(row.entry) } } }
        .contextMenu(forSelectionType: String.self) { names in
            let chosen = pane.scrub == nil ? pane.entries.filter { names.contains($0.name) } : []
            let guarded = pane.live?.isAntiTamper == true
            if !chosen.isEmpty {
                Button("Copy to \(app.other(pane).title)") { app.copy(chosen, from: pane, to: app.other(pane)) }.disabled(!app.other(pane).isOpen)
                let macs = app.servers.filter { $0.kind == .mac }
                if !macs.isEmpty { Menu("Hand Over to") { ForEach(macs) { m in Button("\(m.title)…") { app.handingOver = HandoverRequest(items: chosen, from: pane, to: m) } } } }
                if let l = pane.live, !guarded, chosen.count == 1, chosen[0].kind == .file {
                    Button("Edit") { Task { await app.auto.edit(chosen[0], in: pane) } }
                    if let s = l.session as? LinkingSession {
                        switch s.linkTimes {
                        case .fixed(let n): Button("Copy Link for \(n / 3_600) Hours") { Task { await pane.copyLink(chosen[0], seconds: n) } }
                        case .upTo(let most): Menu("Copy Link That Works for") { ForEach([(3_600, "1 Hour"), (86_400, "1 Day"), (604_800, "7 Days"), (2_592_000, "30 Days")].filter { $0.0 <= most }, id: \.0) { n, name in Button(name) { Task { await pane.copyLink(chosen[0], seconds: n) } } } }
                        }
                    }
                }
                if !guarded {
                    if chosen.count == 1 { Button("Rename…") { Task { await pane.rename(chosen[0]) } } }
                    Button("Delete…", role: .destructive) { Task { await pane.delete(chosen) } }
                }
                if pane.live == nil { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(chosen.map { URL(fileURLWithPath: RemotePath.join(pane.path, $0.name)) }) } }
                Divider()
            }
            if pane.scrub == nil { Button("New Folder…") { Task { await pane.newFolder() } } }
        } primaryAction: { names in
            if pane.scrub == nil, names.count == 1, let e = pane.entries.first(where: { names.contains($0.name) }) { Task { await pane.activate(e) } }
        }
        .onDeleteCommand { if pane.live?.isAntiTamper != true { Task { await pane.delete(pane.selected) } } }
        .onChange(of: pane.selection) { DispatchQueue.main.async { app.active = pane } }
        .overlay {
            if sorted.isEmpty, !pane.isBusy, pane.error == nil {
                ContentUnavailableView(pane.scrub == nil ? "Empty folder" : "Nothing was here yet", systemImage: "folder", description: pane.scrub == nil ? Text("Drop files here to add them.") : nil)
            }
        }
    }

    private func provider(_ e: RemoteEntry) -> NSItemProvider? {
        guard pane.scrub == nil else { return nil }
        let p = NSItemProvider(), full = RemotePath.join(pane.path, e.name)
        p.suggestedName = e.name
        let item = try? JSONEncoder().encode(DragItem(fromLeft: pane === app.left, name: e.name))
        p.registerDataRepresentation(forTypeIdentifier: DragItem.type.identifier, visibility: .ownProcess) { done in done(item, nil); return nil }
        if pane.live == nil { p.registerObject(URL(fileURLWithPath: full) as NSURL, visibility: .all) }
        else if e.kind == .file, let pool = pane.live?.pool {   // dragged to Finder: fetched when dropped
            p.registerFileRepresentation(forTypeIdentifier: (UTType(filenameExtension: (e.name as NSString).pathExtension) ?? .data).identifier, visibility: .all) { done in
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), file = folder.appendingPathComponent(e.name)
                let progress = Progress(totalUnitCount: max(1, e.size ?? 1))
                Task {
                    do {
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        try await pool.run([FileJob(isUpload: false, remote: full, local: file, size: e.size ?? 0)]) { progress.completedUnitCount = $0.bytes }
                        done(file, false, nil)
                    } catch { done(nil, false, error) }
                    try? FileManager.default.removeItem(at: folder)
                }
                return progress
            }
        }
        return p
    }
}
extension Pane.Row {
    var isFolder: Bool { entry.kind == .directory }
    var sortName: String { entry.name.lowercased() }
    var sortSize: Int64 { entry.size ?? -1 }
    var sortDate: Date { entry.modified ?? .distantPast }
    var symbol: String {
        switch entry.kind {
        case .directory: "folder.fill"
        case .symlink: "arrowshape.turn.up.right"
        case .file:
            switch UTType(filenameExtension: (entry.name as NSString).pathExtension) {
            case let t? where t.conforms(to: .image): "photo"
            case let t? where t.conforms(to: .movie): "film"
            case let t? where t.conforms(to: .audio): "waveform"
            case let t? where t.conforms(to: .archive): "doc.zipper"
            case let t? where t.conforms(to: .text): "doc.text"
            case let t? where t.conforms(to: .pdf): "doc.richtext"
            default: "doc"
            }
        }
    }
    var tone: Tone {
        guard entry.kind == .file else { return .gray }
        return switch UTType(filenameExtension: (entry.name as NSString).pathExtension) {
        case let t? where t.conforms(to: .image): .pink
        case let t? where t.conforms(to: .movie): .purple
        case let t? where t.conforms(to: .audio): .orange
        case let t? where t.conforms(to: .archive): .gold
        case let t? where t.conforms(to: .text): .blue
        case let t? where t.conforms(to: .pdf): .red
        default: .gray
        }
    }
}

// MARK: Choosing a server

private struct ServerGrid: View {
    @Environment(AppModel.self) private var app
    let pane: Pane
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                tile("This Mac", "Your files", "laptopcomputer", .teal) { pane.openMac() }
                ForEach(app.servers) { s in
                    tile(s.title, s.summary, s.kind.symbol, s.kind.tone, on: app.live[s.id] != nil) { Task { await pane.open(s) } }.contextMenu { ServerMenu(app: app, s: s) }
                }
                tile("New Connection", "Add a server", "plus", .green) { app.editing = Prefs.newServer }
                tile("Pair a Mac", "Connect two Macs directly", "link", .pink) { app.isPairing = true }
            }.padding(16).disabled(pane.isBusy)
        }
    }
    private func tile(_ title: String, _ subtitle: String, _ symbol: String, _ tone: Tone, on: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Badge(symbol: symbol, tone: tone, size: 44)
                Text(title).fontWeight(.semibold).lineLimit(1)
                HStack(spacing: 4) { if on { Circle().fill(.green).frame(width: 6, height: 6).accessibilityLabel("Connected") }; Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }.padding(12)
        }.buttonStyle(CardButton(tone: tone, radius: 14))
    }
}

struct LogView: View {
    let live: LiveServer
    var body: some View {
        LogLines(live: live).navigationTitle("Log: \(live.server.title)")
    }
}

/// What can be done with a connected server; shown in its pane and in the menu bar.
struct ServerActions: View {
    let app: AppModel, pane: Pane, l: LiveServer
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        if !l.isAntiTamper {
            if l.mounts[pane.path] == nil {
                Button("Mount in Finder", systemImage: "externaldrive") { attempt { try await l.mount(pane.path, history: app.history, limit: app.undoLimit) } }
            }
            ForEach(l.mounts.keys.sorted(), id: \.self) { f in Button("Eject “\(f)”", systemImage: "eject") { attempt { try await l.eject(f) } } }
        }
        if l.server.canWatch { Button("Watch This Folder…", systemImage: "eye") { app.sheet = .watch(l, pane.path) } }
        if l.server.canSync { Button("Make a Live Folder…", systemImage: "arrow.triangle.2.circlepath") { app.sheet = .liveFolder(l, pane.path) } }
        if l.server.kind == .sftp { Button("Open Terminal", systemImage: "terminal") { openWindow(value: l.server.id) } }
        if let a = l.antiTamper {
            Button("Check All Items…", systemImage: "checkmark.seal") { attempt { try await check(a) } }
            Button("Export Custody Log…", systemImage: "square.and.arrow.up") { attempt { try await export(a) } }
        }
        Button("Show Log", systemImage: "text.alignleft") { openWindow(id: "log", value: l.server.id) }
        Divider()
        Button("Disconnect") { Task { await app.disconnect(l) } }
    }
    private func attempt(_ body: @escaping () async throws -> Void) {
        Task { pane.isBusy = true; do { try await body() } catch { pane.error = error.localizedDescription }; pane.isBusy = false }
    }
    private func check(_ a: AntiTamperSession) async throws {
        let r = try await a.verify()
        func part(_ t: String, _ l: [String]) -> String { l.isEmpty ? "" : "\n\n\(t):\n" + l.prefix(12).joined(separator: "\n") + (l.count > 12 ? "\nand \(l.count - 12) more" : "") }
        _ = await Dialogs.choose(r.isClean ? "All \(r.intact.count) items are intact" : "Something isn’t right",
            (r.isClean ? "Every item was read back and matches its logged fingerprint." : "\(r.intact.count) items are intact.") + part("Missing", r.missing) + part("Not the file that was logged", r.altered)
            + part("Never logged", r.unlogged) + part("Custody log", r.logProblems) + "\n\nLog fingerprint: \(await a.log.fingerprint)", ["OK"], critical: !r.isClean)
    }
    private func export(_ a: AntiTamperSession) async throws {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Custody log.json"; panel.allowedContentTypes = [.json]
        if let url = await Dialogs.pick(panel) { try await a.log.export().write(to: url, options: .atomic) }
    }
}
