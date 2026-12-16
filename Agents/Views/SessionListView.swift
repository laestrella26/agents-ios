import SwiftUI

// MARK: - Session list (Mac: SessionList.tsx, grouped by date)

struct SessionListView: View {
    @ObservedObject var store: WorkspaceStore
    let compact: Bool
    /// iPad: shows/hides the left sidebar (Mac: the sidebar toggle, Cmd+B).
    var toggleSidebar: (() -> Void)? = nil
    @Environment(\.palette) private var p
    @EnvironmentObject private var app: AppModel
    @State private var renaming: SessionSummary?
    @State private var renameText = ""
    @State private var creating = false

    var body: some View {
        VStack(spacing: 0) {
            if compact {
                ServerButton(store: store, compact: true)
                    .padding(.horizontal, 14)
                    .padding(.top, 4)
                FilterChips(store: store)
                    .padding(.top, 10)
            }
            if store.lastingProblem, !store.state.isConnected {
                ConnectionBanner(store: store)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }
            list
                // Nov 27 2026 (Duo folded): rows run to the screen edge under the right-hand button column. The search
                // field, server card and chips above stay clear of the buttons.
                .ignoresSafeArea(.container, edges: compact && UIDevice.current.userInterfaceIdiom == .phone ? .trailing : [])
        }
        .background(p.list.ignoresSafeArea())
        .navigationTitle(store.filterTitle)
        .navigationBarTitleDisplayMode(compact ? .large : .inline)
        .searchable(text: $store.search, placement: compact ? .navigationBarDrawer(displayMode: .automatic) : .toolbar, prompt: "Search titles")
        .toolbar {
            if compact {
                // Phones (and the Duo cover) have no sidebar, so Settings needs its own button.
                ToolbarItem(placement: .topBarLeading) {
                    Button { app.showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
                // Nov 14 2026: Pages on phones (no sidebar here).
                ToolbarItem(placement: .topBarLeading) {
                    Button { store.showingPages = true } label: { Image(systemName: "square.grid.2x2") }
                        .accessibilityLabel("Pages")
                }
            }
            if let toggleSidebar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: toggleSidebar) { Image(systemName: "sidebar.left") }
                        .keyboardShortcut("b", modifiers: .command)
                        .accessibilityLabel("Toggle Sidebar")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                // Tap: new session (inside the project on screen, if any). Long-press: pick a project.
                Menu {
                    Button { Task { await newSession(projectId: nil) } } label: { Label("New Session", systemImage: "square.and.pencil") }
                    if !store.activeProjects.isEmpty {
                        Section("In Project") {
                            ForEach(store.activeProjects) { pr in
                                Button { Task { await newSession(projectId: pr.id) } } label: { Label(pr.name, systemImage: "folder") }
                            }
                        }
                    }
                } label: {
                    if creating { ProgressView() } else { Image(systemName: "square.and.pencil") }
                } primaryAction: {
                    Task { await newSession(projectId: store.currentProjectId) }
                }
                .disabled(!store.state.isConnected || creating)
                .accessibilityLabel(store.currentProjectId == nil ? "New Session" : "New Session in Project")
            }
        }
        .refreshable { await store.refreshAll() }
        .alert("Rename Session", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                if let s = renaming { Task { await store.rename(s.id, renameText) } }
                renaming = nil
            }
        }
    }

    private var isConnecting: Bool { store.state == .connecting || store.state == .idle }

    @ViewBuilder private var list: some View {
        let groups = DateGroup.group(store.filteredSessions)
        if store.filteredSessions.isEmpty {
            VStack(spacing: 8) {
                if store.isLoading || (isConnecting && store.sessions.isEmpty) {
                    ProgressView()
                } else {
                    Text(store.search.isEmpty ? "No sessions here" : "No matching sessions")
                        .font(Fonts.label).foregroundStyle(p.textTertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if compact {
            List {
                ForEach(groups) { g in
                    Section {
                        ForEach(g.items) { s in
                            NavigationLink(value: s.id) { SessionRow(store: store, session: s) }
                                .listRowBackground(p.list)
                                .listRowInsets(EdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14))
                                .modifier(RowActions(store: store, session: s, onRename: startRename))
                        }
                    } header: { GroupHeader(title: g.title) }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        } else {
            List {
                ForEach(groups) { g in
                    Section {
                        ForEach(g.items) { s in
                            Button {
                                store.selectedSessionId = s.id
                                store.markRead(s.id)
                            } label: { SessionRow(store: store, session: s) }
                                .buttonStyle(.plain)
                                .listRowBackground(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(store.selectedSessionId == s.id ? p.fillSelected : .clear)
                                        .padding(.horizontal, 8))
                                .listRowInsets(EdgeInsets(top: 0, leading: 18, bottom: 0, trailing: 18))
                                .listRowSeparator(.hidden)
                                .modifier(RowActions(store: store, session: s, onRename: startRename))
                        }
                    } header: { GroupHeader(title: g.title) }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }

    private func startRename(_ s: SessionSummary) {
        renameText = s.name ?? ""
        renaming = s
    }

    private func newSession(projectId: String?) async {
        creating = true
        defer { creating = false }
        guard let id = await store.createSession(projectId: projectId) else { return }
        store.filter = projectId.map { .project($0) } ?? .all
        store.search = ""
        if compact { store.phonePath = [id] }
        else { store.selectedSessionId = id }
    }
}

private struct GroupHeader: View {
    let title: String
    @Environment(\.palette) private var p
    var body: some View {
        Text(title)
            .font(.system(size: ts(12), weight: .semibold))
            .foregroundStyle(p.textTertiary)
            .textCase(nil)
    }
}

struct DateGroup: Identifiable {
    var id: String { title }
    let title: String
    var items: [SessionSummary]

    /// Mac "group by date": Today, Yesterday, then weekday names this week, then month/year.
    static func group(_ list: [SessionSummary]) -> [DateGroup] {
        let cal = Calendar.current
        let now = Date()
        var out: [DateGroup] = []
        let weekday = DateFormatter(); weekday.dateFormat = "EEEE"
        let month = DateFormatter(); month.dateFormat = "MMMM yyyy"
        for s in list {
            let d = s.date
            let title: String
            if cal.isDateInToday(d) { title = "Today" }
            else if cal.isDateInYesterday(d) { title = "Yesterday" }
            else if let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: now)).day, days < 7 {
                title = weekday.string(from: d)
            } else { title = month.string(from: d) }
            if out.last?.title == title { out[out.count - 1].items.append(s) } else { out.append(DateGroup(title: title, items: [s])) }
        }
        return out
    }
}

// MARK: - Row (Mac SessionItem.tsx: glyph · title · age / run state, else labels, else preview)

struct SessionRow: View {
    @ObservedObject var store: WorkspaceStore
    let session: SessionSummary
    @Environment(\.palette) private var p

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusGlyph(statusId: session.status, size: 14, color: p.entity(store.status(session.status)?.color))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(session.title)
                        .font(.system(size: ts(14.5), weight: session.hasUnread ? .semibold : .medium))
                        .foregroundStyle(p.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    trailing
                }
                subtitle
            }
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var trailing: some View {
        HStack(spacing: 5) {
            if session.hasUnread {
                Circle().fill(p.accentSolid).frame(width: 8, height: 8)
            }
            if session.isFlagged {
                Image(systemName: "flag.fill").font(.system(size: ts(11))).foregroundStyle(p.infoRaw)
            } else {
                Text(Self.age(session.date))
                    .font(.system(size: ts(12)))
                    .monospacedDigit()
                    .foregroundStyle(session.hasUnread ? p.accentText : p.textTertiary)
            }
        }
    }

    private enum RunState { case needsYou, working, failed, plan }

    private var runState: RunState? {
        if store.pendingPermissions[session.id]?.isEmpty == false { return .needsYou }
        if session.isProcessing { return .working }
        if session.lastMessageRole == "error" { return .failed }
        if session.lastMessageRole == "plan" { return .plan }
        return nil
    }

    @ViewBuilder private var subtitle: some View {
        let labels = session.labels.compactMap { e in store.label(e).map { (e, $0) } }
        switch runState {
        case .needsYou:
            Label("Waiting for you", systemImage: "hand.raised").font(Fonts.labelSm).foregroundStyle(p.infoText).labelStyle(TightLabel())
        case .working:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).tint(p.accentSolid)
                Text("Working…").font(Fonts.labelSm).foregroundStyle(p.textSecondary)
            }
        case .failed:
            Label("Stopped with an error", systemImage: "exclamationmark.circle").font(Fonts.labelSm).foregroundStyle(p.destructiveText).labelStyle(TightLabel())
        case .plan:
            Label("Plan ready for review", systemImage: "list.bullet.clipboard").font(Fonts.labelSm).foregroundStyle(p.successText).labelStyle(TightLabel())
        case nil:
            if !labels.isEmpty {
                LabelChips(items: labels.prefix(4).map { ($0.1.name, p.entity($0.1.color) ?? p.textTertiary, valueOf($0.0)) })
            } else if let pv = session.preview, !pv.isEmpty, session.name != nil {
                Text(pv).font(Fonts.labelSm).foregroundStyle(p.textTertiary).lineLimit(1)
            }
        }
    }

    private func valueOf(_ entry: String) -> String? {
        let parts = entry.components(separatedBy: "::")
        return parts.count > 1 ? parts[1] : nil
    }

    static func age(_ d: Date) -> String { SessionAge.text(d) }
}

struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.icon.font(.system(size: ts(12))); configuration.title }
    }
}

