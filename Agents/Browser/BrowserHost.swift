import Foundation
import SwiftUI
import UIKit
import WebKit

// MARK: - Browser host (the agent's browser tool, opened on this device)
// Port of the Mac's remote browser bridge (craft-agents-oss 0.10+):
//  - the client advertises `client:browser:invoke` in its handshake (server-core transport/capabilities.ts);
//  - the server's RemoteBrowserPaneManager sends one request per IBrowserPaneManager call:
//    `{ v: 1, method, args, sessionId, workspaceId }` (transport/browser-capability.ts);
//  - the Mac answers in BrowserPaneManager.dispatchCapability (apps/electron/src/main/browser-pane-manager.ts:2689),
//    which is what `handle(_:)` below mirrors, method by method, including the ownership checks;
//  - the server routes a session's browser to the client that sent its last message
//    (SessionManager.setLastMessageClientId), so panes only appear for sessions driven from this device.
// Panes live here, on the WorkspaceStore, not in a view: the agent keeps working while the user is elsewhere.
// There is no client-to-server browser event in the protocol: state changes stay local (Mac: the toolbar).

@MainActor
final class BrowserHost: ObservableObject {
    static let capability = "client:browser:invoke"

    @Published private(set) var panes: [BrowserPane] = []
    /// Phone: the pane shown full screen.
    @Published var presentedPaneId: String?
    private var counter = 0
    private let parking = ParkingLot()

    func pane(_ id: String) -> BrowserPane? { panes.first { $0.id == id } }

    /// The pane the UI shows for a session: bound first, then last owned (Mac getBoundForSession).
    func pane(forSession sid: String) -> BrowserPane? {
        panes.last { $0.boundSessionId == sid } ?? panes.last { $0.ownerSessionId == sid }
    }

    func destroyAll() {
        for p in panes { p.teardown() }
        panes.removeAll()
        presentedPaneId = nil
    }

    // MARK: Dispatcher (dispatchCapability)

