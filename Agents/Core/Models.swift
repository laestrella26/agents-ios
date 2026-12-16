import Foundation

// MARK: - Session summary
// Fields from `Session` in packages/shared/src/protocol/dto.ts:47-120 (sessions:get rows).

struct SessionSummary: Identifiable, Hashable, Codable {
    var id: String
    var name: String?
    var preview: String?
    var status: String
    var labels: [String]
    var lastMessageAt: Double
    var isProcessing: Bool
    var isFlagged: Bool
    var hasUnread: Bool
    var lastMessageRole: String?
    var hidden: Bool
    var isArchived: Bool
    var permissionMode: String?
    var model: String?
    var llmConnection: String?
    var enabledSourceSlugs: [String]
    /// Nov 14 2026: workspace project the session is bound to (dto.ts Session.projectId).
    var projectId: String?

    init?(json j: JSONValue) {
        guard let id = j["id"]?.stringValue else { return nil }
        self.id = id
        projectId = j["projectId"]?.stringValue
        name = j["name"]?.stringValue
        preview = j["preview"]?.stringValue
        status = j["sessionStatus"]?.stringValue ?? "todo"
        labels = j["labels"]?.arrayValue?.compactMap { $0.stringValue } ?? []
        lastMessageAt = j["lastMessageAt"]?.doubleValue ?? j["lastUsedAt"]?.doubleValue ?? j["createdAt"]?.doubleValue ?? 0
        isProcessing = j["isProcessing"]?.boolValue ?? false
        isFlagged = j["isFlagged"]?.boolValue ?? false
        hasUnread = j["hasUnread"]?.boolValue ?? false
        lastMessageRole = j["lastMessageRole"]?.stringValue
        hidden = j["hidden"]?.boolValue ?? false
        isArchived = j["isArchived"]?.boolValue ?? false
        permissionMode = j["permissionMode"]?.stringValue
        model = j["model"]?.stringValue
        llmConnection = j["llmConnection"]?.stringValue
        enabledSourceSlugs = j["enabledSourceSlugs"]?.arrayValue?.compactMap { $0.stringValue } ?? []
    }

    init(newId: String, name: String?) {
        id = newId; self.name = name; preview = nil; status = "todo"; labels = []
        lastMessageAt = Date().timeIntervalSince1970 * 1000
        isProcessing = false; isFlagged = false; hasUnread = false; lastMessageRole = nil
        hidden = false; isArchived = false; permissionMode = nil; model = nil; llmConnection = nil
        enabledSourceSlugs = []
        projectId = nil
    }

    /// getSessionTitle: name, else preview, else "Untitled" (chat.titlePlaceholder)
    var title: String {
        if let n = name, !n.isEmpty { return n }
        if let p = preview, !p.isEmpty { return p }
        return "Untitled"
    }
    var date: Date { Date(timeIntervalSince1970: lastMessageAt / 1000) }
}

// MARK: - Workspace definitions

struct StatusDef: Identifiable, Hashable {
    var id: String
    var label: String
    var category: String   // open | closed
    var color: JSONValue?
    var order: Int

    init?(json j: JSONValue) {
        guard let id = j["id"]?.stringValue else { return nil }
        self.id = id
        label = j["label"]?.stringValue ?? id
        category = j["category"]?.stringValue ?? "open"
        color = j["color"]
        order = Int(j["order"]?.doubleValue ?? 0)
    }
}

struct LabelDef: Identifiable, Hashable {
    var id: String
    var name: String
    var color: JSONValue?
    var depth: Int
    var hasChildren: Bool

    /// labels:list is a tree (children[]); flatten it depth-first, keeping the parent colour as a fallback.
    static func flatten(_ arr: [JSONValue], depth: Int = 0, inherited: JSONValue? = nil) -> [LabelDef] {
        var out: [LabelDef] = []
        for j in arr {
            guard let id = j["id"]?.stringValue else { continue }
            let color = j["color"] ?? inherited
            let kids = j["children"]?.arrayValue ?? []
            out.append(LabelDef(id: id, name: j["name"]?.stringValue ?? id, color: color, depth: depth, hasChildren: !kids.isEmpty))
            out += flatten(kids, depth: depth + 1, inherited: color)
        }
        return out
    }
}

