import Foundation
import UIKit
import WatchConnectivity

/// Nov 21 2026: the Apple Watch app (AgentsWatch) talks to the dashboard server's plain HTTP agent routes
/// (/api/agent/list-lite, history, send, session/new). The watch has no Tailscale, so when the phone is in reach it
/// sends each request here and this phone makes it over its own connection. Only /api/agent/ paths are relayed.
/// Message: ["m": "GET"|"POST", "p": path+query, "b": Data (JSON body)?]  Reply: ["s": status, "d": Data]
final class WatchRelay: NSObject, WCSessionDelegate {
    static let shared = WatchRelay()
    static let base = Home.dashboard
    /// WatchConnectivity replies top out near 64 KB.
    private static let maxReply = 30_000   // well under the ~64 KB WatchConnectivity limit, dictionary overhead included

    /// Nov 22 2026: the watch follows this phone's ACTIVE Agents server, whoever's it is (another user's watch shows his
    /// sessions). the home server keeps the fast dashboard routes and the watch's direct-to-Mini path; any other server is
    /// answered here over the phone's own connection (WatchRPC below). Nov 21 privacy rule still holds: a watch only
    /// ever sees the server its own phone is on, and may go direct to the Mini only when that phone is on the Mini.
    static var activeProfile: ServerProfile? {
        guard let st = SharedState.load() else { return nil }
        return st.profiles.first(where: { $0.id == st.activeId }) ?? st.profiles.first
    }
    static var allowed: Bool { activeProfile != nil }
    static var onMini: Bool { activeProfile?.isHome == true }
    static var context: [String: Any] {
        ["allowed": allowed, "direct": onMini, "profile": activeProfile?.id.uuidString ?? ""]
    }

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            WatchRelay.shared.pushAllowed()
        }
    }

    /// Tells the watch whether it may show anything. It stays blank until it hears "allowed" from its own phone.
    func pushAllowed() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated, WCSession.default.isPaired else { return }
        try? WCSession.default.updateApplicationContext(Self.context)
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        if message["q"] as? String == "allowed" { replyHandler(Self.context); return }
        guard Self.allowed else { replyHandler(["s": 403, "d": Data(), "allowed": false]); return }
        let ctx = Self.context
        if !Self.onMini {
            // Not the Mini: answer over this phone's own connection to its server.
            Task { @MainActor in
                let bg = UIApplication.shared.beginBackgroundTask(withName: "watch-rpc", expirationHandler: nil)
                let (status, data) = await WatchRPC.shared.handle(message)
                replyHandler(ctx.merging(["s": status, "d": Self.fit(data)]) { a, _ in a })
                UIApplication.shared.endBackgroundTask(bg)
            }
            return
        }
        guard let path = message["p"] as? String, path.hasPrefix("/api/agent/"),
              let url = URL(string: Self.base + path) else {
            replyHandler(["s": 400, "d": Data()]); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = (message["m"] as? String) ?? "GET"
        req.timeoutInterval = 25
        if let b = message["b"] as? Data {
            req.httpBody = b
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        // Woken in the background by the watch: ask for enough time to finish the request.
        var bg: UIBackgroundTaskIdentifier = .invalid
        DispatchQueue.main.async { bg = UIApplication.shared.beginBackgroundTask(withName: "watch-relay") { UIApplication.shared.endBackgroundTask(bg) } }
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            replyHandler(ctx.merging(["s": status, "d": Self.fit(data ?? Data())]) { a, _ in a })
            DispatchQueue.main.async { if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) } }
        }.resume()
    }

    /// Long transcripts: shorten each message's text until the reply fits.
    static func fit(_ d: Data) -> Data {
        guard var obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              var msgs = obj["messages"] as? [[String: Any]] else { return d.count > maxReply ? Data() : d }
        // Always shorten answers for the watch (Nov 21 2026: long answers pushed the reply past the limit).
        for i in msgs.indices {
            if let c = msgs[i]["content"] as? String, c.count > 3000 { msgs[i]["content"] = String(c.prefix(3000)) + "…" }
            msgs[i]["toolInput"] = nil
        }
        obj["messages"] = msgs
        if let out = try? JSONSerialization.data(withJSONObject: obj), out.count <= maxReply { return out }
        var cap = 1500
        while cap >= 200 {
            for i in msgs.indices {
                if let c = msgs[i]["content"] as? String, c.count > cap { msgs[i]["content"] = String(c.prefix(cap)) + "…" }
                msgs[i]["toolInput"] = nil
            }
            obj["messages"] = msgs
            if let out = try? JSONSerialization.data(withJSONObject: obj), out.count <= maxReply { return out }
            cap /= 2
        }
        // Still too big: keep only the newest messages.
        while msgs.count > 2 {
            msgs.removeFirst()
            obj["messages"] = msgs
            if let out = try? JSONSerialization.data(withJSONObject: obj), out.count <= maxReply { return out }
        }
        return Data()
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) { pushAllowed() }
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { WCSession.default.activate() }
}

