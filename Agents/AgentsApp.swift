import SwiftUI
import WidgetKit
import BackgroundTasks

@main
struct AgentsApp: App {
    @UIApplicationDelegateAdaptor(AgentsAppDelegate.self) private var appDelegate
    @StateObject private var app = AppModel()
    @AppStorage("appearance") private var appearance = Appearance.system.rawValue
    @AppStorage("textSize") private var textSize = TextSize.system.rawValue
    @AppStorage("theme") private var theme = "default"

    init() {
        HardwareKeyboard.install()   // Dec 17 2026: no on-screen keyboard while the Magic Keyboard is attached
        #if targetEnvironment(simulator)
        if let v = ProcessInfo.processInfo.environment["AGENTS_BLANKTEST"] { BlankWindowTest.set(v == "1") }   // sim hook
        #endif
    }

    var body: some Scene {
        WindowGroup {
            if BlankWindowTest.isOn {
                // Nov 8 2026: resize diagnostic. Nothing of the app's UI, palette, Pencil or window code; just a plain
                // view in a stock WindowGroup scene. Switched in Settings > About or craftagents://blanktest?on=1|0.
                BlankWindowTestView()
                    .onOpenURL { BlankWindowTest.handle($0) }
            } else {
            RootView()
                .id(textSize)   // fonts are read once per render: rebuild everything when Text Size changes
                .environmentObject(app)
                .environmentObject(app.profiles)
                .overlay(alignment: .top) { InAppBannerView() }   // Nov 26 2026: in-app reply banner
                .modifier(PaletteProvider())
                .preferredColorScheme(Palette.forcedScheme(theme: theme) ?? Appearance(rawValue: appearance)?.scheme)
                .onOpenURL { if !BlankWindowTest.handle($0) { app.handle($0) } }
            }
        }
    }
}

struct AddServerRequest: Identifiable {
    let id = UUID()
    var link: ConnectionLink?
    var editing: ServerProfile?
}

@MainActor
final class AppModel: ObservableObject {
    let profiles = ProfileStore()
    @Published private(set) var store: WorkspaceStore? {
        didSet { if store != nil, let u = Self.pendingURL { Self.pendingURL = nil; DispatchQueue.main.async { self.handle(u) } } }
    }
    /// Nov 18 2026 (Spotlight / Siri App Shortcuts): the running app, and a link that arrived before a server was up.
    static weak var current: AppModel?
    static var pendingURL: URL?
    static func open(_ url: URL) {
        if let app = current, app.store != nil { app.handle(url) } else { pendingURL = url }
    }
    @Published var addServer: AddServerRequest?
    /// Dec 16 2026: craftagents://email?id=<gmail id> from an EA widget row. Shown as a sheet (EmailPreviewView).
    @Published var emailPreview: EmailPreviewRequest?
    @Published var showSettings = false
    private var stores: [UUID: WorkspaceStore] = [:]