struct LabelChips: View {
    let items: [(String, Color, String?)]
    @Environment(\.palette) private var p
    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                HStack(spacing: 4) {
                    Circle().fill(it.1).frame(width: 6, height: 6)
                    Text(it.2.map { "\(it.0): \($0)" } ?? it.0).lineLimit(1)
                }
                .font(.system(size: ts(11.5)))
                .foregroundStyle(p.textSecondary)
                .padding(.leading, 6).padding(.trailing, 7).padding(.vertical, 2)
                .background(it.1.opacity(p.isDark ? 0.18 : 0.12), in: Capsule())
            }
        }
    }
}

// MARK: - Row actions (Mac SessionMenu: status, flag, rename, archive)

struct RowActions: ViewModifier {
    @ObservedObject var store: WorkspaceStore
    let session: SessionSummary
    let onRename: (SessionSummary) -> Void
    @State private var confirmDelete = false

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Menu {
                    ForEach(store.statuses) { s in
                        Button { Task { await store.setStatus(session.id, s.id) } } label: {
                            if s.id == session.status { Label(s.label, systemImage: "checkmark") } else { Text(s.label) }
                        }
                    }
                } label: { Label("Status", systemImage: "circle.dashed") }
                Button { Task { await store.setFlag(session.id, !session.isFlagged) } } label: {
                    Label(session.isFlagged ? "Unflag" : "Flag", systemImage: session.isFlagged ? "flag.slash" : "flag")
                }
                Button { onRename(session) } label: { Label("Rename", systemImage: "pencil") }
                Divider()
                Button { Task { await store.archive(session.id) } } label: { Label("Archive", systemImage: "archivebox") }
                Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
            }
            .confirmationDialog("Delete this session?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { Task { await store.delete(session.id) } }
            } message: { Text("\(session.title) will be deleted permanently. Archive keeps it instead.") }
            .swipeActions(edge: .leading) {
                Button { Task { await store.setFlag(session.id, !session.isFlagged) } } label: {
                    Image(systemName: session.isFlagged ? "flag.slash" : "flag")
                }.tint(.orange)
            }
            .swipeActions(edge: .trailing) {
                Button { confirmDelete = true } label: { Image(systemName: "trash") }.tint(.red)
                Button { Task { await store.archive(session.id) } } label: { Image(systemName: "archivebox") }.tint(.gray)
                if session.status != "done" {
                    Button { Task { await store.setStatus(session.id, "done") } } label: { Image(systemName: "checkmark") }.tint(.purple)
                }
            }
    }
}

