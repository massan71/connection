import FTPCore
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

/// What can be opened at the bottom of either side, under its files.
enum Panel: String, CaseIterable, Identifiable {
    case servers, info, transfers, live, rewind, activity
    var id: Self { self }
    var name: String { switch self { case .servers: "Servers"; case .info: "Info"; case .transfers: "Transfers"; case .live: "Live"; case .rewind: "Rewind"; case .activity: "Activity" } }
    var symbol: String { switch self { case .servers: "server.rack"; case .info: "info.circle"; case .transfers: "arrow.up.arrow.down.circle"; case .live: "eye.circle"; case .rewind: "clock.arrow.circlepath"; case .activity: "text.alignleft" } }
    var tone: Tone { switch self { case .servers: .blue; case .info: .teal; case .transfers: .green; case .live: .pink; case .rewind: .violet; case .activity: .orange } }
    var key: KeyEquivalent { KeyEquivalent(Character(String(Self.allCases.firstIndex(of: self)! + 1))) }
}

/// The open panel, and the row of buttons that switches between them.
struct PanelArea: View {
    @Environment(AppModel.self) private var app
    @Bindable var pane: Pane
    @State private var heightBefore: CGFloat?
    var body: some View {
        if let p = pane.panel {
            Divider().overlay { Color.clear.frame(height: 9).contentShape(Rectangle()).onHover { if $0 { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }.gesture(resize) }.zIndex(1)
            VStack(spacing: 0) {
                switch p {
                case .servers: ServersPanel(pane: pane)
                case .info: InfoPanel(pane: pane)
                case .transfers: TransfersPanel()
                case .live: LivePanel(pane: pane)
                case .rewind: RewindPanel(pane: pane)
                case .activity: ActivityPanel(pane: pane)
                }
            }.frame(maxWidth: .infinity).frame(height: pane.panelHeight).background(p.tone.ink.opacity(0.05))
        }
        Divider()
        HStack(spacing: 4) {
            ForEach(Panel.allCases) { button($0) }
            Spacer(minLength: 0)
            if pane.isOpen { ViewThatFits(in: .horizontal) { Text(summary).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).fixedSize(); Color.clear.frame(width: 0, height: 0) }.layoutPriority(-1) }
        }.padding(.horizontal, 8).frame(height: 46).background(.bar)
    }
    private var resize: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { v in
            let from = heightBefore ?? pane.panelHeight
            heightBefore = from; pane.panelHeight = min(max(from - v.translation.height, 120), 340)
        }.onEnded { _ in heightBefore = nil }
    }
    private var summary: String {
        let chosen = pane.selected
        guard !chosen.isEmpty else { let n = pane.rows.count; return "\(n) item\(n == 1 ? "" : "s")" }
        return "\(chosen.count) of \(pane.rows.count) selected"
    }
    private func button(_ p: Panel) -> some View {
        let on = pane.panel == p, running = app.transfers.filter { $0.state == .running }.count, failed = app.transfers.contains { if case .failed = $0.state { true } else { false } }
        return Button { pane.toggle(p) } label: {
            IconLabel(name: p.name, symbol: p.symbol, tone: p.tone, isOn: on, size: 17)
                .overlay(alignment: .topTrailing) {
                    if p == .live, app.auto.needsYou > 0 { Text(app.auto.needsYou > 99 ? "99+" : "\(app.auto.needsYou)").font(.system(size: 9, weight: .bold)).foregroundStyle(.white).padding(.horizontal, 4).background(Tone.red.color, in: Capsule()) }
                    else if p == .transfers, running > 0 { Text("\(running)").font(.system(size: 9, weight: .bold)).foregroundStyle(.white).padding(.horizontal, 4).background(Tone.red.color, in: Capsule()) }
                    else if p == .transfers, failed { Image(systemName: "exclamationmark.circle.fill").font(.system(size: 11)).foregroundStyle(Tone.red.ink) }
                }
        }.buttonStyle(.icon(isOn: on)).help(on ? "Close \(p.name)" : p.name).accessibilityLabel(p.name).accessibilityValue(p == .live && app.auto.needsYou > 0 ? "\(app.auto.needsYou) need you" : p != .transfers ? "" : running > 0 ? "\(running) running" : failed ? "Some failed" : "").accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Title row shared by the panels.
struct PanelHeader<Actions: View>: View {
    let panel: Panel, note: String
    @ViewBuilder let actions: Actions
    var body: some View {
        HStack(spacing: 6) {
            Text(panel.name).fontWeight(.semibold)
            Text(note).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            actions
        }.font(.callout).controlSize(.small).padding(.horizontal, 12).frame(height: 34)
    }
}
private struct PanelNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 24).frame(maxWidth: .infinity, maxHeight: .infinity) }
}