    init() {
        defer { Self.current = self }
        #if targetEnvironment(simulator)
        // Simulator-only test hook: SIMCTL_CHILD_AGENTS_SEED_LINK=<connection link> seeds a profile.
        if profiles.profiles.isEmpty, let raw = ProcessInfo.processInfo.environment["AGENTS_SEED_LINK"],
           let l = ConnectionLink.parse(raw) {
            let prof = ServerProfile(name: l.name ?? "Server", url: l.url, workspaceId: l.workspaceId ?? "",
                                     allowSelfSigned: l.guessesSelfSigned, colorHex: profiles.nextColor())
            profiles.upsert(prof, token: l.token)
            profiles.activeId = prof.id
        }
        #endif
        activate(profiles.activeId)
        #if targetEnvironment(simulator)
        // Dec 17 2026: AGENTS_OPEN_URL=<craftagents link> runs it at launch (a widget tap on a cold app);
        // AGENTS_OPEN_URL2 runs a second one after AGENTS_OPEN_URL2_AFTER seconds (a tap while the app is open).
        do {
            let env = ProcessInfo.processInfo.environment
            for (key, after) in [("AGENTS_OPEN_URL", 0.3), ("AGENTS_OPEN_URL2", env["AGENTS_OPEN_URL2_AFTER"].flatMap(Double.init) ?? 20)] {
                if let raw = env[key], let u = URL(string: raw) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in self?.handle(u) }
                }
            }
        }
        // AGENTS_OPEN_SETTINGS=1|theme opens Settings (theme = straight to the theme page) (Nov 25 2026).
        if ProcessInfo.processInfo.environment["AGENTS_OPEN_SETTINGS"] != nil { showSettings = true }
        // AGENTS_OPEN_PAGES=1 opens Pages; AGENTS_OPEN_PAGE=<slug> also opens that page (Nov 14 2026).
        if ProcessInfo.processInfo.environment["AGENTS_OPEN_PAGES"] == "1" {
            store?.showingPages = true
            let env = ProcessInfo.processInfo.environment
            if let after = env["AGENTS_OPEN_PAGE_AFTER"].flatMap(Double.init) {   // like tapping a tile later
                let slug = env["AGENTS_OPEN_PAGE"], s = store
                DispatchQueue.main.asyncAfter(deadline: .now() + after) { s?.openPageSlug = slug }
            } else {
                store?.openPageSlug = env["AGENTS_OPEN_PAGE"]
            }
        }
        // AGENTS_WATCHRPC_TEST=1 (Nov 22 2026): answer the watch's list + history requests over this profile's RPC and
        // write the replies to Documents/watchrpc-test.json.
        if ProcessInfo.processInfo.environment["AGENTS_WATCHRPC_TEST"] == "1" {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                var out: [String: Any] = [:]
                let (s1, d1) = await WatchRPC.shared.handle(["m": "GET", "p": "/api/agent/list-lite?limit=3"])
                out["listStatus"] = s1; out["list"] = (try? JSONSerialization.jsonObject(with: d1)) ?? String(decoding: d1, as: UTF8.self)
                let sid = ((out["list"] as? [String: Any])?["sessions"] as? [[String: Any]])?.first?["id"] as? String ?? ""
                let hid = ProcessInfo.processInfo.environment["AGENTS_WATCHRPC_SESSION"] ?? sid
                let (s2, d2) = await WatchRPC.shared.handle(["m": "GET", "p": "/api/agent/history?id=\(hid)&limit=4&tools=1"])
                out["historyStatus"] = s2; out["historyBytes"] = d2.count; out["fittedBytes"] = WatchRelay.fit(d2).count
                out["history"] = (try? JSONSerialization.jsonObject(with: WatchRelay.fit(d2))) ?? String(decoding: d2, as: UTF8.self)
                let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("watchrpc-test.json")
                try? JSONSerialization.data(withJSONObject: out, options: .prettyPrinted).write(to: url)
            }
        }
        if let sid = ProcessInfo.processInfo.environment["AGENTS_OPEN_SESSION"] {
            store?.selectedSessionId = sid
            store?.phonePath = [sid]
            // AGENTS_SEND_TEXT: send a message from this client once it advertises the browser host, so the
            // server pins the session's browser here (SessionManager.setLastMessageClientId).
            if let text = ProcessInfo.processInfo.environment["AGENTS_SEND_TEXT"], let store {
                Task { @MainActor in
                    for _ in 0..<120 where !(store.browserHostActive && store.state.isConnected) {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                    }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    await store.chat(sid).send(text)
                }
            }
        }
        #endif
    }

    func activate(_ id: UUID?) {
        guard let id, let p = profiles.profiles.first(where: { $0.id == id }) else {
            store?.stop(); store = nil; return
        }
        if store?.profile.id == id, store?.connection != nil { return }
        store?.stop()
        profiles.activeId = id
        let s = stores[id] ?? WorkspaceStore(profile: p)
        s.onRecent = { [weak self] pid, list in self?.profiles.publishShared(recent: (pid, list)) }
        s.onShortcutsChanged = { AgentsAppShortcuts.updateAppShortcutParameters() }
        stores[id] = s
        store = s
        s.start()
        AgentsPush.reregister()   // Nov 26 2026: notifications follow the active server
    }

    /// After add/edit: rebuild that profile's store so it reconnects with the new URL/token.
    func saved(_ p: ServerProfile) {
        if store?.profile.id == p.id { store?.stop(); store = nil }
        stores[p.id] = nil
        activate(p.id)
    }

    func remove(_ id: UUID) {
        stores[id]?.stop()
        stores[id] = nil
        if store?.profile.id == id { store = nil }
        profiles.remove(id)
        activate(profiles.activeId)
    }

    /// craftagents://add?… opens Add Server prefilled; craftagents://session/<id> opens a session.
    func handle(_ url: URL) {
        // Nov 24 2026: the share sheet's mic (ShareDraft). Switch to its server, open or create the session,
        // fill the composer and start dictating.
        if url.host == "sharedraft" {
            guard let draft = ShareDraft.take() else { return }
            if store?.profile.id != draft.profileId, profiles.profiles.contains(where: { $0.id == draft.profileId }) {
                activate(draft.profileId)
            }
            guard let store else { return }
            Task { @MainActor in
                for _ in 0..<60 where !store.state.isConnected { try? await Task.sleep(for: .milliseconds(250)) }
                var sid = draft.target
                if sid == nil { sid = await store.createSession(projectId: draft.projectId) }
                guard let sid else { return }
                store.showingPages = false
                store.filter = .all
                store.search = ""
                store.incomingDraft = IncomingDraft(sessionId: sid, text: draft.text, uploads: draft.uploads)
                store.autoDictate = sid
                store.selectedSessionId = sid
                store.phonePath = [sid]
            }
            return
        }
        // Nov 13 2026 (widget buttons): craftagents://new starts a session; ?voice=1 opens it with dictation running.
        if url.host == "new", let store {
            let voice = url.query?.contains("voice=1") == true
            // Nov 18 2026: ?project=<id> starts it inside that project (Spotlight "New Session in <project>").
            let project = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "project" }?.value
            let viewing = store.selectedSessionId ?? store.phonePath.last   // Dec 8 2026: triage hint
            // Dec 8 2026 : the mic opens a share-sheet-style panel first; the session is picked (with triage's
            // suggestion) when she sends, not created up front.
            if voice {
                store.showingPages = false
                store.voiceCapture = VoiceCaptureRequest(projectId: project, viewing: viewing)
                return
            }
            Task { @MainActor in
                for _ in 0..<60 where !store.state.isConnected { try? await Task.sleep(for: .milliseconds(250)) }
                guard let id = await store.createSession(projectId: project) else { return }
                store.showingPages = false
                store.filter = project.map { .project($0) } ?? .all
                store.search = ""
                if voice { store.autoDictate = id }
                store.selectedSessionId = id
                store.phonePath = [id]
            }
            return
        }
        // Dec 16 2026: EA widget rows. craftagents://open?url=<link> hands the row's source (sms:, Gmail, Calendar,
        // craftdocs:, tracking page) to iOS; an Agents link inside it is handled here.
        if url.host == "email" {
            if let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value, !id.isEmpty {
                addServer = nil
                showSettings = false
                emailPreview = EmailPreviewRequest(gmailId: id)
            }
            return
        }
        if url.host == "open" {
            guard let s = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value,
                  let target = URL(string: s) else { return }
            if target.scheme == "craftagents" { handle(target); return }
            UIApplication.shared.open(target)
            return
        }
        // Nov 14 2026: craftagents://pages opens Pages; craftagents://page/<slug> opens one page.
        if url.host == "pages" || url.host == "page", let store {
            store.showingPages = true
            store.openPageSlug = url.host == "page" ? url.pathComponents.dropFirst().first : nil
            return
        }
        if url.host == "session", let sid = url.pathComponents.dropFirst().first, let store {
            // Dec 10 2026: the Executive Assistant widget's mic opens its chat with dictation running.
            if url.query?.contains("voice=1") == true { store.autoDictate = sid }
            // Dec 17 2026 (feedback: the widget should land on the message that raised the item):
            // ?message=<server message id> and/or ?at=<ms> scroll the chat there and flash it.
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let mid = q.first { $0.name == "message" }?.value.flatMap { $0.isEmpty ? nil : $0 }
            let at = q.first { $0.name == "at" }?.value.flatMap(Double.init)
            if mid != nil || at != nil {
                store.showingPages = false
                store.focusRequest = ChatFocusRequest(sessionId: sid, messageId: mid, at: at)
            }
            store.filter = .all
            store.selectedSessionId = sid
            store.phonePath = [sid]
            return
        }
        if let link = ConnectionLink.parse(url.absoluteString) { addServer = AddServerRequest(link: link) }
    }
}

