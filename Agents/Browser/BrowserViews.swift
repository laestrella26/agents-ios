import SwiftUI
import WebKit

// MARK: - Browser UI (option A, mock/browser-options.html + browser-duo.html)
// iPad and the unfolded Duo: the page is a third pane beside the chat. Phone and the Duo cover screen:
// a "Browser needs you" card in the chat opens it full screen. Either way the chrome is back/forward,
// a read-only address pill and reload, then a purple "Agent is using this page" bar with Take over,
// or a green "You have control" bar with Hand back.

struct BrowserPaneView: View {
    @ObservedObject var pane: BrowserPane
    /// iPad: close the side pane (the pane itself stays alive for the agent).
    var onClose: (() -> Void)?
    @Environment(\.palette) private var p

    var body: some View {
        VStack(spacing: 0) {
            chrome
            controlBar
            ZStack {
                PaneWebView(pane: pane, blocked: pane.blocksUser)
                if pane.blocksUser {
                    // The agent is driving: touches stop here until Take over (Mac: the overlay shield).
                    Rectangle()
                        .fill(Color.black.opacity(0.001))
                        .overlay(Rectangle().strokeBorder(p.accentSolid.opacity(0.55), lineWidth: 2))
                        .contentShape(Rectangle())
                        .onTapGesture {}
                        .accessibilityLabel("The agent is using this page. Tap Take over to use it yourself.")
                }
            }
        }
        .background(p.paper.ignoresSafeArea())
        .onAppear { pane.isVisible = true }
        .onDisappear { pane.isVisible = false }
        .animation(.easeOut(duration: 0.18), value: pane.blocksUser)
        .animation(.easeOut(duration: 0.18), value: pane.userControl)
    }

