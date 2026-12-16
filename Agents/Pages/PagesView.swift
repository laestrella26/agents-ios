import SwiftUI
import WebKit

// MARK: - Pages (Nov 14 2026, Picked mockup A "Mac Mirror")
// Mac: components/pages/PagesHome.tsx (tile grid) + PageView.tsx (one page, full width, slim bar).
// iPad: the sidebar's Pages row swaps sessions for this area; opening a page hides the sidebar so it gets the whole
// width. iPhone: a Pages button on the session list opens it full screen.

struct PagesArea: View {
    @ObservedObject var store: WorkspaceStore
    /// iPad: hides/shows the sidebar column. nil on iPhone.
    var toggleSidebar: (() -> Void)? = nil
    /// iPhone: closes the full-screen Pages cover.
    var done: (() -> Void)? = nil
    @Environment(\.palette) private var p

    private var path: Binding<[String]> {
        Binding(get: { store.openPageSlug.map { [$0] } ?? [] },
                set: { store.openPageSlug = $0.last })
    }

    var body: some View {
        NavigationStack(path: path) {
            PagesHome(store: store, toggleSidebar: toggleSidebar, done: done)
                .navigationDestination(for: String.self) { slug in
                    PageScreen(store: store, slug: slug).id(slug)
                }
        }
    }
}

struct PagesHome: View {
    @ObservedObject var store: WorkspaceStore
    var toggleSidebar: (() -> Void)?
    var done: (() -> Void)?
    @Environment(\.palette) private var p

    var body: some View {
        ScrollView {
            if store.pages.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: ts(34), weight: .light))
                        .foregroundStyle(p.textTertiary)
                    Text(store.state.isConnected ? "No pages yet" : "Not connected")
                        .font(.system(size: ts(15), weight: .semibold)).foregroundStyle(p.text)
                    Text("Ask an agent to make one: a dashboard, a tracker, a report.")
                        .font(Fonts.labelSm).foregroundStyle(p.textTertiary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 120)
                .padding(.horizontal, 30)
                .frame(maxWidth: .infinity)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 230, maximum: 420), spacing: 14)], spacing: 14) {
                    ForEach(store.pages) { page in
                        Button { store.openPageSlug = page.slug } label: { PageTile(store: store, page: page) }
                            .buttonStyle(.plain)
                            .disabled(!page.hasContent)
                    }
                }
                .padding(16)
            }
        }
        .background(p.paper.ignoresSafeArea())
        .navigationTitle("Pages")
        .navigationBarTitleDisplayMode(done != nil ? .large : .inline)
        .refreshable { await store.refreshPages() }
        .toolbar {
            if let toggleSidebar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: toggleSidebar) { Image(systemName: "sidebar.left") }
                        .keyboardShortcut("b", modifiers: .command)
                        .accessibilityLabel("Toggle Sidebar")
                }
            }
            if let done {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: done) }
            }
        }
        .task { await store.refreshPages() }
    }
}

struct PageTile: View {
    @ObservedObject var store: WorkspaceStore
    let page: PageInfo
    @Environment(\.palette) private var p
    @State private var thumb: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Color.white
                if let thumb {
                    // Pin the page's top edge: the header is the part worth seeing (scaledToFill centred it).
                    GeometryReader { g in
                        Image(uiImage: thumb).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: g.size.width, height: max(g.size.height, g.size.width * thumb.size.height / max(thumb.size.width, 1)),
                                   alignment: .top)
                            .frame(width: g.size.width, height: g.size.height, alignment: .top)
                    }
                } else {
                    Image(systemName: page.isLive ? "chart.bar.xaxis" : "doc.richtext")
                        .font(.system(size: ts(28), weight: .light))
                        .foregroundStyle(p.textTertiary)
                }
            }
            .frame(height: 150)
            .clipped()
            .overlay(alignment: .bottom) { Rectangle().fill(p.borderSubtle).frame(height: 1) }

            VStack(alignment: .leading, spacing: 3) {
                Text(page.name)
                    .font(.system(size: ts(14.5), weight: .semibold)).foregroundStyle(p.text).lineLimit(1)
                Text(page.description ?? " ")
                    .font(Fonts.labelSm).foregroundStyle(p.textSecondary)
                    .lineLimit(2, reservesSpace: true)
                HStack(spacing: 5) {
                    Circle().fill(page.lastRefreshOk ? p.successRaw : p.destructiveRaw).frame(width: 7, height: 7)
                    Text(page.hasContent ? page.metaLine : "No content yet")
                        .font(Fonts.caption).foregroundStyle(page.lastRefreshOk ? p.successText : p.destructiveText)
                        .lineLimit(1)
                }
                .padding(.top, 3)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .background(p.raised)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(p.borderSubtle, lineWidth: 1))
        .contentShape(Rectangle())
        .task(id: PageThumbnails.key(store: store, page: page)) {
            thumb = await PageThumbnails.shared.image(store: store, page: page)
        }
    }
}