struct RootView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.palette) private var p
    @Environment(\.scenePhase) private var phase
    @State private var wasBackground = false

    var body: some View {
        Group {
            if let store = app.store {
                WorkspaceRoot(store: store).id(store.profile.id)
                    .modifier(VoiceCaptureHost(store: store))
            } else {
                WelcomeView()
            }
        }
        // Nov 27 2026: on the Duo, run to the right edge and auto-hide the side strip .
        .ignoresSafeArea(.container, edges: UIDevice.current.userInterfaceIdiom == .phone ? .horizontal : [])
        .persistentSystemOverlays(.hidden)
        .statusBarHidden(UIDevice.current.userInterfaceIdiom == .phone)   // the Duo's side strip IS the status bar (wifi, battery)
        .tint(p.accentSolid)
        .background(p.paper.ignoresSafeArea())   // Nov 6 2026: the window's own black showed at the Duo's edges
        .onAppear { paintWindow() }
        .onChange(of: p.isDark) { _, _ in paintWindow() }
        .sheet(item: $app.addServer) { req in
            AddServerView(request: req).modifier(PaletteProvider())
        }
        .sheet(item: $app.emailPreview) { req in
            EmailPreviewView(request: req).modifier(PaletteProvider())
        }
        .sheet(isPresented: $app.showSettings) {
            SettingsView().modifier(PaletteProvider())
        }
        .onChange(of: phase) { _, new in
            if new == .background { wasBackground = true; app.store?.publishWidget(); WidgetCenter.shared.reloadAllTimelines(); AgentsAppDelegate.schedule() }
            if new == .active, wasBackground { wasBackground = false; app.store?.foregrounded() }
        }
    }
}

