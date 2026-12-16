import SwiftUI

/// Dec 8 2026 (feedback: "a pop-up similar to the share sheet that happens first rather than starting to dictate in a
/// session directly"; then "if the agent is pretty confident, it'll just go to that session. But if it's not, it could
/// show me options for what it thinks I might mean, and then I can click it"). The widget's mic opens this panel and
/// starts listening. When she stops, the Mini's triage (/api/agent/triage) runs: a confident match gets the message
/// straight away; otherwise its guesses are listed first, and tapping any row sends there. Nothing is created
/// until a row is picked (New session creates one).
struct VoiceCaptureRequest: Identifiable {
    let id = UUID()
    let projectId: String?
    /// The session on screen when the widget was tapped (triage hint).
    let viewing: String?
}

/// Presents the panel for store.voiceCapture over whichever layout is showing.
struct VoiceCaptureHost: ViewModifier {
    @ObservedObject var store: WorkspaceStore
    func body(content: Content) -> some View {
        content.sheet(item: $store.voiceCapture) { req in
            VoiceCaptureView(store: store, req: req)
                .modifier(PaletteProvider())
                .presentationDetents([.large])
                .interactiveDismissDisabled(true)
        }
    }
}

struct VoiceCaptureView: View {
    @ObservedObject var store: WorkspaceStore
    let req: VoiceCaptureRequest
    @StateObject private var dictation = Dictation()
    @State private var text = ""
    @State private var guesses: [(id: String, name: String, confidence: Double)] = []
    /// Project for a new session: starts as the widget's, then triage's suggestion unless she picked one herself.
    @State private var newProject: String?
    @State private var projectPicked = false
    @State private var projectSuggested = false
    @State private var triaging = false
    @State private var sending = false
    @State private var error: String?
    @State private var query = ""
    @State private var showCount = 8
    @FocusState private var focused: Bool
    @Environment(\.palette) private var p
    @Environment(\.dismiss) private var dismiss

