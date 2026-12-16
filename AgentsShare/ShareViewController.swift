import UIKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Share extension (option A, picked Nov 5 2026)
// Shared item on top, server, "New session" or one of the latest sessions, optional instruction, Send.
// Links and text go into the message; photos and files upload with file:storeAttachment first,
// exactly like the app's composer (ChatModel.send).

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let model = ShareModel(context: extensionContext)
        model.openURL = { [weak self] url in self?.openInApp(url) ?? false }
        let host = UIHostingController(rootView: ShareView(model: model).modifier(PaletteProvider()))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        Task { await model.loadItems() }
    }

    /// Extensions can't call UIApplication.shared; walk the responder chain to the app object instead.
    func openInApp(_ url: URL) -> Bool {
        var r: UIResponder? = self
        while let cur = r {
            if let app = cur as? UIApplication {
                app.open(url, options: [:], completionHandler: nil)
                return true
            }
            r = cur.next
        }
        return false
    }
}

struct SharedItem: Identifiable {
    let id = UUID()
    enum Kind { case url(URL), text(String), file(Upload) }
    var kind: Kind

    var title: String {
        switch kind {
        case .url(let u): u.host ?? u.absoluteString
        case .text(let t): String(t.prefix(80))
        case .file(let f): f.name
        }
    }
    var subtitle: String {
        switch kind {
        case .url(let u): u.absoluteString
        case .text: "Text"
        case .file(let f): ByteCountFormatter.string(fromByteCount: Int64(f.data.count), countStyle: .file)
        }
    }
}

@MainActor
final class ShareModel: ObservableObject {
    weak var context: NSExtensionContext?
    @Published var items: [SharedItem] = []
    @Published var state: SharedState? = SharedState.load()
    @Published var profileId: UUID?
    @Published var target: String? = nil   // nil = new session
    @Published var instruction = ""
    @Published var sending = false
    @Published var error: String?
    @Published var liveRecent: [SharedState.RecentSession]?
    // Nov 30 2026 : a new session can go straight into a project.
    @Published var projectId: String?
    @Published var liveProjects: [SharedState.SharedProject]?
    // Nov 27 2026 (feedback: more recent sessions, search, filter): the full list is kept; the view filters and pages it.
    @Published var query = ""
    @Published var openOnly = false
    @Published var showCount = 5
    var previews: [String: String] = [:]
    var openURL: ((URL) -> Bool)?

    init(context: NSExtensionContext?) {
        self.context = context
        profileId = state?.activeId ?? state?.profiles.first?.id
    }

    var profile: ServerProfile? { state?.profiles.first { $0.id == profileId } }
    var recent: [SharedState.RecentSession] {
        liveRecent ?? (profileId.flatMap { state?.recent[$0.uuidString] } ?? [])
    }
    static let closed: Set<String> = ["done", "cancelled"]
    /// Active projects for this server: live from projects:get, else the app's cached copy.
    var projects: [SharedState.SharedProject] {
        liveProjects ?? (profileId.flatMap { state?.projects?[$0.uuidString] } ?? [])
    }
    var project: SharedState.SharedProject? { projects.first { $0.id == projectId } }

    func refreshProjects() async {
        guard let p = profile, let c = makeConnection(p) else { return }
        defer { c.disconnect() }
        guard (try? await c.connect()) != nil,
              let r = try? await c.invoke("projects:get", [.string(p.workspaceId)], timeout: 20) else { return }
        let list = (r.arrayValue ?? []).compactMap(ProjectInfo.init(json:)).filter { !$0.archived }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { SharedState.SharedProject(id: $0.id, name: $0.name, color: $0.color) }
        if profileId == p.id { liveProjects = list }
    }
    /// Search (title + first message) and the Open filter, before paging.
    var matches: [SharedState.RecentSession] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return recent.filter { s in
            if openOnly, Self.closed.contains(s.status) { return false }
            guard !q.isEmpty else { return true }
            let words = q.split(separator: " ").map(String.init)
            let hay = (s.title + " " + (previews[s.id] ?? "")).lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
    }
    var shown: [SharedState.RecentSession] { Array(matches.prefix(query.isEmpty ? showCount : max(showCount, 30))) }

