import Foundation

// MARK: - Transcript model
// Mirrors the Mac's turn grouping (packages/ui/src/components/chat/TurnCard.tsx + turn/turn-utils.ts):
// a user bubble, then an assistant turn = a work log of activities (tools and intermediate commentary,
// collapsed to "N steps · <intent>") followed by the answer. History comes from sessions:getMessages,
// whose messages are flat (core/src/types/message.ts:253): role user | assistant | tool | error | plan | info…

struct Activity: Identifiable, Hashable, Codable {
    enum Kind: Hashable, Codable { case tool, intermediate }
    enum Status: Hashable, Codable { case running, completed, error, backgrounded }
    var id: String
    var kind: Kind
    var toolName: String = ""
    var displayName: String?
    var intent: String?
    var inputSummary: String?
    var content: String?
    var status: Status = .completed

    var label: String { displayName ?? Activity.prettyToolName(toolName) }

    /// tool-display.ts getToolDisplayName, simplified: mcp__source__tool_name -> "Tool name"
    static func prettyToolName(_ raw: String) -> String {
        guard raw.hasPrefix("mcp__") else { return raw }
        let parts = raw.split(separator: "_", omittingEmptySubsequences: true)
        let tail = parts.dropFirst(2).joined(separator: " ")
        return tail.isEmpty ? raw : tail.prefix(1).uppercased() + tail.dropFirst()
    }

    /// ActivityRow.tsx: intent (plain) · input summary (mono). Picks the one argument that says what happened.
    static func summarize(_ input: JSONValue?) -> String? {
        guard let input else { return nil }
        for key in ["command", "file_path", "path", "pattern", "query", "url", "prompt", "skill", "description"] {
            if let s = input[key]?.stringValue, !s.isEmpty {
                let line = s.split(separator: "\n").first.map(String.init) ?? s
                if key == "file_path" || key == "path" { return (line as NSString).lastPathComponent }
                return String(line.prefix(200))
            }
        }
        return nil
    }
}

struct AssistantTurn: Identifiable, Hashable, Codable {
    var id: String
    var activities: [Activity] = []
    var response: String?
    var streaming: String = ""
    var isOpen = true
    /// Dec 17 2026 (EA widget anchors): every server message id folded into this turn, and the time (ms) of its
    /// answer, so craftagents://session/<id>?message=<msg>&at=<ms> can find the row. Optional so saved transcripts
    /// from older builds still decode.
    var messageIds: [String]? = nil
    var at: Double? = nil

    var failedCount: Int { activities.filter { $0.status == .error }.count }
    var stepCount: Int { activities.count }
}

enum ChatItem: Identifiable, Hashable, Codable {
    case user(id: String, text: String, pending: Bool, files: [String] = [])
    case system(id: String, text: String)
    case turn(AssistantTurn)
    case notice(id: String, text: String, isError: Bool)
    case plan(id: String, text: String)

    var id: String {
        switch self {
        case .user(let id, _, _, _), .system(let id, _), .notice(let id, _, _), .plan(let id, _): return id
        case .turn(let t): return t.id
        }
    }
}

@MainActor
final class ChatModel: ObservableObject {
    let sessionId: String
    @Published var items: [ChatItem] = []
    @Published var isProcessing = false { didSet { if isProcessing && !oldValue { startWatchdog() } } }
    /// Nov 18 2026 (feedback: "the chat doesn't refresh even though you've finished; I have to flip to another session
    /// and back"): events can be lost without the socket noticing (a blip, the app backgrounded mid-turn). While a
    /// turn runs, if this session goes 30 s without an event, reload the transcript from the server.
    private var lastEventAt = Date()
    private var watchdog: Task<Void, Never>?
    private var resyncing = false
    /// When this chat last took in the transcript (ms since 1970, like SessionSummary.lastMessageAt).
    var lastSeenMessageAt: Double = 0
    @Published var loadError: String?
    @Published var loadErrorIsSoft = false   // slow/dropped connection: shown grey, retried once by itself
    private var autoRetried = false
    @Published var loaded = false
    @Published var model: String?
    @Published var connection: String?
    @Published var permissionMode: PermissionMode = .ask
    @Published var enabledSources: [String] = []
    /// How many items from the end are shown; long histories run to thousands of rows.
    @Published var visibleCount = 80
    /// True while the transcript on screen is the saved copy and the live one hasn't arrived.
    @Published var showingCache = false
    /// Quiet retry in progress after a network blip (shown as a small grey line, not a red error).
    @Published var reconnecting = false
    /// Text of a message that really failed to send, handed back to the composer so it isn't lost.
    @Published var restoreDraft: String?
    /// Bumped when the full transcript lands (after the light copy), so the view can keep its place at the end.
    @Published var fullLoadedAt = Date.distantPast
    /// Dec 17 2026: `items` is the whole transcript (not the saved copy or the dashboard's recent-only light copy).
    var isFull = false