// MARK: Servers

/// What can be done with a saved server.
struct ServerMenu: View {
    let app: AppModel, s: Server
    var body: some View {
        if s.kind != .evidence { Button("Edit…") { app.editing = s }.disabled(app.live[s.id] != nil && s.kind != .mac) }
        if ServerKind.addable.contains(s.kind) { Button("Duplicate") { var c = s; c.id = UUID(); c.name = s.title + " copy"; app.editing = c } }
        Button(s.isBookmarked ? "Hide from Bookmark Bar" : "Show in Bookmark Bar") { app.setBookmarked(s, !s.isBookmarked) }
        if let l = app.live[s.id] { Button("Disconnect") { Task { await app.disconnect(l) } } }
        Divider(); Button(s.kind == .mac ? "Unpair…" : "Remove…", role: .destructive) { app.remove(s) }.disabled(app.live[s.id] != nil)
    }
}
extension Server {
    var summary: String { kind.name + (encryption == .off || kind == .evidence ? "" : encryption == .on ? " · encrypted" : " · Anti-Tamper") }
}

private struct ServersPanel: View {
    @Environment(AppModel.self) private var app
    let pane: Pane
    var body: some View {
        PanelHeader(panel: .servers, note: "Click one to open it on this side") {
            Button("Pair a Mac", systemImage: "link") { app.isPairing = true }.buttonStyle(.soft(.pink))
            Button("New", systemImage: "plus") { app.editing = Prefs.newServer }.buttonStyle(.filled(Panel.servers.tone))
        }
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 6)], spacing: 6) {
                chip("This Mac", "Your files", "laptopcomputer", .teal, isHere: pane.isOpen && pane.live == nil) { pane.openMac() }
                ForEach(app.servers) { s in
                    chip(s.title, s.summary, s.kind.symbol, s.kind.tone, on: app.live[s.id] != nil, isHere: pane.live?.server.id == s.id) { Task { await pane.open(s) } }.contextMenu { ServerMenu(app: app, s: s) }
                }
            }.padding(.horizontal, 10).padding(.bottom, 10).disabled(pane.isBusy)
        }
    }
    private func chip(_ title: String, _ subtitle: String, _ symbol: String, _ tone: Tone, on: Bool = false, isHere: Bool, _ action: @escaping () -> Void) -> some View {
        Button { if !isHere { action() } } label: {
            HStack(spacing: 8) {
                Badge(symbol: symbol, tone: tone, size: 26)
                VStack(alignment: .leading, spacing: 0) { Text(title).fontWeight(.medium).lineLimit(1); Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Spacer(minLength: 0)
                if on { Circle().fill(.green).frame(width: 7, height: 7).accessibilityLabel("Connected") }
            }.padding(6)
        }.buttonStyle(CardButton(tone: tone, isHere: isHere)).accessibilityAddTraits(isHere ? .isSelected : [])
    }
}

/// A card that takes on its color when pointed at.
struct CardButton: ButtonStyle {
    let tone: Tone
    var isHere = false
    var radius: CGFloat = 9
    func makeBody(configuration c: Configuration) -> some View { Card(configuration: c, tone: tone, isHere: isHere, radius: radius) }
    private struct Card: View {
        let configuration: ButtonStyleConfiguration, tone: Tone, isHere: Bool, radius: CGFloat
        @State private var hovers = false
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            configuration.label.frame(maxWidth: .infinity)
                .background { shape.fill(Color(nsColor: .controlBackgroundColor)); shape.fill(tone.ink.opacity(configuration.isPressed ? 0.2 : hovers || isHere ? 0.12 : 0.04)) }
                .overlay { shape.strokeBorder(tone.ink.opacity(isHere ? 0.8 : hovers ? 0.5 : 0.18), lineWidth: isHere ? 1.5 : 1) }
                .contentShape(shape).onHover { hovers = $0 }
        }
    }
}

// MARK: Info

