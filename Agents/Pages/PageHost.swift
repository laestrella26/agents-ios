import Foundation
import UIKit
import WebKit

// MARK: - Page host (Mac: components/pages/PageFrame.tsx + shared/page-bridge.ts)
// Renders the EXACT content string pages:createLease returned (the lease is bound to its digest) in a WKWebView
// and speaks craft-pages/v1 with it:
//   host → page  init { page, nonce, snapshot, grants } · data { snapshot } (live only) · action-result · grants
//   page → host  ready · action · action-cancel · open-url · grant-request
// Pages post to window.parent, which in a top-level web view is the page's own window. The listener that forwards
// those messages to Swift runs in an ISOLATED content world, so page script can neither call the native handler
// directly nor tamper with the user-activation tracking (the Mac gets the same from an opaque-origin iframe).
// Every privileged message must echo the lease nonce; the server's PageActionBroker re-checks lease, nonce, replay
// and grant on its own, so this is the first gate, not the only one.

@MainActor
final class PageHost: NSObject, ObservableObject {
    static let protocolName = "craft-pages/v1"
    static let world = WKContentWorld.world(name: "craftPagesHost")

    let slug: String
    private weak var store: WorkspaceStore?
    /// Thumbnail renders: no actions, no prompts, no links.
    let offscreen: Bool

    @Published private(set) var loading = true
    @Published private(set) var error: String?
    /// Grant request waiting for the user's answer (the approval sheet).
    @Published var pendingRequest: [GrantRequestEntry]?
    @Published private(set) var issuing = false
    @Published private(set) var grants: [PageGrant] = []
    /// Bumped whenever a fresh web view replaces the old one (content changed), so SwiftUI swaps it in.
    @Published private(set) var generation = 0

    private(set) var webView: WKWebView
    private var lease: PageLease?
    private var kind = "static"
    private var snapshot: JSONValue = .null
    private var denied: Set<String> = []
    private var locallyIssued: Set<String> = []
    private var limiter = PageActionLimiter()
    private var loadedDigest: String?
    private var dataStamp: Double = 0
    var onFinishedRender: (() -> Void)?

    struct GrantRequestEntry: Identifiable {
        let key: String
        let description: String?
        let action: JSONValue
        var id: String { key + PageDescriptor.signature(action) }
    }

    init(slug: String, store: WorkspaceStore, offscreen: Bool = false) {
        self.slug = slug
        self.store = store
        self.offscreen = offscreen
        webView = WKWebView(frame: .zero)
        super.init()
    }

    deinit {
        // Lease release needs the main actor; the view's onDisappear normally does it first.
    }

    // MARK: Load

    func load() async {
        guard let store else { return }
        loading = true
        error = nil
        let info = store.page(slug)
        kind = info?.kind ?? "static"
        do {
            let newLease = try await store.createPageLease(slug)
            async let data = store.pageData(slug)
            snapshot = await data
            if let old = lease { store.releasePageLease(old.leaseId) }
            lease = newLease
            loadedDigest = newLease.contentDigest
            dataStamp = info.map { max($0.lastRefreshAt ?? 0, $0.updatedAt) } ?? 0
            denied = []
            locallyIssued = []
            grants = usableConfigGrants(info)
            makeWebView()
            webView.loadHTMLString(newLease.content, baseURL: nil)
        } catch {
            loading = false
            self.error = (error as? WireError)?.message ?? error.localizedDescription
        }
    }

    func close() {
        for id in limiter.inFlight.keys { store?.cancelPageAction(id) }
        if let l = lease { store?.releasePageLease(l.leaseId) }
        lease = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.stopLoading()
    }

    private func makeWebView() {
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()          // no cookies or storage carried between pages
        config.defaultWebpagePreferences.allowsContentJavaScript = kind != "static"
        config.allowsInlineMediaPlayback = true
        let ucc = WKUserContentController()
        // Pages are written for the Mac's iframe and rarely declare a viewport; without one iOS lays them out 980 pt
        // wide and shrinks them (Nov 14 2026, Duo). Add a device-width viewport unless the page brings its own.
        ucc.addUserScript(WKUserScript(source: Self.viewportScript, injectionTime: .atDocumentEnd,
                                       forMainFrameOnly: true, in: Self.world))
        if kind != "static" {
            ucc.addUserScript(WKUserScript(source: Self.bridgeScript, injectionTime: .atDocumentStart,
                                           forMainFrameOnly: true, in: Self.world))
            ucc.add(WeakHandler(self), contentWorld: Self.world, name: "craftPages")
        }
        config.userContentController = ucc
        let wv = WKWebView(frame: webView.frame, configuration: config)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.isOpaque = true
        wv.backgroundColor = .white                         // the page's own canvas, as on the Mac
        wv.scrollView.backgroundColor = .white
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.allowsLinkPreview = false
        #if DEBUG
        if #available(iOS 16.4, *) { wv.isInspectable = true }
        #endif
        webView = wv
        generation += 1
    }

