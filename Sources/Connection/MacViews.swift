import FTPCore
import SwiftUI

/// Shows at a glance whether a link to another Mac is proven right now.
struct SecurityBadge: View {
    @Environment(AppModel.self) private var app
    let live: LiveServer
    @State private var isOpen = false
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { now in
            let s = live.security, fresh = s.map { now.date.timeIntervalSince($0.lastProof) < 100 } ?? false
            Button { isOpen.toggle() } label: {
                Label(s == nil ? "Checking" : fresh ? "Verified" : "Not verified", systemImage: fresh ? "checkmark.shield.fill" : "shield").font(.caption).foregroundStyle(fresh ? .green : .orange)
            }.buttonStyle(.plain).popover(isPresented: $isOpen, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    if let s {
                        row("checkmark.shield.fill", "Both Macs proven \(Int(max(0, now.date.timeIntervalSince(s.lastProof)))) s ago", "Repeated every 30 seconds, with new keys. \(s.proofs) time\(s.proofs == 1 ? "" : "s") so far.")
                        row("lock.fill", "End-to-end encrypted", s.isPostQuantum ? "AES-256, with ML-KEM-1024 against future quantum computers." : "AES-256. One of the Macs has no post-quantum keys (macOS 26 or later).")
                        row(s.route == .relayed ? "tray.2" : "arrow.left.and.right", s.route.name.prefix(1).uppercased() + s.route.name.dropFirst(), s.route == .relayed ? "Slower than a direct link. The storage can’t read anything." : "Nothing in between stores your files.")
                    }
                    if let p = app.macs.peers.first(where: { $0.id == live.server.host }) {
                        Divider()
                        Text("Its fingerprint").font(.caption).foregroundStyle(.secondary); Text(p.identity.readableFingerprint).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                    Button("Check Now") { if let p = live.peer { Task { await app.macs.check(live, p) } } }
                }.padding().frame(width: 330)
            }
        }.fixedSize().task { if live.security == nil { live.security = live.peer?.status } }
    }
    private func row(_ i: String, _ t: String, _ d: String) -> some View {
        HStack(alignment: .top) { Image(systemName: i).foregroundStyle(.green).frame(width: 20); VStack(alignment: .leading) { Text(t).fontWeight(.medium); Text(d).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) } }
    }
}

/// Where a connection starts is usually where it may write.
@MainActor private func start(_ id: UUID?, _ app: AppModel) -> String { app.servers.first { $0.id == id }.map { $0.startPath.isEmpty ? "/" : $0.startPath } ?? "/" }

struct PairingSheet: View {
    private enum Way { case network, internet }
    private struct Question: Identifiable { let id = UUID(); let name: String, digits: String, reply: (Bool) -> Void }
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var way = Way.network
    @State private var found: [PeerBrowser.Found] = []
    @State private var browser: PeerBrowser?
    @State private var question: Question?
    @State private var waiting: String?
    @State private var problem: String?
    @State private var place: UUID?
    @State private var folder = "/"
    @State private var invitation: PeerInvitation?
    @State private var typed = ""
    @State private var box: Mailbox?
    @State private var work: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair a Mac").font(.title2).fontWeight(.semibold)
            if let q = question { compare(q) } else {
                Picker("", selection: $way) { Text("On This Network").tag(Way.network); Text("Over the Internet").tag(Way.internet) }.pickerStyle(.segmented).labelsHidden().disabled(waiting != nil)
                if way == .network { network } else { internet }
            }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            Spacer(minLength: 0)
            HStack { if let waiting, question == nil { ProgressView().controlSize(.small); Text(waiting).foregroundStyle(.secondary) }; Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(20).frame(width: 460, height: 400)
        .task { await listen() }
        .onChange(of: way) { Task { await listen() } }
        .onDisappear { question?.reply(false); work?.cancel(); browser?.stop(); let b = box; Task { try? await app.macs.pairable().0.stopPairing(); await b?.close() } }
    }