extension RootView {
    /// The app's own UIWindow only (never UITextEffectsWindow etc.: painting those blacked out another app, Oct 30 2026).
    func paintWindow() {
        let color = UIColor(p.paper)
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for w in scene.windows where type(of: w) == UIWindow.self { w.backgroundColor = color }
            // Nov 7 2026 (iPad mini split screen): SwiftUI derived a minimum window size from the column widths,
            // wider than half the mini, so iPadOS drew Agents at that size and shrank it (squeezed text, three
            // columns). A small minimum lets the window be its real size and fit(width:) fold the columns.
        }
    }
}

struct WorkspaceRoot: View {
    @ObservedObject var store: WorkspaceStore
    @EnvironmentObject private var app: AppModel
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.palette) private var p
    @State var columns: NavigationSplitViewVisibility = .all
    @State var autoFolded = false          // columns we hid ourselves because the window got narrow
    @State var lastWidth: CGFloat = 1200
    @State var fitted = false

    @State var rootWidth: CGFloat = 0
    /// Pages area (two columns: sidebar + Pages). A page open hides the sidebar so it gets the full width.
    @State var pageColumns: NavigationSplitViewVisibility = .all
    /// Nov 18 2026 (iPad mini 8 portrait, stuck with no session list twice): below 1000 pt the three-column split
    /// misbehaves (sidebar and list fight over one overlay, the binding drifts from what's shown). Narrow windows use
    /// two columns, list + chat, and the sidebar opens as a panel.
    @State var narrowColumns: NavigationSplitViewVisibility = .all
    @State var showSidebarPanel = false
    private var windowWidth: CGFloat { min(rootWidth > 0 ? rootWidth : 1200, Self.sceneWidth ?? .infinity) }
    private var narrowSplit: Bool { windowWidth < 1000 }

    /// Split layout only when the window really is wide (Nov 7 2026: in a scaled split-screen tile the size class
    /// stayed .regular, so it never fell back to the phone layout).
    private var wide: Bool { hSize == .regular && (rootWidth == 0 || rootWidth >= 600) }

    var body: some View {
        Group { layout }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in rootWidth = w }
    }

    @ViewBuilder private var layout: some View {
        if wide && store.showingPages {
            NavigationSplitView(columnVisibility: $pageColumns) {
                SidebarView(store: store, close: rootWidth < 1000 ? { withAnimation { pageColumns = .detailOnly } } : nil)
                    .navigationSplitViewColumnWidth(min: 0, ideal: 250, max: 300)
                    .toolbar(removing: .sidebarToggle)
            } detail: {
                PagesArea(store: store, toggleSidebar: {
                    withAnimation { pageColumns = pageColumns == .detailOnly ? .all : .detailOnly }
                })
            }
            .navigationSplitViewStyle(.balanced)
            .background(p.paper.ignoresSafeArea())
            // async: set during the first layout pass, the split view put its own default back (same as fit()).
            .onAppear { DispatchQueue.main.async { pageColumns = store.openPageSlug != nil || rootWidth < 1000 ? .detailOnly : .all } }
            .onChange(of: store.openPageSlug) { _, slug in
                DispatchQueue.main.async { withAnimation { pageColumns = slug != nil || rootWidth < 1000 ? .detailOnly : .all } }
            }
        } else if wide && narrowSplit {
            NavigationSplitView(columnVisibility: $narrowColumns) {
                SessionListView(store: store, compact: false) { showSidebarPanel = true }
                    .navigationSplitViewColumnWidth(min: 280, ideal: 330, max: 400)
                    .toolbar(removing: .sidebarToggle)
            } detail: {
                if let sid = store.selectedSessionId {
                    ChatWithBrowser(store: store, browser: store.browser, sessionId: sid,
                                    listVisible: narrowColumns != .detailOnly,
                                    toggleList: { setNarrow(narrowColumns == .detailOnly ? .all : .detailOnly) },
                                    hideList: { setNarrow(.detailOnly) })
                        .id(sid)
                } else {
                    EmptyDetail(store: store, showList: narrowColumns == .detailOnly ? { setNarrow(.all) } : nil)
                }
            }
            .navigationSplitViewStyle(.balanced)
            .background(p.paper.ignoresSafeArea())
            .onChange(of: store.selectedSessionId) { _, sid in
                if sid == nil, narrowColumns == .detailOnly { setNarrow(.all) }
            }
            .sheet(isPresented: $showSidebarPanel) {
                SidebarView(store: store, close: { showSidebarPanel = false })
                    .modifier(PaletteProvider())
                    .presentationDetents([.large])
            }
            .onChange(of: store.showingPages) { _, on in if on { showSidebarPanel = false } }
            // Nov 25 2026 : Settings is a sheet on the root, and iOS won't show it over this panel's sheet, so it
            // only appeared after she swiped the panel away. Close the panel; Settings then comes up by itself.
            .onChange(of: app.showSettings) { _, on in if on { showSidebarPanel = false } }
        } else if wide {
            NavigationSplitView(columnVisibility: $columns) {
                SidebarView(store: store, close: lastWidth < 1000 ? { closeSidebar() } : nil)
                    .navigationSplitViewColumnWidth(min: 0, ideal: 250, max: 300)
                    .toolbar(removing: .sidebarToggle)
            } content: {
                SessionListView(store: store, compact: false) {
                    withAnimation { columns = columns == .all ? .doubleColumn : .all }
                }
                    .navigationSplitViewColumnWidth(min: 0, ideal: 340, max: 420)
            } detail: {
                if let sid = store.selectedSessionId {
                    ChatWithBrowser(store: store, browser: store.browser, sessionId: sid,
                                    listVisible: columns != .detailOnly,
                                    toggleList: { withAnimation { columns = columns == .detailOnly ? .doubleColumn : .detailOnly } },
                                    hideList: { withAnimation { columns = .detailOnly } })
                        .id(sid)
                } else {
                    // Nov 18 2026: with no chat open there was no way back to a hidden list (iPad mini: stuck).
                    EmptyDetail(store: store, showList: columns == .detailOnly ? { withAnimation { columns = .doubleColumn } } : nil)
                }
            }
            .navigationSplitViewStyle(.balanced)
            .background(p.paper.ignoresSafeArea())
            // Nov 7 2026 (iPad mini M6 split screen): three columns at ~700 pt squeezed everything. Fold the
            // sidebar below 1000 pt and the session list too below 700 pt (iPad mini portrait is 744) (when a chat is open); open them
            // again when the window widens, unless the user moved them herself.
            // async: set during the first layout pass, the split view put its own default back (Nov 7 2026)
            // Nov 18 2026 (iPad mini 8 portrait, 756 pt): the split view's OWN width sometimes read 1158 (its landscape
            // size) mid-layout, so fit() flipped between "all three" and "fold", ending with every column hidden.
            // Fit to the window (rootWidth, measured outside the split view) instead.
            .onAppear { DispatchQueue.main.async { fit(width: rootWidth > 0 ? rootWidth : lastWidth) } }
            .onChange(of: rootWidth) { _, w in DispatchQueue.main.async { fit(width: w) } }
            .onChange(of: store.selectedSessionId) { _, sid in
                if sid == nil, columns == .detailOnly { withAnimation { columns = .doubleColumn } }   // never leave nothing to pick from
                if sid != nil, lastWidth < 700, columns != .detailOnly { withAnimation { columns = .detailOnly }; autoFolded = true }
            }
        } else {
            NavigationStack(path: $store.phonePath) {
                SessionListView(store: store, compact: true)
                    .navigationDestination(for: String.self) { sid in
                        ChatView(store: store, chat: store.chat(sid)).id(sid)
                            // Nov 27 2026 (Duo folded): run under the right-hand button column to the screen edge.
                            // Dec 14 2026 (Duo open, split screen: a blank strip down the left): the left side too.
                            .ignoresSafeArea(.container, edges: UIDevice.current.userInterfaceIdiom == .phone ? .horizontal : [])
                    }
            }
            .browserFullScreen(store.browser)
            .fullScreenCover(isPresented: $store.showingPages) {
                PagesArea(store: store, done: { store.showingPages = false; store.openPageSlug = nil })
                    .modifier(PaletteProvider())
            }
        }
    }
}