    func handle(_ args: [JSONValue]) async throws -> JSONValue {
        guard let req = args.first, req["v"]?.doubleValue == 1 else {
            throw WireError(code: "HANDLER_ERROR", message: "Unsupported browser capability request shape (v=\(args.first?["v"].map { "\($0)" } ?? "undefined")).")
        }
        let method = req["method"]?.stringValue ?? ""
        let a = req["args"]?.arrayValue ?? []
        let sid = req["sessionId"]?.stringValue ?? ""
        let ws = req["workspaceId"]?.stringValue ?? ""
        func arg(_ i: Int) -> JSONValue { i < a.count ? a[i] : .null }
        func owned() throws -> BrowserPane {
            let id = arg(0).stringValue ?? ""
            guard let p = pane(id) else { throw WireError(code: "BROWSER_INSTANCE_NOT_OWNED", message: "Browser instance \"\(id)\" not found.") }
            guard p.workspaceId == ws, p.boundSessionId == sid || p.ownerSessionId == sid else {
                throw WireError(code: "BROWSER_INSTANCE_NOT_OWNED", message: "Browser instance \"\(id)\" is not owned by this session.")
            }
            return p
        }

        switch method {
        // Session-scoped
        case "createForSession":
            let show = arg(1)["show"]?.boolValue ?? false
            return .string(createForSession(sid, ws, show: show).id)
        case "getOrCreateForSession":
            return .string(createForSession(sid, ws, show: false).id)
        case "focusBoundForSession":
            let p = createForSession(sid, ws, show: true)
            surface(p)
            return .string(p.id)
        case "destroyForSession":
            for p in panes where p.boundSessionId == sid && p.workspaceId == ws { destroy(p) }
            return .null
        case "clearVisualsForSession":
            for p in panes where p.boundSessionId == sid && p.workspaceId == ws { p.agentControl = nil }
            return .null
        case "unbindAllForSession":
            for p in panes where p.boundSessionId == sid && p.workspaceId == ws {
                p.boundSessionId = nil
                p.ownerType = "manual"
                p.ownerSessionId = p.ownerSessionId ?? sid
            }
            return .null
        case "setAgentControl":
            // Mac: the first window bound to the session gets the overlay.
            if let p = panes.first(where: { $0.boundSessionId == sid && $0.workspaceId == ws }) {
                p.agentControl = .init(displayName: arg(1)["displayName"]?.stringValue, intent: arg(1)["intent"]?.stringValue)
            }
            return .null
        case "clearAgentControl":
            for p in panes where p.boundSessionId == sid && p.workspaceId == ws { p.agentControl = nil }
            return .null

        // Instance id (+ optional session id)
        case "clearAgentControlForInstance":
            let p = try owned()
            if let other = p.boundSessionId, other != sid {
                return ["released": false, "reason": .string("Browser window \"\(p.id)\" is locked to session \(other).")]
            }
            guard p.agentControl != nil else { return ["released": false, "reason": "No active agent overlay on the target window."] }
            p.agentControl = nil
            return ["released": true]
        case "getInstance":
            let p = try owned()
            return ["ownerType": .string(p.ownerType), "ownerSessionId": p.ownerSessionId.map(JSONValue.string) ?? .null,
                    "isVisible": .bool(p.isVisible), "title": .string(p.title), "currentUrl": .string(p.url)]
        case "listInstances":
            return .array(panes.filter { $0.workspaceId == ws && ($0.boundSessionId == sid || $0.ownerSessionId == sid) }.map(\.info))
        case "bindSession":
            let p = try owned()
            p.boundSessionId = sid; p.ownerType = "session"; p.ownerSessionId = sid
            return .null
        case "focus":
            surface(try owned())
            return .null
        case "hide":
            let p = try owned()
            p.userClosed = true
            if presentedPaneId == p.id { presentedPaneId = nil }
            return .null
        case "destroyInstance":
            destroy(try owned())
            return .null

        // Navigation
        case "navigate":
            let p = try owned()
            surface(p)
            return try await p.navigate(arg(1).stringValue ?? "")
        case "goBack":
            let p = try owned(); if p.webView.canGoBack { p.webView.goBack() }
            return .null
        case "goForward":
            let p = try owned(); if p.webView.canGoForward { p.webView.goForward() }
            return .null

        // Interaction
        case "getAccessibilitySnapshot":
            return try await owned().accessibilitySnapshot()
        case "clickElement":
            return try await owned().clickElement(arg(1).stringValue ?? "", options: arg(2))
        case "clickAtCoordinates":
            let p = try owned()
            try await p.recordAction("browser_click_at") { _ = try await p.run("return JSON.stringify(H.clickAt(x, y))", ["x": arg(1).doubleValue ?? 0, "y": arg(2).doubleValue ?? 0]) }
            return .null
        case "drag":
            let p = try owned()
            let n = (1...4).map { arg($0).doubleValue ?? 0 }
            try await p.recordAction("browser_drag") {
                _ = try await p.run("return JSON.stringify(await H.drag(x1, y1, x2, y2))", ["x1": n[0], "y1": n[1], "x2": n[2], "y2": n[3]])
            }
            return .null
        case "fillElement":
            return try await owned().fill(arg(1).stringValue ?? "", arg(2).stringValue ?? "")
        case "typeText":
            let p = try owned()
            try await p.recordAction("browser_type") { _ = try await p.run("return JSON.stringify(H.insertText(text))", ["text": arg(1).stringValue ?? ""]) }
            return .null
        case "selectOption":
            return try await owned().select(arg(1).stringValue ?? "", arg(2).stringValue ?? "")
        case "sendKey":
            let p = try owned()
            guard let key = arg(1)["key"]?.stringValue?.trimmingCharacters(in: .whitespaces), !key.isEmpty else {
                throw WireError(code: "HANDLER_ERROR", message: "browser_key requires key")
            }
            let mods = arg(1)["modifiers"]?.arrayValue?.compactMap(\.stringValue) ?? []
            _ = try await p.run("return JSON.stringify(H.pressKey(key, mods))", ["key": key, "mods": mods])
            return .null
        case "scroll":
            let p = try owned()
            let amount = arg(2).doubleValue ?? 500
            let dir = arg(1).stringValue ?? "down"
            let dx = dir == "left" ? -amount : dir == "right" ? amount : 0
            let dy = dir == "up" ? -amount : dir == "down" ? amount : 0
            _ = try await p.run("window.scrollBy(dx, dy); return 'true'", ["dx": dx, "dy": dy])
            return .null
        case "waitFor":
            return try await owned().waitFor(arg(1))
        case "evaluate":
            return try await owned().evaluate(arg(1).stringValue ?? "")

        // Clipboard (the Mac uses the page's navigator.clipboard, i.e. the system clipboard)
        case "setClipboard":
            _ = try owned()
            UIPasteboard.general.string = arg(1).stringValue ?? ""
            return .null
        case "getClipboard":
            _ = try owned()
            return .string(UIPasteboard.general.string ?? "")

        // Capture / introspection
        case "screenshot":
            return try await owned().screenshot(arg(1))
        case "screenshotRegion":
            return try await owned().screenshotRegion(arg(1))
        case "getConsoleLogs":
            return owned_consoleLogs(try owned(), arg(1))
        case "getNetworkLogs":
            return owned_networkLogs(try owned(), arg(1))
        case "windowResize":
            // A pane is as big as the screen it is on; report the viewport it has.
            let v = try await owned().run("return JSON.stringify(H.viewport())")
            return ["width": v["width"] ?? 0, "height": v["height"] ?? 0]
        case "getDownloads":
            _ = try owned()
            return []
        case "uploadFile":
            throw WireError(code: "BROWSER_REMOTE_UPLOAD_NOT_SUPPORTED",
                            message: "File upload from a remote agent is not supported yet. Ask the user to attach the file to the session.")
        case "detectSecurityChallenge":
            let id = arg(0).stringValue ?? ""
            guard let p = pane(id) else { return BrowserPane.noChallenge }
            _ = try owned()
            let verdict = try await p.detectSecurityChallenge()
            if verdict["detected"]?.boolValue == true { surface(p) }
            return verdict
        default:
            throw WireError(code: "HANDLER_ERROR", message: "Unknown browser capability method: \(method)")
        }
    }

    // MARK: Lifecycle