    private func compare(_ q: Question) -> some View {
        VStack(spacing: 12) {
            Text("Do both Macs show the same digits?").font(.headline)
            Text(q.digits).font(.system(size: 38, weight: .semibold, design: .monospaced)).textSelection(.enabled)
            Text("Compare them with the person at “\(q.name)”, in person or on a call. If they differ, someone is in between: cancel.").multilineTextAlignment(.center).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack { Button("They Differ") { answer(q, false) }; Button("They Match") { answer(q, true) }.buttonStyle(.borderedProminent) }
        }.frame(maxWidth: .infinity).padding(.top, 20)
    }
    private func answer(_ q: Question, _ ok: Bool) { question = nil; waiting = ok ? "Waiting for the other Mac to confirm…" : nil; q.reply(ok) }

    @ViewBuilder private var network: some View {
        Text("Open this window on both Macs, then choose the other one here or there.").foregroundStyle(.secondary)
        List(found) { f in HStack { Label(f.name, systemImage: "desktopcomputer"); Spacer(); Button("Pair") { run { keys, ask in try await PeerHost.pair(with: f, keys: keys, confirm: ask) } }.disabled(waiting != nil) } }
            .overlay { if found.isEmpty { VStack { ProgressView().controlSize(.small); Text("Looking for Macs…").foregroundStyle(.secondary) } } }
    }
    private var places: [Server] { app.servers.filter { ServerKind.addable.contains($0.kind) } }
    @ViewBuilder private var internet: some View {
        Text("Both Macs need a connection to the same storage, to find each other. It only ever sees encrypted data.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if places.isEmpty { Label("Add a connection both Macs can use first, such as an FTP server or cloud storage.", systemImage: "info.circle") } else {
            Form {
                Picker("Meet at", selection: $place) { Text("Choose…").tag(UUID?.none); ForEach(places) { Text($0.title).tag(UUID?.some($0.id)) } }
                TextField("Folder", text: $folder)
            }.disabled(invitation != nil || waiting != nil)
            .onChange(of: place) { folder = start(place, app) }
            if let i = invitation {
                Text("Send this invitation to the other person. It works once, while this window is open.").foregroundStyle(.secondary)
                HStack { Text(i.text).font(.system(.body, design: .monospaced)).textSelection(.enabled); Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(i.text, forType: .string) } }
            } else {
                HStack { Button("Invite") { invite() }; Text("or enter an invitation:").fixedSize().foregroundStyle(.secondary); TextField("XXXX-XXXX-…", text: $typed); Button("Join") { join() }.disabled(PeerInvitation(typed) == nil) }
                    .disabled(place == nil || waiting != nil)
            }
        }
    }

    private var confirm: PeerHost.Confirm {
        { other, digits in await withCheckedContinuation { c in DispatchQueue.main.async { question = Question(name: other.name, digits: digits) { c.resume(returning: $0) } } } }
    }
    private func finished(_ p: Peer) { let meeting = way == .internet ? place.map { Peer.MeetingPlace(server: $0, folder: RemotePath.normalize(folder)) } : nil
        Task { let s = await app.macs.add(p, meeting: meeting); dismiss(); try? await Task.sleep(nanoseconds: 400_000_000); app.editing = s }
    }
    private func failed(_ e: Error) { waiting = nil; question = nil; problem = (e as? RemoteError)?.reason == .cancelled ? nil : e.localizedDescription; if invitation == nil { Task { await listen() } } }

    /// While this window shows the network, this Mac can be found and paired from the other one.
    private func listen() async {
        browser?.stop(); browser = nil; found = []
        guard way == .network else { try? await app.macs.pairable().0.stopPairing(); return }
        do {
            let (host, keys) = try await app.macs.pairable(), name = keys.identity.name
            host.acceptPairing(named: name, confirm: confirm) { r in DispatchQueue.main.async { switch r { case .success(let p): finished(p); case .failure(let e): failed(e) } } }
            browser = PeerBrowser(excluding: name) { l in DispatchQueue.main.async { found = l } }
        } catch { problem = error.localizedDescription }
    }
    private func run(_ body: @escaping (PeerKeys, @escaping PeerHost.Confirm) async throws -> Peer) {
        problem = nil; waiting = "Connecting…"
        work = Task { do { finished(try await body(app.macs.pairable().1, confirm)) } catch { failed(error) } }
    }
    private func invite() {
        guard let place else { return }
        problem = nil; waiting = "Waiting for the other Mac…"
        work = Task {
            do {
                let open = try app.macs.mailboxOpener(place), (host, _) = try await app.macs.pairable(), i = PeerInvitation()
                host.acceptPairing(named: nil, confirm: confirm) { r in DispatchQueue.main.async { invitation = nil; switch r { case .success(let p): finished(p); case .failure(let e): failed(e) } } }
                box = await host.acceptPairing(i, open, folder: RemotePath.normalize(folder)); invitation = i
            } catch { failed(error) }
        }
    }
    private func join() {
        guard let place, let i = PeerInvitation(typed) else { return }
        run { keys, ask in try await PeerHost.pair(with: i, app.macs.mailboxOpener(place), folder: RemotePath.normalize(folder), keys: keys, confirm: ask) }
    }
}