    weak var store: WorkspaceStore?

    init(sessionId: String, store: WorkspaceStore) {
        self.sessionId = sessionId
        self.store = store
    }

    var shownItems: ArraySlice<ChatItem> { items.suffix(visibleCount) }

    /// Dec 17 2026 (EA widget anchors): the row holding server message `messageId`, else the first answered turn at
    /// or after `at` (ms). Returns the row's index in `items`.
    func anchorIndex(messageId: String?, at: Double?, complete: Bool = false) -> Int? {
        if let mid = messageId, !mid.isEmpty {
            if let i = items.firstIndex(where: { item in
                if item.id == mid { return true }
                if case .turn(let t) = item { return t.id == "turn-" + mid || (t.messageIds?.contains(mid) ?? false) }
                return false
            }) { return i }
        }
        if let at {
            let hit = items.firstIndex { item in
                if case .turn(let t) = item, let ta = t.at, t.response != nil { return ta >= at - 1000 }
                return false
            }
            // The light copy only holds recent rows: a hit is only trusted when the transcript reaches back past
            // `at` (or the full one has loaded), else the first row on screen would win by default.
            let reachesBack = items.contains { if case .turn(let t) = $0, let ta = t.at { return ta < at - 1000 }; return false }
            if reachesBack || complete || isFull { return hit }
        }
        return nil
    }

    var hiddenCount: Int { max(0, items.count - visibleCount) }

    // MARK: Load

    func load() async {
        guard let store else { return }
        // Saved copy first: instant on reopen, readable offline. The live transcript replaces it.
        if !loaded, let cached = TranscriptCache.load(profile: store.profile.id, session: sessionId) {
            items = cached
            isFull = false
            loaded = true
            showingCache = true
        }
        // Nov 7 2026 (feedback, Duo on travel Wi-Fi: older sessions wouldn't open): big transcripts (17 MB) never
        // finished in time. On the home server, show the dashboard's light history first (recent messages + tool steps,
        // ~100 KB), then try for the full transcript quietly with a long time limit.
        var liteShown = false
        if let base = store.liteHistoryBase,
           let q = sessionId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: "\(base)/api/agent/history?id=\(q)&limit=80&tools=1") {
            // Nov 8 2026 (feedback: red "Couldn't load" too often): 10 s was too short on travel Wi-Fi / cellular, and a
            // miss meant waiting on the full 17 MB transcript. 25 s, and one retry.
            var req = URLRequest(url: url); req.timeoutInterval = 25
            var got: (Data, URLResponse)? = try? await URLSession.shared.data(for: req)
            if got == nil { try? await Task.sleep(nanoseconds: 1_500_000_000); got = try? await URLSession.shared.data(for: req) }
            if let (d, r) = got, (r as? HTTPURLResponse)?.statusCode == 200,
               let j = JSONValue.parse(d), j["messages"] != nil {
                let parsed = await Task.detached(priority: .userInitiated) { ChatModel.build(from: j) }.value
                if !parsed.isEmpty || items.isEmpty {
                    items = parsed
                    isFull = false
                    model = j["model"]?.stringValue ?? model
                    connection = j["llmConnection"]?.stringValue ?? connection
                    if let pm = PermissionMode(rawValue: j["permissionMode"]?.stringValue ?? "") { permissionMode = pm }
                    showingCache = false
                    loaded = true
                    liteShown = true
                    if let s = store.session(sessionId) { isProcessing = s.isProcessing }
                }
            }
        }

