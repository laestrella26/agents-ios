import Foundation
import SwiftUI
import WebKit

// MARK: - Pages (Nov 14 2026)
// The Mac's Pages (apps/electron/src/renderer/components/pages/*) over the same RPC: pages:get lists them,
// pages:createLease returns the exact HTML to render plus a nonce, pages:getData the data snapshot, and
// pages:executeAction / pages:issueGrant back the page's source buttons. pages:changed pushes the whole list
// whenever a page.json changes (refresh finished, agent edit, grant issued).

struct PageGrant: Hashable {
    let id: String
    let action: JSONValue
    let contentDigest: String?
    let expiresAt: Double
    let description: String?

    init?(json: JSONValue) {
        guard let id = json["id"]?.stringValue, let action = json["action"] else { return nil }
        self.id = id
        self.action = action
        contentDigest = json["contentDigest"]?.stringValue
        expiresAt = json["expiresAt"]?.doubleValue ?? 0
        description = json["description"]?.stringValue
    }

    /// shared/pages/types.ts isPageGrantUsable: bound to the rendered digest and not expired.
    func usable(digest: String?) -> Bool {
        digest != nil && contentDigest == digest && expiresAt > Date().timeIntervalSince1970 * 1000
    }

    /// What a page learns about a grant (page-bridge.ts toGrantSummary).
    var summary: JSONValue {
        .object(["id": .string(id), "action": action, "expiresAt": .number(expiresAt)])
    }
}

struct PageInfo: Identifiable, Hashable {
    let slug: String
    let name: String
    let description: String?
    let kind: String              // static | interactive | live
    let contentDigest: String?
    let updatedAt: Double
    let lastRefreshAt: Double?
    let lastRefreshOk: Bool
    let lastRefreshError: String?
    let refreshCron: String?
    let shareURL: String?
    let grants: [PageGrant]
    var id: String { slug }

    init?(json: JSONValue) {
        let c = json["config"] ?? json
        guard let slug = c["slug"]?.stringValue else { return nil }
        self.slug = slug
        name = c["name"]?.stringValue ?? slug
        description = c["description"]?.stringValue
        kind = c["kind"]?.stringValue ?? "static"
        contentDigest = c["contentDigest"]?.stringValue
        updatedAt = c["updatedAt"]?.doubleValue ?? 0
        lastRefreshAt = c["lastRefresh"]?["at"]?.doubleValue
        lastRefreshOk = c["lastRefresh"]?["ok"]?.boolValue ?? true
        lastRefreshError = c["lastRefresh"]?["error"]?.stringValue
        refreshCron = c["refresh"]?["cron"]?.stringValue
        shareURL = c["share"]?["url"]?.stringValue
        grants = c["grants"]?.arrayValue?.compactMap(PageGrant.init(json:)) ?? []
    }

    var hasContent: Bool { contentDigest != nil }
    var isLive: Bool { kind == "live" }

    /// "Live · refreshed 11:00 AM" (Mac PageTile meta line).
    var metaLine: String {
        let kindName = kind == "live" ? "Live" : kind == "interactive" ? "Interactive" : "Static"
        guard let at = lastRefreshAt ?? (updatedAt > 0 ? updatedAt : nil) else { return kindName }
        let verb = lastRefreshAt != nil ? (lastRefreshOk ? "refreshed" : "refresh failed") : "updated"
        return "\(kindName) · \(verb) \(Self.when(at))"
    }

    static func when(_ ms: Double) -> String {
        let d = Date(timeIntervalSince1970: ms / 1000)
        let mins = Int(-d.timeIntervalSinceNow / 60)
        if mins < 1 { return "just now" }
        if mins < 60 { return "\(mins) min ago" }
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "h:mm a" : "MMM d, h:mm a"
        return f.string(from: d)
    }
}

struct PageLease {
    let leaseId: String
    let nonce: String
    let contentDigest: String
    let content: String
}

extension WorkspaceStore {
    private var ws: JSONValue { .string(workspaceId) }

    func refreshPages() async {
        guard let v = try? await invokeWithRetry("pages:get", [ws]), let arr = v.arrayValue else { return }
        setPages(arr)
    }