extension WorkspaceRoot {
    /// The window's real width (the scene), Nov 18 2026: layout reports can be the split view's landscape size.
    static var sceneWidth: CGFloat? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.coordinateSpace.bounds.width
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.coordinateSpace.bounds.width
    }

    /// Apply a column setting even when the binding already holds it (SwiftUI can show something else).
    fileprivate func setNarrow(_ v: NavigationSplitViewVisibility) {
        WindowDiag.report(splitWidth: windowWidth, columns: "narrow->\(v)")
        if narrowColumns == v { narrowColumns = v == .all ? .detailOnly : .all; DispatchQueue.main.async { withAnimation { narrowColumns = v } } }
        else { withAnimation { narrowColumns = v } }
    }

    fileprivate func fit(width reported: CGFloat) {
        let w = min(reported, Self.sceneWidth ?? reported)
        if abs(w - lastWidth) > 20 { WindowDiag.report(splitWidth: w, columns: "\(columns)") }
        lastWidth = w
        let want: NavigationSplitViewVisibility =
            w < 700 && store.selectedSessionId != nil ? .detailOnly : (w < 1000 ? .doubleColumn : .all)
        if want == .all {
            if autoFolded { withAnimation { columns = .all }; autoFolded = false }
        } else if !fitted || rank(want) < rank(columns) {
            // First layout: SwiftUI can already report .doubleColumn while still SHOWING all three (iPad portrait,
            // Nov 7 2026), so setting the same value again changes nothing. Bounce through .all to make it apply.
            if !fitted && columns == want { columns = .all; DispatchQueue.main.async { columns = want } }
            else { withAnimation { columns = want } }
            autoFolded = true
        }
        fitted = true
    }
    /// Nov 13 2026: hide the sidebar in a narrow (portrait) window. If the binding already says it's hidden (the
    /// sidebar was swiped out and SwiftUI never told us), bounce through .all so the split view really applies it.
    fileprivate func closeSidebar() {
        let want: NavigationSplitViewVisibility =
            lastWidth < 700 && store.selectedSessionId != nil ? .detailOnly : .doubleColumn
        if columns == want { columns = .all; DispatchQueue.main.async { withAnimation { columns = want } } }
        else { withAnimation { columns = want } }
        autoFolded = true
    }
    private func rank(_ v: NavigationSplitViewVisibility) -> Int {
        v == .detailOnly ? 0 : v == .doubleColumn ? 1 : 2
    }
}

