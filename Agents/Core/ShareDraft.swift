import Foundation

// Nov 24 2026 : iOS won't let the share extension record (AVAudioEngine start fails), so the share sheet's
// mic hands everything to the app: it saves this draft in the shared keychain and opens craftagents://sharedraft.
// The app opens (or creates) the session, fills the composer with the text and files, and starts dictation.
struct ShareDraft: Codable {
    struct File: Codable {
        var name: String
        var mimeType: String
        var kind: String
        var data: Data
        var preview: Data?
    }
    var profileId: UUID
    var target: String?          // nil = new session
    var projectId: String?       // Nov 30 2026: project for a new session (nil = none)
    var text: String
    var files: [File]
    var at: Date = Date()

    var uploads: [Upload] {
        files.map { Upload(name: $0.name, mimeType: $0.mimeType, data: $0.data, kind: $0.kind, preview: $0.preview) }
    }

    static let account = "shareDraft"

    @discardableResult
    func save() -> Bool {
        guard let d = try? JSONEncoder().encode(self) else { return false }
        return SharedKeychain.set(d, Self.account)
    }

    /// Reads and deletes the draft (only one hand-off at a time; older than 10 minutes is ignored).
    static func take() -> ShareDraft? {
        guard let d = SharedKeychain.data(account) else { return nil }
        SharedKeychain.set(nil, account)
        guard let draft = try? JSONDecoder().decode(ShareDraft.self, from: d), draft.at.timeIntervalSinceNow > -600 else { return nil }
        return draft
    }
}

/// What the composer of `sessionId` should pick up when it appears (from a share-sheet hand-off).
struct IncomingDraft: Equatable {
    var sessionId: String
    var text: String
    var uploads: [Upload]
}
