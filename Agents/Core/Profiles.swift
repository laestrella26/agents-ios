import Foundation
import Security
import SwiftUI

// MARK: - Server profiles
// Same fields as the desktop app's `remoteServer` workspace entry (packages/core/src/types/workspace.ts:14-18:
// url, token, remoteWorkspaceId), plus a display name, a colour and the self-signed switch.
// The profile list lives in UserDefaults; each token lives in the Keychain under the profile id.

struct ServerProfile: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var url: String
    var workspaceId: String
    var allowSelfSigned: Bool
    var colorHex: String
    /// Dictation engine: true = the home server relay, false = on-device speech. nil = by host (the home server = relay).
    var dictationRelay: Bool? = nil

    /// Dec 12 2026 (sharing the app outside the household): the Mini-only extras (relay dictation, AI handwriting,
    /// push, history/triage, server update, diagnostics) need the profile to be the owner's household.
    /// Any other server gets the plain client: on-device speech, Apple's handwriting reader, nothing sent to the Mini.
    var isHome: Bool { !Home.host.isEmpty && host == Home.host }
    var isHousehold: Bool { isHome }
    var usesRelay: Bool { isHousehold && (dictationRelay ?? isHome) }
    /// Extra words for on-device dictation (names it would otherwise mishear), comma separated.
    var dictationWords: String? = nil

    /// Hints for Apple's recognizer: household names, the server's name, then the profile's own list.
    var dictationHints: [String] {
        let base = (isHousehold ? Home.names : []) + ["Craft", "Craft Agents", "Tailscale"]
        let mine = (dictationWords ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let nameWords = name.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count > 2 }
        return Array(NSOrderedSet(array: base + nameWords + mine)) as? [String] ?? base
    }

    var host: String { URL(string: url)?.host ?? url }
    var initial: String { String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased() }
    var color: Color { Color(hex: colorHex) }

    static let palette = ["#6f49ca", "#05893e", "#0e7fc0", "#c2410c", "#be185d", "#4d7c0f"]
}

/// Optional home server. Leave empty for a plain client. If you also run a companion dashboard (HTTP) next to
/// your Craft Agents server, put its Tailscale/LAN host here to switch on the extras that use it (dictation relay,
/// AI handwriting, push registration, fast history, session triage, server update, diagnostics). Those routes are
/// NOT part of Craft Agents; this repo doesn't include that dashboard.
enum Home {
    static let host = ""
    static let dashboard = ""
    /// Household names for on-device dictation hints; only used on household servers.
    static let names: [String] = []
}

// MARK: - Shared keychain
// The app and the share extension share one keychain access group (entitlement
// keychain-access-groups = $(AppIdentifierPrefix)com.example.Agents.shared). No App Group needed.

enum SharedKeychain {
    static let group = (Bundle.main.object(forInfoDictionaryKey: "AgentsKeychainGroup") as? String) ?? ""
    static let service = "com.example.Agents.shared"

    static func data(_ account: String, service: String = service, group: String? = group) -> Data? {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let group { q[kSecAttrAccessGroup as String] = group }
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    @discardableResult
    static func set(_ data: Data?, _ account: String, service: String = service) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: group,
        ]
        SecItemDelete(base as CFDictionary)
        guard let data else { return true }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

enum TokenStore {
    private static let service = "com.example.Agents.serverToken"

    static func load(_ id: UUID) -> String? {
        if let d = SharedKeychain.data(id.uuidString, service: service) { return String(data: d, encoding: .utf8) }
        // Tokens saved by build 1 live in the app's own (unshared) keychain group: move them over once.
        if let d = SharedKeychain.data(id.uuidString, service: service, group: nil), let t = String(data: d, encoding: .utf8) {
            deleteUnshared(id)
            save(t, for: id)
            return t
        }
        return nil
    }

    @discardableResult
    static func save(_ token: String, for id: UUID) -> Bool {
        SharedKeychain.set(Data(token.utf8), id.uuidString, service: service)
    }

    static func delete(_ id: UUID) {
        SharedKeychain.set(nil, id.uuidString, service: service)
        deleteUnshared(id)
    }

    private static func deleteUnshared(_ id: UUID) {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
        SecItemDelete(q as CFDictionary)
    }
}

/// What the share extension needs without opening the app's UserDefaults.
struct SharedState: Codable {
    var profiles: [ServerProfile]
    var activeId: UUID?
    /// Newest sessions per profile (id, title, status, lastMessageAt), written by the app.
    var recent: [String: [RecentSession]] = [:]

    struct RecentSession: Codable, Hashable, Identifiable {
        var id: String
        var title: String
        var status: String
        var lastMessageAt: Double
    }

    /// Nov 30 2026: active projects per profile, for the share sheet's "New session in project" picker.
    /// Optional so state saved by older builds still decodes.
    var projects: [String: [SharedProject]]?

    struct SharedProject: Codable, Hashable, Identifiable {
        var id: String
        var name: String
        var color: String?
    }

    static func load() -> SharedState? {
        guard let d = SharedKeychain.data("state") else { return nil }
        return try? JSONDecoder().decode(SharedState.self, from: d)
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { SharedKeychain.set(d, "state") }
    }
}

/// Nov 13 2026: the app's latest session list for the widget (shared keychain, read instantly by the widget; its
/// own live fetch can take longer than iOS gives a widget).
struct WidgetSnapshot: Codable {
    struct Row: Codable, Hashable, Identifiable {
        var id: String
        var title: String
        var preview: String
        var unread: Bool
        var working: Bool
        var flagged: Bool
        var last: Double   // ms
    }
    var profileId: UUID
    var server: String
    var rows: [Row]
    var at: Date