struct EmptyDetail: View {
    @ObservedObject var store: WorkspaceStore
    var showList: (() -> Void)? = nil
    @Environment(\.palette) private var p

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: ts(34), weight: .light))
                .foregroundStyle(p.textTertiary)
            Text("No session selected")
                .font(.system(size: ts(15), weight: .semibold))
                .foregroundStyle(p.text)
            Text("Pick a session from the list, or start a new one.")
                .font(Fonts.labelSm)
                .foregroundStyle(p.textTertiary)
            if let showList {
                Button(action: showList) { Label("Show Sessions", systemImage: "sidebar.left") }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(p.paper.ignoresSafeArea())
    }
}

/// Nov 7 2026: what size Agents' window really is (iPad mini split screen kept three squeezed columns).
/// Shown in Settings > About, and sent once per resize to the dashboard log on the Mini (the home server only).
enum WindowDiag {
    static var summary: String {
        guard let sc = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return "?" }
        let w = sc.coordinateSpace.bounds.size, scr = sc.screen.bounds.size
        let size = sc.traitCollection.horizontalSizeClass == .regular ? "regular" : "compact"
        let m = sc.sizeRestrictions?.minimumSize ?? .zero
        return "\(Int(w.width))×\(Int(w.height)) of \(Int(scr.width))×\(Int(scr.height)), \(size), min \(Int(m.width))×\(Int(m.height))"
    }

    static func report(splitWidth: CGFloat, columns: String) {
        guard UserDefaults.standard.bool(forKey: "diag.ownerMini") else { return }
        var c = URLComponents(string: Home.dashboard + "/api/agents-diag")!
        c.queryItems = [URLQueryItem(name: "m", value: "split=\(Int(splitWidth)) win=\(summary) cols=\(columns)")]
        URLSession.shared.dataTask(with: c.url!).resume()
    }
}

