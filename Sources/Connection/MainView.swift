import FTPCore
import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @Environment(AppModel.self) private var app
    @AppStorage(BookmarkBar.setting) private var showsBookmarks = true
    var body: some View {
        @Bindable var app = app
        VStack(spacing: 0) {
            if showsBookmarks, !app.servers.isEmpty { BookmarkBar() }
            HSplitView {
                PaneView(pane: app.left).frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                PaneView(pane: app.right).frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            }
            if app.compares, app.left.isOpen, app.right.isOpen { CompareBar() }
            if !app.transfers.isEmpty { TransferBar() }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { app.copy(app.right.selected, from: app.right, to: app.left) } label: { Label("Copy Left", systemImage: "arrow.left") }
                    .disabled(app.right.selected.isEmpty || !app.left.isOpen).help("Copy the right side’s selection to the left")
                Button { app.copy(app.left.selected, from: app.left, to: app.right) } label: { Label("Copy Right", systemImage: "arrow.right") }
                    .disabled(app.left.selected.isEmpty || !app.right.isOpen).help("Copy the left side’s selection to the right")
                Toggle(isOn: $app.compares) { Label("Compare", systemImage: "square.split.2x1") }.help("Highlight what differs between the two sides")
                Button { app.editing = Server() } label: { Label("New Connection", systemImage: "plus") }.help("New connection")
            }
        }
        .sheet(item: $app.editing) { s in if s.kind == .mac { MacEditor(server: s) } else { ServerEditor(server: s) } }
        .sheet(isPresented: $app.isPairing) { PairingSheet() }
        .sheet(item: $app.handingOver) { HandoverSheet(request: $0) }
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
        }.frame(height: 30)
        Divider()
    }
    private func item(_ s: Server) -> some View {
        let l = app.live[s.id]
        return Button { app.openBookmark(s) } label: {
            HStack(spacing: 5) {
                Image(systemName: s.kind.symbol).foregroundStyle(.tint)
                Text(s.title).lineLimit(1).frame(maxWidth: 160).fixedSize()
                if l != nil { Circle().fill(.green).frame(width: 6, height: 6).accessibilityLabel("Connected") }
            }.padding(.horizontal, 8).padding(.vertical, 4).contentShape(Rectangle())
        }
        .buttonStyle(.accessoryBar).help("Open \(s.title) (\(s.kind.name))")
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

enum Difference {
    case same, onlyHere, different, folder
    var color: Color { switch self { case .same, .folder: .clear; case .onlyHere: .green; case .different: .orange } }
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
            Button { app.copy(right, from: app.right, to: app.left) } label: { Label("Bring \(right.count) here", systemImage: "arrow.left") }.disabled(right.isEmpty)
            Spacer()
            Text(left.isEmpty && right.isEmpty ? "Both sides match" : "\(Image(systemName: "plus.circle.fill")) only on one side   \(Image(systemName: "circle.lefthalf.filled")) different size")
                .foregroundStyle(.secondary).font(.callout)
                .help("Compares names and sizes in the two folders shown. Folders’ contents and files of equal size aren’t examined further.")
            Spacer()
            Button { app.copy(left, from: app.left, to: app.right) } label: { Label("Send \(left.count) there", systemImage: "arrow.right") }.disabled(left.isEmpty)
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
            PaneHeader(pane: pane)
            Divider()
            if let error = pane.error {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button { pane.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Dismiss")
                }.font(.callout).padding(10).background(.orange.opacity(0.1))
            }
            if pane.isOpen {
                FileTable(pane: pane)
                if !pane.timeline.isEmpty || app.history.nextRedo(place: pane.place) != nil { RewindBar(pane: pane) }
            } else { ServerGrid(pane: pane) }
        }
        .overlay { if isTarget { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 3).padding(2).allowsHitTesting(false) } }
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
            Menu {
                Button("This Mac", systemImage: "laptopcomputer") { pane.openMac() }
                Button("All Connections", systemImage: "square.grid.2x2") { pane.reset() }
                Divider()
                ForEach(app.servers) { s in Button(s.title, systemImage: s.kind.symbol) { Task { await pane.open(s) } } }
            } label: {
                Label { Text(pane.title).fontWeight(.semibold) } icon: { Image(systemName: pane.live?.server.kind.symbol ?? (pane.isOpen ? "laptopcomputer" : "square.grid.2x2")) }
            }.menuStyle(.borderlessButton).fixedSize()
            if let l = pane.live {
                if l.server.kind == .mac { SecurityBadge(live: l) }
                if l.isAntiTamper { Image(systemName: "checkmark.seal.fill").foregroundStyle(.green).help("Anti-Tamper: items can’t be changed or deleted, and every one is logged") }
                else if l.factory.keys != nil { Image(systemName: "lock.fill").foregroundStyle(.green).help("Encrypted on this Mac before upload") }
                if l.server.proxy != nil { Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(.purple).help("Routed through Tor or a SOCKS proxy") }
                if l.server.isPlain { Image(systemName: "lock.open").foregroundStyle(.orange).help("This connection isn’t encrypted") }
            }
            Spacer(minLength: 4)
            if pane.isOpen {
                if pane.isBusy { ProgressView().controlSize(.small) }
                Button { Task { await pane.goBack() } } label: { Image(systemName: "chevron.left") }.disabled(!pane.canGoBack).help("Back")
                Button { Task { await pane.go(RemotePath.parent(pane.path)) } } label: { Image(systemName: "chevron.up") }.disabled(pane.path == "/").help("Enclosing folder")
                Button { Task { await pane.reload() } } label: { Image(systemName: "arrow.clockwise") }.help("Reload")
                if let l = pane.live { serverMenu(l) }
            } else if pane.isBusy { ProgressView().controlSize(.small); Text("Connecting…").foregroundStyle(.secondary) }
        }.buttonStyle(.borderless).padding(.horizontal, 10).frame(height: 36)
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
        } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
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
                    Image(systemName: row.symbol).foregroundStyle(row.isFolder ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)).frame(width: 18)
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
private extension Text {
    func tag(_ c: Color) -> some View { font(.caption2).foregroundStyle(c).padding(.horizontal, 5).padding(.vertical, 1).background(c.opacity(0.12), in: Capsule()) }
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
            default: "doc"
            }
        }
    }
}