    /// Mac createForSession: reuse the session's window, else a fresh one. Remote callers never adopt
    /// another session's window. Unlike the Mac, a window the session left (`unbindAllForSession` makes it
    /// "manual") is re-bound on its next turn instead of opening another WKWebView on the phone.
    private func createForSession(_ sid: String, _ ws: String, show: Bool) -> BrowserPane {
        if let p = panes.last(where: { $0.workspaceId == ws && ($0.boundSessionId == sid || $0.ownerSessionId == sid) }) {
            p.boundSessionId = sid; p.ownerType = "session"; p.ownerSessionId = sid
            if show { surface(p) }
            return p
        }
        counter += 1
        let p = BrowserPane(id: "browser-\(counter)", workspaceId: ws, sessionId: sid, parking: parking)
        panes.append(p)
        surface(p)
        #if targetEnvironment(simulator)
        // Simulator-only test hook: AGENTS_OPEN_BROWSER=1 opens new panes full screen on the phone.
        if ProcessInfo.processInfo.environment["AGENTS_OPEN_BROWSER"] == "1" { presentedPaneId = p.id }
        #endif
        return p
    }

    /// Bring the pane forward: iPad side pane reopens, the phone card shows again.
    func surface(_ p: BrowserPane) {
        p.userClosed = false
        p.surfacedAt = Date()
    }

    private func destroy(_ p: BrowserPane) {
        p.teardown()
        panes.removeAll { $0 === p }
        if presentedPaneId == p.id { presentedPaneId = nil }
    }

    private func owned_consoleLogs(_ p: BrowserPane, _ o: JSONValue) -> JSONValue {
        let level = o["level"]?.stringValue ?? "all"
        let limit = max(1, min(500, Int(o["limit"]?.doubleValue ?? 50)))
        let list = level == "all" ? p.consoleLogs : p.consoleLogs.filter { $0["level"]?.stringValue == level }
        return .array(Array(list.suffix(limit)))
    }

    private func owned_networkLogs(_ p: BrowserPane, _ o: JSONValue) -> JSONValue {
        let status = o["status"]?.stringValue ?? "all"
        let limit = max(1, min(500, Int(o["limit"]?.doubleValue ?? 50)))
        let method = o["method"]?.stringValue?.uppercased()
        let type = o["resourceType"]?.stringValue?.lowercased()
        let list = p.networkLogs.filter { e in
            if let method, e["method"]?.stringValue != method { return false }
            if let type, e["resourceType"]?.stringValue?.lowercased() != type { return false }
            let s = Int(e["status"]?.doubleValue ?? 0)
            switch status {
            case "failed": return e["ok"]?.boolValue != true
            case "2xx": return (200..<300).contains(s)
            case "3xx": return (300..<400).contains(s)
            case "4xx": return (400..<500).contains(s)
            case "5xx": return (500..<600).contains(s)
            default: return true
            }
        }
        return .array(Array(list.suffix(limit)))
    }
}

// MARK: - Parking lot
// WebKit only renders, snapshots and runs timers at full speed for a web view in a window. A pane nobody is
// looking at waits here: full-size, behind the app's root view, untouchable.

@MainActor
final class ParkingLot {
    private let container: UIView = {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        return v
    }()

    func park(_ web: WKWebView) {
        guard let window = Self.window else { web.removeFromSuperview(); return }
        if container.superview !== window {
            container.frame = window.bounds
            window.insertSubview(container, at: 0)
        }
        if web.superview !== container {
            web.removeFromSuperview()
            web.frame = container.bounds
            web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(web)
        }
    }

    static var window: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
    }
}

// MARK: - Pane

@MainActor
final class BrowserPane: NSObject, ObservableObject, Identifiable {
    struct AgentControl: Equatable { var displayName: String?; var intent: String? }

    let id: String
    let workspaceId: String
    var ownerSessionId: String?
    var boundSessionId: String?
    var ownerType = "session"

    @Published var url = ""
    @Published var title = ""
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    /// Mac `agentControl`: set while the agent is acting (setAgentControl), cleared between turns.
    @Published var agentControl: AgentControl?
    /// Local only ("Take over"): the protocol has no takeover signal, so this just unblocks touches.
    @Published var userControl = false
    /// The user closed the iPad side pane or dismissed the card; the next create/focus/navigate reopens it.
    @Published var userClosed = false
    @Published var surfacedAt = Date()
    /// On screen (Mac `isVisible`: the window is shown).
    @Published var isVisible = false

    var blocksUser: Bool { agentControl != nil && !userControl }

    let webView: WKWebView
    private let parking: ParkingLot
    private var observers: [NSKeyValueObservation] = []
    private var nextRef = 0
    var consoleLogs: [JSONValue] = []
    var networkLogs: [JSONValue] = []
    private var inflight = 0
    private var lastNetworkActivity = Date()
    private var lastAction: (tool: String, ref: String?, status: String, timestamp: Double, geometry: JSONValue?)?
    private var loadWaiter: (nav: WKNavigation?, aborted: Bool, cont: CheckedContinuation<Void, Error>)?
    private var navWaiters: [CheckedContinuation<Void, Never>] = []