    private var chrome: some View {
        HStack(spacing: 10) {
            // Nov 30 2026 (feedback: "I can't tap it"): the close button sat at the right end, under the chat's floating
            // toolbar button. It leads the bar now, where nothing covers it.
            if let onClose {
                Button(action: onClose) { Image(systemName: "xmark.circle.fill").font(.system(size: ts(17))) }
                    .accessibilityLabel("Close browser")
                    .padding(.trailing, 2)
            }
            Button { pane.webView.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!pane.canGoBack || pane.blocksUser)
            Button { pane.webView.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!pane.canGoForward || pane.blocksUser)
            HStack(spacing: 6) {
                Image(systemName: pane.url.hasPrefix("https:") ? "lock.fill" : "globe")
                    .font(.system(size: ts(11)))
                    .foregroundStyle(p.textTertiary)
                Text(displayURL)
                    .font(.system(size: ts(13)))
                    .foregroundStyle(p.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(p.sunken, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(p.borderSubtle, lineWidth: 1))
            Button { if pane.isLoading { pane.webView.stopLoading() } else { pane.webView.reload() } } label: {
                Image(systemName: pane.isLoading ? "xmark" : "arrow.clockwise")
            }
            .disabled(pane.blocksUser)
        }
        .font(.system(size: ts(14), weight: .medium))
        .foregroundStyle(p.textSecondary)
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(p.paper.ignoresSafeArea())
        .overlay(alignment: .bottom) { Rectangle().fill(p.borderSubtle).frame(height: 1) }
    }

    private var displayURL: String {
        guard let u = URL(string: pane.url), let host = u.host else { return pane.url.isEmpty ? "about:blank" : pane.url }
        let path = u.path == "/" ? "" : u.path
        return host.replacingOccurrences(of: "www.", with: "") + path
    }

    @ViewBuilder private var controlBar: some View {
        if pane.userControl {
            bar(tint: p.successRaw.opacity(p.isDark ? 0.16 : 0.10)) {
                Image(systemName: "checkmark").font(.system(size: ts(12), weight: .bold)).foregroundStyle(p.successText)
                Text("You have control").font(.system(size: ts(13), weight: .semibold)).foregroundStyle(p.successText)
            } button: {
                Button("Hand back") { pane.userControl = false }
                    .font(.system(size: ts(12.5), weight: .semibold))
                    .foregroundStyle(p.text)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(p.raised, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(p.border, lineWidth: 1))
            }
        } else if pane.agentControl != nil {
            bar(tint: p.accentTint) {
                Circle().fill(p.accentSolid).frame(width: 7, height: 7)
                Text(agentLabel).font(.system(size: ts(13), weight: .semibold)).foregroundStyle(p.accentText).lineLimit(1)
            } button: {
                Button("Take over") { pane.userControl = true }
                    .font(.system(size: ts(12.5), weight: .semibold))
                    .foregroundStyle(p.onAccent)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
    }

    private var agentLabel: String { "Agent is using this page" }

    private func bar<L: View, B: View>(tint: Color, @ViewBuilder label: () -> L, @ViewBuilder button: () -> B) -> some View {
        HStack(spacing: 8) {
            label()
            Spacer(minLength: 8)
            button().buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 40)
        .background(tint)
        .transition(.opacity)
    }
}

/// Hosts the pane's WKWebView while this view is on screen; hands it back to the parking lot after.
struct PaneWebView: UIViewRepresentable {
    let pane: BrowserPane
    let blocked: Bool

    func makeCoordinator() -> BrowserPane { pane }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.clipsToBounds = true
        return v
    }

    func updateUIView(_ v: UIView, context: Context) {
        let w = pane.webView
        if w.superview !== v {
            w.removeFromSuperview()
            w.frame = v.bounds
            w.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            v.addSubview(w)
        }
        w.isUserInteractionEnabled = !blocked
    }

    static func dismantleUIView(_ v: UIView, coordinator: BrowserPane) {
        if coordinator.webView.superview === v {
            coordinator.webView.isUserInteractionEnabled = true
            coordinator.park()
        }
    }
}

// MARK: - "Browser needs you" card (in the chat)

struct BrowserCardSlot: View {
    @ObservedObject var browser: BrowserHost
    let sessionId: String
    /// Phone and Duo cover: the card opens the page full screen; iPad: it reopens the side pane.
    let compact: Bool

    var body: some View {
        if let pane = browser.pane(forSession: sessionId) {
            BrowserCardGate(pane: pane, compact: compact) {
                if compact { browser.presentedPaneId = pane.id } else { pane.userClosed = false }
            }
        }
    }
}

private struct BrowserCardGate: View {
    @ObservedObject var pane: BrowserPane
    let compact: Bool
    let open: () -> Void

    var body: some View {
        // iPad shows the card only while the side pane is closed; the phone until it is dismissed.
        if compact ? !pane.userClosed : pane.userClosed {
            BrowserNeedsYouCard(pane: pane, onOpen: open, onDismiss: compact ? { pane.userClosed = true } : nil)
                .transition(.opacity)
        }
    }
}

struct BrowserNeedsYouCard: View {
    @ObservedObject var pane: BrowserPane
    let onOpen: () -> Void
    var onDismiss: (() -> Void)?
    @Environment(\.palette) private var p

    private var chip: String {
        let t = pane.title.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty, t.count <= 18 { return t }
        return pane.host.isEmpty ? "Browser" : pane.host.replacingOccurrences(of: "www.", with: "")
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(chip)
                .font(.system(size: ts(12), weight: .semibold))
                .foregroundStyle(p.isDark ? Color.black : Color.white)
                .lineLimit(1)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(p.text, in: Capsule())
                .fixedSize()
                .frame(maxWidth: 150, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text("Browser needs you")
                    .font(.system(size: ts(13.5), weight: .semibold))
                    .foregroundStyle(p.text)
                Text(pane.agentControl != nil && !pane.userControl ? "Agent is using this page" : "Take over, then hand it back")
                    .font(.system(size: ts(11.5)))
                    .foregroundStyle(p.textTertiary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            Button(action: onOpen) {
                Text("Open")
                    .font(.system(size: ts(13.5), weight: .semibold))
                    .foregroundStyle(p.onAccent)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(p.accentSolid, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: ts(11), weight: .semibold))
                        .foregroundStyle(p.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(12)
        .background(p.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(p.border, lineWidth: 1))
    }
}

// MARK: - iPad / Duo unfolded: chat | browser

struct ChatWithBrowser: View {
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var browser: BrowserHost
    let sessionId: String
    @Environment(\.palette) private var p
    var listVisible: Bool = true
    var toggleList: (() -> Void)? = nil
    var hideList: (() -> Void)? = nil

    private var showingBrowser: Bool {
        guard let pane = browser.pane(forSession: sessionId) else { return false }
        return !pane.userClosed
    }

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                ChatView(store: store, chat: store.chat(sessionId))
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .clipped()
                if let pane = browser.pane(forSession: sessionId) {
                    BrowserSideSlot(pane: pane, width: geo.size.width / 2)
                }
            }
        }
        // Nov 27 2026: the Duo keeps a right-hand inset for its (hidden) side strip, and this GeometryReader plus the
        // chat's .clipped() stopped the chat short of it: a white band, then text cut off when only ChatView ignored it.
        .ignoresSafeArea(.container, edges: UIDevice.current.userInterfaceIdiom == .phone ? .trailing : [])
        .background(p.paper.ignoresSafeArea())
        // Nov 6 2026 (feedback, Duo unfolded): list + chat + browser was too tight. The session list folds away
        // when the browser opens; the button brings it back.
        .onAppear { if showingBrowser { hideList?() } }
        .onChange(of: showingBrowser) { _, on in if on { hideList?() } }
        .toolbar {
            // A closed page can come back: globe button while this session still has one.
            if let pane = browser.pane(forSession: sessionId) {
                ToolbarItem(placement: .topBarTrailing) { ReopenBrowserButton(pane: pane) }
            }
            if let toggleList {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: toggleList) { Image(systemName: listVisible ? "sidebar.left" : "list.bullet") }
                        .accessibilityLabel(listVisible ? "Hide Sessions" : "Show Sessions")
                }
            }
        }
    }
}

private struct BrowserSideSlot: View {
    @ObservedObject var pane: BrowserPane
    let width: CGFloat
    @Environment(\.palette) private var p

