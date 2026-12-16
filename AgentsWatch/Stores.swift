import Foundation
import WatchKit

@MainActor
final class SessionsStore: ObservableObject {
    @Published var sessions: [WSession] = []
    @Published var error: String?
    @Published var loading = false
    private var chats: [String: ChatStore] = [:]

    init() {
        NotificationCenter.default.addObserver(forName: .agentsAllowedChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !Dashboard.shared.allowed { self.wipe() } else { await self.load() }
            }
        }
        // Nov 22 2026: the phone switched Agents servers: nothing from the old one may stay on the watch.
        NotificationCenter.default.addObserver(forName: .agentsProfileChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.sessions = []; self.chats = [:]; self.error = nil
                await self.load()
            }
        }
    }

    /// Drop everything shown or kept from the server.
    func wipe() {
        sessions = []
        chats = [:]
        error = Dashboard.notAllowedText
    }

    func load() async {
        loading = true
        defer { loading = false }
        do {
            let j = try await Dashboard.shared.get("/api/agent/list-lite?limit=25")
            sessions = ((j["sessions"] as? [[String: Any]]) ?? []).compactMap(WSession.init)
            error = nil
        } catch {
            if !Dashboard.shared.allowed { wipe(); return }
            self.error = error.localizedDescription
        }
    }

    func chat(_ id: String) -> ChatStore {
        if let c = chats[id] { return c }
        let c = ChatStore(sessionId: id)
        chats[id] = c
        return c
    }

    func name(_ id: String) -> String { sessions.first { $0.id == id }?.name ?? "Session" }

    /// New session with a first message. Returns its id.
    func create(_ text: String) async -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ChatStore.isRealText(t) else {
            if !t.isEmpty { error = "Dictation didn't come through. Nothing was sent."; WKInterfaceDevice.current().play(.failure) }
            return nil
        }
        do {
            let j = try await Dashboard.shared.post("/api/agent/session/new", ["text": t])
            guard let id = j["sessionId"] as? String else { error = "Couldn't start a session."; return nil }
            chat(id).expect(t)
            Task { try? await Task.sleep(nanoseconds: 2_000_000_000); await load() }
            return id
        } catch {
            self.error = "Couldn't start a session: \(error.localizedDescription)"
            WKInterfaceDevice.current().play(.failure)
            return nil
        }
    }
}

@MainActor
final class ChatStore: ObservableObject {
    let sessionId: String
    @Published var messages: [WMessage] = []
    @Published var error: String?
    @Published var loaded = false
    @Published var sending = false
    /// Bumped when a new answer lands, so the view can scroll to its first line.
    @Published var newAnswerId: String?
    /// After she sends: waiting for an answer newer than this (ms since 1970).
    private var awaitingSince: Double?
    /// Answers already there when she sent: the reply is any answer not in this set (no clock comparison needed).
    private var answersAtSend: Set<String> = []
    /// Bumped after a send so the view's polling loop restarts and checks right away.
    @Published var poke = 0
    private var pendingText: String?
    private var wasWorking = false
    /// Polling misses in a row. One miss keeps the chat as it is and retries soon; only repeated misses show an error.
    @Published var misses = 0

    init(sessionId: String) {
        self.sessionId = sessionId
        NotificationCenter.default.addObserver(forName: .agentsAllowedChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !Dashboard.shared.allowed else { return }
                self.messages = []; self.awaitingSince = nil; self.pendingText = nil
                self.error = Dashboard.notAllowedText
            }
        }
        NotificationCenter.default.addObserver(forName: .agentsProfileChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.messages = []; self?.awaitingSince = nil; self?.pendingText = nil }
        }
    }

    /// The last ~12 user messages and answers. Steps (tools, in-between commentary) only show as the working line.
    var shown: [WMessage] {
        var rows = messages.filter { $0.role == "user" || $0.isAnswer }
        if let p = pendingText, !rows.contains(where: { $0.role == "user" && $0.text == p && !$0.pending }) {
            if awaitingSince != nil { rows.append(WMessage(pendingUser: p)) }
        }
        return Array(rows.suffix(12))
    }

    var working: Bool {
        if awaitingSince != nil {
            return !messages.contains { $0.isAnswer && !answersAtSend.contains($0.id) }
        }
        guard let last = messages.last else { return false }
        let age = Date().timeIntervalSince1970 - last.ts / 1000
        return !last.isAnswer && age < 20 * 60
    }

    /// The newest step's text while a turn runs ("Building for the iPad mini 8…").
    var currentStep: String? {
        guard working, let last = messages.last(where: { $0.role == "tool" || ($0.role == "assistant" && $0.intermediate) }) else { return nil }
        if let since = awaitingSince, last.ts < since { return nil }
        let t = last.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(140))
    }

    func expect(_ text: String) {
        pendingText = text
        awaitingSince = Date().timeIntervalSince1970 * 1000 - 2000
        answersAtSend = Set(messages.filter(\.isAnswer).map(\.id))
        wasWorking = true
    }

    func load() async {
        do {
            let q = sessionId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? sessionId
            let j = try await Dashboard.shared.get("/api/agent/history?id=\(q)&limit=4&tools=1")
            let fresh = ((j["messages"] as? [[String: Any]]) ?? []).compactMap(WMessage.init)
            let oldLastAnswer = messages.last(where: \.isAnswer)?.id
            messages = fresh
            loaded = true
            error = nil
            if awaitingSince != nil, fresh.contains(where: { $0.isAnswer && !answersAtSend.contains($0.id) }) {
                awaitingSince = nil
                pendingText = nil
            }
            if let since = awaitingSince, Date().timeIntervalSince1970 * 1000 - since > 30 * 60 * 1000 {
                awaitingSince = nil   // give up waiting after half an hour
            }
            let nowWorking = working
            if wasWorking && !nowWorking, let a = fresh.last(where: \.isAnswer), a.id != oldLastAnswer {
                WKInterfaceDevice.current().play(.success)
                newAnswerId = a.id
            }
            wasWorking = nowWorking
        } catch {
            if !Dashboard.shared.allowed { messages = []; self.error = Dashboard.notAllowedText; loaded = true; return }
            misses += 1
            if misses >= 3 || messages.isEmpty { self.error = error.localizedDescription }
            loaded = true
            return
        }
        misses = 0
    }

    /// Nov 21 2026: watchOS dictation that fails mid-recording can hand back just "." Don't send that.
    static func isRealText(_ t: String) -> Bool { t.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count >= 2 }

    func send(_ text: String) async {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isRealText(t) else {
            if !t.isEmpty {
                error = "Dictation didn't come through (got \"\(t)\"). Nothing was sent; try again."
                WKInterfaceDevice.current().play(.failure)
            }
            return
        }
        sending = true
        defer { sending = false }
        expect(t)
        do {
            _ = try await Dashboard.shared.post("/api/agent/send", ["sessionId": sessionId, "text": t])
            WKInterfaceDevice.current().play(.click)
            poke += 1
        } catch {
            awaitingSince = nil
            pendingText = nil
            wasWorking = false
            self.error = "Not sent: \(error.localizedDescription)"
            WKInterfaceDevice.current().play(.failure)
        }
    }
}