// MARK: - Window minimum (Nov 7 2026, Fable's second opinion)
// iPadOS 26+ scales a window into a split-screen tile when the tile is narrower than the scene's minimum. SwiftUI kept
// publishing the split view's column minimums (~756 pt) as that minimum. Set ours from a scene delegate, where it
// sticks, and put it back every time the geometry changes.

final class AgentsAppDelegate: NSObject, UIApplicationDelegate {
    static let refreshId = "com.example.Agents.refresh"

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Nov 21 2026: the Apple Watch app reaches the Mini through this phone (no Tailscale on the watch).
        WatchRelay.shared.start()
        // Nov 26 2026: agent-reply notifications moved here from the earlier app (AgentsPush.swift).
        AgentsPush.start(application, delegate: self)
        // Nov 13 2026: background refresh keeps the widget's list fresh (the widget can't fetch it itself).
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshId, using: nil) { task in
            Self.schedule()
            let work = Task { @MainActor in
                let ok = await WidgetRefresh.run()
                if ok { WidgetCenter.shared.reloadAllTimelines() }
                task.setTaskCompleted(success: ok)
            }
            task.expirationHandler = { work.cancel() }
        }
        return true
    }

    static func schedule() {
        let r = BGAppRefreshTaskRequest(identifier: refreshId)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let c = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowApplication, !BlankWindowTest.isOn { c.delegateClass = AgentsSceneDelegate.self }
        return c
    }
}