    private var listening: Bool { dictation.phase != .idle }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var recent: [SessionSummary] {
        let q = query.lowercased()
        return store.sessions
            .filter { s in !s.isArchived && !s.hidden && !guesses.contains { $0.id == s.id } }
            .filter { q.isEmpty || $0.title.lowercased().contains(q) || ($0.preview ?? "").lowercased().contains(q) }
            .sorted { $0.lastMessageAt > $1.lastMessageAt }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    messageCard.padding(.horizontal, 16).padding(.top, 8)
                    if let e = error ?? dictation.error {
                        Label(e, systemImage: "exclamationmark.triangle").font(Fonts.labelSm).foregroundStyle(p.destructiveText)
                            .padding(.horizontal, 18).padding(.top, 8)
                    }
                    header(guesses.isEmpty ? "SEND TO" : "DID YOU MEAN")
                    if triaging {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small).frame(width: 20)
                            Text("Finding the right session…").font(.system(size: 15)).foregroundStyle(p.textTertiary)
                        }
                        .padding(.horizontal, 20).padding(.vertical, 9)
                    }
                    ForEach(guesses, id: \.id) { g in
                        option(id: g.id,
                               icon: AnyView(Image(systemName: "sparkles").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.accentSolid)),
                               title: g.name, subtitle: g.confidence >= 0.6 ? "Likely" : "Maybe")
                    }
                    if !guesses.isEmpty { header("OR") }
                    option(id: nil, icon: AnyView(Image(systemName: "plus").font(.system(size: 15, weight: .semibold)).foregroundStyle(p.accentSolid)),
                           title: "New session",
                           subtitle: project.map { "in \($0.name)" + (projectSuggested && !projectPicked ? " · suggested" : "") })
                    if !store.activeProjects.isEmpty { projectRow.padding(.horizontal, 16).padding(.top, 2).padding(.bottom, 4) }
                    searchBar.padding(.horizontal, 16).padding(.vertical, 6)
                    ForEach(recent.prefix(showCount)) { s in
                        option(id: s.id, icon: AnyView(StatusGlyph(statusId: s.status, size: 15)),
                               title: s.title, subtitle: SessionAge.text(Date(timeIntervalSince1970: s.lastMessageAt / 1000)))
                    }
                    if recent.count > showCount {
                        Button { showCount += 10 } label: {
                            Text("Show more (\(recent.count - showCount))").font(.system(size: 14, weight: .medium)).foregroundStyle(p.accentText)
                                .padding(.horizontal, 20).padding(.vertical, 10)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                if sending {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Sending…").font(Fonts.labelSm).foregroundStyle(p.textTertiary) }
                        .frame(maxWidth: .infinity).padding(.vertical, 12).background(p.paper)
                } else if !listening && !trimmed.isEmpty {
                    Text("Tap where it should go").font(Fonts.labelSm).foregroundStyle(p.textTertiary)
                        .frame(maxWidth: .infinity).padding(.vertical, 10).background(p.paper)
                }
            }
            .background(p.paper)
            .navigationTitle("Voice to Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dictation.cancel(); store.voiceCapture = nil }
                }
            }
        }
        .tint(p.accentSolid)
        .task { newProject = req.projectId; await startListening() }
        .onDisappear { if dictation.phase != .idle { dictation.cancel() } }
    }

    // MARK: Message

    @ViewBuilder private var messageCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !trimmed.isEmpty || !listening {
                TextField(listening ? "" : "Say or type what you need", text: $text, axis: .vertical)
                    .font(Fonts.body).foregroundStyle(p.text)
                    .lineLimit(2...10)
                    .focused($focused)
            }
            if listening {
                HStack(spacing: 10) {
                    HStack(alignment: .center, spacing: 3) {
                        ForEach(Array(dictation.levels.enumerated()), id: \.offset) { _, l in
                            Capsule().fill(p.accentSolid).frame(width: 3, height: max(4, 26 * l))
                        }
                    }
                    .frame(height: 28)
                    .animation(.linear(duration: 0.08), value: dictation.levels)
                    Spacer(minLength: 4)
                    if let mic = dictation.externalMic {
                        Label(mic, systemImage: "headphones").font(Fonts.labelSm).lineLimit(1).foregroundStyle(.orange)
                    }
                    if dictation.phase == .finishing {
                        Text("Transcribing…").font(Fonts.labelSm).foregroundStyle(p.textTertiary)
                    } else {
                        Text(String(format: "%d:%02d", Int(dictation.elapsed) / 60, Int(dictation.elapsed) % 60))
                            .font(Fonts.labelSm).monospacedDigit().foregroundStyle(p.textTertiary)
                    }
                    micButton
                }
            } else {
                HStack {
                    Spacer()
                    micButton
                }
            }
        }
        .padding(12)
        .background(p.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(p.border, lineWidth: 1))
    }

    @ViewBuilder private var micButton: some View {
        switch dictation.phase {
        case .idle:
            Button { focused = false; Task { await startListening() } } label: {
                Image(systemName: "mic").font(.system(size: 15, weight: .medium)).foregroundStyle(p.textSecondary)
                    .frame(width: 34, height: 34).background(p.fillBubble, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dictate more")
        case .recording:
            Button { Task { await stopListening() } } label: {
                Image(systemName: "stop.fill").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 34, height: 34).background(p.destructiveRaw, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop dictating")
        case .starting, .finishing:
            ProgressView().controlSize(.small).frame(width: 34, height: 34)
        }
    }

    private func startListening() async {
        await dictation.start(useRelay: store.profile.usesRelay, hints: store.profile.dictationHints)
    }

    private func stopListening() async {
        guard let t = await dictation.stop(), !t.isEmpty else { return }
        let base = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = base.isEmpty ? t : base + " " + t
        await runTriage()
    }

    private func runTriage() async {
        triaging = true
        let s = await store.triageMatch(trimmed, exclude: nil, viewing: req.viewing)
        triaging = false
        guard let s else { guesses = []; return }
        if !projectPicked, let pid = s.projectId, store.activeProjects.contains(where: { $0.id == pid }) {
            newProject = pid
            projectSuggested = true
        }
        if s.confidence >= s.threshold, !listening {
            await send(to: s.id, matched: true)     // confident: straight there
            return
        }
        guesses = s.options.filter { $0.confidence >= 0.15 }
    }

    private func send(to target: String?, matched: Bool = false) async {
        let t = trimmed
        guard !t.isEmpty, !sending else { return }
        sending = true
        defer { sending = false }
        for _ in 0..<40 where !store.state.isConnected { try? await Task.sleep(for: .milliseconds(250)) }
        var sid = target
        if sid == nil {
            sid = await store.createSession(projectId: newProject)
            if sid != nil { store.filter = newProject.map { .project($0) } ?? .all; store.search = "" }
        }
        guard let sid else { error = "Couldn't start a session. Check the connection and try again."; return }
        store.showingPages = false
        store.selectedSessionId = sid
        store.voiceCapture = nil
        let chat = store.chat(sid)
        if matched {
            chat.items.append(.notice(id: "triage-" + UUID().uuidString,
                                      text: "Added here from the widget mic (it matched this session).", isError: false))
        }
        await chat.send(t)
    }

    private var project: ProjectInfo? { newProject.flatMap { id in store.activeProjects.first { $0.id == id } } }

    // Same as the share sheet's project row (Nov 30 2026).
    private var projectRow: some View {
        Menu {
            Button { newProject = nil; projectPicked = true } label: {
                if newProject == nil { Label("No project", systemImage: "checkmark") } else { Text("No project") }
            }
            Divider()
            ForEach(store.activeProjects) { pr in
                Button { newProject = pr.id; projectPicked = true } label: {
                    if pr.id == newProject { Label(pr.name, systemImage: "checkmark") } else { Text(pr.name) }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder").font(.system(size: 13, weight: .medium))
                    .foregroundStyle(project?.color.map { Color(hex: $0) } ?? p.textTertiary)
                    .frame(width: 20)
                Text("Project for a new session").font(.system(size: 14)).foregroundStyle(p.textSecondary)
                Spacer()
                Text(project?.name ?? "None").font(.system(size: 14, weight: .medium))
                    .foregroundStyle(project == nil ? p.textTertiary : p.text).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(p.textTertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(p.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(p.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: Rows (same look as the share sheet)

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(p.textTertiary)
            TextField("Search sessions", text: $query)
                .font(.system(size: 15)).foregroundStyle(p.text)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(p.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(p.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(p.border, lineWidth: 1))
    }

    private func header(_ t: String) -> some View {
        Text(t).font(.system(size: 12, weight: .semibold)).foregroundStyle(p.textTertiary)
            .padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 6)
    }

    /// Tapping a row sends there (Dec 8 2026: "show me options ... and then I can click it").
    private func option(id: String?, icon: AnyView, title: String, subtitle: String?) -> some View {
        let on = false
        return Button { focused = false; Task { await send(to: id) } } label: {
            HStack(spacing: 10) {
                icon.frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 15)).foregroundStyle(p.text).lineLimit(1)
                    if let subtitle { Text(subtitle).font(.system(size: 12)).foregroundStyle(p.textTertiary) }
                }
                Spacer()
                if on { Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(p.accentSolid) }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(on ? p.accentTint : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(listening || sending || trimmed.isEmpty)
        .opacity(listening || trimmed.isEmpty ? 0.5 : 1)
        .padding(.horizontal, 8)
    }
}
