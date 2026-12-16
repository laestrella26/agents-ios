import SwiftUI

// MARK: - Left sidebar (Mac: apps/electron/src/renderer/components/app-shell/LeftSidebar.tsx)
// Server switcher on top (where the Mac puts its workspace switcher), then All Sessions, Flagged,
// Statuses, Labels, Workspace (Sources), Settings at the bottom.

struct SidebarView: View {
    @ObservedObject var store: WorkspaceStore
    @EnvironmentObject private var app: AppModel
    @Environment(\.palette) private var envPalette
    private var p: Palette { envPalette.sidebar }   // Bold colour: deep accent sidebar, white text
    @State private var showSources = false
    /// Nov 13 2026: iPad portrait. The sidebar can slide out over the session list and cover the list's toggle,
    /// and this column has no toolbar, so it needs its own way out. nil when there's room for all three columns.
    var close: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ServerButton(store: store)
                if let close {
                    Button(action: close) {
                        Image(systemName: "sidebar.left")
                            .font(.system(size: 17, weight: .regular))
                            .foregroundStyle(p.text)
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Hide Sidebar")
                }
            }
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    NavRow(icon: .symbol("tray"), title: "All Sessions", count: store.count(.all),
                           selected: !store.showingPages && store.filter == .all) { store.showingPages = false; store.filter = .all }
                    NavRow(icon: .symbol("flag"), title: "Flagged", count: store.count(.flagged),
                           selected: !store.showingPages && store.filter == .flagged) { store.showingPages = false; store.filter = .flagged }
                    // Nov 14 2026: Pages (Mac: the sidebar's Pages entry). Swaps sessions for the Pages grid. Up here,
                    // not under Workspace: a long label list pushed it off screen (the Mac collapses Labels).
                    NavRow(icon: .symbol("square.grid.2x2"), title: "Pages", count: store.pages.count,
                           selected: store.showingPages) { store.showingPages = true }

                    // Nov 14 2026: Projects (Mac: the sidebar's Projects list). Tapping one shows its sessions, and
                    // New Session then starts inside it; long-press a project to start one straight away.
                    if !store.activeProjects.isEmpty {
                        SectionHeader("Projects")
                        ForEach(store.activeProjects) { pr in
                            NavRow(icon: .tinted("folder", pr.color.map { Color(hex: $0) }), title: pr.name,
                                   count: store.count(.project(pr.id)),
                                   selected: !store.showingPages && store.filter == .project(pr.id)) {
                                store.showingPages = false; store.filter = .project(pr.id)
                            }
                            .contextMenu {
                                Button { Task { await newSession(in: pr) } } label: { Label("New Session in \(pr.name)", systemImage: "square.and.pencil") }
                                    .disabled(!store.state.isConnected)
                            }
                        }
                    }

                    if !store.statuses.isEmpty {
                        SectionHeader("Statuses")
                        ForEach(store.statuses) { s in
                            NavRow(icon: .status(s.id), title: s.label, count: store.count(.status(s.id)),
                                   selected: !store.showingPages && store.filter == .status(s.id)) { store.showingPages = false; store.filter = .status(s.id) }
                        }
                    }
                    if !store.labels.isEmpty {
                        SectionHeader("Labels")
                        ForEach(store.labels) { l in
                            NavRow(icon: .dot(p.entity(l.color) ?? p.textTertiary), title: l.name, count: nil,
                                   selected: !store.showingPages && store.filter == .label(l.id), indent: l.depth) { store.showingPages = false; store.filter = .label(l.id) }
                        }
                    }
                    SectionHeader("Workspace")
                    NavRow(icon: .symbol("powerplug"), title: "Sources", count: store.sources.count,
                           selected: false) { showSources = true }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
            Divider().overlay(p.borderSubtle)
            NavRow(icon: .symbol("gearshape"), title: "Settings", count: nil, selected: false) { app.showSettings = true }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
        }
        .background(p.navigator.ignoresSafeArea())
        .environment(\.palette, p)
        .toolbar(.hidden, for: .navigationBar)
        // Narrow window: picking a filter tucks the sidebar away so the list it changed is visible.
        .onChange(of: store.filter) { _, _ in close?() }
        .sheet(isPresented: $showSources) {
            NavigationStack { SourcesView(store: store) }.modifier(PaletteProvider())
        }
    }
}

