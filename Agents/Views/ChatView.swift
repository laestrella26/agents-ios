import SwiftUI

// MARK: - Conversation (Mac: ChatDisplay.tsx + packages/ui chat/TurnCard.tsx, UserMessageBubble.tsx)

struct ChatView: View {
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var chat: ChatModel
    @Environment(\.palette) private var p
    @Environment(\.horizontalSizeClass) private var hSize
    /// Follow new output only while she's at the end (Nov 20 2026: scrolling up to reread while the agent worked got
    /// yanked back down). Her finger decides: dragging turns it off, coming to rest near the end turns it back on.
    /// Content growth never changes it, so a big streamed chunk can't unpin her by accident.
    @State private var following = true
    @State private var confirmDelete = false
    /// Dec 17 2026 (EA widget anchors): the row a widget tap landed on. While set, loads and the light->full swap
    /// don't yank the chat to the end; her own drag, a send, or the jump button clears it.
    @State private var pinnedId: String?
    @State private var flashId: String?
    @Environment(\.dismiss) private var dismiss

    private var session: SessionSummary? { store.session(chat.sessionId) }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    // Not lazy (Nov 5 2026): LazyVStack only estimates off-screen row heights, so scrolling to the
                    // bottom after a load or a streamed answer overshot into empty space (black in dark mode) on
                    // both phones. At most 80 rows are shown, so measuring them all is cheap.
                    VStack(alignment: .leading, spacing: 18) {
                        if chat.hiddenCount > 0 {
                            Button("Show \(min(chat.hiddenCount, 80)) earlier") { chat.visibleCount += 80 }
                                .font(Fonts.labelSm)
                                .frame(maxWidth: .infinity)
                        }
                        ForEach(chat.shownItems) { item in
                            ChatItemView(item: item, store: store)
                                .background {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(p.accentSolid.opacity(0.16))
                                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .stroke(p.accentSolid.opacity(0.55), lineWidth: 1.5))
                                        .padding(-8)
                                        .opacity(flashId == item.id ? 1 : 0)
                                }
                                .id(item.id)
                        }
                        if chat.isProcessing, !lastIsOpenTurn {
                            ThinkingRow()
                        }
                        BrowserCardSlot(browser: store.browser, sessionId: chat.sessionId, compact: hSize != .regular)
                        if chat.reconnecting {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Reconnecting…").font(Fonts.caption)
                            }
                            .foregroundStyle(p.textTertiary)
                            .frame(maxWidth: .infinity)
                        }
                        if let err = chat.loadError {
                            NoticeView(text: chat.showingCache ? "Offline. This is the saved copy from your last visit."
                                             : chat.loadErrorIsSoft ? "The connection is slow. Still trying to load this conversation…"
                                             : "Couldn't load this conversation: \(err)",
                                       isError: !chat.showingCache && !chat.loadErrorIsSoft)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .frame(maxWidth: 820, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, hSize == .regular ? 28 : 16)
                    .padding(.vertical, 18)
                }
                .scrollDismissesKeyboard(.interactively)
                .defaultScrollAnchor(.bottom)
                .overlay { if !chat.loaded && chat.loadError == nil { ProgressView() } }
                .onChange(of: chat.items.count) { _, _ in
                    // Her own message just went out: always show it, and resume following.
                    if case .user(_, _, true, _) = chat.items.last { pinnedId = nil; toBottom(proxy, force: true) }
                    else if case .user = chat.items.last, pinnedId == nil { toBottom(proxy, force: true) }
                    else { toBottom(proxy) }
                    focus(proxy, final: false)
                }
                .onChange(of: chat.items.last) { _, _ in
                    // Follow a streaming answer as it grows.
                    if chat.isProcessing { toBottom(proxy) }
                }
                .onChange(of: chat.loaded) { _, _ in toBottom(proxy, force: true); focus(proxy, final: false) }
                .onChange(of: chat.showingCache) { _, _ in toBottom(proxy, force: true); focus(proxy, final: false) }
                // Light copy -> full transcript swap (Nov 7 2026): stay at the end unless she has scrolled up.
                .onChange(of: chat.fullLoadedAt) { _, _ in toBottom(proxy); rejump(proxy); focus(proxy, final: true) }
                // Dec 17 2026: a widget tap while this chat is already open.
                .onChange(of: store.focusRequest) { _, _ in focus(proxy, final: chat.isFull) }
                .onAppear { focus(proxy, final: chat.isFull) }
                .onScrollPhaseChange { old, new, ctx in
                    let g = ctx.geometry
                    let fromBottom = g.contentSize.height - (g.contentOffset.y + g.containerSize.height)
                    if new == .interacting {
                        following = false
                        pinnedId = nil
                    } else if new == .idle, old == .interacting || old == .decelerating {
                        following = fromBottom < 80
                    }
                }
                // Stick to the bottom (Nov 7 2026: sessions sometimes opened short of the end because images and
                // previews finished loading after the jump). If she was at the end when the content grew, follow it;
                // if she had scrolled up to read, leave her there.
                .onScrollGeometryChange(for: ScrollEdgeState.self) { g in
                    ScrollEdgeState(height: g.contentSize.height,
                                    fromBottom: g.contentSize.height - (g.contentOffset.y + g.containerSize.height))
                } action: { old, new in
                    if new.height > old.height + 1, following {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !following {
                        Button { pinnedId = nil; toBottom(proxy, force: true) } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(width: 38, height: 38)
                                .background(.regularMaterial, in: Circle())
                                .overlay(alignment: .topTrailing) {
                                    if chat.isProcessing {
                                        Circle().fill(p.accentSolid).frame(width: 9, height: 9).offset(x: -2, y: 2)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(p.text)
                        .padding(.trailing, 14).padding(.bottom, 10)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                }
                .animation(.easeOut(duration: 0.15), value: following)
            }
            if let req = store.pendingPermissions[chat.sessionId]?.first {
                // Mac: the permission prompt takes the composer's place (StructuredInput / PermissionRequest.tsx)
                PermissionPanel(request: req) { allowed, always in
                    Task { await store.respond(req, allowed: allowed, always: always) }
                }
                .padding(.horizontal, hSize == .regular ? 20 : 10)
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                ComposerView(store: store, chat: chat)
                    .padding(.horizontal, hSize == .regular ? 20 : 10)
                    .padding(.bottom, 10)
            }
        }
        .animation(.easeOut(duration: 0.2), value: store.pendingPermissions[chat.sessionId]?.first?.requestId)
        .background(p.paper.ignoresSafeArea())
        .environment(\.fileLoader, FileLoader.make(store))
        .navigationTitle(session?.title ?? "Session")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .confirmationDialog("Delete this session?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { await store.delete(chat.sessionId) }; dismiss() }
        } message: { Text("It will be deleted permanently. Archive keeps it instead.") }
        .task {
            await chat.load()
            store.markRead(chat.sessionId)
        }
    }

    /// Scroll now, then again once the new rows have been laid out (the first jump can land before they exist).
    struct ScrollEdgeState: Equatable { var height: CGFloat; var fromBottom: CGFloat }

    /// `force` = load / her own send / the jump button: go to the end even if she'd scrolled up, and resume following.
    /// The delayed retries re-check `following`, so one that fires after she starts dragging up does nothing.
    private func toBottom(_ proxy: ScrollViewProxy, force: Bool = false) {
        if pinnedId != nil { return }
        if force { following = true }
        guard following else { return }
        proxy.scrollTo("bottom", anchor: .bottom)
        for delay in [0.15, 0.5, 1.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if following { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    /// Dec 17 2026 (EA widget anchors): if a focus request is waiting for this chat, scroll to its row, flash it, and
    /// hold there. Rows not in the recent copy wait for the full transcript (`final`), then the request is dropped.
    private func focus(_ proxy: ScrollViewProxy, final: Bool) {
        guard let req = store.focusRequest, req.sessionId == chat.sessionId, chat.loaded, !chat.items.isEmpty else { return }
        guard let i = chat.anchorIndex(messageId: req.messageId, at: req.at, complete: final) else {
            if final { store.focusRequest = nil }
            return
        }
        store.focusRequest = nil
        let fromEnd = chat.items.count - i
        if fromEnd > chat.visibleCount { chat.visibleCount = fromEnd + 10 }
        let id = chat.items[i].id
        following = false
        pinnedId = id
        func jump() { if pinnedId == id { proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.06)) } }
        DispatchQueue.main.async { jump() }
        for delay in [0.2, 0.6, 1.3, 2.2] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { jump() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            withAnimation(.easeIn(duration: 0.2)) { flashId = id }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) {
            if flashId == id { withAnimation(.easeOut(duration: 0.8)) { flashId = nil } }
        }
    }

    /// The full transcript replaced the recent copy: find the pinned row again (it may only exist now).
    private func rejump(_ proxy: ScrollViewProxy) {
        guard let id = pinnedId, let i = chat.items.firstIndex(where: { $0.id == id }) else { return }
        let fromEnd = chat.items.count - i
        if fromEnd > chat.visibleCount { chat.visibleCount = fromEnd + 10 }
        for delay in [0.05, 0.4, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { if pinnedId == id { proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.06)) } }
        }
    }

    private var lastIsOpenTurn: Bool {
        if case .turn(let t) = chat.items.last { return t.isOpen }
        return false
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if let s = session {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Menu {
                        ForEach(store.statuses) { st in
                            Button { Task { await store.setStatus(s.id, st.id) } } label: {
                                if st.id == s.status { Label(st.label, systemImage: "checkmark") } else { Text(st.label) }
                            }
                        }
                    } label: { Label("Status: \(store.status(s.status)?.label ?? s.status)", systemImage: "circle.dashed") }
                    Button { Task { await store.setFlag(s.id, !s.isFlagged) } } label: {
                        Label(s.isFlagged ? "Unflag" : "Flag", systemImage: s.isFlagged ? "flag.slash" : "flag")
                    }
                    Button { Task { await chat.load() } } label: { Label("Reload", systemImage: "arrow.clockwise") }
                    Divider()
                    Button { Task { await store.archive(s.id) } } label: { Label("Archive", systemImage: "archivebox") }
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                } label: {
                    StatusGlyph(statusId: s.status, size: 17, color: p.entity(store.status(s.status)?.color))
                }
            }
        }
    }
}

