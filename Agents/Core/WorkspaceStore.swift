import Foundation
import WidgetKit
import SwiftUI

// MARK: - One server profile's live state
// Owns the ServerConnection, the session list and the workspace definitions (statuses, labels,
// sources, LLM connections), routes `session:event` pushes to the list and to open chats, and keeps
// a small on-disk cache so the list is readable while the server is unreachable.

enum SidebarFilter: Hashable {
    case all, flagged, status(String), label(String), project(String)
}

@MainActor
final class WorkspaceStore: ObservableObject {
    let profile: ServerProfile
    private(set) var connection: ServerConnection?
    var workspaceId: String { connection?.workspaceId ?? profile.workspaceId }

    @Published var state: ConnectionState = .idle
    /// True only once the connection has been down for 5 s, so brief reconnects don't flash the banner.
    @Published var lastingProblem = false
    private var problemWork: DispatchWorkItem?
    @Published var serverVersion: String?
    @Published var sessions: [SessionSummary] = []
    @Published var statuses: [StatusDef] = []
    @Published var labels: [LabelDef] = []
    @Published var sources: [SourceInfo] = []
    @Published var llmConnections: [LLMConnectionInfo] = []
    @Published var skills: [SkillInfo] = []
    /// Nov 14 2026: workspace Pages (Core/Pages.swift). Kept current by pages:changed pushes.
    @Published var pages: [PageInfo] = []
    /// Nov 14 2026: workspace projects (projects:get), shown in the sidebar; kept current by projects:changed.
    @Published var projects: [ProjectInfo] = []
    var activeProjects: [ProjectInfo] { projects.filter { !$0.archived } }
    func project(_ id: String?) -> ProjectInfo? { id.flatMap { pid in projects.first { $0.id == pid } } }
    /// iPad/wide layout: the sidebar's Pages row is selected (the content area shows Pages instead of sessions).
    @Published var showingPages = false
    /// Page open in the Pages area (wide) or the Pages sheet (phone).
    @Published var openPageSlug: String?
    @Published var pendingPermissions: [String: [PermissionRequest]] = [:]
    @Published var lastLoaded: Date?
    @Published var isLoading = false

    @Published var filter: SidebarFilter = .all
    @Published var search = ""
    /// Dec 8 2026 (feedback: closing the Duo jumped to a different session): the unfolded split view reads
    /// selectedSessionId and the folded NavigationStack reads phonePath. They were set separately, so a fold or
    /// unfold showed whatever was last opened in the OTHER layout. Each now follows the other.
    @Published var selectedSessionId: String? {
        didSet {
            guard selectedSessionId != oldValue else { return }
            if let sid = selectedSessionId { if phonePath.last != sid { phonePath = [sid] } }
            else if !phonePath.isEmpty { phonePath = [] }
        }
    }
    /// iPhone navigation stack (session ids).
    @Published var phonePath: [String] = [] {
        didSet {
            // Back to the list keeps the unfolded chat as it was; only an opened session is copied over.
            if let sid = phonePath.last, sid != selectedSessionId { selectedSessionId = sid }
        }
    }
    /// Session that should open with dictation already running (the widget's voice button).
    @Published var autoDictate: String?
    /// Dec 17 2026 (EA widget rows): open a session scrolled to one message and flash it.
    /// Set by craftagents://session/<id>?message=<msg id>&at=<ms>; ChatView consumes it.
    @Published var focusRequest: ChatFocusRequest?
    /// Dec 8 2026 (session triage): a session started from the widget's mic. Its first send asks the Mini
    /// (/api/agent/triage) whether an existing session already covers it; see sendTriaged.
    @Published var triageSessionId: String?
    /// The session that was on screen when the widget mic was tapped (a vague follow-up most likely belongs there).
    var triageViewing: String?
    /// A "maybe" match waiting for the owner's answer in a pop-up (Dec 8 2026: she expected to be asked).
    struct TriageAsk: Identifiable { let id: String; let text: String; let matchId: String; let name: String }
    @Published var triageAsk: TriageAsk?
    /// Dec 8 2026: the widget mic's capture panel (VoiceCapture.swift), shown over either layout.
    @Published var voiceCapture: VoiceCaptureRequest?
    /// Text + files from the share sheet's mic hand-off (ShareDraft), for that session's composer.
    @Published var incomingDraft: IncomingDraft?