        // Nov 6 2026 (feedback, on cellular): a one-second blip showed a red "Couldn't load". Retry quietly first;
        // only a lasting failure is shown.
        var lastError: Error?
        for delay in (liteShown ? [0.0, 2.0] : [0.0, 0.8, 1.6, 3.0, 5.0]) {
            if delay > 0 {
                reconnecting = !liteShown
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            do {
                let result = try await store.invokeWithRetry("sessions:getMessages", [.string(sessionId)], timeout: 120)
                let parsed = await Task.detached(priority: .userInitiated) { ChatModel.build(from: result) }.value
                items = parsed
                isFull = true
                showingCache = false
                TranscriptCache.save(parsed, profile: store.profile.id, session: sessionId)
                isProcessing = result["isProcessing"]?.boolValue ?? false
                if isProcessing, case .turn(var t) = items.last { t.isOpen = true; items[items.count - 1] = .turn(t) }
                model = result["model"]?.stringValue
                connection = result["llmConnection"]?.stringValue
                permissionMode = PermissionMode(rawValue: result["permissionMode"]?.stringValue ?? "") ?? .ask
                enabledSources = result["enabledSourceSlugs"]?.arrayValue?.compactMap { $0.stringValue } ?? []
                loadError = nil
                loadErrorIsSoft = false
                autoRetried = false
                reconnecting = false
                loaded = true
                fullLoadedAt = Date()
                lastSeenMessageAt = Date().timeIntervalSince1970 * 1000
                if result["hasUnread"]?.boolValue == true { await store.command(sessionId, ["type": .string("markRead")]) }
                return
            } catch {
                lastError = error
                if !ServerConnection.isNotDelivered(error), (error as? WireError)?.code != "REQUEST_TIMEOUT" { break }
            }
        }
        reconnecting = false
        if liteShown { return }   // the recent part is on screen; the full transcript just didn't arrive
        loadError = lastError?.localizedDescription ?? "Not connected"
        // A slow or dropped connection isn't an error in the conversation: grey note, and try again by itself once.
        loadErrorIsSoft = lastError.map { ServerConnection.isNotDelivered($0) || ($0 as? WireError)?.code == "REQUEST_TIMEOUT" } ?? true
        loaded = true
        if loadErrorIsSoft, !autoRetried {
            autoRetried = true
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard let self, self.loadError != nil else { return }
                await self.load()
            }
        }
    }

    nonisolated static func build(from result: JSONValue) -> [ChatItem] {
        let messages = result["messages"]?.arrayValue ?? result.arrayValue ?? []
        // Craft Agents writes the session's own folder as {{SESSION_PATH}} inside messages (agent_lite.py, Oct 15
        // 2026); previews of files saved there need the real path.
        let sessionPath = result["sessionFolderPath"]?.stringValue
        var out: [ChatItem] = []
        var turn: AssistantTurn?

        func closeTurn() {
            if var t = turn { t.isOpen = false; out.append(.turn(t)) }
            turn = nil
        }

        for (i, m) in messages.enumerated() {
            if m["hidden"]?.boolValue == true { continue }
            let id = m["id"]?.stringValue ?? "m\(i)"
            let ts = m["timestamp"]?.doubleValue
            var content = m["content"]?.stringValue ?? ""
            if let sp = sessionPath, content.contains("{{SESSION_PATH}}") {
                content = content.replacingOccurrences(of: "{{SESSION_PATH}}", with: sp)
            }
            switch m["role"]?.stringValue ?? "" {
            case "user":
                closeTurn()
                if content.hasPrefix("<system-notification>") {
                    out.append(.system(id: id, text: "Automatic notification"))
                } else {
                    let files = m["attachments"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
                    out.append(.user(id: id, text: content, pending: false, files: files))
                }
            case "tool":
                if turn == nil { turn = AssistantTurn(id: "turn-" + id) }
                let prevIds = turn?.messageIds ?? []
                turn?.messageIds = prevIds + [id]
                let status: Activity.Status
                switch m["toolStatus"]?.stringValue {
                case "error": status = .error
                case "executing", "pending": status = .running
                case "backgrounded": status = .backgrounded
                default: status = m["isError"]?.boolValue == true ? .error : .completed
                }
                turn?.activities.append(Activity(
                    id: m["toolUseId"]?.stringValue ?? id, kind: .tool,
                    toolName: m["toolName"]?.stringValue ?? "Tool",
                    displayName: m["toolDisplayName"]?.stringValue,
                    intent: m["toolIntent"]?.stringValue ?? m["toolInput"]?["description"]?.stringValue,
                    inputSummary: Activity.summarize(m["toolInput"]),
                    status: status))
            case "assistant":
                if m["isIntermediate"]?.boolValue == true {
                    if turn == nil { turn = AssistantTurn(id: "turn-" + id) }
                    let prevIds = turn?.messageIds ?? []
                    turn?.messageIds = prevIds + [id]
                    turn?.activities.append(Activity(id: id, kind: .intermediate, content: content))
                } else {
                    if turn == nil { turn = AssistantTurn(id: "turn-" + id) }
                    let prevIds = turn?.messageIds ?? []
                    turn?.messageIds = prevIds + [id]
                    turn?.at = ts
                    turn?.response = content
                    closeTurn()
                }
            case "error":
                closeTurn()
                out.append(.notice(id: id, text: content, isError: true))
            case "plan":
                closeTurn()
                out.append(.plan(id: id, text: content))
            case "info", "warning":
                if !content.isEmpty { out.append(.notice(id: id, text: content, isError: false)) }
            default:
                break
            }
        }
        closeTurn()
        return out
    }

    // MARK: Live events (dto.ts:422-469)

    private var openTurnIndex: Int? {
        guard let i = items.indices.last, case .turn(let t) = items[i], t.isOpen else { return nil }
        return i
    }

    private func mutateOpenTurn(_ f: (inout AssistantTurn) -> Void) {
        if let i = openTurnIndex, case .turn(var t) = items[i] {
            f(&t); items[i] = .turn(t)
        } else {
            var t = AssistantTurn(id: "live-" + UUID().uuidString)
            f(&t); items.append(.turn(t))
        }
    }

    private func closeOpenTurn() {
        if let i = openTurnIndex, case .turn(var t) = items[i] {
            if !t.streaming.isEmpty { t.response = (t.response ?? "") + t.streaming; t.streaming = "" }
            for k in t.activities.indices where t.activities[k].status == .running { t.activities[k].status = .completed }
            t.isOpen = false
            items[i] = .turn(t)
        }
    }

    private func startWatchdog() {
        watchdog?.cancel()
        lastEventAt = Date()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, self.isProcessing else { return }
                if Date().timeIntervalSince(self.lastEventAt) > 30 { await self.resync() }
            }
        }
    }

    /// Re-read the transcript (and whether the turn is still running) without clearing the screen first.
    func resync() async {
        guard loaded, !resyncing else { return }
        resyncing = true
        defer { resyncing = false; lastEventAt = Date() }
        await load()
    }

    func handle(_ e: JSONValue) {
        lastEventAt = Date()
        lastSeenMessageAt = Date().timeIntervalSince1970 * 1000
        switch e["type"]?.stringValue ?? "" {
        case "text_delta":
            isProcessing = true
            let d = e["delta"]?.stringValue ?? ""
            mutateOpenTurn { $0.streaming += d }
        case "text_discard":
            mutateOpenTurn { $0.streaming = "" }
        case "text_complete":
            let text = e["text"]?.stringValue ?? ""
            if e["parentToolUseId"]?.stringValue != nil { return }
            if e["isIntermediate"]?.boolValue == true {
                mutateOpenTurn {
                    $0.streaming = ""
                    if !text.isEmpty { $0.activities.append(Activity(id: UUID().uuidString, kind: .intermediate, content: text)) }
                }
            } else {
                mutateOpenTurn { $0.streaming = ""; $0.response = text }
                closeOpenTurn()
            }
        case "tool_start":
            isProcessing = true
            let tid = e["toolUseId"]?.stringValue ?? UUID().uuidString
            if e["parentToolUseId"]?.stringValue != nil { return }
            mutateOpenTurn { t in
                t.streaming = ""
                guard !t.activities.contains(where: { $0.id == tid }) else { return }
                t.activities.append(Activity(
                    id: tid, kind: .tool, toolName: e["toolName"]?.stringValue ?? "Tool",
                    displayName: e["toolDisplayName"]?.stringValue,
                    intent: e["toolIntent"]?.stringValue ?? e["toolInput"]?["description"]?.stringValue,
                    inputSummary: Activity.summarize(e["toolInput"]), status: .running))
            }
        case "tool_result":
            let tid = e["toolUseId"]?.stringValue ?? ""
            let err = e["isError"]?.boolValue == true
            mutateOpenTurn { t in
                if let k = t.activities.firstIndex(where: { $0.id == tid }) { t.activities[k].status = err ? .error : .completed }
            }
        case "task_backgrounded", "shell_backgrounded":
            let tid = e["toolUseId"]?.stringValue ?? ""
            mutateOpenTurn { t in
                if let k = t.activities.firstIndex(where: { $0.id == tid }) { t.activities[k].status = .backgrounded }
            }
        case "complete", "interrupted":
            closeOpenTurn()
            isProcessing = false
            if let store { TranscriptCache.save(items, profile: store.profile.id, session: sessionId) }
        case "error", "typed_error":
            closeOpenTurn()
            isProcessing = false
            let msg = e["error"]?.stringValue ?? e["error"]?["message"]?.stringValue ?? "Something went wrong"
            items.append(.notice(id: UUID().uuidString, text: msg, isError: true))
        case "info":
            if let m = e["message"]?.stringValue, !m.isEmpty { items.append(.notice(id: UUID().uuidString, text: m, isError: false)) }
        case "user_message":
            let msg = e["message"]
            let text = msg?["content"]?.stringValue ?? ""
            let mid = msg?["id"]?.stringValue ?? UUID().uuidString
            let files = msg?["attachments"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
            if let i = items.lastIndex(where: { if case .user(_, let t, true, _) = $0 { return t == text }; return false }) {
                if case .user(_, _, _, let f) = items[i] { items[i] = .user(id: mid, text: text, pending: false, files: files.isEmpty ? f : files) }
            } else if !items.contains(where: { $0.id == mid }) {
                closeOpenTurn()
                items.append(text.hasPrefix("<system-notification>") ? .system(id: mid, text: "Automatic notification")
                                                                      : .user(id: mid, text: text, pending: false, files: files))
            }
            isProcessing = true
        case "plan_submitted":
            closeOpenTurn()
            let m = e["message"]
            items.append(.plan(id: m?["id"]?.stringValue ?? UUID().uuidString, text: m?["content"]?.stringValue ?? ""))
        case "permission_mode_changed":
            if let m = PermissionMode(rawValue: e["permissionMode"]?.stringValue ?? "") { permissionMode = m }
        case "session_model_changed":
            model = e["model"]?.stringValue
        case "connection_changed":
            connection = e["connectionSlug"]?.stringValue
        case "sources_changed":
            enabledSources = e["enabledSourceSlugs"]?.arrayValue?.compactMap { $0.stringValue } ?? enabledSources
        default:
            break
        }
    }

    // MARK: Actions

    func send(_ text: String, uploads: [Upload] = []) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !uploads.isEmpty, let store else { return }
        closeOpenTurn()
        items.append(.user(id: "pending-" + UUID().uuidString, text: trimmed, pending: true, files: uploads.map(\.name)))
        isProcessing = true
        do {
            // Mac App.tsx:1295-1362: store each file first (file:storeAttachment writes it to the session's
            // attachments folder, makes thumbnails, converts Office to markdown), then send the FileAttachment
            // with storedPath/markdownPath and the StoredAttachment list.
            var files: [JSONValue] = []
            var stored: [JSONValue] = []
            for u in uploads {
                guard let st = try? await store.connection?.invoke("file:storeAttachment", [.string(sessionId), u.json], timeout: 90),
                      var f = u.json.objectValue else {
                    items.append(.notice(id: UUID().uuidString, text: "Couldn't upload \(u.name).", isError: true))
                    continue
                }
                if let sp = st["storedPath"] { f["storedPath"] = sp }
                if let mp = st["markdownPath"], !mp.isNull { f["markdownPath"] = mp }
                if let mt = st["mimeType"]?.stringValue { f["mimeType"] = .string(mt) }
                if let rb = st["resizedBase64"]?.stringValue { f["base64"] = .string(rb) }
                files.append(.object(f))
                stored.append(st)
            }
            // (sessionId, message, attachments?, storedAttachments?, options?)
            // A send that never left the phone (socket down, reconnecting) is retried quietly; one that may have
            // reached the server (timeout) is not, so nothing gets sent twice.
            let args: [JSONValue] = [.string(sessionId), .string(store.qualifySkills(trimmed)), .array(files), .array(stored), .object([:])]
            var attempt = 0
            while true {
                do {
                    _ = try await store.connection?.invoke("sessions:sendMessage", args, timeout: 75)
                    reconnecting = false
                    break
                } catch where ServerConnection.isNotDelivered(error) && attempt < 4 {
                    attempt += 1
                    reconnecting = true
                    try? await Task.sleep(nanoseconds: UInt64(Double(attempt) * 1.5 * 1_000_000_000))
                    // Nov 12 2026 (feedback: "a bug that keeps happening", the same message arriving twice): the socket can
                    // drop AFTER the message went out but before the server's reply, which looks like "not delivered".
                    // Before sending again, ask the server whether it already has it.
                    if await messageArrived(trimmed) { reconnecting = false; break }
                } catch where (error as? WireError)?.code == "REQUEST_TIMEOUT" {
                    // Nov 8 2026 (feedback: red "Couldn't send" when the message HAD gone through): the server was just slow
                    // to confirm. Ask it whether the message arrived before calling it a failure.
                    if await messageArrived(trimmed) { reconnecting = false; break }
                    throw error
                }
            }
        } catch {
            isProcessing = false
            reconnecting = false
            // Take the unsent bubble back out and return the text to the message box.
            if let i = items.lastIndex(where: { if case .user(_, let t, true, _) = $0 { return t == trimmed }; return false }) {
                items.remove(at: i)
            }
            restoreDraft = trimmed
            items.append(.notice(id: UUID().uuidString,
                                 text: "Couldn't send. Your message is back in the box: \(error.localizedDescription)", isError: true))
        }
    }

    /// After a send timed out: did the server get it anyway? (the user_message event may already have confirmed it)
    private func messageArrived(_ text: String) async -> Bool {
        func confirmed() -> Bool {
            items.contains { if case .user(_, let t, false, _) = $0 { return t == text }; return false }
        }
        if confirmed() { return true }
        guard let store, let r = try? await store.connection?.invoke("sessions:getMessages", [.string(sessionId)], timeout: 60) else {
            return confirmed()
        }
        let msgs = r["messages"]?.arrayValue ?? []
        let lastUser = msgs.last { $0["role"]?.stringValue == "user" }
        let body = lastUser?["content"]?.stringValue ?? ""
        let b = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return confirmed() || (!b.isEmpty && (b.contains(text) || text.contains(b)))
    }

    func stop() async {
        _ = try? await store?.connection?.invoke("sessions:cancel", [.string(sessionId)])
    }

    func setModel(_ modelId: String?, connection slug: String?) async {
        guard let store else { return }
        do {
            _ = try await store.connection?.invoke("session:setModel",
                [.string(sessionId), .string(store.workspaceId), modelId.map { .string($0) } ?? .null, slug.map { .string($0) } ?? .null])
            model = modelId
            if let slug { connection = slug }
        } catch {
            items.append(.notice(id: UUID().uuidString, text: "Couldn't switch model: \(error.localizedDescription)", isError: true))
        }
    }

    func setPermissionMode(_ m: PermissionMode) async {
        let old = permissionMode
        permissionMode = m
        guard let store else { return }
        if !(await store.command(sessionId, ["type": .string("setPermissionMode"), "mode": .string(m.rawValue)])) {
            permissionMode = old
        }
    }

    func setSources(_ slugs: [String]) async {
        let old = enabledSources
        enabledSources = slugs
        guard let store else { return }
        if !(await store.command(sessionId, ["type": .string("setSources"), "sourceSlugs": .array(slugs.map { .string($0) })])) {
            enabledSources = old
        }
    }
}