// MARK: - Items

struct ChatItemView: View {
    let item: ChatItem
    @ObservedObject var store: WorkspaceStore
    @Environment(\.palette) private var p

    var body: some View {
        switch item {
        case .user(_, let text, let pending, let files):
            UserBubble(text: text, pending: pending, files: files)
        case .system(_, let text):
            HStack(spacing: 6) {
                Image(systemName: "bell").font(.system(size: ts(11)))
                Text(text)
            }
            .font(Fonts.caption)
            .foregroundStyle(p.textTertiary)
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .turn(let t):
            TurnView(turn: t)
        case .notice(_, let text, let isError):
            NoticeView(text: text, isError: isError)
        case .plan(_, let text):
            PlanCard(text: text)
        }
    }
}

/// UserMessageBubble.tsx: right-aligned, fill-bubble, 16pt radius.
struct UserBubble: View {
    let text: String
    let pending: Bool
    var files: [String] = []
    @Environment(\.palette) private var p

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !files.isEmpty {
                HStack(spacing: 6) {
                    Spacer(minLength: 48)
                    ForEach(files, id: \.self) { f in
                        Label(f, systemImage: "paperclip")
                            .font(Fonts.labelSm).lineLimit(1)
                            .foregroundStyle(p.textSecondary)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(p.fillBubble, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
                .opacity(pending ? 0.6 : 1)
            }
            if !text.isEmpty { bubble }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private var bubble: some View {
        HStack {
            Spacer(minLength: 48)
            Text(text)
                .font(Fonts.body)
                .foregroundStyle(p.bubbleText)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(p.bubble, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .opacity(pending ? 0.6 : 1)
        }
    }
}

struct TurnView: View {
    let turn: AssistantTurn
    @State private var expanded = false
    @Environment(\.palette) private var p

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !turn.activities.isEmpty {
                WorkLog(turn: turn, expanded: $expanded)
            }
            if let r = turn.response, !r.isEmpty {
                MarkdownView(text: r)
            }
            if !turn.streaming.isEmpty {
                MarkdownView(text: turn.streaming + " ▍")
            } else if turn.isOpen && turn.response == nil && turn.activities.isEmpty {
                ThinkingRow()
            }
        }
    }
}

/// turn/WorkLog.tsx: one summary row "N steps · intent" with a chevron; expands to rows on a hairline.
struct WorkLog: View {
    let turn: AssistantTurn
    @Binding var expanded: Bool
    @Environment(\.palette) private var p

    private var preview: String? {
        if turn.isOpen {
            if let running = turn.activities.last(where: { $0.status == .running }) {
                return running.intent ?? running.label + "…"
            }
            if let last = turn.activities.last(where: { $0.kind == .intermediate })?.content { return last }
            return turn.activities.last?.intent
        }
        return turn.activities.first(where: { $0.intent != nil })?.intent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() } } label: {
                HStack(spacing: 8) {
                    if turn.isOpen {
                        ProgressView().controlSize(.mini).tint(p.accentSolid).frame(width: 14)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.system(size: ts(11), weight: .semibold))
                            .foregroundStyle(p.textTertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .frame(width: 14)
                    }
                    (Text(turn.isOpen ? stepText : (preview == nil ? "\(stepText) completed" : stepText))
                        .foregroundColor(p.text).fontWeight(.medium)
                     + Text(preview.map { " · " + $0.replacingOccurrences(of: "\n", with: " ") } ?? "")
                        .foregroundColor(p.textSecondary))
                        .font(.system(size: ts(13.5)))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if turn.failedCount > 0 {
                        Text("\(turn.failedCount) failed")
                            .font(.system(size: ts(11), weight: .medium))
                            .foregroundStyle(p.destructiveText)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(p.destructiveTint, in: Capsule())
                    }
                }
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded || (turn.isOpen && turn.response == nil) {
                let rows = expanded ? turn.activities : Array(turn.activities.suffix(3))
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { a in ActivityRow(activity: a) }
                }
                .padding(.leading, 14)
                .overlay(alignment: .leading) {
                    Rectangle().fill(p.border).frame(width: 1).padding(.leading, 7)
                }
            }
        }
    }

    private var stepText: String { turn.stepCount == 1 ? "1 step" : "\(turn.stepCount) steps" }
}