    func setPages(_ arr: [JSONValue]) {
        pages = arr.compactMap(PageInfo.init(json:))
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func page(_ slug: String) -> PageInfo? { pages.first { $0.slug == slug } }

    func createPageLease(_ slug: String) async throws -> PageLease {
        let v = try await invokeWithRetry("pages:createLease", [ws, .string(slug)])
        guard let lease = v["lease"], let id = lease["leaseId"]?.stringValue, let nonce = lease["nonce"]?.stringValue,
              let content = v["content"]?.stringValue else {
            throw WireError(code: "BAD_REPLY", message: "The server didn't return this page's content.")
        }
        return PageLease(leaseId: id, nonce: nonce, contentDigest: lease["contentDigest"]?.stringValue ?? "", content: content)
    }

    func releasePageLease(_ leaseId: String) {
        let ws = self.ws
        Task { _ = try? await connection?.invoke("pages:releaseLease", [ws, .string(leaseId)]) }
    }

    func pageData(_ slug: String) async -> JSONValue {
        (try? await invokeWithRetry("pages:getData", [ws, .string(slug)])) ?? .null
    }

    func executePageAction(_ request: JSONValue) async throws -> JSONValue {
        guard let c = connection else { throw WireError(code: "CLIENT_DISCONNECTED", message: "Not connected") }
        return try await c.invoke("pages:executeAction", [ws, request], timeout: 130)   // no retry: actions can mutate
    }

    func cancelPageAction(_ requestId: String) {
        let ws = self.ws
        Task { _ = try? await connection?.invoke("pages:cancelAction", [ws, .string(requestId)]) }
    }

    func issuePageGrant(_ slug: String, action: JSONValue, description: String?) async throws -> PageGrant {
        var input: [String: JSONValue] = ["action": action]
        if let description { input["description"] = .string(description) }
        let v = try await invokeWithRetry("pages:issueGrant", [ws, .string(slug), .object(input)])
        guard let g = PageGrant(json: v) else { throw WireError(code: "BAD_REPLY", message: "The server didn't confirm the grant.") }
        return g
    }

    func revokePageGrant(_ slug: String, _ grantId: String) async {
        _ = try? await invokeWithRetry("pages:revokeGrant", [ws, .string(slug), .string(grantId)])
        await refreshPages()
    }

    func deletePage(_ slug: String) async -> Bool {
        do { _ = try await invokeWithRetry("pages:delete", [ws, .string(slug)]) } catch { return false }
        pages.removeAll { $0.slug == slug }
        return true
    }

    /// The Mac's poster, only when the server has a fresh one (Electron captures them; a headless server doesn't).
    func pageThumbnail(_ slug: String) async -> UIImage? {
        guard let v = try? await invokeWithRetry("pages:getThumbnail", [ws, .string(slug)]),
              let url = v["dataUrl"]?.stringValue, let comma = url.firstIndex(of: ",") else { return nil }
        guard let data = Data(base64Encoded: String(url[url.index(after: comma)...])) else { return nil }
        return UIImage(data: data)
    }
}

// MARK: - Descriptor helpers (page-bridge.ts descriptorEquals / descriptorSignature)

enum PageDescriptor {
    static func signature(_ d: JSONValue) -> String {
        let kind = d["kind"]?.stringValue ?? ""
        switch kind {
        case "mcp": return "mcp:\(d["sourceSlug"]?.stringValue ?? ""):\(d["toolName"]?.stringValue ?? "")"
        case "script":
            let args = d["args"]?.arrayValue?.compactMap(\.stringValue).joined(separator: "\u{0}") ?? ""
            return "script:\(d["script"]?.stringValue ?? ""):\(d["runtime"]?.stringValue ?? "bun"):\(args)"
        default:
            return "api:\(d["sourceSlug"]?.stringValue ?? ""):\(d["method"]?.stringValue ?? ""):\(d["pathPattern"]?.stringValue ?? "")"
        }
    }

    /// Plain words for the approval sheet (Mac grant-visuals.tsx).
    static func describe(_ d: JSONValue) -> String {
        switch d["kind"]?.stringValue {
        case "mcp": return "Use \(d["toolName"]?.stringValue ?? "a tool") in \(d["sourceSlug"]?.stringValue ?? "a source")"
        case "script": return "Run the script \(d["script"]?.stringValue ?? "")"
        default:
            return "\(d["method"]?.stringValue ?? "GET") \(d["pathPattern"]?.stringValue ?? "") on \(d["sourceSlug"]?.stringValue ?? "a source")"
        }
    }
}

/// page-bridge.ts PageActionRateLimiter: 5 in flight (1 mutating), 30 a minute.
struct PageActionLimiter {
    private(set) var inFlight: [String: Bool] = [:]
    private var starts: [Date] = []

    mutating func canStart(mutating: Bool) -> String? {
        let now = Date()
        starts.removeAll { now.timeIntervalSince($0) >= 60 }
        if starts.count >= 30 { return "rate-limit" }
        if inFlight.count >= 5 { return "in-flight-limit" }
        if mutating, inFlight.values.contains(true) { return "in-flight-limit" }
        return nil
    }
    mutating func start(_ id: String, mutating: Bool) { inFlight[id] = mutating; starts.append(Date()) }
    mutating func finish(_ id: String) { inFlight[id] = nil }
}