extension SidebarView {
    func newSession(in pr: ProjectInfo) async {
        store.showingPages = false
        store.filter = .project(pr.id)
        store.search = ""
        guard let id = await store.createSession(projectId: pr.id) else { return }
        store.selectedSessionId = id
        store.phonePath = [id]
    }
}

private struct SectionHeader: View {
    let title: String
    @Environment(\.palette) private var p
    init(_ t: String) { title = t }
    var body: some View {
        Text(title)
            .font(.system(size: ts(12), weight: .semibold))
            .foregroundStyle(p.textTertiary)
            .padding(.horizontal, 10)
            .padding(.top, 16)
            .padding(.bottom, 4)
    }
}

enum NavIcon {
    case symbol(String)
    case status(String)
    case dot(Color)
    case tinted(String, Color?)
}

struct NavRow: View {
    let icon: NavIcon
    let title: String
    let count: Int?
    let selected: Bool
    var indent: Int = 0
    let action: () -> Void
    @Environment(\.palette) private var p

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Group {
                    switch icon {
                    case .symbol(let s): Image(systemName: s).font(.system(size: ts(14)))
                    case .status(let id): StatusGlyph(statusId: id, size: 14)
                    case .dot(let c): Circle().fill(c).frame(width: 9, height: 9)
                    case .tinted(let s, let c):
                        Image(systemName: s).font(.system(size: ts(14)))
                            .foregroundStyle(c ?? (selected ? p.text : p.textSecondary))
                    }
                }
                .frame(width: 18)
                .foregroundStyle(selected ? p.text : p.textSecondary)
                Text(title)
                    .font(.system(size: ts(14), weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? p.text : p.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let count, count > 0 {
                    Text("\(count)").font(.system(size: ts(12))).monospacedDigit().foregroundStyle(p.textTertiary)
                }
            }
            .padding(.leading, 10 + CGFloat(indent) * 14)
            .padding(.trailing, 10)
            .frame(minHeight: 34)
            .background(selected ? p.fillSelected : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Server switcher

struct ServerButton: View {
    @ObservedObject var store: WorkspaceStore
    var compact = false
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var profiles: ProfileStore
    @Environment(\.palette) private var p

    var body: some View {
        Menu {
            Section("Servers") {
                ForEach(profiles.profiles) { prof in
                    Button {
                        app.activate(prof.id)
                    } label: {
                        if prof.id == store.profile.id {
                            Label(prof.name, systemImage: "checkmark")
                        } else {
                            Text(prof.name)
                        }
                    }
                }
            }
            Section {
                Button { app.addServer = AddServerRequest() } label: { Label("Add Server", systemImage: "qrcode.viewfinder") }
                Button { app.showSettings = true } label: { Label("Manage Servers", systemImage: "gearshape") }
            }
        } label: {
            HStack(spacing: 9) {
                ServerAvatar(profile: store.profile, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(store.profile.name)
                        .font(.system(size: ts(14), weight: .semibold))
                        .foregroundStyle(p.text)
                        .lineLimit(1)
                    ConnectionLine(store: store)
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: ts(11), weight: .semibold))
                    .foregroundStyle(p.textTertiary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(p.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(p.border, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ConnectionLine: View {
    @ObservedObject var store: WorkspaceStore
    @Environment(\.palette) private var p

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: ts(11.5))).foregroundStyle(p.textTertiary).lineLimit(1)
        }
    }

    private var color: Color {
        switch store.state {
        case .connected: p.successRaw
        case .connecting, .idle: p.infoRaw
        default: p.destructiveRaw
        }
    }

    private var text: String {
        switch store.state {
        case .connected: store.serverVersion.map { "Connected · \($0)" } ?? "Connected"
        case .connecting: "Connecting…"
        case .idle: "Not connected"
        case .unreachable: "Can't reach server"
        case .authFailed: "Token rejected"
        case .failed: "Connection failed"
        }
    }
}