/// turn/ActivityRow.tsx: status icon · tool name · intent · mono input summary.
struct ActivityRow: View {
    let activity: Activity
    @Environment(\.palette) private var p

    var body: some View {
        HStack(spacing: 8) {
            Group {
                switch (activity.kind, activity.status) {
                case (.intermediate, _):
                    Image(systemName: "text.bubble").foregroundStyle(p.textTertiary)
                case (_, .running):
                    ProgressView().controlSize(.mini).tint(p.accentSolid)
                case (_, .error):
                    Image(systemName: "xmark").foregroundStyle(p.destructiveText)
                case (_, .backgrounded):
                    Image(systemName: "arrow.triangle.branch").foregroundStyle(p.accentText)
                default:
                    Image(systemName: "checkmark").foregroundStyle(p.successRaw)
                }
            }
            .font(.system(size: ts(11), weight: .semibold))
            .frame(width: 16)

            if activity.kind == .intermediate {
                Text(activity.content ?? "")
                    .font(.system(size: ts(13)))
                    .foregroundStyle(p.textSecondary)
                    .lineLimit(2)
            } else {
                Text(activity.label)
                    .font(.system(size: ts(13)))
                    .foregroundStyle(activity.status == .error ? p.destructiveText : p.textSecondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Group {
                    if let i = activity.intent { Text(i) }
                    else if let s = activity.inputSummary { Text(s).font(Fonts.monoSm) }
                }
                .font(.system(size: ts(13)))
                .foregroundStyle(p.textTertiary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 28)
    }
}

struct ThinkingRow: View {
    @Environment(\.palette) private var p
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.mini).tint(p.accentSolid)
            Text("Starting...").font(.system(size: ts(13.5))).foregroundStyle(p.textTertiary)
        }
    }
}

struct NoticeView: View {
    let text: String
    let isError: Bool
    @Environment(\.palette) private var p
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle" : "info.circle")
                .font(.system(size: ts(13)))
                .padding(.top, 1)
            Text(text).font(Fonts.labelSm).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .foregroundStyle(isError ? p.destructiveText : p.textSecondary)
        .padding(10)
        .background(isError ? p.destructiveTint : p.fillBubble, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// TurnCard.tsx:1476: "Plan" header on a raised card.
struct PlanCard: View {
    let text: String
    @Environment(\.palette) private var p
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "list.bullet.clipboard").font(.system(size: ts(13)))
                Text("Plan").font(.system(size: ts(13.5), weight: .medium))
            }
            .foregroundStyle(p.text)
            .padding(.horizontal, 16)
            .frame(height: 36)
            Divider().overlay(p.borderSubtle)
            MarkdownView(text: text).padding(16)
        }
        .background(p.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(color: .black.opacity(p.isDark ? 0.3 : 0.06), radius: 6, y: 2)
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(p.borderSubtle, lineWidth: 1))
    }
}