    private static let viewportScript = """
    (() => {
      if (document.querySelector('meta[name="viewport"]')) return;
      const m = document.createElement('meta');
      m.name = 'viewport';
      m.content = 'width=device-width, initial-scale=1';
      (document.head || document.documentElement).appendChild(m);
    })();
    """

    /// Runs in the isolated world: forwards page → host bridge messages with whether a real gesture is active.
    private static let bridgeScript = """
    (() => {
      const P = 'craft-pages/v1';
      const IN = new Set(['ready', 'action', 'action-cancel', 'open-url', 'grant-request']);
      let lastGesture = 0;
      for (const t of ['pointerdown', 'pointerup', 'touchend', 'click', 'keydown']) {
        window.addEventListener(t, (e) => { if (e.isTrusted) lastGesture = Date.now(); }, true);
      }
      window.addEventListener('message', (e) => {
        const m = e.data;
        if (!m || typeof m !== 'object' || m.protocol !== P || !IN.has(m.type)) return;
        let json;
        try { json = JSON.stringify(m); } catch (_) { return; }
        if (!json || json.length > 262144) return;
        // Only real (isTrusted) touches/keys count. Not navigator.userActivation: native evaluateJavaScript calls
        // (our own init/data posts) count as gestures in WebKit, which would let a page act without a tap.
        const activated = Date.now() - lastGesture < 5000;
        window.webkit.messageHandlers.craftPages.postMessage({ json, activated });
      });
    })();
    """

    // MARK: Updates from the page list (pages:changed)

    /// Called whenever the store's copy of this page changes.
    func pageChanged(_ info: PageInfo?) {
        guard let info, lease != nil else { return }
        if let d = info.contentDigest, d != loadedDigest {
            Task { await load() }           // agent rewrote the page: re-lease and remount with the new content
            return
        }
        reconcileGrants(info)
        let stamp = max(info.lastRefreshAt ?? 0, info.updatedAt)
        if stamp > dataStamp {
            dataStamp = stamp
            Task {
                guard let store else { return }
                let s = await store.pageData(slug)
                snapshot = s
                if kind == "live" { post(["type": .string("data"), "payload": .object(["snapshot": s])]) }
            }
        }
    }

    private func usableConfigGrants(_ info: PageInfo?) -> [PageGrant] {
        (info?.grants ?? []).filter { $0.usable(digest: lease?.contentDigest) }
    }

    private func reconcileGrants(_ info: PageInfo) {
        let fromConfig = usableConfigGrants(info)
        let configIds = Set(fromConfig.map(\.id))
        locallyIssued.subtract(configIds)
        let pendingLocal = grants.filter { locallyIssued.contains($0.id) }
        let next = fromConfig + pendingLocal
        if Set(next.map(\.id)) != Set(grants.map(\.id)) { postGrants(next) }
    }

    // MARK: Host → page

    private func post(_ message: [String: JSONValue]) {
        guard !offscreen || message["type"]?.stringValue == "init" || message["type"]?.stringValue == "data" else { return }
        var m = message
        m["protocol"] = .string(Self.protocolName)
        guard let data = try? JSONEncoder().encode(JSONValue.object(m)), let json = String(data: data, encoding: .utf8) else { return }
        webView.evaluateJavaScript("window.postMessage(\(json), '*');", in: nil, in: .page) { _ in }
    }

    private func postInit() {
        guard let lease else { return }
        post(["type": .string("init"), "payload": .object([
            "page": .object(["slug": .string(slug), "kind": .string(kind)]),
            "nonce": .string(lease.nonce),
            "snapshot": snapshot,
            "grants": .array(grants.map(\.summary)),
        ])])
    }

    private func postGrants(_ next: [PageGrant]) {
        grants = next
        post(["type": .string("grants"), "payload": .object(["grants": .array(next.map(\.summary))])])
    }

    private func postResult(_ result: JSONValue) {
        post(["type": .string("action-result"), "payload": .object(["result": result])])
    }

    private func reject(_ requestId: String, _ error: String) {
        postResult(.object(["requestId": .string(requestId), "ok": .bool(false), "error": .string(error), "durationMs": .number(0)]))
    }

    // MARK: Page → host