// MARK: Rewind

private struct RewindBar: View {
    @Environment(AppModel.self) private var app
    let pane: Pane
    var body: some View {
        let changes = Array(pane.timeline.suffix(60)), at = pane.scrub.flatMap { id in changes.firstIndex { $0.id == id } } ?? changes.count
        Divider()
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Label("Rewind", systemImage: "clock.arrow.circlepath").fontWeight(.medium)
                if at < changes.count {
                    Text("Before “\(changes[at].title)”, \(changes[at].date.formatted(.relative(presentation: .named)))").foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("Back to Now") { pane.scrub = nil }
                    Button("Go Back to Here") { Task { await app.rollback(to: changes[at], in: pane) } }.buttonStyle(.borderedProminent).disabled(pane.isBusy)
                } else {
                    Text(changes.last.map { "Now · last change: \($0.title)" } ?? "Everything here is undone").foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if let redo = app.history.nextRedo(place: pane.place) { Button("Redo") { Task { await app.undo(redo, in: pane) } }.disabled(pane.isBusy) }
                }
            }.font(.callout).controlSize(.small)
            GeometryReader { g in
                let step = g.size.width / CGFloat(max(1, changes.count))
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary).frame(height: 4)
                    Capsule().fill(Color.accentColor.opacity(0.6)).frame(width: step * CGFloat(at), height: 4)
                    ForEach(changes.indices, id: \.self) { i in
                        Circle().fill(changes[i].irreversible != nil ? Color.red : i < at ? .accentColor : .secondary).frame(width: 7, height: 7)
                            .offset(x: step * (CGFloat(i) + 0.5) - 3.5).help(changes[i].title + (changes[i].irreversible.map { " (can’t be undone: \($0.lowercased()))" } ?? ""))
                    }
                    Circle().fill(.background).stroke(Color.accentColor, lineWidth: 2).frame(width: 14, height: 14).shadow(radius: 1).offset(x: min(max(step * CGFloat(at) - 7, 0), g.size.width - 14))
                }
                .frame(maxHeight: .infinity).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    let i = min(max(Int((v.location.x / step).rounded()), 0), changes.count), new = i == changes.count ? nil : changes[i].id
                    if pane.scrub != new { pane.scrub = new; pane.selection = [] }
                })
            }.frame(height: 16)
            .accessibilityElement().accessibilityLabel("Rewind timeline").accessibilityValue(at == changes.count ? "Now" : "Before \(changes[at].title)")
            .accessibilityAdjustableAction { d in
                let i = min(max(at + (d == .increment ? 1 : -1), 0), changes.count); pane.scrub = i == changes.count ? nil : changes[i].id
            }
        }.padding(.horizontal, 12).padding(.vertical, 8).background(pane.scrub == nil ? Color.clear : Color.accentColor.opacity(0.07))
    }
}

// MARK: Transfers and FastAdapt