private struct InfoPanel: View {
    @Environment(AppModel.self) private var app
    let pane: Pane
    var body: some View {
        let chosen = pane.selected, other = app.other(pane)
        PanelHeader(panel: .info, note: chosen.count > 1 ? "\(chosen.count) items" : "") {
            if !chosen.isEmpty {
                if pane.live?.isAntiTamper != true {
                    Button("Delete…", systemImage: "trash") { Task { await pane.delete(chosen) } }.buttonStyle(.soft(.red)).disabled(pane.isBusy)
                    if chosen.count == 1 { Button("Rename…", systemImage: "pencil") { Task { await pane.rename(chosen[0]) } }.buttonStyle(.soft(.gold)).disabled(pane.isBusy) }
                }
                Button("Copy to \(other.title)", systemImage: pane === app.left ? "arrow.right" : "arrow.left") { app.copy(chosen, from: pane, to: other) }.buttonStyle(.filled(other.tone)).disabled(!other.isOpen)
            }
        }
        if !pane.isOpen { PanelNote("Open a connection to see details about its files.") }
        else if pane.scrub != nil { PanelNote("You’re looking at the past. Go back to now in Rewind to see details.") }
        else if chosen.count == 1 { one(chosen[0], other) }
        else { many(chosen.isEmpty ? pane.entries : chosen, isFolder: chosen.isEmpty) }
    }
    private func one(_ e: RemoteEntry, _ other: Pane) -> some View {
        let full = RemotePath.join(pane.path, e.name), twin = other.isOpen ? other.entries.first { $0.name == e.name } : nil
        return ScrollView {
            HStack(alignment: .top, spacing: 14) {
                Preview(entry: e, file: pane.live == nil ? URL(fileURLWithPath: full) : nil).frame(width: 84, height: 84)
                Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 4) {
                    line("Name", e.name)
                    line("Kind", e.kindName)
                    if let s = e.size, e.kind == .file { line("Size", "\(s.formatted(.byteCount(style: .file))) (\(s.formatted()) bytes)") }
                    if let m = e.modified { line("Modified", m.formatted(date: .long, time: .standard)) }
                    line("Path", full)
                    if other.isOpen, other.place != pane.place || other.path != pane.path {
                        line("Other side", twin.map { t in t.kind != e.kind ? "Something else has this name" : e.kind != .file ? "Also there" : t.size == e.size ? "Same size" : "Different size (\(t.size?.formatted(.byteCount(style: .file)) ?? "unknown"))" } ?? "Not there")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.horizontal, 12).padding(.bottom, 10)
        }
    }
    private func many(_ all: [RemoteEntry], isFolder: Bool) -> some View {
        let folders = all.filter { $0.kind == .directory }.count, files = all.filter { $0.kind == .file }
        return ScrollView {
            HStack(alignment: .top, spacing: 14) {
                Badge(symbol: isFolder ? "folder.fill" : "square.stack.fill", tone: pane.tone, size: 56).frame(width: 84)
                Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 4) {
                    if isFolder { line("Folder", pane.path) }
                    line("Files", "\(files.count)")
                    line("Folders", "\(folders)")
                    if !files.isEmpty { line("Size", files.reduce(0) { $0 + ($1.size ?? 0) }.formatted(.byteCount(style: .file)) + (folders > 0 ? ", not counting what’s in folders" : "")) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.horizontal, 12).padding(.bottom, 10)
        }
    }
    private func line(_ name: String, _ value: String) -> some View {
        GridRow { Text(name).foregroundStyle(.secondary).gridColumnAlignment(.trailing).fixedSize(); Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }.font(.callout)
    }
}
private extension RemoteEntry {
    var type: UTType { kind == .directory ? .folder : UTType(filenameExtension: (name as NSString).pathExtension) ?? .data }
    var kindName: String { switch kind { case .directory: "Folder"; case .symlink: "Link"; case .file: type == .data ? "File" : type.localizedDescription ?? "File" } }
}
/// What's in a file on this Mac; for one on a server, the picture for its kind, so that nothing is downloaded just to look.
private struct Preview: View {
    let entry: RemoteEntry, file: URL?
    @Environment(\.displayScale) private var scale
    @State private var picture: NSImage?
    var body: some View {
        Image(nsImage: picture ?? NSWorkspace.shared.icon(for: entry.type)).resizable().scaledToFit().accessibilityHidden(true)
            .task(id: [file?.path ?? entry.name, "\(entry.modified?.timeIntervalSince1970 ?? 0)"]) {
                picture = nil
                guard let file, entry.kind == .file else { return }
                let r = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: 84, height: 84), scale: scale, representationTypes: .thumbnail)
                let made = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: r).nsImage
                if !Task.isCancelled { picture = made }
            }
    }
}

// MARK: Transfers and FastAdapt