/// Nov 22 2026: the dashboard's /api/agent/ routes, answered from any Agents server over the app's WebSocket RPC
/// (same calls as WorkspaceStore/ChatModel). Output matches the dashboard's JSON so the watch doesn't care which.
@MainActor
final class WatchRPC {
    static let shared = WatchRPC()
    private var conn: ServerConnection?
    private var connProfile: UUID?
    private var listCache: (at: Date, profile: UUID, rows: [SessionSummary])?

    private func connection() -> ServerConnection? {
        guard let p = WatchRelay.activeProfile, let url = URL(string: p.url), let token = TokenStore.load(p.id) else { return nil }
        if let c = conn, connProfile == p.id { return c }
        conn?.disconnect()
        listCache = nil
        let c = ServerConnection(url: url, token: token, workspaceId: p.workspaceId, allowSelfSigned: p.allowSelfSigned)
        conn = c; connProfile = p.id
        return c
    }

    func handle(_ m: [String: Any]) async -> (Int, Data) {
        guard let raw = m["p"] as? String, let comps = URLComponents(string: raw) else { return (400, Data()) }
        let q = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let body = (m["b"] as? Data).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        guard let c = connection() else { return (503, Self.json(["error": "No server set up in Agents on the iPhone."])) }
        do {
            switch comps.path {
            case "/api/agent/list-lite":
                let rows = try await sessions(c)
                let limit = Int(q["limit"] ?? "") ?? 25
                return (200, Self.json(["sessions": rows.prefix(limit).map { s -> [String: Any] in
                    ["id": s.id, "name": s.title, "sessionStatus": s.status, "lastMessageAt": s.lastMessageAt, "preview": s.preview ?? ""]
                }]))
            case "/api/agent/history":
                guard let sid = q["id"], !sid.isEmpty else { return (400, Data()) }
                let r = try await c.invoke("sessions:getMessages", [.string(sid)], timeout: 25)
                return (200, Self.json(["id": sid, "messages": Self.lite(r, limit: Int(q["limit"] ?? "") ?? 8)]))
            case "/api/agent/send":
                guard let sid = body["sessionId"] as? String, let text = body["text"] as? String else { return (400, Data()) }
                try await send(c, sid, text)
                phoneAppRefresh()
                return (200, Self.json(["success": true, "sessionId": sid]))
            case "/api/agent/session/new":
                let r = try await c.invoke("sessions:create", [.string(c.workspaceId), .object([:])])
                guard let sid = r["id"]?.stringValue else { return (500, Self.json(["error": "create failed"])) }
                listCache = nil
                if let text = body["text"] as? String, !text.isEmpty { try await send(c, sid, text) }
                phoneAppRefresh()
                return (200, Self.json(["success": true, "sessionId": sid]))
            default:
                return (404, Data())
            }
        } catch {
            return (502, Self.json(["error": error.localizedDescription]))
        }
    }