    func loadItems() async {
        let providers = (context?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        var out: [SharedItem] = []
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.url.identifier), !p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               let u = try? await p.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL {
                out.append(SharedItem(kind: .url(u))); continue
            }
            if p.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                let raw = try? await p.loadItem(forTypeIdentifier: UTType.image.identifier)
                let data: Data? = (raw as? URL).flatMap { try? Data(contentsOf: $0) } ?? (raw as? Data) ?? (raw as? UIImage)?.jpegData(compressionQuality: 0.9)
                let name = (raw as? URL)?.lastPathComponent ?? "image.jpg"
                if let data, let u = Uploads.image(named: name, from: data) { out.append(SharedItem(kind: .file(u))) }
                continue
            }
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) || p.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
                let raw = try? await p.loadItem(forTypeIdentifier: UTType.data.identifier)
                if let url = raw as? URL, let u = Uploads.file(url: url) { out.append(SharedItem(kind: .file(u))); continue }
                if let d = raw as? Data, let u = Uploads.file(name: p.suggestedName ?? "file", data: d) { out.append(SharedItem(kind: .file(u))); continue }
            }
            if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
               let t = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
                if let u = URL(string: t.trimmingCharacters(in: .whitespacesAndNewlines)), u.scheme?.hasPrefix("http") == true {
                    out.append(SharedItem(kind: .url(u)))
                } else {
                    out.append(SharedItem(kind: .text(t)))
                }
            }
        }
        items = out
    }

    /// The cached list comes from the app; refresh it live (lightweight parse of sessions:get).
    func refreshRecent() async {
        guard let p = profile else { return }
        // Nov 26 2026 (feedback: the share sheet only showed this device's recent sessions): on the home server, ask the
        // dashboard's small list (newest first, every device). sessions:get is several MB there and usually didn't
        // finish inside the share extension, so it fell back to the app's cached list from this device.
        if p.isHome, let url = URL(string: Home.dashboard + "/api/agent/list-lite?limit=150"),
           let (d, resp) = try? await URLSession.shared.data(from: url), (resp as? HTTPURLResponse)?.statusCode == 200,
           let rows = (JSONValue.parse(d))?["sessions"]?.arrayValue {
            var pv: [String: String] = [:]
            let list = rows.compactMap { j -> SharedState.RecentSession? in
                guard let id = j["id"]?.stringValue else { return nil }
                let preview = j["preview"]?.stringValue ?? ""
                pv[id] = preview
                // Untitled sessions come back named by their id; show the first message instead.
                var name = j["name"]?.stringValue ?? ""
                if name.isEmpty || name == id { name = preview.isEmpty ? "Untitled" : String(preview.prefix(80)) }
                return SharedState.RecentSession(id: id, title: name,
                                                 status: j["sessionStatus"]?.stringValue ?? "todo",
                                                 lastMessageAt: j["lastMessageAt"]?.doubleValue ?? 0)
            }.sorted { $0.lastMessageAt > $1.lastMessageAt }
            if profileId == p.id, !list.isEmpty { previews = pv; liveRecent = list; return }
        }
        guard let c = makeConnection(p) else { return }
        defer { c.disconnect() }
        guard (try? await c.connect()) != nil, let r = try? await c.invoke("sessions:get", [], timeout: 30) else { return }
        let list = (r.arrayValue ?? []).compactMap { j -> SharedState.RecentSession? in
            guard let id = j["id"]?.stringValue, j["hidden"]?.boolValue != true, j["isArchived"]?.boolValue != true else { return nil }
            let name = j["name"]?.stringValue ?? j["preview"]?.stringValue ?? "Untitled"
            return SharedState.RecentSession(id: id, title: name, status: j["sessionStatus"]?.stringValue ?? "todo",
                                             lastMessageAt: j["lastMessageAt"]?.doubleValue ?? 0)
        }.sorted { $0.lastMessageAt > $1.lastMessageAt }
        if profileId == p.id { liveRecent = Array(list.prefix(150)) }
    }

    func switchProfile(_ id: UUID) {
        profileId = id
        target = nil
        projectId = nil
        liveProjects = nil
        liveRecent = nil
        previews = [:]
        showCount = 5
    }

    private func makeConnection(_ p: ServerProfile) -> ServerConnection? {
        guard let url = URL(string: p.url), let token = TokenStore.load(p.id) else { return nil }
        return ServerConnection(url: url, token: token, workspaceId: p.workspaceId, allowSelfSigned: p.allowSelfSigned)
    }

    var messageText: String {
        var parts: [String] = []
        let ins = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ins.isEmpty { parts.append(ins) }
        for i in items {
            switch i.kind {
            case .url(let u): parts.append(u.absoluteString)
            case .text(let t): parts.append(t)
            case .file: break
            }
        }
        return parts.joined(separator: "\n\n")
    }

    func send() async {
        guard let p = profile, let c = makeConnection(p) else { error = "Open Agents and add a server first."; return }
        sending = true
        error = nil
        defer { sending = false; c.disconnect() }
        do {
            try await c.connect()
            var sid = target
            if sid == nil {
                var opts: [String: JSONValue] = [:]
                if let projectId { opts["projectId"] = .string(projectId) }
                let r = try await c.invoke("sessions:create", [.string(p.workspaceId), .object(opts)])
                sid = r["id"]?.stringValue
            }
            guard let sid else { error = "Couldn't create a session."; return }
            var files: [JSONValue] = []
            var stored: [JSONValue] = []
            for case .file(let u) in items.map(\.kind) {
                let st = try await c.invoke("file:storeAttachment", [.string(sid), u.json], timeout: 90)
                guard var f = u.json.objectValue else { continue }
                if let sp = st["storedPath"] { f["storedPath"] = sp }
                if let mp = st["markdownPath"], !mp.isNull { f["markdownPath"] = mp }
                if let mt = st["mimeType"]?.stringValue { f["mimeType"] = .string(mt) }
                if let rb = st["resizedBase64"]?.stringValue { f["base64"] = .string(rb) }
                files.append(.object(f))
                stored.append(st)
            }
            _ = try await c.invoke("sessions:sendMessage",
                                   [.string(sid), .string(messageText), .array(files), .array(stored), .object([:])], timeout: 60)
            context?.completeRequest(returningItems: nil)
        } catch {
            switch ServerConnection.classify(error) {
            case .unreachable: self.error = "Can't reach \(p.host). Is Tailscale on?"
            case .authFailed: self.error = "The server refused the token. Update it in Agents."
            default: self.error = error.localizedDescription
            }
        }
    }

    /// Nov 24 2026: iOS won't let a share extension record, so the mic hands everything to the app (ShareDraft).
    func dictateInApp() {
        guard let p = profile else { error = "Open Agents and add a server first."; return }
        let files: [ShareDraft.File] = items.compactMap {
            guard case .file(let u) = $0.kind else { return nil }
            return ShareDraft.File(name: u.name, mimeType: u.mimeType, kind: u.kind, data: u.data, preview: u.preview)
        }
        let draft = ShareDraft(profileId: p.id, target: target, projectId: target == nil ? projectId : nil,
                               text: messageText, files: files)
        guard draft.save() else { error = "Couldn't hand this to Agents (too large?)."; return }
        guard openURL?(URL(string: "craftagents://sharedraft")!) == true else {
            error = "Couldn't open Agents. Open it yourself; your share is waiting there."; return
        }
        context?.completeRequest(returningItems: nil)
    }

    func cancel() {
        context?.cancelRequest(withError: NSError(domain: "Agents", code: 0))
    }
}

