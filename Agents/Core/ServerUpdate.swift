import SwiftUI

// MARK: - Server updates from the app (Nov 25 2026)
// The owner updated the headless Craft Agents server on the Mini from the MacBook only. The Mini's dashboard now runs a safe
// updater (craft-dashboard/server_update.py -> ~/.craft-agent/server-update/update.sh): the new version is built next to
// the old one, the server is switched over and checked, and it switches back by itself if the new one doesn't answer.
// The dashboard is a separate process from the Agents server, so these calls keep working while the server is down
// (that's when Roll Back matters). Only for the home server profile; auth = the server token this app already holds.

@MainActor
final class ServerUpdateModel: ObservableObject {
    struct Status: Decodable {
        struct State: Decodable { var state: String?; var message: String?; var target: String?; var previous: String? }
        var running: String?
        var latest: String?
        var state: State?
        var updating: Bool
        var canRollBack: Bool
        var busy: [String]
    }

    @Published var status: Status?
    @Published var error: String?
    @Published var busyPrompt: [String]?
    private let base = URL(string: Home.dashboard + "/api/server-update/") ?? URL(string: "http://localhost/")!
    private let token: String
    private var timer: Timer?

    // Nov 27 2026: a second server (Docker on a Linux box) too. Same Mini routes; the Mini tells the two apart by token.
    static func available(for profile: ServerProfile) -> Bool { profile.isHousehold }

    let where_: String
    init(profile: ServerProfile) {
        token = TokenStore.load(profile.id) ?? ""
        where_ = "the home server"
    }

    var updateAvailable: Bool {
        guard let l = status?.latest, let r = status?.running else { return false }
        return Self.key(r).lexicographicallyPrecedes(Self.key(l))   // latest is newer than running
    }
    static func key(_ v: String) -> [Int] { v.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) } }

    func start() {
        Task { await refresh() }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }
    func stop() { timer?.invalidate(); timer = nil }

    private func request(_ path: String, body: [String: Any]? = nil) -> URLRequest {
        var r = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 20)
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return r
    }

    func refresh() async {
        do {
            let (d, resp) = try await URLSession.shared.data(for: request("status"))
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { error = "The Mini said no (\((resp as? HTTPURLResponse)?.statusCode ?? 0))."; return }
            status = try JSONDecoder().decode(Status.self, from: d)
            error = nil
        } catch {
            self.error = "Can't reach the Mini's dashboard."
        }
    }

    func update(force: Bool = false) async {
        await post("start", body: ["tag": status?.latest ?? "", "force": force])
    }
    func rollBack() async { await post("rollback", body: [:]) }

    private func post(_ path: String, body: [String: Any]) async {
        do {
            let (d, resp) = try await URLSession.shared.data(for: request(path, body: body))
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
            if code == 409, let busy = obj?["busy"] as? [String] { busyPrompt = busy; return }
            if code != 200 { error = obj?["error"] as? String ?? "Failed (\(code))." }
            await refresh()
        } catch {
            self.error = "Can't reach the Mini's dashboard."
        }
    }
}

struct ServerUpdateSection: View {
    @StateObject private var model: ServerUpdateModel
    @Environment(\.palette) private var p
    @State private var confirmUpdate = false
    @State private var confirmRollBack = false

    init(profile: ServerProfile) { _model = StateObject(wrappedValue: ServerUpdateModel(profile: profile)) }

    var body: some View {
        Section {
            LabeledContent("Running") {
                if let r = model.status?.running { Text(r) }
                else if model.status != nil { Text("Not answering").foregroundStyle(p.destructiveText) }
                else { ProgressView().controlSize(.small) }
            }
            if let st = model.status {
                if st.updating {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(st.state?.message ?? "Working…").font(.subheadline).foregroundStyle(p.textSecondary)
                    }
                } else {
                    if let s = st.state?.state, let m = st.state?.message, ["done", "rolled-back", "failed", "ready"].contains(s) {
                        Label(m, systemImage: s == "done" || s == "ready" ? "checkmark.circle" : "exclamationmark.triangle")
                            .font(.subheadline)
                            .foregroundStyle(s == "done" || s == "ready" ? p.successText : p.destructiveText)
                    }
                    if model.updateAvailable, let l = st.latest {
                        Button { confirmUpdate = true } label: { Label("Update to \(l)", systemImage: "arrow.down.circle") }
                    } else if st.running != nil {
                        Text("Up to date").font(.subheadline).foregroundStyle(p.textSecondary)
                    }
                    if st.canRollBack {
                        Button(role: .destructive) { confirmRollBack = true } label: {
                            Label("Roll Back to \(Self.name(st.state?.previous))", systemImage: "arrow.uturn.backward")
                        }
                    }
                }
            }
            if let e = model.error { Text(e).font(.footnote).foregroundStyle(p.destructiveText) }
        } header: { Text("Server") } footer: {
            Text("Updates the Craft Agents server on \(model.where_). The new version is built next to the current one; if it doesn't start, the server goes back by itself. Roll Back works even while the server is down.")
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .confirmationDialog("Update the server to \(model.status?.latest ?? "")?", isPresented: $confirmUpdate, titleVisibility: .visible) {
            Button("Update") { Task { await model.update() } }
        } message: {
            Text("Every connected app, this one included, disconnects for a few minutes while it builds and restarts. If the new version doesn't answer, it switches back to \(model.status?.running ?? "the current one") by itself.")
        }
        .confirmationDialog("Roll back the server?", isPresented: $confirmRollBack, titleVisibility: .visible) {
            Button("Roll Back", role: .destructive) { Task { await model.rollBack() } }
        } message: { Text("Switches the server back to \(Self.name(model.status?.state?.previous)) and restarts it.") }
        .alert("Agents are working", isPresented: Binding(get: { model.busyPrompt != nil }, set: { if !$0 { model.busyPrompt = nil } })) {
            Button("Update Anyway", role: .destructive) { Task { await model.update(force: true) } }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("These sessions were active in the last minute and would be stopped by the restart:\n" + (model.busyPrompt ?? []).joined(separator: "\n"))
        }
    }

    /// "/Users/…/craft-agents-releases/v0.16.0" -> "v0.16.0"; the original checkout reads as "the previous version".
    static func name(_ path: String?) -> String {
        guard let path, !path.isEmpty else { return "the previous version" }
        let last = (path as NSString).lastPathComponent
        return last == "craft-agents-oss" ? "the original install" : last
    }
}