    /// Nov 23 2026 (feedback: a session started from the watch never showed in the phone app). sessions:create doesn't
    /// broadcast (rpc/sessions.ts: emitCreatedEvent false), so the app's own list only learns of it on its next full
    /// load. Refresh it now, and again once the first reply has had time to land.
    private func phoneAppRefresh() {
        guard let store = AppModel.current?.store else { return }
        Task { @MainActor in
            await store.refreshSessions()
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            await store.refreshSessions()
        }
    }

    /// sessions:get is the whole list (MBs on a big workspace): reuse it for a few seconds.
    private func sessions(_ c: ServerConnection) async throws -> [SessionSummary] {
        if let lc = listCache, lc.profile == connProfile, Date().timeIntervalSince(lc.at) < 8 { return lc.rows }
        let r = try await c.invoke("sessions:get", [], timeout: 25)
        let rows = await Task.detached(priority: .userInitiated) {
            (r.arrayValue ?? []).compactMap(SessionSummary.init(json:))
                .filter { !$0.hidden && !$0.isArchived }
                .sorted { $0.lastMessageAt > $1.lastMessageAt }
        }.value
        if let p = connProfile { listCache = (Date(), p, rows) }
        return rows
    }

    /// The server only confirms a send when it's taken it; a turn can run for minutes. Report success once it's
    /// accepted, or after 8 s with no error (the watch's reply would otherwise time out). Never sent twice.
    private func send(_ c: ServerConnection, _ sid: String, _ text: String) async throws {
        let args: [JSONValue] = [.string(sid), .string(text), .array([]), .array([]), .object([:])]
        let job = Task { try await c.invoke("sessions:sendMessage", args, timeout: 75) }
        let first = await withTaskGroup(of: Error??.self) { g -> Error?? in
            g.addTask { do { _ = try await job.value; return .some(nil) } catch { return .some(error) } }
            g.addTask { try? await Task.sleep(nanoseconds: 8_000_000_000); return nil }
            let r = await g.next() ?? nil
            g.cancelAll()
            return r
        }
        listCache = nil
        if case .some(.some(let e)) = first { throw e }
    }

    /// Same rows as the dashboard's agent_lite.history(tools=True): user/assistant/plan messages plus small tool rows,
    /// the last `limit` conversation messages with the tool rows between them.
    nonisolated static func lite(_ r: JSONValue, limit: Int) -> [[String: Any]] {
        let msgs = r["messages"]?.arrayValue ?? r.arrayValue ?? []
        var rows: [[String: Any]] = []
        for (i, m) in msgs.enumerated() {
            if m["hidden"]?.boolValue == true { continue }
            let role = m["role"]?.stringValue ?? ""
            let id = m["id"]?.stringValue ?? "m\(i)"
            let ts = m["timestamp"]?.doubleValue ?? 0
            let content = m["content"]?.stringValue ?? ""
            switch role {
            case "user":
                if content.hasPrefix("<system-notification>") || content.isEmpty { continue }
                rows.append(["id": id, "role": "user", "content": content, "timestamp": ts])
            case "assistant", "plan":
                if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                rows.append(["id": id, "role": role, "content": content, "timestamp": ts,
                             "isIntermediate": m["isIntermediate"]?.boolValue ?? false])
            case "tool":
                var row: [String: Any] = ["id": id, "role": "tool", "content": "", "timestamp": ts,
                                          "toolName": m["toolName"]?.stringValue ?? "Tool"]
                if let v = m["toolIntent"]?.stringValue { row["toolIntent"] = v }
                if let v = m["toolDisplayName"]?.stringValue { row["toolDisplayName"] = v }
                rows.append(row)
            default: continue
            }
        }
        let convo = rows.indices.filter { rows[$0]["role"] as? String != "tool" }
        let start = convo.count > limit ? convo[convo.count - limit] : 0
        return Array(rows[start...])
    }

    static func json(_ o: Any) -> Data { (try? JSONSerialization.data(withJSONObject: o)) ?? Data() }
}