struct MacEditor: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State var server: Server
    @State private var peer: Peer?
    @State private var meets: UUID?
    @State private var folder = "/"
    @State private var address = ""
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section { TextField("Name", text: $server.name) }
                if let p = peer {
                    Section("What “\(server.title)” can use on this Mac") {
                        LabeledContent("Shared folder") {
                            Text(p.sharedFolder.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "Nothing").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            Button("Choose…") { let o = NSOpenPanel(); o.canChooseDirectories = true; o.canChooseFiles = false; o.canCreateDirectories = true; if o.runModal() == .OK { peer?.sharedFolder = o.url?.path } }
                            if p.sharedFolder != nil { Button("Stop") { peer?.sharedFolder = nil } }
                        }
                        Toggle("May add, change and delete files", isOn: Binding(get: { p.mayChange }, set: { peer?.mayChange = $0 })).disabled(p.sharedFolder == nil)
                        Text("Deleted files go to this Mac’s Trash. Handing over signed artifacts always works, and always asks you first.").font(.caption).foregroundStyle(.secondary)
                    }
                    Section("Finding each other") {
                        Text("On the same network this works by itself. Over the internet, both Macs look in the same place on a storage you both can use, then connect directly if the routers allow it. Choose the same place on both.").font(.caption).foregroundStyle(.secondary)
                        Picker("Meet at", selection: $meets) { Text("Same network only").tag(UUID?.none); ForEach(app.servers.filter { ServerKind.addable.contains($0.kind) }) { Text($0.title).tag(UUID?.some($0.id)) } }
                        .onChange(of: meets) { old, new in if new != peer?.meetingPlace?.server { folder = start(new, app) } }
                        if meets != nil { TextField("Folder", text: $folder) }
                        TextField("Fixed address", text: $address, prompt: Text("Optional, e.g. over a VPN: 10.0.0.5:7000"))
                    }
                    Section("Its fingerprint") { Text(p.identity.readableFingerprint).font(.system(.body, design: .monospaced)).textSelection(.enabled) }
                }
            }.formStyle(.grouped)
            Divider()
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Button("Save") { save() }.keyboardShortcut(.defaultAction) }.padding()
        }
        .frame(width: 520, height: 600)
        .onAppear { peer = app.macs.book.find(server.host); meets = peer?.meetingPlace?.server; folder = peer?.meetingPlace?.folder ?? "/"; address = peer?.address ?? "" }
    }
    private func save() {
        app.save(server)
        if var p = peer {
            p.meetingPlace = meets.map { .init(server: $0, folder: RemotePath.normalize(folder)) }
            let a = address.trimmingCharacters(in: .whitespaces); p.address = a.isEmpty ? nil : a
            Task { await app.macs.update(p) }
        }
        dismiss()
    }
}

struct HandoverSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let request: HandoverRequest
    @State private var person = ""
    @State private var note = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Hand over \(request.items.count == 1 ? "“\(request.items[0].name)”" : "\(request.items.count) items") to \(request.to.title)").font(.title3).fontWeight(.semibold)
            Text("Every file is fingerprinted, signed with this Mac’s key and sealed so that only \(request.to.title) can open it. The other person signs for it. Both signatures are saved as proof in Evidence, on both Macs.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form { TextField("Your name", text: $person); TextField("Note", text: $note, prompt: Text("Case number, for example"), axis: .vertical).lineLimit(2...4) }
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Button("Sign and Hand Over") { app.macs.handOver(request, person: person, note: note); dismiss() }.keyboardShortcut(.defaultAction).disabled(person.trimmingCharacters(in: .whitespaces).isEmpty) }
        }.padding(20).frame(width: 460).onAppear { person = app.macs.person }
    }
}