private struct TransferBar: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        Divider()
        VStack(spacing: 0) {
            HStack {
                Text("Transfers").fontWeight(.medium); Spacer()
                Button("Clear Finished") { app.transfers.removeAll { $0.state != .running } }.disabled(!app.transfers.contains { $0.state != .running })
            }.font(.callout).buttonStyle(.borderless).padding(.horizontal, 12).padding(.vertical, 6)
            ScrollView { LazyVStack(spacing: 0) { ForEach(app.transfers) { TransferRow(t: $0) } } }.frame(height: min(CGFloat(app.transfers.count) * 46, 140))
        }
    }
}
private struct TransferRow: View {
    let t: Transfer
    var body: some View {
        HStack(spacing: 12) {
            switch t.state {
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            case .cancelled: Image(systemName: "minus.circle").foregroundStyle(.secondary)
            case .running: Image(systemName: t.symbol + ".circle").foregroundStyle(.tint)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(t.title).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if case .failed(let why) = t.state { Text(why).foregroundStyle(.red).lineLimit(1).help(why) }
                    else { Text(t.state == .running ? "\(t.phase) · \(t.done.formatted(.byteCount(style: .file))) of \(t.total.formatted(.byteCount(style: .file)))" : t.phase).foregroundStyle(.secondary) }
                }
                if t.state == .running { ProgressView(value: t.fraction).controlSize(.small) }
            }
            if t.state == .running {
                VStack(alignment: .trailing, spacing: 3) {
                    HStack(spacing: 3) {
                        ForEach(0..<min(t.limit, 16), id: \.self) { i in Capsule().fill(i < t.connections ? Color.green : Color.secondary.opacity(0.25)).frame(width: 4, height: 10) }
                    }.animation(.snappy, value: t.connections)
                    Text("\(Int64(t.speed).formatted(.byteCount(style: .file)))/s").monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }.help("FastAdapt: using \(t.connections) of up to \(t.limit) connections").accessibilityElement().accessibilityLabel("FastAdapt, \(t.connections) connections")
                Spark(values: t.speeds).frame(width: 70, height: 26).accessibilityHidden(true)
                Button { t.task?.cancel() } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary).help("Stop").accessibilityLabel("Stop")
            }
        }.font(.callout).padding(.horizontal, 12).frame(height: 46)
    }
}
private struct Spark: View {
    let values: [Double]
    var body: some View {
        Canvas { c, size in
            guard values.count > 1, let top = values.max(), top > 0 else { return }
            var p = Path()
            for (i, v) in values.enumerated() {
                let q = CGPoint(x: size.width * CGFloat(i) / CGFloat(values.count - 1), y: size.height * (1 - 0.95 * v / top))
                if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
            }
            c.stroke(p, with: .color(.accentColor), lineWidth: 1.5)
            p.addLine(to: CGPoint(x: size.width, y: size.height)); p.addLine(to: CGPoint(x: 0, y: size.height))
            c.fill(p, with: .color(.accentColor.opacity(0.15)))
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
                tile("This Mac", "Your files", "laptopcomputer") { pane.openMac() }
                ForEach(app.servers) { s in
                    tile(s.title, s.kind.name + (s.encryption == .off || s.kind == .evidence ? "" : s.encryption == .on ? " · encrypted" : " · Anti-Tamper"), s.kind.symbol, on: app.live[s.id] != nil) { Task { await pane.open(s) } }
                        .contextMenu {
                            if s.kind != .evidence { Button("Edit…") { app.editing = s }.disabled(app.live[s.id] != nil && s.kind != .mac) }
                            if ServerKind.addable.contains(s.kind) { Button("Duplicate") { var c = s; c.id = UUID(); c.name = s.title + " copy"; app.editing = c } }
                            Button(s.isBookmarked ? "Hide from Bookmark Bar" : "Show in Bookmark Bar") { app.setBookmarked(s, !s.isBookmarked) }
                            if let l = app.live[s.id] { Button("Disconnect") { Task { await app.disconnect(l) } } }
                            Divider(); Button(s.kind == .mac ? "Unpair…" : "Remove…", role: .destructive) { app.remove(s) }.disabled(app.live[s.id] != nil)
                        }
                }
                tile("New Connection", "Add a server", "plus") { app.editing = Server() }
                tile("Pair a Mac", "Connect two Macs directly", "link") { app.isPairing = true }
            }.padding(16).disabled(pane.isBusy)
        }
    }
    private func tile(_ title: String, _ subtitle: String, _ symbol: String, on: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 26)).foregroundStyle(.tint).frame(height: 32)
                Text(title).fontWeight(.medium).lineLimit(1)
                HStack(spacing: 4) { if on { Circle().fill(.green).frame(width: 6, height: 6) }; Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }.padding(12).frame(maxWidth: .infinity).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10)).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct LogView: View {
    let live: LiveServer
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(live.log) { l in Text((l.line.outgoing ? "→ " : "← ") + l.line.text).foregroundStyle(l.line.outgoing ? .primary : .secondary).frame(maxWidth: .infinity, alignment: .leading) }
            }.font(.system(.caption, design: .monospaced)).textSelection(.enabled).padding(10)
        }.defaultScrollAnchor(.bottom).navigationTitle("Log: \(live.server.title)")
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
