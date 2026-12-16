import SwiftUI
import SafariServices

// MARK: - Reconnect a source (Nov 17 2026)
// Same path as the Craft Agents web app (apps/webui/src/adapter/web-api.ts performOAuth): oauth:start with
// callbackUrl = <server>/api/oauth/callback. The provider sends the browser to the Craft relay
// (https://thecraftagents.com/auth/callback), the relay forwards it to the server's callback, and the server
// finishes the token exchange itself. The phone only opens the page and watches oauth:status.

struct ReconnectPage: Identifiable { let id = UUID(); let url: URL }

@MainActor
final class SourceReconnect: ObservableObject {
    @Published var page: ReconnectPage?
    @Published var busySlug: String?
    @Published var showAlert = false
    var alertTitle = ""
    var alertMessage = ""

    private var flowId: String?
    private var flowState: String?
    private var sourceName = ""
    private var watch: Task<Void, Never>?

    /// wss://host[:port]/… -> https://host[:port] (ws -> http): where the server's web routes live.
    static func httpBase(_ wsURL: String) -> String? {
        guard var c = URLComponents(string: wsURL) else { return nil }
        switch c.scheme?.lowercased() {
        case "wss": c.scheme = "https"
        case "ws": c.scheme = "http"
        case "https", "http": break
        default: return nil
        }
        c.path = ""; c.query = nil; c.fragment = nil
        return c.url?.absoluteString
    }

    func start(_ s: SourceInfo, store: WorkspaceStore) {
        guard busySlug == nil else { return }
        guard let base = Self.httpBase(store.profile.url) else { fail("Can't work out this server's web address."); return }
        busySlug = s.slug; sourceName = s.name
        Task {
            do {
                let r = try await store.invokeWithRetry("oauth:start", [.object([
                    "sourceSlug": .string(s.slug),
                    "callbackUrl": .string(base + "/api/oauth/callback"),
                    "joinLive": .bool(true),
                    "restart": .bool(true),
                ])], timeout: 60)
                guard let fid = r["flowId"]?.stringValue else { throw WireError(code: "BAD_REPLY", message: "The server didn't start a sign-in.") }
                flowId = fid; flowState = r["state"]?.stringValue
                if let u = r["authUrl"]?.stringValue, let url = URL(string: u) { page = ReconnectPage(url: url) }
                watchFlow(store)
            } catch {
                busySlug = nil
                fail(error.localizedDescription)
            }
        }
    }

    /// Poll oauth:status until the server reports the outcome (it finishes the exchange when the callback arrives).
    private func watchFlow(_ store: WorkspaceStore) {
        watch?.cancel()
        watch = Task {
            for _ in 0..<300 {                                   // ~10 minutes, the flow's own lifetime
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { return }
                guard let fid = flowId, let st = try? await store.invokeWithRetry("oauth:status", [.object(["flowId": .string(fid)])]) else { continue }
                if st["live"]?.boolValue == true { continue }
                let outcome = st["outcome"]
                finish(store, success: outcome?["success"]?.boolValue == true,
                       error: outcome?["error"]?.stringValue, email: outcome?["email"]?.stringValue)
                return
            }
            finish(store, success: false, error: "The sign-in timed out.", email: nil)
        }
    }

    private func finish(_ store: WorkspaceStore, success: Bool, error: String?, email: String?) {
        watch?.cancel(); watch = nil
        page = nil
        busySlug = nil; flowId = nil; flowState = nil
        Task { await store.refreshAll() }
        if success {
            alertTitle = "\(sourceName) is connected"
            alertMessage = email.map { "Signed in as \($0)." } ?? "You're signed in again."
        } else {
            alertTitle = "Couldn't reconnect \(sourceName)"
            alertMessage = error ?? "The sign-in didn't finish."
        }
        showAlert = true
    }

    /// The Safari sheet was closed. If the server already finished, the watcher reports it; otherwise give it a
    /// few seconds (the callback may still be landing), then end the flow.
    func sheetClosed(_ store: WorkspaceStore) {
        guard let fid = flowId else { return }
        Task {
            try? await Task.sleep(for: .seconds(6))
            guard flowId == fid else { return }                  // finished meanwhile
            watch?.cancel(); watch = nil
            if let state = flowState {
                _ = try? await store.invokeWithRetry("oauth:cancel", [.object(["flowId": .string(fid), "state": .string(state)])])
            }
            busySlug = nil; flowId = nil; flowState = nil
            await store.refreshAll()
        }
    }

    private func fail(_ msg: String) {
        alertTitle = "Couldn't start the sign-in"
        alertMessage = msg
        showAlert = true
    }
}

struct SafariSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let vc = SFSafariViewController(url: url)
        vc.dismissButtonStyle = .done
        return vc
    }
    func updateUIViewController(_ vc: SFSafariViewController, context: Context) {}
}