// MARK: - iPhone filter chips (stand in for the sidebar)

struct FilterChips: View {
    @ObservedObject var store: WorkspaceStore
    @Environment(\.palette) private var p

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip("All", .all)
                // Nov 29 2026 (feedback: "can I see my projects first?"): projects are chips right after All; statuses follow.
                ForEach(store.activeProjects) { pr in chip(pr.name, .project(pr.id), icon: "folder") }
                chip("Flagged", .flagged)
                ForEach(store.statuses.filter { $0.category == "open" }) { s in chip(s.label, .status(s.id)) }
                Menu {
                    ForEach(store.statuses.filter { $0.category != "open" }) { s in
                        Button(s.label) { store.filter = .status(s.id) }
                    }
                    if !store.labels.isEmpty {
                        Section("Labels") {
                            ForEach(store.labels) { l in
                                Button(String(repeating: "   ", count: l.depth) + l.name) { store.filter = .label(l.id) }
                            }
                        }
                    }
                } label: {
                    chipLabel(labelTitle ?? "More", selected: labelTitle != nil, trailing: "chevron.down")
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var labelTitle: String? {
        switch store.filter {
        case .label(let l): return store.labels.first { $0.id == l }?.name
        case .status(let s) where store.status(s)?.category != "open": return store.status(s)?.label
        default: return nil
        }
    }

    private func chip(_ title: String, _ f: SidebarFilter, icon: String? = nil) -> some View {
        Button { store.filter = f } label: { chipLabel(title, selected: store.filter == f, leading: icon) }.buttonStyle(.plain)
    }

    private func chipLabel(_ title: String, selected: Bool, leading: String? = nil, trailing: String? = nil) -> some View {
        HStack(spacing: 4) {
            if let leading { Image(systemName: leading).font(.system(size: ts(10), weight: .semibold)) }
            Text(title)
            if let trailing { Image(systemName: trailing).font(.system(size: ts(9), weight: .bold)) }
        }
        .font(.system(size: ts(13), weight: selected ? .semibold : .regular))
        .foregroundStyle(selected ? p.accentText : p.textSecondary)
        .padding(.horizontal, 11).padding(.vertical, 6)
        .background(selected ? p.accentTint : p.fillBubble, in: Capsule())
    }
}