    init(id: String, workspaceId: String, sessionId: String, parking: ParkingLot) {
        self.id = id
        self.workspaceId = workspaceId
        self.ownerSessionId = sessionId
        self.boundSessionId = sessionId
        self.parking = parking
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        // Ask for desktop sites, like the Mac app's browser (Nov 6 2026: the NAS served its stripped-down
        // mobile DSM to the phone user agent).
        config.defaultWebpagePreferences.preferredContentMode = .desktop
        config.userContentController.addUserScript(WKUserScript(source: BrowserJS.hooks, injectionTime: .atDocumentStart,
                                                                forMainFrameOnly: true, in: .page))
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        super.init()
        config.userContentController.add(MessageProxy(self), contentWorld: .page, name: "craftAgents")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        #if DEBUG
        if #available(iOS 16.4, *) { webView.isInspectable = true }
        #endif
        observers = [
            webView.observe(\.url, options: [.new]) { [weak self] w, _ in Task { @MainActor in self?.syncState(urlChanged: true) } },
            webView.observe(\.title, options: [.new]) { [weak self] _, _ in Task { @MainActor in self?.syncState() } },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in Task { @MainActor in self?.syncState() } },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in Task { @MainActor in self?.syncState() } },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in Task { @MainActor in self?.syncState() } },
        ]
        parking.park(webView)
    }

    func teardown() {
        observers.removeAll()
        webView.stopLoading()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.removeFromSuperview()
        loadWaiter?.cont.resume(throwing: WireError(code: "BROWSER_INSTANCE_NOT_OWNED", message: "Browser instance \"\(id)\" was closed."))
        loadWaiter = nil
        navWaiters.forEach { $0.resume() }
        navWaiters.removeAll()
    }

    /// Back behind the app when no view shows the pane.
    func park() { parking.park(webView) }

    private func syncState(urlChanged: Bool = false) {
        let newURL = webView.url?.absoluteString ?? ""
        if urlChanged, newURL != url { navWaiters.forEach { $0.resume() }; navWaiters.removeAll() }
        url = newURL
        title = webView.title ?? ""
        isLoading = webView.isLoading
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if isLoading { lastNetworkActivity = Date() }
    }

    var host: String { URL(string: url)?.host ?? "" }

    /// BrowserInstanceInfo (shared/protocol/dto.ts:872).
    var info: JSONValue {
        ["id": .string(id), "url": .string(url), "title": .string(title), "favicon": .null, "isLoading": .bool(isLoading),
         "canGoBack": .bool(canGoBack), "canGoForward": .bool(canGoForward),
         "boundSessionId": boundSessionId.map(JSONValue.string) ?? .null, "ownerType": .string(ownerType),
         "ownerSessionId": ownerSessionId.map(JSONValue.string) ?? .null, "isVisible": .bool(isVisible),
         "agentControlActive": .bool(agentControl != nil), "themeColor": .null, "workspaceId": .string(workspaceId)]
    }

    // MARK: JavaScript

    /// Runs `body` after the host library (`H`) in an isolated world; bodies return JSON strings.
    func run(_ body: String, _ args: [String: Any] = [:]) async throws -> JSONValue {
        try await callJS(BrowserJS.lib + "\n" + body, args, world: .defaultClient)
    }

    private func callJS(_ body: String, _ args: [String: Any], world: WKContentWorld) async throws -> JSONValue {
        let raw: Any? = try await withCheckedThrowingContinuation { c in
            webView.callAsyncJavaScript(body, arguments: args, in: nil, in: world) { result in
                switch result {
                case .success(let v): c.resume(returning: v)
                case .failure(let e): c.resume(throwing: WireError(code: "HANDLER_ERROR", message: Self.jsMessage(e)))
                }
            }
        }
        if let s = raw as? String { return JSONValue.parse(Data(s.utf8)) ?? .string(s) }
        if let raw, !(raw is NSNull) { return JSONValue(any: raw) }
        return .null
    }

    private static func jsMessage(_ e: Error) -> String {
        let ns = e as NSError
        if let m = ns.userInfo["WKJavaScriptExceptionMessage"] as? String {
            return m.hasPrefix("Error: ") ? String(m.dropFirst(7)) : m
        }
        return ns.localizedDescription
    }

    func recordAction(_ tool: String, ref: String? = nil, _ f: () async throws -> Void) async throws {
        do {
            try await f()
            lastAction = (tool, ref, "succeeded", Date().timeIntervalSince1970 * 1000, nil)
        } catch {
            lastAction = (tool, ref, "failed", Date().timeIntervalSince1970 * 1000, nil)
            throw error
        }
    }

    // MARK: Navigation (BrowserPaneManager.navigate, :809)

    func navigate(_ raw: String) async throws -> JSONValue {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasScheme = s.range(of: "^[a-z][a-z0-9+.-]*://", options: [.regularExpression, .caseInsensitive]) != nil
        if !hasScheme && !s.hasPrefix("about:") {
            let looksLikeHost = s.range(of: #"^(localhost|\d{1,3}(?:\.\d{1,3}){3}|[\w-]+(?:\.[\w-]+)+)(?::\d+)?(?:/|$)"#,
                                        options: [.regularExpression, .caseInsensitive]) != nil
            s = looksLikeHost ? "https://\(s)"
                : "https://duckduckgo.com/?q=\(s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s)"
        }
        guard let target = URL(string: s) else { throw WireError(code: "HANDLER_ERROR", message: "Invalid URL: \(raw)") }
        loadWaiter?.cont.resume(throwing: WireError(code: "HANDLER_ERROR", message: "Navigation superseded"))
        loadWaiter = nil
        let timeout: TimeInterval = 30
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let nav = webView.load(URLRequest(url: target))
            loadWaiter = (nav, false, c)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, let w = self.loadWaiter, w.nav === nav else { return }
                self.loadWaiter = nil
                w.cont.resume(throwing: WireError(code: "HANDLER_ERROR", message: "Navigation to \"\(s)\" timed out after \(Int(timeout))s"))
            }
        }
        syncState()
        return ["url": .string(url), "title": .string(title)]
    }

    private func finishLoad(_ nav: WKNavigation?, error: Error?) {
        guard let w = loadWaiter else { return }
        let ours = w.nav === nav
        if let error {
            let ns = error as NSError
            // A redirect by script cancels the first load (-999); wait for whichever load finishes next.
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { if ours { loadWaiter?.aborted = true }; return }
            // "Frame load interrupted": a download or content WebKit won't show. The load is over.
            if ns.domain == WKError.errorDomain || ns.domain == "WebKitErrorDomain", ns.code == 102 { loadWaiter = nil; w.cont.resume(); return }
            guard ours else { return }
            loadWaiter = nil
            w.cont.resume(throwing: WireError(code: "HANDLER_ERROR", message: "\(ns.localizedDescription) (\(webView.url?.absoluteString ?? ""))"))
            return
        }
        if ours || w.aborted { loadWaiter = nil; w.cont.resume() }
    }

    private func waitForNavigation(timeoutMs: Double) async throws {
        let ok: Bool = await withTaskGroup(of: Bool.self) { g in
            g.addTask { @MainActor in await withCheckedContinuation { c in self.navWaiters.append(c) }; return true }
            g.addTask { try? await Task.sleep(nanoseconds: UInt64(timeoutMs * 1_000_000)); return false }
            let first = await g.next() ?? false
            g.cancelAll()
            if !first { self.navWaiters.forEach { $0.resume() }; self.navWaiters.removeAll() }
            return first
        }
        if !ok { throw WireError(code: "HANDLER_ERROR", message: "navigation timeout") }
    }

    // MARK: Interaction

    func accessibilitySnapshot() async throws -> JSONValue {
        let r = try await run("return JSON.stringify(H.snapshot(base))", ["base": nextRef])
        if let n = r["nextRef"]?.doubleValue { nextRef = Int(n) }
        return ["url": .string(webView.url?.absoluteString ?? url), "title": .string(webView.title ?? title), "nodes": r["nodes"] ?? []]
    }

    /// BrowserPaneManager.clickElement (:1015): click, then the optional wait. Returns BrowserClickResult.
    func clickElement(_ ref: String, options: JSONValue) async throws -> JSONValue {
        let r: JSONValue
        do {
            r = try await run("return JSON.stringify(await H.click(ref))", ["ref": ref])
        } catch {
            lastAction = ("browser_click", ref, "failed", Date().timeIntervalSince1970 * 1000, nil)
            throw error
        }
        lastAction = ("browser_click", ref, "succeeded", Date().timeIntervalSince1970 * 1000, Self.geometry(of: r))
        let waitFor = options["waitFor"]?.stringValue ?? "none"
        let timeoutMs = max(100, options["timeoutMs"]?.doubleValue ?? 10_000)
        if waitFor == "navigation" {
            do { try await waitForNavigation(timeoutMs: timeoutMs) } catch {
                throw WireError(code: "HANDLER_ERROR", message: "Click navigation wait timed out after \(Int(timeoutMs))ms (no navigation event observed). "
                    + "Tip: retry with \"click \(ref)\" (no navigation wait), then use \"wait url <pattern>\" or \"wait network-idle\".")
            }
        } else if waitFor == "network-idle" {
            _ = try await self.waitFor(["kind": "network-idle", "timeoutMs": options["timeoutMs"] ?? .null])
        }
        var out: [String: JSONValue] = ["via": r["via"] ?? "script"]
        if let note = r["note"], !note.isNull { out["note"] = note }
        return .object(out)
    }

    func fill(_ ref: String, _ value: String) async throws -> JSONValue {
        do {
            let r = try await run("return JSON.stringify(await H.fill(ref, value))", ["ref": ref, "value": value])
            lastAction = ("browser_fill", ref, "succeeded", Date().timeIntervalSince1970 * 1000, Self.geometry(of: r))
        } catch {
            lastAction = ("browser_fill", ref, "failed", Date().timeIntervalSince1970 * 1000, nil)
            throw error
        }
        return .null
    }

    func select(_ ref: String, _ value: String) async throws -> JSONValue {
        do {
            let r = try await run("return JSON.stringify(await H.select(ref, value))", ["ref": ref, "value": value])
            lastAction = ("browser_select", ref, "succeeded", Date().timeIntervalSince1970 * 1000, Self.geometry(of: r))
        } catch {
            lastAction = ("browser_select", ref, "failed", Date().timeIntervalSince1970 * 1000, nil)
            throw error
        }
        return .null
    }

    private static func geometry(of r: JSONValue) -> JSONValue {
        var g: [String: JSONValue] = [:]
        for k in ["ref", "role", "name", "box", "clickPoint"] { if let v = r[k], !v.isNull { g[k] = v } }
        return .object(g)
    }

    /// BrowserPaneManager.waitFor (:1698).
    func waitFor(_ args: JSONValue) async throws -> JSONValue {
        let kind = args["kind"]?.stringValue ?? ""
        let timeoutMs = max(100, args["timeoutMs"]?.doubleValue ?? 10_000)
        let pollMs = max(25, args["pollMs"]?.doubleValue ?? 100)
        let idleMs = max(100, args["idleMs"]?.doubleValue ?? 700)
        let value = args["value"]?.stringValue?.trimmingCharacters(in: .whitespaces) ?? ""
        let started = Date()
        func until(_ detail: String, _ check: () async -> Bool) async throws -> JSONValue {
            while Date().timeIntervalSince(started) * 1000 <= timeoutMs {
                if await check() {
                    return ["ok": true, "kind": .string(kind), "elapsedMs": .number((Date().timeIntervalSince(started) * 1000).rounded()), "detail": .string(detail)]
                }
                try await Task.sleep(nanoseconds: UInt64(pollMs * 1_000_000))
            }
            throw WireError(code: "HANDLER_ERROR", message: "Wait timed out after \(Int(timeoutMs))ms (\(kind))")
        }
        switch kind {
        case "selector":
            guard !value.isEmpty else { throw WireError(code: "HANDLER_ERROR", message: "browser_wait selector requires value") }
            return try await until("selector matched: \(value)") {
                (try? await run("return JSON.stringify(!!document.querySelector(s))", ["s": value]))?.boolValue == true
            }
        case "text":
            guard !value.isEmpty else { throw WireError(code: "HANDLER_ERROR", message: "browser_wait text requires value") }
            return try await until("text found: \(value)") {
                (try? await run("return JSON.stringify(!!(document.body && document.body.innerText && document.body.innerText.includes(t)))", ["t": value]))?.boolValue == true
            }
        case "url":
            guard !value.isEmpty else { throw WireError(code: "HANDLER_ERROR", message: "browser_wait url requires value") }
            return try await until("url matched: \(value)") { url.contains(value) }
        case "network-idle":
            return try await until("network idle for \(Int(idleMs))ms") {
                !webView.isLoading && inflight <= 0 && Date().timeIntervalSince(lastNetworkActivity) * 1000 >= idleMs
            }
        default:
            throw WireError(code: "HANDLER_ERROR", message: "Unknown wait kind: \(kind)")
        }
    }

    /// Mac: webContents.executeJavaScript(expression), awaited. An expression is wrapped and awaited
    /// (no eval, so page CSP doesn't block it); statements fall back to evaluateJavaScript.
    func evaluate(_ expression: String) async throws -> JSONValue {
        let wrapped = "const __v = await (\n\(expression)\n);\nif (__v === undefined) return null;\ntry { return JSON.stringify(__v) } catch { return JSON.stringify(String(__v)) }"
        do {
            let r = try await callJS(wrapped, [:], world: .page)
            return r
        } catch let e as WireError where e.message.contains("SyntaxError") || e.message.contains("Unexpected") {
            let raw: Any? = try await withCheckedThrowingContinuation { c in
                webView.evaluateJavaScript(expression, in: nil, in: .page) { result in
                    switch result {
                    case .success(let v): c.resume(returning: v)
                    case .failure(let err): c.resume(throwing: WireError(code: "HANDLER_ERROR", message: Self.jsMessage(err)))
                    }
                }
            }
            return raw.map(JSONValue.init(any:)) ?? .null
        }
    }

    // MARK: Screenshots (BrowserPaneManager.screenshot, :1137)

    func screenshot(_ o: JSONValue) async throws -> JSONValue {
        let annotate = o["annotate"]?.boolValue == true
        let agent = annotate || o["mode"]?.stringValue == "agent"
        let format = o["format"]?.stringValue == "jpeg" ? "jpeg" : "png"
        let quality = o["jpegQuality"]?.doubleValue ?? 80
        if !agent {
            let data = try await capture(rect: nil, format: format, quality: quality)
            return Self.wire(data, format, metadata: o["includeMetadata"]?.boolValue == true ? ["mode": "raw"] : nil)
        }
        var warnings: [JSONValue] = []
        var refs = o["refs"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if annotate {
            do { refs = try await accessibilitySnapshot()["nodes"]?.arrayValue?.compactMap { $0["ref"]?.stringValue } ?? [] }
            catch { warnings.append(.string("Accessibility snapshot for annotation failed: \(error.localizedDescription)")); refs = [] }
        }
        var geometries: [JSONValue] = []
        for ref in refs {
            do { geometries.append(try await run("return JSON.stringify(H.geometry(ref))", ["ref": ref])) }
            catch { if !annotate { warnings.append(.string("Could not resolve ref \(ref): \(error.localizedDescription)")) } }
        }
        let viewport = try await run("return JSON.stringify(H.viewport())")
        if annotate {
            let vw = viewport["width"]?.doubleValue ?? 0, vh = viewport["height"]?.doubleValue ?? 0
            let onScreen = geometries.filter { g in
                let x = g["box"]?["x"]?.doubleValue ?? 0, y = g["box"]?["y"]?.doubleValue ?? 0
                let w = g["box"]?["width"]?.doubleValue ?? 0, h = g["box"]?["height"]?.doubleValue ?? 0
                return w > 0 && h > 0 && x < vw && y < vh && x + w > 0 && y + h > 0
            }
            if onScreen.count > 100 { warnings.append(.string("Annotation capped at 100 of \(onScreen.count) on-screen elements")) }
            geometries = Array(onScreen.prefix(100))
        }
        if o["includeLastAction"]?.boolValue == true, let g = lastAction?.geometry { geometries.append(g) }
        let metadataText = lastAction.map { "\($0.tool) \u{2022} \($0.status) \u{2022} \(Self.iso($0.timestamp))" }
            ?? "browser_screenshot \u{2022} \(Self.iso(Date().timeIntervalSince1970 * 1000))"
        var partial = false
        if !geometries.isEmpty || o["includeMetadata"]?.boolValue == true {
            do {
                _ = try await run("return JSON.stringify(H.renderOverlay(p))", ["p": JSONValue.object([
                    "geometries": .array(geometries), "includeMetadata": .bool(o["includeMetadata"]?.boolValue == true),
                    "metadataText": .string(metadataText), "includeClickPoints": true]).anyValue])
            } catch {
                partial = true
                warnings.append(.string("Annotation overlay failed: \(error.localizedDescription)"))
            }
        }
        defer { Task { _ = try? await self.run("return JSON.stringify(H.clearOverlay())") } }
        let data = try await capture(rect: nil, format: format, quality: quality)
        var meta: [String: JSONValue] = [
            "mode": "agent", "viewport": viewport,
            "targets": .array(geometries.map { g in .object(["ref": g["ref"] ?? .null, "role": g["role"] ?? .null, "name": g["name"] ?? .null,
                                                           "box": g["box"] ?? .null, "clickPoint": g["clickPoint"] ?? .null]) }),
            "annotationPartial": .bool(partial),
        ]
        if let a = lastAction {
            meta["action"] = ["tool": .string(a.tool), "ref": a.ref.map(JSONValue.string) ?? .null, "status": .string(a.status), "timestamp": .number(a.timestamp)]
        }
        if !warnings.isEmpty { meta["warnings"] = .array(warnings) }
        return Self.wire(data, format, metadata: .object(meta))
    }

    func screenshotRegion(_ t: JSONValue) async throws -> JSONValue {
        let coords = ["x", "y", "width", "height"].allSatisfy { t[$0]?.doubleValue != nil }
        let ref = t["ref"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let selector = t["selector"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let modes = [coords, ref != nil, selector != nil].filter { $0 }.count
        if modes == 0 { throw WireError(code: "HANDLER_ERROR", message: "Region screenshot requires either coordinates, ref, or selector") }
        if modes > 1 { throw WireError(code: "HANDLER_ERROR", message: "Region screenshot target is ambiguous. Provide only one of coordinates, ref, or selector") }
        var box: (x: Double, y: Double, w: Double, h: Double)
        if let ref {
            let g = try await run("return JSON.stringify(H.geometry(ref))", ["ref": ref])["box"]
            box = (g?["x"]?.doubleValue ?? 0, g?["y"]?.doubleValue ?? 0, g?["width"]?.doubleValue ?? 0, g?["height"]?.doubleValue ?? 0)
        } else if let selector {
            let g = try await run("return JSON.stringify(H.selectorGeometry(s))", ["s": selector])["box"]
            box = (g?["x"]?.doubleValue ?? 0, g?["y"]?.doubleValue ?? 0, g?["width"]?.doubleValue ?? 0, g?["height"]?.doubleValue ?? 0)
        } else {
            box = (t["x"]!.doubleValue!, t["y"]!.doubleValue!, t["width"]!.doubleValue!, t["height"]!.doubleValue!)
        }
        let pad = max(0, t["padding"]?.doubleValue ?? 0)
        box = (box.x - pad, box.y - pad, box.w + pad * 2, box.h + pad * 2)
        let viewport = try await run("return JSON.stringify(H.viewport())")
        let vw = viewport["width"]?.doubleValue ?? 0, vh = viewport["height"]?.doubleValue ?? 0
        let cx = max(0, floor(box.x)), cy = max(0, floor(box.y))
        let maxW = max(0, floor(vw - cx)), maxH = max(0, floor(vh - cy))
        let cw = min(max(1, floor(box.w)), maxW), ch = min(max(1, floor(box.h)), maxH)
        if maxW <= 0 || maxH <= 0 || cw <= 0 || ch <= 0 {
            throw WireError(code: "HANDLER_ERROR", message: "Resolved screenshot region is outside the current viewport")
        }
        let format = t["format"]?.stringValue == "jpeg" ? "jpeg" : "png"
        let data = try await capture(rect: CGRect(x: cx, y: cy, width: cw, height: ch), format: format, quality: t["jpegQuality"]?.doubleValue ?? 80)
        return Self.wire(data, format, metadata: [
            "mode": "raw", "viewport": viewport,
            "region": ["x": .number(cx), "y": .number(cy), "width": .number(cw), "height": .number(ch)],
            "targetMode": .string(ref != nil ? "ref" : selector != nil ? "selector" : "coords"),
        ])
    }

    /// Captures in CSS pixels (the Mac downscales from device pixels so image coordinates match click-at).
    /// `rect` is in CSS pixels; the web view may show the page zoomed (desktop sites on a phone).
    private func capture(rect: CGRect?, format: String, quality: Double) async throws -> Data {
        let viewport = try await run("return JSON.stringify(H.viewport())")
        let vw = viewport["width"]?.doubleValue ?? Double(webView.bounds.width)
        let vh = viewport["height"]?.doubleValue ?? Double(webView.bounds.height)
        let scale = vw > 0 ? Double(webView.bounds.width) / vw : 1
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true
        if let rect {
            config.rect = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
        }
        let image: UIImage = try await withCheckedThrowingContinuation { c in
            webView.takeSnapshot(with: config) { img, err in
                if let img { c.resume(returning: img) }
                else { c.resume(throwing: WireError(code: "HANDLER_ERROR", message: "screenshot failed: \(err?.localizedDescription ?? "no image")")) }
            }
        }
        let size = rect.map { CGSize(width: $0.width, height: $0.height) } ?? CGSize(width: vw, height: vh)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        let out = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        let data = format == "jpeg" ? out.jpegData(compressionQuality: max(0, min(1, quality / 100))) : out.pngData()
        guard let data, !data.isEmpty else { throw WireError(code: "HANDLER_ERROR", message: "screenshot failed: empty image") }
        return data
    }

    /// ScreenshotResultWire: imageBytes is a Uint8Array, which the codec carries as {__craftRpcType: "u8", base64}.
    private static func wire(_ data: Data, _ format: String, metadata: JSONValue?) -> JSONValue {
        var o: [String: JSONValue] = ["imageFormat": .string(format),
                                      "imageBytes": ["__craftRpcType": "u8", "base64": .string(data.base64EncodedString())]]
        if let metadata { o["metadata"] = metadata }
        return .object(o)
    }

    private static func iso(_ ms: Double) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: ms / 1000))
    }

    // MARK: Security challenge (BrowserPaneManager.detectSecurityChallenge, :1848)

    static let noChallenge: JSONValue = ["detected": false, "provider": "none", "signals": [], "suspected": false]

    func detectSecurityChallenge() async throws -> JSONValue {
        let first = await checkChallenge()
        guard first["detected"]?.boolValue == true else { return first }
        try await Task.sleep(nanoseconds: 750_000_000)
        return await checkChallenge()
    }

    private func checkChallenge() async -> JSONValue {
        let startURL = url
        var facts: [String: JSONValue] = ["url": .string(startURL), "loading": .bool(webView.isLoading), "urlChanged": false, "page": .null, "ax": .null]
        if !webView.isLoading {
            if let page = try? await run("return JSON.stringify(H.challengeFacts())") {
                facts["page"] = page
                if let nodes = try? await accessibilitySnapshot()["nodes"]?.arrayValue {
                    let actionable: Set<String> = ["button", "link", "textbox", "searchbox", "combobox", "checkbox", "radio", "switch",
                                                   "menuitem", "menuitemcheckbox", "menuitemradio", "tab", "option", "slider", "spinbutton", "listbox"]
                    let n = nodes.filter { actionable.contains($0["role"]?.stringValue?.lowercased() ?? "") && $0["disabled"]?.boolValue != true }.count
                    facts["ax"] = ["nodes": .number(Double(nodes.count)), "actionable": .number(Double(n))]
                }
            }
            facts["urlChanged"] = .bool(url != startURL)
        }
        return (try? await run("return JSON.stringify(H.classifyChallenge(f))", ["f": JSONValue.object(facts).anyValue])) ?? Self.noChallenge
    }

    // MARK: Page messages

    fileprivate func received(_ body: Any) {
        guard let m = body as? [String: Any] else { return }
        let now = Date().timeIntervalSince1970 * 1000
        switch m["t"] as? String {
        case "console":
            consoleLogs.append(["timestamp": .number(now), "level": .string(m["level"] as? String ?? "log"), "message": .string(m["message"] as? String ?? "")])
            if consoleLogs.count > 500 { consoleLogs.removeFirst(consoleLogs.count - 500) }
        case "net":
            lastNetworkActivity = Date()
            if m["phase"] as? String == "start" { inflight += 1; return }
            inflight = max(0, inflight - 1)
            addNetwork(method: m["method"] as? String ?? "GET", url: m["url"] as? String ?? "",
                       status: (m["status"] as? NSNumber)?.intValue ?? 0, type: m["type"] as? String ?? "fetch", ok: (m["ok"] as? Bool) ?? false)
        default: break
        }
    }

    private func addNetwork(method: String, url: String, status: Int, type: String, ok: Bool) {
        networkLogs.append(["timestamp": .number(Date().timeIntervalSince1970 * 1000), "method": .string(method), "url": .string(url),
                            "status": .number(Double(status)), "resourceType": .string(type), "ok": .bool(ok)])
        if networkLogs.count > 500 { networkLogs.removeFirst(networkLogs.count - 500) }
    }
}