struct ShareView: View {
    @ObservedObject var model: ShareModel
    @Environment(\.palette) private var p
    @FocusState private var focused: Bool
    @FocusState private var searching: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(model.items) { item in itemCard(item) }
                    if model.items.isEmpty {
                        Text("Nothing to share").font(Fonts.labelSm).foregroundStyle(p.textTertiary).padding(16)
                    }
                    if let prof = model.profile {
                        serverRow(prof).padding(.horizontal, 16).padding(.top, 4)
                    } else {
                        Text("Open Agents and add a server first.").font(Fonts.label).foregroundStyle(p.destructiveText).padding(16)
                    }
                    header("SEND TO")
                    option(id: nil, icon: AnyView(Image(systemName: "plus").font(.system(size: 15, weight: .semibold)).foregroundStyle(p.accentSolid)),
                           title: "New session", subtitle: nil)
                    if model.target == nil, !model.projects.isEmpty { projectRow.padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 2) }
                    if !model.recent.isEmpty { searchBar.padding(.horizontal, 16).padding(.vertical, 6) }
                    ForEach(model.shown) { s in
                        option(id: s.id, icon: AnyView(StatusGlyph(statusId: s.status, size: 15)),
                               title: s.title, subtitle: SessionAge.text(Date(timeIntervalSince1970: s.lastMessageAt / 1000)))
                    }
                    if !model.query.isEmpty, model.matches.isEmpty {
                        Text("No sessions match \u{201C}\(model.query)\u{201D}").font(Fonts.labelSm).foregroundStyle(p.textTertiary)
                            .padding(.horizontal, 20).padding(.vertical, 8)
                    }
                    let more = model.matches.count - model.shown.count
                    if more > 0 {
                        Button { model.showCount = model.shown.count + 10 } label: {
                            Text("Show more (\(more))").font(.system(size: 14, weight: .medium)).foregroundStyle(p.accentText)
                                .padding(.horizontal, 20).padding(.vertical, 10)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            // Nov 24 2026 : the instruction box lived in the scroll view and the pinned Send button covered it
            // once the keyboard came up. It now sits in the bottom bar with Send, so both ride above the keyboard.
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    if let e = model.error {
                        Label(e, systemImage: "exclamationmark.triangle").font(Fonts.labelSm).foregroundStyle(p.destructiveText)
                    }
                    HStack(alignment: .bottom, spacing: 8) {
                        TextField("What should the agent do with this? (optional)", text: $model.instruction, axis: .vertical)
                            .font(Fonts.body)
                            .foregroundStyle(p.text)
                            .lineLimit(1...5)
                            .focused($focused)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 5)
                        micButton
                    }
                    .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 6)
                    .background(p.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(p.border, lineWidth: 1))
                    Button { Task { await model.send() } } label: {
                        Group { if model.sending { ProgressView().tint(.white) } else { Text("Send") } }
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .disabled(model.sending || model.profile == nil || (model.items.isEmpty && model.instruction.isEmpty))
                }
                .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 10)
                .background(p.paper)
            }
            .background(p.paper)
            // Nov 27 2026: refreshRecent was never called, so only the app's small cached list showed. Load live per server.
            .task(id: model.profileId) { await model.refreshRecent() }
            .task(id: model.profileId) { await model.refreshProjects() }
            .navigationTitle("Send to Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.cancel() } } }
        }
        .tint(p.accentSolid)
    }

    // Nov 30 2026: which project the new session goes into (None = no project).
    private var projectRow: some View {
        Menu {
            Button { model.projectId = nil } label: {
                if model.projectId == nil { Label("No project", systemImage: "checkmark") } else { Text("No project") }
            }
            Divider()
            ForEach(model.projects) { pr in
                Button { model.projectId = pr.id } label: {
                    if pr.id == model.projectId { Label(pr.name, systemImage: "checkmark") } else { Text(pr.name) }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder").font(.system(size: 13, weight: .medium))
                    .foregroundStyle(model.project?.color.map { Color(hex: $0) } ?? p.textTertiary)
                    .frame(width: 20)
                Text("Project").font(.system(size: 14)).foregroundStyle(p.textSecondary)
                Spacer()
                Text(model.project?.name ?? "None").font(.system(size: 14, weight: .medium))
                    .foregroundStyle(model.project == nil ? p.textTertiary : p.text).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(p.textTertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(p.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(p.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Project for the new session: \(model.project?.name ?? "none")")
    }

    // Nov 27 2026: search (title and first message) plus an "Open" filter that hides done/cancelled sessions.
    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(p.textTertiary)
                TextField("Search sessions", text: $model.query)
                    .font(.system(size: 15)).foregroundStyle(p.text)
                    .focused($searching)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .submitLabel(.search)
                if !model.query.isEmpty {
                    Button { model.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(p.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(p.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(p.border, lineWidth: 1))
            Button { model.openOnly.toggle() } label: {
                Text("Open").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(model.openOnly ? .white : p.textSecondary)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(model.openOnly ? p.accentSolid : p.fillBubble, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.openOnly ? "Showing open sessions only" : "Show open sessions only")
        }
    }

    // Nov 24 2026: the mic opens Agents with this share in the composer, already listening (see ShareDraft).
    private var micButton: some View {
        Button { focused = false; model.dictateInApp() } label: {
            Image(systemName: "mic")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(p.textSecondary)
                .frame(width: 32, height: 32)
                .background(p.fillBubble, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(model.profile == nil)
        .accessibilityLabel("Dictate in Agents")
    }

    private func itemCard(_ item: SharedItem) -> some View {
        HStack(spacing: 12) {
            Group {
                if case .file(let f) = item.kind, let d = f.preview, let img = UIImage(data: d) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Image(systemName: icon(item)).font(.system(size: 18)).foregroundStyle(p.accentText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(p.accentTint)
                }
            }
            .frame(width: 46, height: 46)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(p.text).lineLimit(1)
                Text(item.subtitle).font(Fonts.labelSm).foregroundStyle(p.textTertiary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(p.sunken, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16).padding(.bottom, 8)
    }

    private func icon(_ item: SharedItem) -> String {
        switch item.kind {
        case .url: "link"
        case .text: "text.alignleft"
        case .file(let f): f.kind == "pdf" ? "doc.richtext" : "doc"
        }
    }

    private func serverRow(_ prof: ServerProfile) -> some View {
        Menu {
            ForEach(model.state?.profiles ?? []) { pr in
                Button { model.switchProfile(pr.id) } label: {
                    if pr.id == prof.id { Label(pr.name, systemImage: "checkmark") } else { Text(pr.name) }
                }
            }
        } label: {
            HStack(spacing: 9) {
                ServerAvatar(profile: prof, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(prof.name).font(.system(size: 14, weight: .semibold)).foregroundStyle(p.text)
                    Text(prof.host).font(.system(size: 11.5)).foregroundStyle(p.textTertiary)
                }
                Spacer()
                Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(p.textTertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(p.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func header(_ t: String) -> some View {
        Text(t).font(.system(size: 12, weight: .semibold)).foregroundStyle(p.textTertiary)
            .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 6)
    }

    private func option(id: String?, icon: AnyView, title: String, subtitle: String?) -> some View {
        let on = model.target == id
        return Button { model.target = id } label: {
            HStack(spacing: 10) {
                icon.frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 15)).foregroundStyle(p.text).lineLimit(1)
                    if let subtitle { Text(subtitle).font(.system(size: 12)).foregroundStyle(p.textTertiary) }
                }
                Spacer()
                if on { Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.accentSolid) }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(on ? p.accentTint : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
    }
}