    var body: some View {
        if !pane.userClosed {
            HStack(spacing: 0) {
                Rectangle().fill(p.border).frame(width: 1)
                BrowserPaneView(pane: pane) { withAnimation(.easeOut(duration: 0.2)) { pane.userClosed = true } }
            }
            .frame(width: width)
            .transition(.move(edge: .trailing))
        }
    }
}

// MARK: - Phone / Duo cover: full screen

struct BrowserFullScreen: View {
    @ObservedObject var pane: BrowserPane
    let onDone: () -> Void
    @Environment(\.palette) private var p

    var body: some View {
        NavigationStack {
            BrowserPaneView(pane: pane)
                .navigationTitle("Browser")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        // Done hands the page back to the agent (mock: "Done hands it back").
                        Button("Done") { pane.userControl = false; onDone() }
                            .font(.system(size: ts(16), weight: .semibold))
                    }
                }
        }
        .tint(p.accentSolid)
    }
}

extension View {
    /// Phone: presents the store's browser pane full screen when the card's Open is tapped.
    func browserFullScreen(_ browser: BrowserHost) -> some View {
        modifier(BrowserFullScreenModifier(browser: browser))
    }
}

private struct BrowserFullScreenModifier: ViewModifier {
    @ObservedObject var browser: BrowserHost

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: Binding(
            get: { browser.presentedPaneId.flatMap { browser.pane($0) } != nil },
            set: { if !$0 { browser.presentedPaneId = nil } }
        )) {
            if let pane = browser.presentedPaneId.flatMap({ browser.pane($0) }) {
                BrowserFullScreen(pane: pane) { browser.presentedPaneId = nil }
                    .modifier(PaletteProvider())
            }
        }
    }
}

/// Shown only while this session's page is closed; watches the pane itself so it appears/disappears live.
private struct ReopenBrowserButton: View {
    @ObservedObject var pane: BrowserPane
    var body: some View {
        if pane.userClosed {
            Button { withAnimation(.easeOut(duration: 0.2)) { pane.userClosed = false } } label: { Image(systemName: "globe") }
                .accessibilityLabel("Show Browser")
        }
    }
}