    static func load() -> WidgetSnapshot? {
        guard let d = SharedKeychain.data("widget") else { return nil }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: d)
    }
    func save() {
        if let d = try? JSONEncoder().encode(self) { _ = SharedKeychain.set(d, "widget") }
    }
    static func rows(_ list: [SessionSummary]) -> [Row] {
        list.filter { !$0.hidden && !$0.isArchived }
            .sorted { $0.lastMessageAt > $1.lastMessageAt }
            .prefix(40)
            .map { Row(id: $0.id, title: $0.title, preview: String(($0.preview ?? "").replacingOccurrences(of: "\n", with: " ").prefix(120)),
                       unread: $0.hasUnread, working: $0.isProcessing, flagged: $0.isFlagged, last: $0.lastMessageAt) }
    }
}

@MainActor
final class ProfileStore: ObservableObject {
    @Published private(set) var profiles: [ServerProfile] = []
    @Published var activeId: UUID? {
        didSet {
            UserDefaults.standard.set(activeId?.uuidString, forKey: Self.activeKey)
            if oldValue != activeId { publishShared() }
        }
    }

    private static let listKey = "serverProfiles.v1"
    private static let activeKey = "serverProfiles.active"

    init() {
        if let d = UserDefaults.standard.data(forKey: Self.listKey),
           let list = try? JSONDecoder().decode([ServerProfile].self, from: d) {
            profiles = list
        }
        // Nov 7 2026 (an update wiped a second server, and the owner's on her first TestFlight install): app data can be
        // reset by an update or reinstall, but the Keychain survives. The shared state there mirrors the server
        // list (written for the share extension), and the tokens live there too, so restore from it.
        if profiles.isEmpty, let saved = SharedState.load(), !saved.profiles.isEmpty {
            profiles = saved.profiles.filter { TokenStore.load($0.id) != nil }
            if let d = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(d, forKey: Self.listKey) }
            if let a = saved.activeId, profiles.contains(where: { $0.id == a }) {
                UserDefaults.standard.set(a.uuidString, forKey: Self.activeKey)
            }
        }
        if let s = UserDefaults.standard.string(forKey: Self.activeKey), let id = UUID(uuidString: s),
           profiles.contains(where: { $0.id == id }) {
            activeId = id
        } else {
            activeId = profiles.first?.id
        }
        publishShared()
    }

    var active: ServerProfile? { profiles.first { $0.id == activeId } }

    func upsert(_ p: ServerProfile, token: String?) {
        if let token, !token.isEmpty { TokenStore.save(token, for: p.id) }
        if let i = profiles.firstIndex(where: { $0.id == p.id }) { profiles[i] = p } else { profiles.append(p) }
        persist()
    }

    func remove(_ id: UUID) {
        TokenStore.delete(id)
        profiles.removeAll { $0.id == id }
        if activeId == id { activeId = profiles.first?.id }
        persist()
    }

    func nextColor() -> String {
        ServerProfile.palette[profiles.count % ServerProfile.palette.count]
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(d, forKey: Self.listKey) }
        publishShared()
    }

    /// Mirrors the profile list into the shared keychain for the share extension.
    func publishShared(recent: (UUID, [SharedState.RecentSession])? = nil) {
        var st = SharedState.load() ?? SharedState(profiles: [], activeId: nil)
        st.profiles = profiles
        st.activeId = activeId
        st.recent = st.recent.filter { k, _ in profiles.contains { $0.id.uuidString == k } }
        if let (id, list) = recent { st.recent[id.uuidString] = list }
        st.save()
    }
}

// MARK: - Connection link
// craftagents://add?name=Home&url=wss%3A%2F%2F…&token=…&ws=<workspaceId>[&selfSigned=1]
// Also accepts the desktop app's config.json snippet ({"remoteServer": {url, token, remoteWorkspaceId}})
// so a pasted workspace entry works too.

struct ConnectionLink: Equatable {
    var name: String?
    var url: String
    var token: String
    var workspaceId: String?
    var selfSigned: Bool?

    static func parse(_ raw: String) -> ConnectionLink? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let comps = URLComponents(string: text), comps.scheme == "craftagents" {
            let q = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
            guard let url = q["url"], let token = q["token"] ?? q["t"], !url.isEmpty, !token.isEmpty else { return nil }
            return ConnectionLink(name: q["name"], url: url, token: token,
                                  workspaceId: q["ws"] ?? q["workspace"],
                                  selfSigned: q["selfSigned"].map { $0 == "1" || $0 == "true" })
        }
        // JSON: either {"remoteServer": {...}} or the inner object, possibly wrapped in a workspace entry.
        let candidate = text.hasPrefix("{") ? text : "{\(text)}"
        if let json = JSONValue.parse(Data(candidate.utf8)) {
            let rs = json["remoteServer"] ?? json
            if let url = rs["url"]?.stringValue, let token = rs["token"]?.stringValue {
                return ConnectionLink(name: json["name"]?.stringValue, url: url, token: token,
                                      workspaceId: rs["remoteWorkspaceId"]?.stringValue, selfSigned: nil)
            }
        }
        return nil
    }

    /// Bare IP hosts (the home server, wss://<ip>:9100) can't have a public certificate.
    var guessesSelfSigned: Bool {
        if let s = selfSigned { return s }
        guard let host = URL(string: url)?.host else { return false }
        return host.allSatisfy { $0.isNumber || $0 == "." } || host.hasSuffix(".local")
    }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        if s.count == 6 {
            self.init(red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255, blue: Double(v & 0xff) / 255)
        } else {
            self.init(red: 0.5, green: 0.5, blue: 0.5)
        }
    }
}