// MARK: - One page

struct PageScreen: View {
    @ObservedObject var store: WorkspaceStore
    let slug: String
    @StateObject private var host: PageHost
    @Environment(\.palette) private var p
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false
    @State private var showGrants = false

    init(store: WorkspaceStore, slug: String) {
        self.store = store
        self.slug = slug
        _host = StateObject(wrappedValue: PageHost(slug: slug, store: store))
    }

    private var page: PageInfo? { store.page(slug) }

    var body: some View {
        VStack(spacing: 0) {
            if let page, !page.lastRefreshOk {
                Label(page.lastRefreshError.map { "Last refresh failed: \($0)" } ?? "Last refresh failed",
                      systemImage: "exclamationmark.triangle")
                    .font(Fonts.labelSm).foregroundStyle(p.destructiveText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(p.destructiveRaw.opacity(0.08))
            }
            ZStack {
                Color.white
                PageWebView(webView: host.webView).id(host.generation)
                    .opacity(host.loading ? 0 : 1)
                if host.loading && host.error == nil { ProgressView() }
                if let err = host.error {
                    VStack(spacing: 10) {
                        Text("Couldn't open this page").font(.system(size: ts(15), weight: .semibold)).foregroundStyle(.black)
                        Text(err).font(Fonts.labelSm).foregroundStyle(.gray).multilineTextAlignment(.center)
                        Button("Try Again") { Task { await host.load() } }.buttonStyle(.bordered)
                    }
                    .padding(30)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white)
                }
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .background(p.paper.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(page?.name ?? slug).font(.system(size: ts(15), weight: .semibold)).foregroundStyle(p.text).lineLimit(1)
                    if let page { Text(page.metaLine).font(Fonts.caption).foregroundStyle(p.textTertiary).lineLimit(1) }
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { Task { await store.refreshPages(); await host.load() } } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Reload Page")
                Menu {
                    if let url = page?.shareURL.flatMap(URL.init(string:)) {
                        Section("Shared publicly") {
                            Button { UIApplication.shared.open(url) } label: { Label("Open Public Link", systemImage: "safari") }
                            Button { UIPasteboard.general.url = url } label: { Label("Copy Public Link", systemImage: "link") }
                            ShareLink(item: url) { Label("Share Link…", systemImage: "square.and.arrow.up") }
                        }
                    }
                    if let page, !page.grants.isEmpty {
                        Button { showGrants = true } label: { Label("Source Access…", systemImage: "key") }
                    }
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete Page", systemImage: "trash") }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .task { await host.load() }
        .onDisappear { host.close() }
        .onChange(of: page) { _, new in host.pageChanged(new) }
        .onChange(of: store.state.isConnected) { _, connected in
            // Back from a dropped connection or the background: the server may have restarted and lost the lease.
            if connected { Task { await store.refreshPages(); await host.load() } }
        }
        .sheet(isPresented: Binding(get: { host.pendingRequest != nil }, set: { if !$0 { host.denyPending() } })) {
            GrantRequestSheet(host: host, pageName: page?.name ?? slug).modifier(PaletteProvider())
        }
        .sheet(isPresented: $showGrants) {
            NavigationStack { PageGrantsView(store: store, slug: slug) }.modifier(PaletteProvider())
        }
        .confirmationDialog("Delete “\(page?.name ?? slug)”?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Page", role: .destructive) {
                Task { if await store.deletePage(slug) { store.openPageSlug = nil } }
            }
        } message: {
            Text(page?.shareURL != nil ? "Its data and source access go with it, and the public link is taken down."
                                       : "Its data and source access go with it.")
        }
    }
}

struct PageWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Source access (Mac: PageGrantRequestDialog.tsx, PageGrantsDialog.tsx)

struct GrantRequestSheet: View {
    @ObservedObject var host: PageHost
    let pageName: String
    @Environment(\.palette) private var p

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("“\(pageName)” is asking to use your sources. It never sees your logins; the server runs each request for it.")
                        .font(Fonts.labelSm).foregroundStyle(p.textSecondary)
                }
                Section("It wants to") {
                    ForEach(host.pendingRequest ?? []) { r in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(r.description ?? PageDescriptor.describe(r.action)).font(Fonts.label).foregroundStyle(p.text)
                            Text(PageDescriptor.describe(r.action)).font(Fonts.monoSm).foregroundStyle(p.textTertiary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("Allow Access?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Don't Allow") { host.denyPending() } }
                ToolbarItem(placement: .confirmationAction) {
                    if host.issuing { ProgressView() } else {
                        Button("Allow") { Task { await host.approvePending() } }.bold()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(host.issuing)
    }
}

struct PageGrantsView: View {
    @ObservedObject var store: WorkspaceStore
    let slug: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p

    var body: some View {
        let page = store.page(slug)
        List {
            ForEach(page?.grants ?? [], id: \.id) { g in
                VStack(alignment: .leading, spacing: 3) {
                    Text(g.description ?? PageDescriptor.describe(g.action)).font(Fonts.label).foregroundStyle(p.text)
                    Text(PageDescriptor.describe(g.action)).font(Fonts.monoSm).foregroundStyle(p.textTertiary)
                    Text(g.usable(digest: page?.contentDigest)
                         ? "Until \(Date(timeIntervalSince1970: g.expiresAt / 1000).formatted(date: .abbreviated, time: .shortened))"
                         : "Inactive: the page changed or it expired")
                        .font(Fonts.caption).foregroundStyle(p.textTertiary)
                }
                .swipeActions {
                    Button("Revoke", role: .destructive) { Task { await store.revokePageGrant(slug, g.id) } }
                }
            }
        }
        .navigationTitle("Source Access")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}

// MARK: - Tile previews
// The Mac captures page posters in Electron; a headless server has none, so pages:getThumbnail is usually null.
// Then the app renders the page itself, offscreen, once per content + refresh, and caches the JPEG.

@MainActor
final class PageThumbnails {
    static let shared = PageThumbnails()
    private var memory: [String: UIImage] = [:]
    private var queue: [(String, CheckedContinuation<Void, Never>)] = []
    private var busy = false

    static func key(store: WorkspaceStore, page: PageInfo) -> String {
        "\(store.profile.id.uuidString)-\(page.slug)-\(page.contentDigest?.prefix(12) ?? "none")-\(Int(page.lastRefreshAt ?? page.updatedAt))"
    }

    private var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("page-thumbs")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func image(store: WorkspaceStore, page: PageInfo) async -> UIImage? {
        guard page.hasContent else { return nil }
        let key = Self.key(store: store, page: page)
        if let m = memory[key] { return m }
        let file = dir.appendingPathComponent(key + ".jpg")
        if let d = try? Data(contentsOf: file), let img = UIImage(data: d) { memory[key] = img; return img }
        // Show the newest older preview of this page while a fresh one renders.
        let prefix = "\(store.profile.id.uuidString)-\(page.slug)-"
        let older = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.filter { $0.hasPrefix(prefix) }.sorted().last
        if let older, let d = try? Data(contentsOf: dir.appendingPathComponent(older)), let img = UIImage(data: d) { memory[key] = img }

        let rendered: UIImage?
        if let server = await store.pageThumbnail(page.slug) { rendered = server } else { rendered = await renderSerially(store: store, page: page) }
        guard let rendered else { return memory[key] }
        memory[key] = rendered
        if let older { try? FileManager.default.removeItem(at: dir.appendingPathComponent(older)) }
        try? rendered.jpegData(compressionQuality: 0.8)?.write(to: file)
        return rendered
    }

    /// One offscreen render at a time.
    private func renderSerially(store: WorkspaceStore, page: PageInfo) async -> UIImage? {
        if busy { await withCheckedContinuation { c in queue.append((page.slug, c)) } }
        busy = true
        defer {
            busy = false
            if !queue.isEmpty { queue.removeFirst().1.resume() }
        }
        return await render(store: store, page: page)
    }

    private func render(store: WorkspaceStore, page: PageInfo) async -> UIImage? {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow) else { return nil }
        let host = PageHost(slug: page.slug, store: store, offscreen: true)
        let size = CGSize(width: 900, height: 600)
        let finished: Bool = await withCheckedContinuation { c in
            var done = false
            host.onFinishedRender = { if !done { done = true; c.resume(returning: true) } }
            Task {
                await host.load()
                host.webView.frame = CGRect(origin: CGPoint(x: -10_000, y: 0), size: size)
                window.insertSubview(host.webView, at: 0)
                if host.error != nil, !done { done = true; c.resume(returning: false) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { if !done { done = true; c.resume(returning: false) } }
        }
        defer { host.webView.removeFromSuperview(); host.close() }
        guard finished else { return nil }
        try? await Task.sleep(for: .milliseconds(900))   // let the init snapshot paint
        let cfg = WKSnapshotConfiguration()
        cfg.rect = CGRect(origin: .zero, size: size)
        cfg.snapshotWidth = 450
        return try? await host.webView.takeSnapshot(configuration: cfg)
    }
}
