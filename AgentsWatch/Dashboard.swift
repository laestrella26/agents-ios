import Foundation
import WatchConnectivity

/// Nov 21 2026: the watch's only link to the agents. It uses the dashboard server's plain HTTP agent routes
/// (watchOS doesn't allow the WebSocket the phone app uses). The watch has no Tailscale, so the iPhone relays
/// (Agents/Watch/WatchRelay.swift) when it's in reach; otherwise the watch tries the Mini directly
/// (works on home Wi-Fi, and over Tailscale if the watch's traffic happens to go through the phone's VPN).
final class Dashboard: NSObject, WCSessionDelegate {
    static let shared = Dashboard()
    private let directBases: [String] = []   // optional: your home dashboard URL(s) for the watch to try directly
    private var lastGoodDirect: String?
    /// Nov 21 2026 (privacy): nothing is fetched unless the paired iPhone says its Agents app is on the home server.
    /// Saved, defaults to false, and the direct-to-Mini path is gated too (it has no login of its own).
    static let notAllowedText = "Open Agents on your iPhone and connect to your server."
    /// Nov 22 2026: may the watch go straight to the home server? Only when its own phone is on the Mini.
    var direct: Bool {
        get { UserDefaults.standard.bool(forKey: "direct") }
        set { UserDefaults.standard.set(newValue, forKey: "direct"); if !newValue { lastGoodDirect = nil } }
    }

    /// Context from the phone: allowed / direct / profile. A different server profile wipes what's on screen.
    func apply(_ ctx: [String: Any]) {
        if let d = ctx["direct"] as? Bool { direct = d } else if ctx["allowed"] != nil { direct = false }
        if let p = ctx["profile"] as? String {
            let old = UserDefaults.standard.string(forKey: "profile")
            UserDefaults.standard.set(p, forKey: "profile")
            if let old, old != p {
                // Same notification as a revoke: stores wipe, then reload if still allowed.
                DispatchQueue.main.async { NotificationCenter.default.post(name: .agentsProfileChanged, object: nil) }
            }
        }
        if let a = ctx["allowed"] as? Bool { allowed = a }
    }

    var allowed: Bool {
        get { UserDefaults.standard.bool(forKey: "allowed") }
        set {
            // Only a real change is announced: every relay reply carries `allowed`, and announcing each one made the
            // stores reload, which asked the phone again, forever.
            let old = UserDefaults.standard.object(forKey: "allowed") as? Bool
            UserDefaults.standard.set(newValue, forKey: "allowed")
            if !newValue { lastGoodDirect = nil }
            guard old != newValue else { return }
            DispatchQueue.main.async { NotificationCenter.default.post(name: .agentsAllowedChanged, object: nil) }
        }
    }
    private var lastProbe = Date.distantPast

    struct Failure: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    var phoneReachable: Bool {
        WCSession.isSupported() && WCSession.default.activationState == .activated && WCSession.default.isReachable
    }
    /// Nov 23 2026 (feedback: "iPhone not nearby" whenever his phone was locked): isReachable often reads false for a
    /// locked iPhone even though a message still wakes Agents there. Always try the phone when the session is up;
    /// only a real failure counts.
    var phoneUsable: Bool {
        WCSession.isSupported() && WCSession.default.activationState == .activated
    }

    func get(_ path: String) async throws -> [String: Any] {
        try await request("GET", path, body: nil)
    }

    func post(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        try await request("POST", path, body: try JSONSerialization.data(withJSONObject: body))
    }