struct MacSettings: View {
    @Environment(AppModel.self) private var app
    @AppStorage("addressServer") private var address = MacCenter.addressServer
    @AppStorage("timestampAuthority") private var authority = ""
    @State private var fingerprint = ""
    var body: some View {
        Form {
            Section("This Mac") {
                if !fingerprint.isEmpty { LabeledContent("Fingerprint") { Text(fingerprint).font(.system(.caption, design: .monospaced)).textSelection(.enabled) } } else { Text("Keys are made when you first pair a Mac.").foregroundStyle(.secondary) }
                if let p = app.macs.problem { Label(p, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
            Section("Direct links over the internet") {
                TextField("Address service", text: $address, prompt: Text("None"))
                Text("Only when connecting over the internet, this service (Cloudflare’s, unless you change it) is asked which public address your router uses. It learns nothing about your files or the other Mac. Your router may also be asked to let the link through. Changes apply when Connection is reopened.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Trusted timestamps") {
                TextField("Timestamp service", text: $authority, prompt: Text("Off"))
                Text("Has an outside authority confirm when a handover happened, instead of relying on the Macs’ clocks. Only a fingerprint is sent. Enter the address of an RFC 3161 service.").font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).onAppear { if !app.macs.peers.isEmpty { fingerprint = (try? app.macs.identity().identity.readableFingerprint) ?? "" } }
    }
}

/// Asks whether to accept artifacts, in a window of its own, so that nothing else that is open can hide the question.
@MainActor
final class ArrivalWindow: NSObject, NSWindowDelegate {
    private static var open: Set<ArrivalWindow> = []
    private let window: NSWindow
    private var answer: ((Bool) -> Void)?
    static func ask(_ m: HandoverManifest, from p: Peer) async -> Bool {
        await withCheckedContinuation { c in open.insert(ArrivalWindow(m, p) { c.resume(returning: $0) }) }
    }
    private init(_ m: HandoverManifest, _ p: Peer, _ answer: @escaping (Bool) -> Void) {
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        self.answer = answer
        window.title = "Handover from \(p.identity.name)"; window.isReleasedWhenClosed = false; window.delegate = self; window.level = .floating
        window.contentViewController = NSHostingController(rootView: ArrivalView(manifest: m, peer: p) { [weak self] in self?.finish($0) })
        window.center(); window.makeKeyAndOrderFront(nil)
    }
    private func finish(_ ok: Bool) { let a = answer; answer = nil; window.close(); Self.open.remove(self); a?(ok) }
    /// Closing the window declines.
    func windowWillClose(_ n: Notification) { if answer != nil { finish(false) } }
}

private struct ArrivalView: View {
    let manifest: HandoverManifest, peer: Peer, answer: (Bool) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("\(manifest.files.count == 1 ? "An artifact" : "\(manifest.files.count) artifacts") from “\(peer.identity.name)”", systemImage: "checkmark.seal.fill").font(.title3).fontWeight(.semibold)
            Text("Handed over by \(manifest.person), \(manifest.sent.formatted(date: .abbreviated, time: .shortened)), \(manifest.files.reduce(0) { $0 + $1.size }.formatted(.byteCount(style: .file))). The signature is that Mac’s, and every file matches its fingerprint.").fixedSize(horizontal: false, vertical: true)
            if !manifest.note.isEmpty { Text("Note: \(manifest.note)").textSelection(.enabled) }
            List(manifest.files, id: \.name) { f in VStack(alignment: .leading) { Text(f.name); Text("SHA-256 \(f.sha256)").font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled) } }.frame(height: 130)
            Text("If you accept, this Mac signs a receipt and stores everything in your evidence folder.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Decline") { answer(false) }; Button("Accept and Sign") { answer(true) }.buttonStyle(.borderedProminent) }
        }.padding(20).frame(width: 480)
    }
}