private struct TransfersPanel: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let running = app.transfers.filter { $0.state == .running }.count
        PanelHeader(panel: .transfers, note: running > 0 ? "\(running) running" : "") {
            Button("Clear Finished") { app.transfers.removeAll { $0.state != .running } }.buttonStyle(.soft(Panel.transfers.tone)).disabled(running == app.transfers.count)
        }
        if app.transfers.isEmpty { PanelNote("Copy something to the other side and its progress shows here.") }
        else { ScrollView { LazyVStack(spacing: 6) { ForEach(app.transfers) { TransferRow(t: $0) } }.padding(.horizontal, 10).padding(.bottom, 10) } }
    }
}
private struct TransferRow: View {
    let t: Transfer
    var body: some View {
        HStack(spacing: 10) {
            switch t.state {
            case .done: Badge(symbol: "checkmark", tone: .green, size: 26)
            case .failed: Badge(symbol: "exclamationmark", tone: .red, size: 26)
            case .cancelled: Badge(symbol: "minus", tone: .gray, size: 26)
            case .running: Badge(symbol: t.symbol, tone: t.tone, size: 26)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(t.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if t.state == .running { ProgressView(value: t.fraction).progressViewStyle(ColorBar(tone: t.tone)) }
                if case .failed(let why) = t.state { Text(why).foregroundStyle(Tone.red.ink).lineLimit(2).help(why).font(.caption).textSelection(.enabled) }
                else if t.state == .running {
                    HStack(spacing: 8) {
                        Text("\(t.phase) · \(t.done.formatted(.byteCount(style: .file))) of \(t.total.formatted(.byteCount(style: .file)))").lineLimit(1)
                        Spacer(minLength: 0)
                        Text("\(Int64(t.speed).formatted(.byteCount(style: .file)))/s").fixedSize()
                        HStack(spacing: 2) {
                            ForEach(0..<min(t.limit, 16), id: \.self) { i in Capsule().fill(i < t.connections ? AnyShapeStyle(Tone.green.ink) : AnyShapeStyle(.quaternary)).frame(width: 3, height: 10) }
                        }.animation(.snappy, value: t.connections).help("FastAdapt: using \(t.connections) of up to \(t.limit) connections")
                            .accessibilityElement().accessibilityLabel("FastAdapt, \(t.connections) connections")
                    }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
                } else { Text(t.phase).font(.caption).foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if t.state == .running {
                Spark(values: t.speeds, color: t.tone.ink).frame(width: 48, height: 30).accessibilityHidden(true)
                Button { t.task?.cancel() } label: { Image(systemName: "xmark") }.buttonStyle(RoundButton(tone: .red)).help("Stop").accessibilityLabel("Stop")
            }
        }.font(.callout).padding(8).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}
private struct Spark: View {
    let values: [Double], color: Color
    var body: some View {
        Canvas { c, size in
            guard values.count > 1, let top = values.max(), top > 0 else { return }
            var p = Path()
            for (i, v) in values.enumerated() {
                let q = CGPoint(x: size.width * CGFloat(i) / CGFloat(values.count - 1), y: size.height * (1 - 0.95 * v / top))
                if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
            }
            c.stroke(p, with: .color(color), lineWidth: 1.5)
            p.addLine(to: CGPoint(x: size.width, y: size.height)); p.addLine(to: CGPoint(x: 0, y: size.height))
            c.fill(p, with: .color(color.opacity(0.15)))
        }
    }
}

// MARK: Rewind

private struct RewindPanel: View {
    @Environment(AppModel.self) private var app
    let pane: Pane
    private let tone = Panel.rewind.tone
    var body: some View {
        let changes = Array(pane.timeline.suffix(60)), at = pane.scrub.flatMap { id in changes.firstIndex { $0.id == id } } ?? changes.count, past = at < changes.count
        PanelHeader(panel: .rewind, note: past ? "Before “\(changes[at].title)”" : "Now") {
            if past {
                Button("Back to Now") { pane.scrub = nil }.buttonStyle(.soft(tone))
                Button("Go Back to Here") { Task { await app.rollback(to: changes[at], in: pane) } }.buttonStyle(.filled(tone)).disabled(pane.isBusy)
            } else if pane.isOpen, let redo = app.history.nextRedo(place: pane.place) {
                Button("Redo", systemImage: "arrow.uturn.forward") { Task { await app.undo(redo, in: pane) } }.buttonStyle(.soft(tone)).disabled(pane.isBusy)
            }
        }
        if !pane.isOpen { PanelNote("Open a connection to see what was changed there.") }
        else if pane.live?.isAntiTamper == true { PanelNote("Items in an Anti-Tamper folder can’t be changed, so there’s nothing to undo.") }
        else if changes.isEmpty { PanelNote("Changes you make here are listed, and you can go back to before any of them.") }
        else {
            slider(changes, at).frame(height: 18).padding(.horizontal, 12).padding(.bottom, 4)
            ScrollView {
                LazyVStack(spacing: 2) { ForEach(changes.indices.reversed(), id: \.self) { i in row(changes[i], isUndone: i >= at, isHere: i == at) } }.padding(.horizontal, 10).padding(.bottom, 10)
            }
        }
    }
    private func look(_ id: UUID?) { if pane.scrub != id { pane.scrub = id; pane.selection = [] } }
    private func row(_ c: Change, isUndone: Bool, isHere: Bool) -> some View {
        Button { look(isHere ? nil : c.id) } label: {
            HStack(spacing: 8) {
                Circle().fill(c.irreversible != nil ? Tone.red.ink : isUndone ? Color.secondary : tone.ink).frame(width: 7, height: 7)
                Text(c.title).lineLimit(1).truncationMode(.middle).foregroundStyle(isUndone ? .secondary : .primary)
                if let why = c.irreversible { Text("can’t be undone").tag(.red).help(why) }
                Spacer(minLength: 4)
                Text(c.date.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary).fixedSize()
            }.font(.callout).padding(.horizontal, 8).padding(.vertical, 4).background(tone.ink.opacity(isHere ? 0.15 : 0), in: RoundedRectangle(cornerRadius: 6)).contentShape(Rectangle())
        }.buttonStyle(.plain).help("See this folder as it was before").accessibilityAddTraits(isHere ? .isSelected : [])
    }
    private func slider(_ changes: [Change], _ at: Int) -> some View {
        GeometryReader { g in
            let step = g.size.width / CGFloat(max(1, changes.count))
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary).frame(height: 6)
                Capsule().fill(tone.badge).frame(width: step * CGFloat(at), height: 6)
                ForEach(changes.indices, id: \.self) { i in
                    Circle().fill(changes[i].irreversible != nil ? Tone.red.ink : i < at ? .white : .secondary).frame(width: 4, height: 4)
                        .offset(x: step * (CGFloat(i) + 0.5) - 2).help(changes[i].title + (changes[i].irreversible.map { " (can’t be undone: \($0.lowercased()))" } ?? ""))
                }
                Circle().fill(.white).stroke(tone.color, lineWidth: 3).frame(width: 14, height: 14).shadow(radius: 1).offset(x: min(max(step * CGFloat(at) - 7, 0), g.size.width - 14))
            }
            .frame(maxHeight: .infinity).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let i = min(max(Int((v.location.x / step).rounded()), 0), changes.count)
                look(i == changes.count ? nil : changes[i].id)
            })
        }
        .accessibilityElement().accessibilityLabel("Rewind timeline").accessibilityValue(at == changes.count ? "Now" : "Before \(changes[at].title)")
        .accessibilityAdjustableAction { d in
            let i = min(max(at + (d == .increment ? 1 : -1), 0), changes.count); look(i == changes.count ? nil : changes[i].id)
        }
    }
}

// MARK: Activity

private struct ActivityPanel: View {
    @Environment(\.openWindow) private var openWindow
    let pane: Pane
    var body: some View {
        PanelHeader(panel: .activity, note: pane.live == nil ? "" : "What’s said between this Mac and the server") {
            if let l = pane.live { Button("Open in Window", systemImage: "macwindow") { openWindow(id: "log", value: l.server.id) }.buttonStyle(.soft(Panel.activity.tone)) }
        }
        if let l = pane.live { LogLines(live: l) } else { PanelNote(pane.isOpen ? "These files are on this Mac, so there’s no server to talk to." : "Open a connection to see what’s said to its server.") }
    }
}
struct LogLines: View {
    let live: LiveServer
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(live.log) { l in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(l.line.outgoing ? "→" : "←").foregroundStyle((l.line.outgoing ? Tone.blue : Tone.green).ink).fontWeight(.bold)
                        Text(l.line.text).foregroundStyle(l.line.outgoing ? .primary : .secondary).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.font(.system(.caption, design: .monospaced)).textSelection(.enabled).padding(10)
        }.defaultScrollAnchor(.bottom)
    }
}
