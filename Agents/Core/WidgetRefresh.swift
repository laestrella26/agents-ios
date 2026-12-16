import Foundation

/// Nov 13 2026: fetch the session list for the widget. Runs in the APP (foreground or background refresh), never in
/// the widget itself: sessions:get is ~5 MB on the home server and a widget is killed long before it can parse that.
enum WidgetRefresh {
    static func activeProfile() -> ServerProfile? {
        guard let st = SharedState.load() else { return nil }
        return st.profiles.first(where: { $0.id == st.activeId }) ?? st.profiles.first
    }

    /// Connects, reads sessions:get, saves the WidgetSnapshot. True on success.
    @MainActor
    static func run() async -> Bool {
        guard let p = activeProfile(), let url = URL(string: p.url), let token = TokenStore.load(p.id) else { return false }
        let c = ServerConnection(url: url, token: token, workspaceId: p.workspaceId, allowSelfSigned: p.allowSelfSigned)
        defer { c.disconnect() }
        guard (try? await c.connect()) != nil, let r = try? await c.invoke("sessions:get", [], timeout: 25) else { return false }
        let rows = await Task.detached(priority: .utility) {
            WidgetSnapshot.rows((r.arrayValue ?? []).compactMap(SessionSummary.init(json:)))
        }.value
        WidgetSnapshot(profileId: p.id, server: p.name, rows: rows, at: Date()).save()
        return true
    }
}