    private func request(_ method: String, _ path: String, body: Data?) async throws -> [String: Any] {
        if !allowed, phoneUsable {
            // Ask the phone (e.g. first launch, before any context arrived).
            let r: [String: Any]? = try? await withCheckedThrowingContinuation { c in
                WCSession.default.sendMessage(["q": "allowed"], replyHandler: { c.resume(returning: $0) }, errorHandler: { c.resume(throwing: $0) })
            }
            if let r { apply(r) }
        }
        guard allowed else { throw Failure(text: Self.notAllowedText) }
        // Nov 21 2026 (feedback: replies took too long to show): at home the Mini answers the watch directly in well
        // under a second, while the relay through the phone can take 20 s for the same reply. Use the direct path
        // whenever it has worked recently; the relay is for when it hasn't.
        if direct, let g = lastGoodDirect {
            if let out = try? await directCall(g, method, path, body, timeout: method == "POST" ? 10 : 3) { return out }
            lastGoodDirect = nil
        }
        var relayError: Error?
        if phoneUsable {
            do {
                let out = try await viaPhone(method, path, body)
                if direct { probeDirectSoon() }
                return out
            }
            catch {
                relayError = error
                // A send that timed out may have reached the server: don't send it a second time.
                if method == "POST", (error as? WCError)?.code == .messageReplyTimedOut { throw error }
            }
        }
        var order = direct ? directBases : []
        if let g = lastGoodDirect { order.removeAll { $0 == g }; order.insert(g, at: 0) }
        for base in order {
            guard let url = URL(string: base + path) else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.timeoutInterval = method == "POST" ? 15 : 6
            if let body { req.httpBody = body; req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            guard let (d, r) = try? await URLSession.shared.data(for: req) else { continue }
            lastGoodDirect = base
            return try Self.decode(d, status: (r as? HTTPURLResponse)?.statusCode ?? 0)
        }
        if let relayError { throw relayError }
        if let e = relayError as? WCError, e.code == .notReachable {
            throw Failure(text: "Can't reach your iPhone. Keep it within Bluetooth range, then try again.")
        }
        throw Failure(text: phoneUsable ? "Couldn't reach the server." : "iPhone not connected.")
    }

    private func directCall(_ base: String, _ method: String, _ path: String, _ body: Data?, timeout: TimeInterval) async throws -> [String: Any] {
        guard let url = URL(string: base + path) else { throw Failure(text: "bad url") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let body { req.httpBody = body; req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (d, r) = try await URLSession.shared.data(for: req)
        return try Self.decode(d, status: (r as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// While on the relay, check about once a minute whether the Mini is reachable directly again (back on home Wi-Fi).
    private func probeDirectSoon() {
        guard lastGoodDirect == nil, Date().timeIntervalSince(lastProbe) > 60 else { return }
        lastProbe = Date()
        Task {
            for base in directBases {
                if (try? await directCall(base, "GET", "/api/agent/list-lite?limit=1", nil, timeout: 2)) != nil {
                    lastGoodDirect = base; return
                }
            }
        }
    }

    private func viaPhone(_ method: String, _ path: String, _ body: Data?) async throws -> [String: Any] {
        var msg: [String: Any] = ["m": method, "p": path]
        if let body { msg["b"] = body }
        func once() async throws -> [String: Any] {
            try await withCheckedThrowingContinuation { c in
                WCSession.default.sendMessage(msg, replyHandler: { c.resume(returning: $0) }, errorHandler: { c.resume(throwing: $0) })
            }
        }
        let reply: [String: Any]
        do { reply = try await once() }
        catch let e as WCError where e.code == .notReachable {
            // A sleeping link often answers on the second try.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            reply = try await once()
        }
        apply(reply)
        if reply["allowed"] as? Bool == false { throw Failure(text: Self.notAllowedText) }
        let status = reply["s"] as? Int ?? 0
        if status == 0 { throw Failure(text: "The iPhone couldn't reach its server.") }
        return try Self.decode(reply["d"] as? Data ?? Data(), status: status)
    }

    private static func decode(_ d: Data, status: Int) throws -> [String: Any] {
        let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        guard (200..<300).contains(status), let obj else {
            throw Failure(text: (obj?["error"] as? String) ?? (d.isEmpty && status == 200 ? "Reply too large." : "Server said \(status)."))
        }
        return obj
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        apply(session.receivedApplicationContext)
    }

    func session(_ session: WCSession, didReceiveApplicationContext ctx: [String: Any]) {
        apply(ctx)
    }
}

extension Notification.Name {
    static let agentsAllowedChanged = Notification.Name("agentsAllowedChanged")
    static let agentsProfileChanged = Notification.Name("agentsProfileChanged")
}

// MARK: - Models

struct WSession: Identifiable, Hashable {
    var id: String
    var name: String
    var preview: String
    var status: String
    var lastMessageAt: Double

    init?(_ j: [String: Any]) {
        guard let id = j["id"] as? String else { return nil }
        self.id = id
        let n = (j["name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        name = n.isEmpty ? "New session" : n
        preview = (j["preview"] as? String) ?? ""
        status = (j["sessionStatus"] as? String) ?? "todo"
        lastMessageAt = number(j["lastMessageAt"])
    }

    var date: Date { Date(timeIntervalSince1970: lastMessageAt / 1000) }
}

struct WMessage: Identifiable, Hashable {
    var id: String
    var role: String          // user | assistant | plan | tool
    var text: String
    var ts: Double
    var intermediate: Bool
    var pending = false

    init?(_ j: [String: Any]) {
        guard let role = j["role"] as? String else { return nil }
        self.role = role
        ts = number(j["timestamp"])
        id = (j["id"] as? String) ?? "\(role)-\(ts)"
        intermediate = (j["isIntermediate"] as? Bool) ?? false
        if role == "tool" {
            let intent = j["toolIntent"] as? String
            let display = j["toolDisplayName"] as? String
            text = intent ?? display ?? Self.pretty((j["toolName"] as? String) ?? "Working")
        } else {
            text = (j["content"] as? String) ?? ""
        }
    }

    init(pendingUser text: String) {
        id = "pending-" + UUID().uuidString
        role = "user"; self.text = text; ts = Date().timeIntervalSince1970 * 1000
        intermediate = false; pending = true
    }

    /// mcp__source__tool_name -> "Tool name"
    static func pretty(_ raw: String) -> String {
        let last = raw.components(separatedBy: "__").last ?? raw
        let s = last.replacingOccurrences(of: "_", with: " ")
        return s.prefix(1).uppercased() + s.dropFirst()
    }

    var isAnswer: Bool { (role == "assistant" && !intermediate) || role == "plan" }
}

private func number(_ v: Any?) -> Double {
    if let d = v as? Double { return d }
    if let i = v as? Int { return Double(i) }
    if let s = v as? String { return Double(s) ?? 0 }
    return 0
}