extension BrowserPane: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        lastNetworkActivity = Date()
        syncState()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // Mac scopeLogsToCommittedPage: a new document starts fresh logs and in-flight counts.
        inflight = 0
        consoleLogs.removeAll()
        navWaiters.forEach { $0.resume() }
        navWaiters.removeAll()
        syncState()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncState()
        finishLoad(navigation, error: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        syncState()
        finishLoad(navigation, error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        syncState()
        finishLoad(navigation, error: error)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let r = navigationResponse.response as? HTTPURLResponse {
            addNetwork(method: "GET", url: r.url?.absoluteString ?? "", status: r.statusCode, type: "document", ok: r.statusCode < 400)
        }
        decisionHandler(.allow)
    }

    /// Popups (window.open, target=_blank) open in the same pane.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }

    // Dialogs must not hang the agent: alerts close, confirms accept, prompts take their default.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) { completionHandler() }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) { completionHandler(true) }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) { completionHandler(defaultText) }
}

/// WKUserContentController retains its handlers; this breaks the cycle with the pane.
private final class MessageProxy: NSObject, WKScriptMessageHandler {
    weak var pane: BrowserPane?
    init(_ pane: BrowserPane) { self.pane = pane }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body
        MainActor.assumeIsolated { pane?.received(body) }
    }
}