    fileprivate func receive(json: String, activated: Bool) {
        guard !offscreen, let lease, let data = json.data(using: .utf8), let m = JSONValue.parse(data),
              m["protocol"]?.stringValue == Self.protocolName, let type = m["type"]?.stringValue else { return }
        let nonceOK = m["nonce"]?.stringValue == lease.nonce
        switch type {
        case "ready":
            postInit()
        case "action":
            handleAction(m, activated: activated, nonceOK: nonceOK)
        case "action-cancel":
            if nonceOK, let id = m["requestId"]?.stringValue { store?.cancelPageAction(id) }
        case "open-url":
            guard nonceOK, activated, let s = m["url"]?.stringValue, s.count <= 2048, let url = URL(string: s),
                  url.scheme == "http" || url.scheme == "https" else { return }
            UIApplication.shared.open(url)
        case "grant-request":
            guard nonceOK else { return }
            handleGrantRequest(m)
        default:
            break
        }
    }

    private func handleAction(_ m: JSONValue, activated: Bool, nonceOK: Bool) {
        guard let requestId = m["requestId"]?.stringValue, requestId.count <= 128 else { return }
        guard nonceOK, let lease else { reject(requestId, "nonce-mismatch: request nonce does not match the render lease"); return }
        guard let grantId = m["grantId"]?.stringValue, let invocation = m["invocation"], invocation.objectValue != nil else {
            reject(requestId, "invalid-request"); return
        }
        // page-bridge.ts isMutatingInvocation: only api GET is read-only.
        let mutating = !(invocation["kind"]?.stringValue == "api" && invocation["method"]?.stringValue == "GET")
        if mutating && !activated { reject(requestId, "user-activation-required: mutating actions need a fresh user gesture"); return }
        if let limited = limiter.canStart(mutating: mutating) { reject(requestId, "\(limited): too many page actions in flight"); return }
        limiter.start(requestId, mutating: mutating)
        let request: JSONValue = .object([
            "requestId": .string(requestId), "pageSlug": .string(slug), "leaseId": .string(lease.leaseId),
            "nonce": .string(lease.nonce), "grantId": .string(grantId), "invocation": invocation,
        ])
        Task {
            defer { limiter.finish(requestId) }
            guard let store else { return }
            do {
                let result = try await store.executePageAction(request)
                postResult(result)
                if result["error"]?.stringValue?.contains("re-mount the page") == true { await load() }
            } catch {
                reject(requestId, (error as? WireError)?.message ?? "Action failed")
            }
        }
    }

    private func handleGrantRequest(_ m: JSONValue) {
        let entries: [GrantRequestEntry] = (m["requests"]?.arrayValue ?? []).prefix(8).compactMap { r in
            guard let key = r["key"]?.stringValue, let action = r["action"], action["kind"]?.stringValue != nil else { return nil }
            return GrantRequestEntry(key: key, description: r["description"]?.stringValue.map { String($0.prefix(500)) }, action: action)
        }
        let remaining = entries.filter { e in
            !grants.contains { $0.action == e.action || PageDescriptor.signature($0.action) == PageDescriptor.signature(e.action) }
                && !denied.contains(PageDescriptor.signature(e.action))
        }
        if remaining.isEmpty || pendingRequest != nil { postGrants(grants); return }
        pendingRequest = remaining
    }

    func approvePending() async {
        guard let pending = pendingRequest, let store else { return }
        issuing = true
        var issued: [PageGrant] = []
        var failure: String?
        for entry in pending {
            do {
                let g = try await store.issuePageGrant(slug, action: entry.action, description: entry.description)
                issued.append(g)
                locallyIssued.insert(g.id)
            } catch {
                failure = (error as? WireError)?.message ?? error.localizedDescription
                break
            }
        }
        postGrants(grants + issued)
        pendingRequest = nil
        issuing = false
        if let failure { self.error = "Couldn't approve: \(failure)" }
    }

    func denyPending() {
        for e in pendingRequest ?? [] { denied.insert(PageDescriptor.signature(e.action)) }
        pendingRequest = nil
        postGrants(grants)
    }
}

// MARK: - Navigation: the page renders once; nothing navigates it away (the Mac's sandbox can't navigate either)

extension PageHost: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let scheme = action.request.url?.scheme?.lowercased() ?? "about"
        let ok = ["about", "data", "blob"].contains(scheme)
        decisionHandler(ok ? .allow : .cancel)
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            loading = false
            postInit()
            onFinishedRender?()
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in await load() }
    }

    nonisolated func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                             for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil   // target=_blank / window.open: ignored, pages use open-url
    }
}

/// WKUserContentController retains its handlers; this keeps it from retaining the host.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var host: PageHost?
    init(_ host: PageHost) { self.host = host }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
              let json = body["json"] as? String else { return }
        let activated = body["activated"] as? Bool ?? false
        MainActor.assumeIsolated { host?.receive(json: json, activated: activated) }
    }
}