    private var chats: [String: ChatModel] = [:]
    /// The agent's browser tool, hosted on this device (Browser/BrowserHost.swift).
    let browser = BrowserHost()
    /// True once this connection advertises `client:browser:invoke`.
    @Published private(set) var browserHostActive = false
    /// Hands the newest sessions to the share extension (via ProfileStore.publishShared).
    var onRecent: ((UUID, [SharedState.RecentSession]) -> Void)?

    init(profile: ServerProfile) {
        UserDefaults.standard.set(profile.isHome, forKey: "diag.ownerMini")   // WindowDiag: the home server only
        self.profile = profile
        loadCache()
    }

    // MARK: Connect

    func start() {
        guard connection == nil else { return }
        guard let url = URL(string: profile.url) else { state = .failed("That server address isn't a valid URL."); return }
        guard let token = TokenStore.load(profile.id), !token.isEmpty else { state = .authFailed("No token saved for this server."); return }
        let c = ServerConnection(url: url, token: token, workspaceId: profile.workspaceId, allowSelfSigned: profile.allowSelfSigned)
        c.onState = { [weak self] s in
            guard let self else { return }
            self.state = s
            self.serverVersion = c.serverVersion
            self.problemWork?.cancel()
            if s.isConnected || s == .connecting || s == .idle {
                if s.isConnected { self.lastingProblem = false }
            }
            if !s.isConnected {
                let w = DispatchWorkItem { [weak self] in
                    guard let self, !self.state.isConnected else { return }
                    self.lastingProblem = true
                }
                self.problemWork = w
                // An auth failure is not a blip: show it right away.
                if case .authFailed = s { self.lastingProblem = true } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
                }
            }
        }
        c.onEvent = { [weak self] ch, args in self?.handleEvent(ch, args) }
        c.onNeedsRefresh = { [weak self] in Task { await self?.refreshAll() } }
        c.clientCapabilities = browserSupported ? [BrowserHost.capability] : []
        c.onServerRequest = { [weak self] channel, args in
            guard let self, channel == BrowserHost.capability else {
                throw WireError(code: "CHANNEL_NOT_FOUND", message: "No handler for: \(channel)")
            }
            return try await self.browser.handle(args)
        }
        connection = c
        Task { await connectAndLoad() }
    }

    func stop() {
        browser.destroyAll()
        browserHostActive = false
        connection?.disconnect()
        connection = nil
        state = .idle
    }

    func retry() {
        stop()
        start()
    }

    func connectAndLoad() async {
        do {
            try await connection?.connect()
            await checkBrowserSupport()
            await refreshAll()
        } catch {
            // State already reflects the failure; cached sessions stay visible.
        }
    }

    func foregrounded() {
        connection?.resumeFromBackground()
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if state.isConnected { await refreshAll() }
        }
    }

    /// Reads are safe to retry once on a fresh socket (the earlier app Aug 1 2026); sends are not.
    func invokeWithRetry(_ channel: String, _ args: [JSONValue] = [], timeout: TimeInterval = ServerConnection.requestTimeout) async throws -> JSONValue {
        guard let c = connection else { throw WireError(code: "CLIENT_DISCONNECTED", message: "Not connected") }
        do { return try await c.invoke(channel, args, timeout: timeout) } catch {
            if (error as? WireError)?.code == "REQUEST_TIMEOUT" { throw error }   // big reply on a slow link: don't restart it
            c.resumeFromBackground()
            try await c.connect()
            return try await c.invoke(channel, args, timeout: timeout)
        }
    }

    /// the home server also runs the dashboard, whose /api/agent/history?tools=1 returns a session's recent messages and
    /// tool steps without the tool output (a 17 MB transcript is ~136 KB). nil for other servers.
    var liteHistoryBase: String? { profile.isHome ? Home.dashboard : nil }

    // MARK: Browser host capability
    // Advertise `client:browser:invoke` only to servers that route the browser tool to clients: 0.10.0 added
    // the remote bridge together with `tools:getBrowserToolEnabled` (release-notes/0.10.0.md), and the tool
    // must be switched on. Capabilities are fixed at handshake, so a change means one fresh reconnect.

    private var browserKey: String { "browserHost." + profile.id.uuidString }
    private var browserSupported: Bool {
        get { UserDefaults.standard.bool(forKey: browserKey) }
        set { UserDefaults.standard.set(newValue, forKey: browserKey) }
    }

    private func checkBrowserSupport() async {
        guard let c = connection else { return }
        var supported = c.has("tools:getBrowserToolEnabled") && Self.version(c.serverVersion ?? "0.10.0", atLeast: [0, 10, 0])
        if supported, let on = (try? await c.invoke("tools:getBrowserToolEnabled", []))?.boolValue { supported = on }
        let advertised = c.clientCapabilities.contains(BrowserHost.capability)
        if supported != advertised {
            browserSupported = supported
            c.clientCapabilities = supported ? [BrowserHost.capability] : []
            try? await c.reconnectFresh()
        }
        browserHostActive = c.clientCapabilities.contains(BrowserHost.capability) && c.state.isConnected
    }

    static func version(_ v: String, atLeast min: [Int]) -> Bool {
        let parts = v.split(whereSeparator: { !$0.isNumber }).prefix(3).map { Int($0) ?? 0 }
        for (i, m) in min.enumerated() {
            let x = i < parts.count ? parts[i] : 0
            if x != m { return x > m }
        }
        return true
    }

    // MARK: Load

    func refreshAll() async {
        guard let c = connection else { return }
        isLoading = true
        defer { isLoading = false }
        let ws = JSONValue.string(workspaceId)
        async let s: () = refreshSessions()
        async let st = try? c.invoke("statuses:list", [ws])
        async let lb = try? c.invoke("labels:list", [ws])
        async let src = try? c.invoke("sources:get", [ws])
        async let llm = try? c.invoke("LLM_Connection:listWithStatus", [])
        async let sk = try? c.invoke("skills:get", [ws], timeout: 60)
        async let pg: () = refreshPages()
        async let pj = try? c.invoke("projects:get", [ws])
        _ = await s
        _ = await pg
        if let v = await pj?.arrayValue { setProjects(v) }
        if let v = await st?.arrayValue { statuses = v.compactMap(StatusDef.init(json:)).sorted { $0.order < $1.order } }
        if let v = await lb?.arrayValue { labels = LabelDef.flatten(v) }
        if let v = await src?.arrayValue { sources = v.compactMap(SourceInfo.init(json:)).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } }
        if let v = await llm?.arrayValue { llmConnections = v.compactMap(LLMConnectionInfo.init(json:)) }
        if let v = await sk?.arrayValue {
            skills = v.compactMap(SkillInfo.init(json:)).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        saveCache()
        resyncOpenChats()
    }

    func refreshSessions() async {
        guard let c = connection else { return }
        do {
            // sessions:get takes no args; it is scoped to the handshake's workspace (rpc/sessions.ts:140-165).
            let result = try await c.invoke("sessions:get", [], timeout: 60)
            let rows = await Task.detached(priority: .userInitiated) { () -> [SessionSummary] in
                (result.arrayValue ?? []).compactMap(SessionSummary.init(json:))
                    .filter { !$0.hidden && !$0.isArchived }
                    .sorted { $0.lastMessageAt > $1.lastMessageAt }
            }.value
            sessions = rows
            lastLoaded = Date()
            publishShortcuts()
            onRecent?(profile.id, rows.prefix(8).map {
                SharedState.RecentSession(id: $0.id, title: $0.title, status: $0.status, lastMessageAt: $0.lastMessageAt)
            })
            publishWidget()
        } catch {}
    }

    /// Hand the current list to the widget (also called when the app goes to the background).
    private func setProjects(_ v: [JSONValue]) {
        projects = v.compactMap(ProjectInfo.init(json:))
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        publishShortcuts()
        // Nov 30 2026: the share sheet's project picker reads these (shared keychain).
        if var st = SharedState.load() {
            var all = st.projects ?? [:]
            all[profile.id.uuidString] = projects.filter { !$0.archived }
                .map { SharedState.SharedProject(id: $0.id, name: $0.name, color: $0.color) }
            st.projects = all
            st.save()
        }
    }

    /// Nov 18 2026: what Spotlight's "Open Session" / "New Session in Project" list (recent + flagged sessions, active
    /// projects), for the server in use. Read by Views/AgentsShortcuts.swift.
    var onShortcutsChanged: (() -> Void)?
    func publishShortcuts() {
        let recent = Array(sessions.prefix(20)) + sessions.dropFirst(20).filter(\.isFlagged).prefix(15)
        let s = recent.map { ["id": $0.id, "title": $0.title] }
        let p = activeProjects.map { ["id": $0.id, "title": $0.name] }
        UserDefaults.standard.set(s, forKey: "shortcuts.sessions")
        UserDefaults.standard.set(p, forKey: "shortcuts.projects")
        onShortcutsChanged?()
    }

    func publishWidget() {
        guard !sessions.isEmpty else { return }
        WidgetSnapshot(profileId: profile.id, server: profile.name, rows: WidgetSnapshot.rows(sessions), at: Date()).save()
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: Lookups

    func status(_ id: String) -> StatusDef? { statuses.first { $0.id == id } }
    /// The Mac rewrites [skill:slug] to [skill:<workspaceId>:slug] for workspace skills, [skill:.agents:slug]
    /// otherwise, before sending (mentions.ts:244-251). Do the same.
    func qualifySkills(_ text: String) -> String {
        guard text.contains("[skill:") else { return text }
        var out = text
        for s in skills {
            let plugin = s.source == "workspace" ? workspaceId : ".agents"
            out = out.replacingOccurrences(of: "[skill:\(s.slug)]", with: "[skill:\(plugin):\(s.slug)]")
        }
        return out
    }

    func label(_ entry: String) -> LabelDef? { let lid = labelId(entry); return labels.first { $0.id == lid } }
    func session(_ id: String) -> SessionSummary? { sessions.first { $0.id == id } }

    var filteredSessions: [SessionSummary] {
        var list = sessions
        switch filter {
        case .all: break
        case .flagged: list = list.filter(\.isFlagged)
        case .status(let s): list = list.filter { $0.status == s }
        case .label(let l):
            let ids = Set([l] + descendants(of: l))
            list = list.filter { $0.labels.contains { ids.contains(labelId($0)) } }
        case .project(let pid): list = list.filter { $0.projectId == pid }
        }
        let q = search.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { list = list.filter { $0.title.localizedCaseInsensitiveContains(q) } }
        return list
    }

    private func descendants(of id: String) -> [String] {
        guard let i = labels.firstIndex(where: { $0.id == id }) else { return [] }
        let depth = labels[i].depth
        var out: [String] = []
        for l in labels[(i + 1)...] { if l.depth <= depth { break }; out.append(l.id) }
        return out
    }

    func count(_ f: SidebarFilter) -> Int {
        switch f {
        case .all: sessions.count
        case .flagged: sessions.filter(\.isFlagged).count
        case .status(let s): sessions.filter { $0.status == s }.count
        case .label(let l): sessions.filter { $0.labels.contains { labelId($0) == l } }.count
        case .project(let pid): sessions.filter { $0.projectId == pid }.count
        }
    }

    var filterTitle: String {
        switch filter {
        case .all: "All Sessions"
        case .flagged: "Flagged"
        case .status(let s): status(s)?.label ?? s
        case .label(let l): labels.first { $0.id == l }?.name ?? l
        case .project(let pid): project(pid)?.name ?? "Project"
        }
    }

    var defaultModelName: String? {
        guard let c = llmConnections.first(where: \.isDefault) ?? llmConnections.first else { return nil }
        return c.models.first { $0.id == c.defaultModel }?.name ?? c.defaultModel
    }

    func modelName(_ id: String?, connection slug: String?) -> String {
        guard let id else { return defaultModelName ?? "Default" }
        for c in llmConnections where slug == nil || c.slug == slug {
            if let m = c.models.first(where: { $0.id == id || $0.id.hasSuffix("/" + id) }) { return m.name }
        }
        return id.replacingOccurrences(of: "claude-", with: "").replacingOccurrences(of: "-", with: " ").capitalized
    }

    // MARK: Chats

    /// Nov 18 2026: after a reconnect / coming back to the app (refreshAll), the chat on screen may have missed its
    /// final events. Reload it when the list disagrees with it: the list says the turn ended but the chat still shows
    /// it running, or the list has a newer message than the chat has seen.
    func resyncOpenChats() {
        let open = Set([selectedSessionId, phonePath.last].compactMap { $0 })
        for sid in open {
            guard let c = chats[sid], c.loaded, let s = session(sid) else { continue }
            if c.isProcessing != s.isProcessing || s.lastMessageAt > c.lastSeenMessageAt + 1000 {
                Task { await c.resync() }
            }
        }
    }

    func chat(_ id: String) -> ChatModel {
        if let c = chats[id] { return c }
        let c = ChatModel(sessionId: id, store: self)
        chats[id] = c
        return c
    }

    // MARK: Events

    private func handleEvent(_ channel: String, _ args: [JSONValue]) {
        switch channel {
        case "session:event":
            guard let e = args.first, let sid = e["sessionId"]?.stringValue else { return }
            updateSummary(sid, e)
            chats[sid]?.handle(e)
        case "statuses:changed", "labels:changed", "sources:changed":
            Task { await refreshAll() }
        case "projects:changed":
            // args = [workspaceId, LoadedProject[]]
            if args.first?.stringValue == workspaceId || args.count < 2, let list = args.last?.arrayValue { setProjects(list) }
        case "pages:changed":
            // args = [workspaceId, LoadedPage[]]
            if args.first?.stringValue == workspaceId || args.count < 2, let list = args.last?.arrayValue { setPages(list) }
        default:
            break
        }
    }

    private func updateSummary(_ sid: String, _ e: JSONValue) {
        let type = e["type"]?.stringValue ?? ""
        if type == "session_created" {
            if session(sid) == nil { sessions.insert(SessionSummary(newId: sid, name: nil), at: 0) }
            return
        }
        if type == "session_deleted" || type == "session_archived" {
            sessions.removeAll { $0.id == sid }
            return
        }
        if type == "permission_request", let r = e["request"], let req = PermissionRequest(json: r, sessionId: sid) {
            pendingPermissions[sid, default: []].append(req)
        }
        // Server 0.16.0 (Nov 25 2026): a prompt answered anywhere (desktop, WebUI, another device) is dropped everywhere.
        if type == "permission_resolved", let rid = e["requestId"]?.stringValue {
            pendingPermissions[sid]?.removeAll { $0.requestId == rid }
            if pendingPermissions[sid]?.isEmpty == true { pendingPermissions[sid] = nil }
        }
        if ["complete", "interrupted", "error", "typed_error"].contains(type) { pendingPermissions[sid] = nil }

        guard let i = sessions.firstIndex(where: { $0.id == sid }) else { return }
        var s = sessions[i]
        let now = Date().timeIntervalSince1970 * 1000
        switch type {
        case "text_delta", "tool_start", "user_message":
            s.isProcessing = true
            if type == "user_message" { s.lastMessageAt = now; s.lastMessageRole = "user" }
        case "complete":
            s.isProcessing = false
            s.lastMessageAt = now
            s.lastMessageRole = "assistant"
            if let u = e["hasUnread"]?.boolValue { s.hasUnread = u && selectedSessionId != sid }
        case "interrupted": s.isProcessing = false
        case "error", "typed_error": s.isProcessing = false; s.lastMessageRole = "error"
        case "plan_submitted": s.lastMessageRole = "plan"
        case "title_generated": s.name = e["title"]?.stringValue ?? s.name
        case "name_changed": s.name = e["name"]?.stringValue ?? s.name
        case "session_status_changed": s.status = e["sessionStatus"]?.stringValue ?? s.status
        case "labels_changed": s.labels = e["labels"]?.arrayValue?.compactMap { $0.stringValue } ?? s.labels
        case "session_flagged": s.isFlagged = true
        case "session_unflagged": s.isFlagged = false
        case "permission_mode_changed": s.permissionMode = e["permissionMode"]?.stringValue
        case "session_model_changed": s.model = e["model"]?.stringValue
        case "project_id_changed": s.projectId = e["projectId"]?.stringValue
        case "session_metadata_changed":
            guard let ch = e["changes"]?.objectValue, let v = ch["projectId"] else { return }
            s.projectId = v.stringValue
        default: return
        }
        sessions[i] = s
        if type == "user_message" || type == "complete", i != 0 {
            sessions.remove(at: i)
            sessions.insert(s, at: 0)
        }
    }

    // MARK: Session actions (sessions:command, dto.ts:499-530)

    @discardableResult
    func command(_ sid: String, _ cmd: [String: JSONValue]) async -> Bool {
        do { _ = try await connection?.invoke("sessions:command", [.string(sid), .object(cmd)]); return true } catch { return false }
    }

    func setStatus(_ sid: String, _ status: String) async {
        mutate(sid) { $0.status = status }
        await command(sid, ["type": .string("setSessionStatus"), "state": .string(status)])
    }

    func setFlag(_ sid: String, _ on: Bool) async {
        mutate(sid) { $0.isFlagged = on }
        await command(sid, ["type": .string(on ? "flag" : "unflag")])
    }

    func rename(_ sid: String, _ name: String) async {
        mutate(sid) { $0.name = name }
        await command(sid, ["type": .string("rename"), "name": .string(name)])
    }

    func archive(_ sid: String) async {
        sessions.removeAll { $0.id == sid }
        if selectedSessionId == sid { selectedSessionId = nil }
        await command(sid, ["type": .string("archive")])
    }

    /// Nov 29 2026 (feedback: a delete option for sessions on mobile). sessions:delete(sessionId), same as the Mac app's
    /// deleteSession. Permanent; callers confirm first.
    func delete(_ sid: String) async {
        sessions.removeAll { $0.id == sid }
        if selectedSessionId == sid { selectedSessionId = nil }
        _ = try? await connection?.invoke("sessions:delete", [.string(sid)])
    }

    func markRead(_ sid: String) {
        guard session(sid)?.hasUnread == true else { return }
        mutate(sid) { $0.hasUnread = false }
        Task { await command(sid, ["type": .string("markRead")]) }
    }

    private func mutate(_ sid: String, _ f: (inout SessionSummary) -> Void) {
        if let i = sessions.firstIndex(where: { $0.id == sid }) { f(&sessions[i]) }
    }

    /// The project a new session should land in: the one whose sessions are on screen.
    var currentProjectId: String? { if case .project(let pid) = filter { return pid }; return nil }

    /// sessions:create(workspaceId, CreateSessionOptions?) returns the Session.
    /// Nov 14 2026: projectId binds it to a project; the server gives it the project's working directory (dto.ts:172).
    func createSession(projectId: String? = nil) async -> String? {
        var opts: [String: JSONValue] = [:]
        if let projectId { opts["projectId"] = .string(projectId) }
        do {
            let r = try await connection?.invoke("sessions:create", [.string(workspaceId), .object(opts)])
            guard let r, var s = SessionSummary(json: r) else { return nil }
            if s.projectId == nil { s.projectId = projectId }
            if session(s.id) == nil { sessions.insert(s, at: 0) }
            return s.id
        } catch { return nil }
    }

    /// Dec 8 2026 (feedback: "decide whether it opens a new session or appends to an existing one", widget mic first,
    /// add on its own only when very confident, include automation sessions, wait in line behind a busy one).
    /// Asks the Mini which session this continues. If the answer clears the server's threshold, the message goes
    /// there (a busy session queues it on the server until its turn ends), the empty new session is deleted and the
    /// match opens. Otherwise, or on any error or timeout, it is sent in the new session as before.
    func sendTriaged(_ text: String, from chat: ChatModel) async {
        let newId = chat.sessionId
        chat.items.append(.notice(id: "triage", text: "Finding the right session…", isError: false))
        let m = await triageMatch(text, exclude: newId, viewing: triageViewing)
        triageViewing = nil
        chat.items.removeAll { if case .notice("triage", _, _) = $0 { return true }; return false }
        guard let m, !m.id.isEmpty, m.id != newId, m.confidence >= m.ask else { await chat.send(text); return }
        if m.confidence >= m.threshold {
            await moveTriaged(text, from: newId, to: m.id, asked: false)
        } else {
            // A maybe: hold the message and ask (ComposerView shows the pop-up for this session).
            chat.items.append(.notice(id: "triage", text: "Waiting for your choice…", isError: false))
            triageAsk = TriageAsk(id: newId, text: text, matchId: m.id, name: m.name)
        }
    }

    /// The pop-up's answer.
    func resolveTriage(addThere: Bool) async {
        guard let a = triageAsk else { return }
        triageAsk = nil
        let c = chat(a.id)
        c.items.removeAll { if case .notice("triage", _, _) = $0 { return true }; return false }
        if addThere { await moveTriaged(a.text, from: a.id, to: a.matchId, asked: true) }
        else { await c.send(a.text) }
    }

    private func moveTriaged(_ text: String, from newId: String, to target: String, asked: Bool) async {
        let t = chat(target)
        selectedSessionId = target
        await delete(newId)
        t.items.append(.notice(id: "triage-" + UUID().uuidString,
                               text: asked ? "Added here from the widget mic." : "Added here from the widget mic (it matched this session).",
                               isError: false))
        await t.send(text)
    }

    struct TriageMatch {
        let id: String; let name: String; let confidence: Double; let threshold: Double; let ask: Double
        /// Up to 3 ranked guesses (best first), each (id, name, confidence).
        var options: [(id: String, name: String, confidence: Double)] = []
        /// Dec 8 2026: the project a NEW session for this message belongs in (nil = none fits).
        var projectId: String? = nil
    }

    func triageMatch(_ text: String, exclude: String?, viewing: String?) async -> TriageMatch? {
        guard let base = liteHistoryBase, let url = URL(string: base + "/api/agent/triage") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["text": text]
        if let exclude { body["exclude"] = exclude }
        if let viewing, viewing != exclude { body["viewing"] = viewing }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              j["confidence"] != nil else { return nil }
        // No session match still carries a project suggestion, so id may be empty.
        let id = j["id"] as? String ?? ""
        let c = (j["confidence"] as? NSNumber)?.doubleValue ?? 0
        let opts: [(id: String, name: String, confidence: Double)] = (j["options"] as? [[String: Any]] ?? []).compactMap { o in
            guard let oid = o["id"] as? String else { return nil }
            return (oid, o["name"] as? String ?? "Untitled", (o["confidence"] as? NSNumber)?.doubleValue ?? 0)
        }
        return TriageMatch(id: id, name: j["name"] as? String ?? "that session", confidence: c,
                           threshold: (j["threshold"] as? NSNumber)?.doubleValue ?? 0.88,
                           ask: (j["ask"] as? NSNumber)?.doubleValue ?? 0.4,
                           options: opts.isEmpty ? (id.isEmpty ? [] : [(id, j["name"] as? String ?? "that session", c)]) : opts,
                           projectId: (j["project"] as? [String: Any])?["id"] as? String)
    }

    func respond(_ req: PermissionRequest, allowed: Bool, always: Bool) async {
        pendingPermissions[req.sessionId]?.removeAll { $0.requestId == req.requestId }
        if pendingPermissions[req.sessionId]?.isEmpty == true { pendingPermissions[req.sessionId] = nil }
        _ = try? await connection?.invoke("sessions:respondToPermission",
                                          [.string(req.sessionId), .string(req.requestId), .bool(allowed), .bool(always)])
    }

    // MARK: Cache (newest 300 rows + definitions)

    private var cacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("servers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(profile.id.uuidString + ".json")
    }

    private struct Cache: Codable {
        var sessions: [SessionSummary]
        var statuses: JSONValue?
        var labels: JSONValue?
        var projects: JSONValue?
        var savedAt: Date
    }

    private func saveCache() {
        let st = JSONValue.array(statuses.map { .object(["id": .string($0.id), "label": .string($0.label), "category": .string($0.category), "color": $0.color ?? .null, "order": .number(Double($0.order))]) })
        let flatLabels = JSONValue.array(labels.map { .object(["id": .string($0.id), "name": .string($0.name), "color": $0.color ?? .null, "depth": .number(Double($0.depth))]) })
        let c = Cache(sessions: Array(sessions.prefix(300)), statuses: st, labels: flatLabels, projects: .array(projects.map(\.json)), savedAt: Date())
        let url = cacheURL
        Task.detached { if let d = try? JSONEncoder().encode(c) { try? d.write(to: url, options: .atomic) } }
    }

    private func loadCache() {
        guard let d = try? Data(contentsOf: cacheURL), let c = try? JSONDecoder().decode(Cache.self, from: d) else { return }
        sessions = c.sessions
        statuses = c.statuses?.arrayValue?.compactMap(StatusDef.init(json:)) ?? []
        labels = c.labels?.arrayValue?.compactMap { j in
            guard let id = j["id"]?.stringValue else { return nil }
            return LabelDef(id: id, name: j["name"]?.stringValue ?? id, color: j["color"], depth: Int(j["depth"]?.doubleValue ?? 0), hasChildren: false)
        } ?? []
        projects = c.projects?.arrayValue?.compactMap(ProjectInfo.init(json:)) ?? []
        lastLoaded = c.savedAt
    }
}

/// Dec 17 2026: where a session should open (see WorkspaceStore.focusRequest).
struct ChatFocusRequest: Equatable {
    let sessionId: String
    let messageId: String?
    let at: Double?
    let nonce = UUID()
}