// MARK: - On-device transcript cache
// One JSON file per session under Caches/transcripts/<profile>/, newest 300 items each, newest 60 sessions
// kept. iOS may purge Caches when space is low, which only costs an instant reopen.

enum TranscriptCache {
    private static func dir(_ profile: UUID) -> URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("transcripts/\(profile.uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static func file(_ profile: UUID, _ session: String) -> URL {
        dir(profile).appendingPathComponent(session.replacingOccurrences(of: "/", with: "_") + ".json")
    }

    static func load(profile: UUID, session: String) -> [ChatItem]? {
        guard let d = try? Data(contentsOf: file(profile, session)) else { return nil }
        return try? JSONDecoder().decode([ChatItem].self, from: d)
    }

    static func save(_ items: [ChatItem], profile: UUID, session: String) {
        let tail = Array(items.suffix(300))
        let url = file(profile, session)
        let folder = dir(profile)
        Task.detached(priority: .utility) {
            guard let d = try? JSONEncoder().encode(tail) else { return }
            try? d.write(to: url, options: .atomic)
            prune(folder)
        }
    }

    private static func prune(_ folder: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]),
              files.count > 60 else { return }
        let sorted = files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for f in sorted.dropFirst(60) { try? fm.removeItem(at: f) }
    }
}