/// Nov 14 2026: a workspace project (projects:get returns LoadedProject[], packages/shared/src/projects/types.ts).
struct ProjectInfo: Identifiable, Hashable {
    var id: String
    var slug: String
    var name: String
    var description: String?
    var workingDirectory: String?
    var color: String?
    var archived: Bool

    init?(json j: JSONValue) {
        let c = j["config"] ?? j
        guard let id = c["id"]?.stringValue else { return nil }
        self.id = id
        slug = c["slug"]?.stringValue ?? id
        name = c["name"]?.stringValue ?? slug
        description = c["description"]?.stringValue
        workingDirectory = c["workingDirectory"]?.stringValue
        color = c["color"]?.stringValue
        archived = c["archivedAt"]?.doubleValue != nil
    }

    var json: JSONValue {
        var o: [String: JSONValue] = ["id": .string(id), "slug": .string(slug), "name": .string(name)]
        if let description { o["description"] = .string(description) }
        if let workingDirectory { o["workingDirectory"] = .string(workingDirectory) }
        if let color { o["color"] = .string(color) }
        if archived { o["archivedAt"] = .number(1) }
        return .object(o)
    }
}

/// Labels on a session can be "id::value"; the id part picks the definition.
func labelId(_ entry: String) -> String {
    entry.components(separatedBy: "::").first ?? entry
}

struct SourceInfo: Identifiable, Hashable {
    var id: String { slug }
    var slug: String
    var name: String
    var tagline: String?
    var type: String?
    var enabled: Bool
    var connected: Bool
    /// Nov 17 2026 (Reconnect): connectionStatus raw value and error, and whether it signs in with OAuth
    /// (isOAuthSource in packages/shared/src/sources/types.ts).
    var status: String?
    var connectionError: String?
    var oauth: Bool

    init?(json j: JSONValue) {
        let c = j["config"] ?? j
        guard let slug = c["slug"]?.stringValue else { return nil }
        self.slug = slug
        name = c["name"]?.stringValue ?? slug
        tagline = c["tagline"]?.stringValue
        type = c["type"]?.stringValue
        enabled = c["enabled"]?.boolValue ?? true
        let status = c["connectionStatus"]?.stringValue
        self.status = status
        connectionError = c["connectionError"]?.stringValue
        connected = status == nil ? (c["isAuthenticated"]?.boolValue ?? true) : status == "connected"
        if type == "mcp" {
            oauth = c["mcp"]?["authType"]?.stringValue == "oauth"
        } else if type == "api" {
            let provider = c["provider"]?.stringValue ?? ""
            oauth = ["google", "slack", "microsoft"].contains(provider) || c["api"]?["authType"]?.stringValue == "oauth"
        } else {
            oauth = false
        }
    }

    /// Signed out, expired or failing: offer Reconnect up front.
    var needsSignIn: Bool { oauth && (status == "needs_auth" || status == "failed" || !connected) }
}

struct ModelInfo: Identifiable, Hashable {
    var id: String
    var name: String
    var supportsThinking: Bool
}

struct LLMConnectionInfo: Identifiable, Hashable {
    var id: String { slug }
    var slug: String
    var name: String
    var isDefault: Bool
    var isAuthenticated: Bool
    var defaultModel: String?
    var models: [ModelInfo]

    init?(json j: JSONValue) {
        guard let slug = j["slug"]?.stringValue else { return nil }
        self.slug = slug
        name = j["name"]?.stringValue ?? slug
        isDefault = j["isDefault"]?.boolValue ?? false
        isAuthenticated = j["isAuthenticated"]?.boolValue ?? true
        defaultModel = j["defaultModel"]?.stringValue
        models = (j["models"]?.arrayValue ?? []).compactMap { m in
            if let s = m.stringValue { return ModelInfo(id: s, name: s, supportsThinking: false) }
            guard let id = m["id"]?.stringValue else { return nil }
            return ModelInfo(id: id, name: m["name"]?.stringValue ?? id, supportsThinking: m["supportsThinking"]?.boolValue ?? false)
        }
    }
}

