import AppIntents
import Foundation

// MARK: - Spotlight / Siri App Shortcuts (Nov 18 2026)
// Picked four: New Session, Talk to Agent, New Session in Project, Open Session. Each opens the app
// (openAppWhenRun; an intent can't open the app's own craftagents:// URL) and hands the link to AppModel.handle,
// which already does craftagents://new[?voice=1|?project=<id>] and craftagents://session/<id>.

@MainActor private func go(_ s: String) { if let u = URL(string: s) { AppModel.open(u) } }

struct NewSessionShortcut: AppIntent {
    static var title: LocalizedStringResource { "New Session" }
    static var description: IntentDescription { "Starts a new agent session." }
    static var openAppWhenRun: Bool { true }
    @MainActor func perform() async throws -> some IntentResult { go("craftagents://new"); return .result() }
}

struct TalkToAgentShortcut: AppIntent {
    static var title: LocalizedStringResource { "Talk to Agent" }
    static var description: IntentDescription { "Starts a new session with dictation already listening." }
    static var openAppWhenRun: Bool { true }
    @MainActor func perform() async throws -> some IntentResult { go("craftagents://new?voice=1"); return .result() }
}

// MARK: Entities from the list the app last saw (WorkspaceStore.publishShortcuts)

struct SessionEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Session" }
    static var defaultQuery = SessionQuery()
    let id: String
    let title: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

struct ProjectEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Project" }
    static var defaultQuery = ProjectQuery()
    let id: String
    let title: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

private func saved(_ key: String) -> [(String, String)] {
    (UserDefaults.standard.array(forKey: key) as? [[String: String]] ?? []).compactMap { d in
        guard let id = d["id"] else { return nil }
        return (id, d["title"] ?? "Untitled")
    }
}

struct SessionQuery: EntityQuery, EnumerableEntityQuery, EntityStringQuery {
    private func all() -> [SessionEntity] { saved("shortcuts.sessions").map { SessionEntity(id: $0.0, title: $0.1) } }
    func entities(for identifiers: [String]) async throws -> [SessionEntity] {
        let known = all()
        return identifiers.map { id in known.first { $0.id == id } ?? SessionEntity(id: id, title: "Session") }
    }
    func entities(matching string: String) async throws -> [SessionEntity] { all().filter { $0.title.localizedCaseInsensitiveContains(string) } }
    func suggestedEntities() async throws -> [SessionEntity] { all() }
    func allEntities() async throws -> [SessionEntity] { all() }
}

struct ProjectQuery: EntityQuery, EnumerableEntityQuery, EntityStringQuery {
    private func all() -> [ProjectEntity] { saved("shortcuts.projects").map { ProjectEntity(id: $0.0, title: $0.1) } }
    func entities(for identifiers: [String]) async throws -> [ProjectEntity] { all().filter { identifiers.contains($0.id) } }
    func entities(matching string: String) async throws -> [ProjectEntity] { all().filter { $0.title.localizedCaseInsensitiveContains(string) } }
    func suggestedEntities() async throws -> [ProjectEntity] { all() }
    func allEntities() async throws -> [ProjectEntity] { all() }
}

struct NewSessionInProjectShortcut: AppIntent {
    static var title: LocalizedStringResource { "New Session in Project" }
    static var description: IntentDescription { "Starts a new agent session inside a project (its folder and context)." }
    static var openAppWhenRun: Bool { true }
    @Parameter(title: "Project") var project: ProjectEntity
    static var parameterSummary: some ParameterSummary { Summary("New session in \(\.$project)") }
    @MainActor func perform() async throws -> some IntentResult {
        go("craftagents://new?project=\(project.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? project.id)")
        return .result()
    }
}

struct OpenSessionShortcut: AppIntent {
    static var title: LocalizedStringResource { "Open Session" }
    static var description: IntentDescription { "Opens one of your recent or flagged agent sessions." }
    static var openAppWhenRun: Bool { true }
    @Parameter(title: "Session") var session: SessionEntity
    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$session)") }
    @MainActor func perform() async throws -> some IntentResult {
        go("craftagents://session/\(session.id)")
        return .result()
    }
}

struct AgentsAppShortcuts: AppShortcutsProvider {
    static var shortcutTileColor: ShortcutTileColor { .purple }
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NewSessionShortcut(), phrases: ["New \(.applicationName) session", "Start a session in \(.applicationName)"],
                    shortTitle: "New Session", systemImageName: "square.and.pencil")
        AppShortcut(intent: TalkToAgentShortcut(), phrases: ["Talk to \(.applicationName)", "Dictate to \(.applicationName)"],
                    shortTitle: "Talk to Agent", systemImageName: "mic")
        AppShortcut(intent: NewSessionInProjectShortcut(),
                    phrases: ["New \(.applicationName) session in \(\.$project)", "Start a \(.applicationName) project session"],
                    shortTitle: "New Session in Project", systemImageName: "folder.badge.plus")
        AppShortcut(intent: OpenSessionShortcut(), phrases: ["Open \(\.$session) in \(.applicationName)", "Open an \(.applicationName) session"],
                    shortTitle: "Open Session", systemImageName: "bubble.left.and.text.bubble.right")
    }
}