final class AgentsSceneDelegate: NSObject, UIWindowSceneDelegate {
    static let minimum = CGSize(width: 320, height: 400)

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        (scene as? UIWindowScene)?.sizeRestrictions?.minimumSize = Self.minimum
    }

    func windowScene(_ windowScene: UIWindowScene, didUpdate previousCoordinateSpace: UICoordinateSpace,
                     interfaceOrientation previousInterfaceOrientation: UIInterfaceOrientation,
                     traitCollection previousTraitCollection: UITraitCollection) {
        windowScene.sizeRestrictions?.minimumSize = Self.minimum
    }
}


// MARK: - Email view (Dec 16 2026)
// the user reads mail in Spark on the Duo. Spark has no link that opens one specific message (its readdle-spark://bl=
// links are opaque tokens only Spark makes), and the Gmail web link lands on the inbox. So an email row on the EA
// widget opens the message here: sender, subject, date and text from the Mini (GET /api/ea/email?id=), with
// Open in Spark and Open in Gmail.

struct EmailPreviewRequest: Identifiable {
    let id = UUID()
    var gmailId: String
}

private struct EmailPreviewData: Decodable {
    var from: String?
    var subject: String?
    var date: String?
    var text: String?
    var gmailURL: String?
    var error: String?
}

struct EmailPreviewView: View {
    let request: EmailPreviewRequest
    @Environment(\.palette) private var p
    @Environment(\.dismiss) private var dismiss
    @State private var mail: EmailPreviewData?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let m = mail {
                        Text(m.subject ?? "(no subject)").font(.title3.weight(.semibold)).foregroundStyle(p.text)
                            .fixedSize(horizontal: false, vertical: true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(sender(m.from)).font(.subheadline.weight(.semibold)).foregroundStyle(p.text)
                            if let d = m.date, !d.isEmpty {
                                Text(prettyDate(d)).font(.footnote).foregroundStyle(p.textSecondary)
                            }
                        }
                        buttons(m)
                        Rectangle().fill(p.fgBase.opacity(0.08)).frame(height: 1)
                        Text(m.text ?? "").font(.body).foregroundStyle(p.text).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if failed {
                        Text("Couldn't load this email from the Mini.").font(.body).foregroundStyle(p.textSecondary)
                        buttons(EmailPreviewData(gmailURL: "https://mail.google.com/mail/u/0/#all/\(request.gmailId)"))
                    } else {
                        HStack { Spacer(); ProgressView(); Spacer() }.padding(.top, 40)
                    }
                }
                .padding(20)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(p.paper.ignoresSafeArea())
            .navigationTitle("Email")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task { await load() }
    }

    private func buttons(_ m: EmailPreviewData) -> some View {
        HStack(spacing: 10) {
            Button { open("readdle-spark://") } label: {
                Label("Open in Spark", systemImage: "paperplane").font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).frame(height: 34)
                    .foregroundStyle(p.onAccent).background(Capsule().fill(p.accentSolid))
            }
            Button { open(m.gmailURL ?? "https://mail.google.com/mail/u/0/#all/\(request.gmailId)") } label: {
                Label("Open in Gmail", systemImage: "envelope").font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).frame(height: 34)
                    .foregroundStyle(p.accentText).background(Capsule().fill(p.accentSolid.opacity(0.12)))
            }
        }
        .buttonStyle(.plain)
    }

    private func open(_ s: String) {
        if let u = URL(string: s) { UIApplication.shared.open(u) }
    }

    private func sender(_ f: String?) -> String {
        guard let f, !f.isEmpty else { return "" }
        if let r = f.range(of: " <") { return String(f[..<r.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
        return f
    }

    private func prettyDate(_ s: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z"] {
            f.dateFormat = fmt
            let core = s.replacingOccurrences(of: #"\s*\(.*\)$"#, with: "", options: .regularExpression)
            if let d = f.date(from: core) { return d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()) }
        }
        return s
    }

    private func load() async {
        let id = request.gmailId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? request.gmailId
        guard let url = URL(string: Home.dashboard + "/api/ea/email?id=" + id) else { failed = true; return }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let (d, r) = try? await URLSession(configuration: .ephemeral).data(for: req),
           (r as? HTTPURLResponse)?.statusCode == 200,
           let m = try? JSONDecoder().decode(EmailPreviewData.self, from: d), m.error == nil {
            mail = m
        } else {
            failed = true
        }
    }
}