// MARK: - Permission request
// SessionManager.ts:4645 emits {type:'permission_request', sessionId, request:{requestId, toolName, command?,
// description, type?, reason?, impact?, risks?}}.

struct PermissionRequest: Identifiable, Hashable {
    var id: String { requestId }
    var requestId: String
    var sessionId: String
    var toolName: String
    var command: String?
    var description: String?
    var reason: String?
    var risks: [String]

    init?(json r: JSONValue, sessionId: String) {
        guard let rid = r["requestId"]?.stringValue else { return nil }
        requestId = rid
        self.sessionId = sessionId
        toolName = r["toolName"]?.stringValue ?? "Tool"
        command = r["command"]?.stringValue
        description = r["description"]?.stringValue
        reason = r["reason"]?.stringValue
        risks = r["risks"]?.arrayValue?.compactMap { $0.stringValue ?? $0["kind"]?.stringValue } ?? []
    }

    /// chat.permissionRisk.* strings
    static func riskLabel(_ k: String) -> String {
        switch k {
        case "deletes": "Deletes data"
        case "sends": "Sends data out"
        case "publishes": "Publishes"
        case "credentials": "Touches secrets"
        case "system": "Changes the system"
        case "spends": "Spends money"
        default: k.capitalized
        }
    }
}

// MARK: - Permission modes (Mac: Explore / Ask to Edit / Guarded / Execute)

enum PermissionMode: String, CaseIterable, Identifiable {
    case safe, ask, guarded, allowAll = "allow-all"
    var id: String { rawValue }
    var label: String {
        switch self { case .safe: "Explore"; case .ask: "Ask to Edit"; case .guarded: "Guarded"; case .allowAll: "Execute" }
    }
    var symbol: String {
        switch self { case .safe: "eye"; case .ask: "hand.raised"; case .guarded: "shield"; case .allowAll: "bolt" }
    }
    var blurb: String {
        switch self {
        case .safe: "Read-only. Writes go to the plans folder."
        case .ask: "Prompts before edits."
        case .guarded: "Runs on its own; risky calls ask first."
        case .allowAll: "Full autonomous execution."
        }
    }
}

// MARK: - Outgoing attachment
// Mirrors the protocol's FileAttachment with inline base64, the shape the desktop renderer sends
// (FreeFormInput.tsx). Ported from the earlier app's AgentUpload.

struct Upload: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var mimeType: String
    var data: Data
    /// image | pdf | text | office | audio | unknown
    var kind: String
    var preview: Data? = nil

    /// FileAttachment (shared/src/utils/files.ts:53). Text files carry `text` as well as base64.
    var json: JSONValue {
        var o: [String: JSONValue] = [
            "type": .string(kind),
            "path": .string("/agents-upload/" + name),
            "name": .string(name),
            "mimeType": .string(mimeType),
            "size": .number(Double(data.count)),
            "base64": .string(data.base64EncodedString()),
        ]
        if kind == "text", let t = String(data: data, encoding: .utf8) { o["text"] = .string(t) }
        return .object(o)
    }
}

// MARK: - Skills (skills:get(workspaceId); the Mac's @ menu, apps/electron/src/renderer/lib/mentions.ts)

struct SkillInfo: Identifiable, Hashable {
    var id: String { slug }
    var slug: String
    var name: String
    var description: String?
    var source: String

    init?(json j: JSONValue) {
        guard let slug = j["slug"]?.stringValue else { return nil }
        self.slug = slug
        name = j["metadata"]?["name"]?.stringValue ?? slug
        description = j["metadata"]?["description"]?.stringValue
        source = j["source"]?.stringValue ?? "workspace"
    }
}
