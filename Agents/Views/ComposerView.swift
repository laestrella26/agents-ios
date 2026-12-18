import SwiftUI
import PhotosUI

// MARK: - Composer (Mac: app-shell/input/FreeFormInput.tsx)
// Raised card: text field, then a bar with model, permission mode and sources pills, and send/stop.

struct ComposerView: View {
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var chat: ChatModel
    @Environment(\.palette) private var p
    @Environment(\.horizontalSizeClass) private var hSize
    @State private var text = ""
    @State private var showSources = false
    @StateObject private var dictation = Dictation()
    @State private var uploads: [Upload] = []
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showFiles = false
    @FocusState private var focused: Bool
    @AppStorage("returnSends") private var returnSends = false
    @State private var shiftReturn = false
    /// Hover to write (Nov 7 2026, feedback: "just like the earlier app's agents view"): the Pencil hovering over the box
    /// swaps the text field for a handwriting pad (iPad only).
    @State private var showWrite = false

    private var canSend: Bool { canSendText(text) }

    private static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? b : a + " " + b
    }

    private func canSendText(_ t: String) -> Bool {
        (!t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !uploads.isEmpty) && store.state.isConnected
    }

    private func send() {
        let t = text
        let u = uploads
        text = ""
        uploads = []
        Drafts.save("", store.profile.id, chat.sessionId)
        // Dec 8 2026: the widget mic's new session asks the Mini where its first message belongs.
        let fresh = !chat.items.contains { if case .user = $0 { return true }; return false }
        if store.triageSessionId == chat.sessionId, u.isEmpty, fresh {
            store.triageSessionId = nil
            Task { await store.sendTriaged(t, from: chat) }
        } else {
            Task { await chat.send(t, uploads: u) }
        }
        keepFocusForKeyboard()
        // Nov 11 2026 (feedback: the sent message stayed in the box): the keyboard can finish its own Return / autocorrect
        // a moment after we clear, and put the old text back. Clear again once it has, if it's still the sent text.
        let sent = t.trimmingCharacters(in: .whitespacesAndNewlines)
        for delay in [0.05, 0.25, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                ComposerImagePaste.shared.clearIfShowing(sent)
                let now = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !now.isEmpty, now == sent || sent.hasPrefix(now) || now.hasPrefix(sent) {
                    text = ""
                    Drafts.save("", store.profile.id, chat.sessionId)
                }
            }
        }
    }

    /// Dec 17 2026 (feedback, iPad Pro + Magic Keyboard: "after it sends my cursor just doesn't sit in the field anymore"):
    /// with a hardware keyboard the box keeps (or gets) the cursor after a send and when a session opens. Touch-only
    /// devices keep the old behavior, where the keyboard goes away.
    private func keepFocusForKeyboard() {
        guard HardwareKeyboard.isConnected else { return }
        for delay in [0.05, 0.35, 0.9] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if dictation.phase == .idle, !showWrite, !focused { focused = true }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !skillMatches.isEmpty { skillSuggestions }
            if !uploads.isEmpty { uploadChips }
            if showWrite {
                InlineHandwritePanel(
                    accent: p.accentSolid,
                    secondary: p.textSecondary,
                    onText: { t in
                        text = Self.join(text, t)
                        withAnimation(.easeInOut(duration: 0.2)) { showWrite = false }
                    },
                    onInkImage: { img in
                        if let d = img.jpegData(compressionQuality: 0.9),
                           let u = Uploads.image(named: "handwritten-\(uploads.count + 1).jpg", from: d) { uploads.append(u) }
                        withAnimation(.easeInOut(duration: 0.2)) { showWrite = false }
                    },
                    onSend: { t in
                        // Stays open, cleared, for the next message (as in the earlier app). Edit and Cancel close it.
                        text = Self.join(text, t)
                        if canSend { send() }
                    },
                    onCancel: { withAnimation(.easeInOut(duration: 0.2)) { showWrite = false } },
                    useMini: store.profile.usesRelay)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if dictation.phase == .idle {
                TextField(chat.items.isEmpty ? "What would you like to work on?" : "Type a message...", text: $text, axis: .vertical)
                    .font(Fonts.body)
                    .foregroundStyle(p.text)
                    .lineLimit(1...8)
                    .focused($focused)
                    .submitLabel(returnSends ? .send : .return)
                    // Hardware keyboard: Shift-Return still makes a new line when Return sends.
                    .onKeyPress(.return, phases: .down) { k in
                        // Dec 17 2026 (Magic Keyboard): Cmd-Return always sends, whatever the Return setting.
                        if k.modifiers.contains(.command) {
                            if canSendText(text) { send() }
                            return .handled
                        }
                        if returnSends && k.modifiers.contains(.shift) { shiftReturn = true; return .ignored }
                        // Nov 21 2026 (feedback, Magic Keyboard): the newline-diff path in onChange missed hardware
                        // Return. Send straight from the key press; the software keyboard still goes via onChange.
                        if returnSends {
                            if canSendText(text) { send() }
                            return .handled
                        }
                        return .ignored
                    }
                    // Dec 17 2026: Esc stops a running agent (like the stop button), else puts the focus down.
                    .onKeyPress(.escape, phases: .down) { _ in
                        if chat.isProcessing {
                            Task { await chat.stop() }
                        } else {
                            focused = false
                        }
                        return .handled
                    }
                    // Nov 7 2026 : only the placeholder's own width took a tap. Full width, and the whole row.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                    .padding(.top, 4)
            } else {
                waveform
            }
            if let e = dictation.error {
                Text(e).font(Fonts.caption).foregroundStyle(p.destructiveText).padding(.horizontal, 4)
            }
            HStack(spacing: 6) {
                attachMenu
                modelMenu
                modeMenu
                Button { showSources = true } label: {
                    pill(icon: "powerplug", text: sourcesText)
                }
                .buttonStyle(.plain)
                Spacer(minLength: 4)
                micButton
                sendButton
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        // a tap on blank card space starts typing; off while the pad is open, so a Pencil dot isn't a tap
        .gesture(TapGesture().onEnded { if dictation.phase == .idle { focused = true } }, including: showWrite ? .none : .all)
        .background {
            if hSize == .regular && !showWrite && dictation.phase == .idle {
                PencilHoverDetector {
                    focused = false
                    withAnimation(.easeInOut(duration: 0.2)) { showWrite = true }
                }
            }
        }
        .background(p.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(p.border, lineWidth: 1))
        .shadow(color: .black.opacity(p.isDark ? 0.35 : 0.06), radius: 10, y: 3)
        // Leaving the chat mid-dictation stops the mic instead of leaving it running (Nov 20 2026).
        .onDisappear { dictation.cancel() }
        // Drafts survive session switches and the app being closed in the background (Nov 6 2026), one per
        // server + session, kept on the device until sent.
        .onAppear {
            if text.isEmpty { text = Drafts.load(store.profile.id, chat.sessionId) }
            pickUpIncoming()
            keepFocusForKeyboard()
        }
        // Pasting images (Nov 26 2026): the keyboard's copied-image chip, Edit > Paste and Cmd-V attach the image.
        .onChange(of: focused) { _, f in if f { installImagePaste() } }
        #if targetEnvironment(simulator)
        .onAppear {
            // AGENTS_PASTE_TEST=1: focus, put an image on the pasteboard and paste it (sim test hook).
            guard ProcessInfo.processInfo.environment["AGENTS_PASTE_TEST"] == "1" else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { focused = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.5) {
                let img = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200)).image { c in
                    UIColor.systemPurple.setFill(); c.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
                }
                UIPasteboard.general.image = img
                UIResponder.firstResponderNow?.paste(nil)
            }
        }
        #endif
        // The session may already be on screen when a share-sheet hand-off arrives (Nov 24 2026).
        .onChange(of: store.autoDictate) { _, _ in pickUpIncoming() }
        // Dec 8 2026: triage "maybe" (see WorkspaceStore.sendTriaged). Held until she picks.
        .alert(store.triageAsk.map { "Add to “\($0.name)”?" } ?? "",
               isPresented: Binding(get: { store.triageAsk?.id == chat.sessionId },
                                    set: { _ in })) {   // the buttons answer; closing alone must not send twice
            Button("Add there") { Task { await store.resolveTriage(addThere: true) } }
            Button("Keep as new session", role: .cancel) { Task { await store.resolveTriage(addThere: false) } }
        } message: {
            Text("This looks like it might continue that session.")
        }
        .onChange(of: text) { old, t in
            // A keyboard image chip leaves an attachment character; lift it into an upload (Nov 27 2026).
            // (No blanket U+FFFC strip here: keyboard dictation uses that character as its placeholder.)
            // Return to Send (Settings, Nov 7 2026, for another user): a single typed newline sends instead. A pasted
            // multi-line block (more than one character added) is left alone.
            if returnSends, !shiftReturn, t.count == old.count + 1,
               t.filter({ $0 == "\n" }).count > old.filter({ $0 == "\n" }).count {
                var stripped = t
                if let i = zip(t.indices, old).first(where: { t[$0.0] != $0.1 })?.0 ?? t.indices.last { stripped.remove(at: i) }
                text = stripped
                if canSendText(stripped) { send() }
                return
            }
            shiftReturn = false
            Drafts.save(t, store.profile.id, chat.sessionId)
        }
        .onChange(of: chat.restoreDraft) { _, t in
            if let t, !t.isEmpty { text = text.isEmpty ? t : t + "\n" + text; chat.restoreDraft = nil }
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 6, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            Task {
                for (i, item) in items.enumerated() {
                    if let d = try? await item.loadTransferable(type: Data.self),
                       let u = Uploads.image(named: "photo-\(i + 1).jpg", from: d) { uploads.append(u) }
                }
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { uploads += urls.compactMap(Uploads.file(url:)) }
        }
        .sheet(isPresented: $showSources) {
            NavigationStack { SessionSourcesView(store: store, chat: chat) }
                .presentationDetents([.medium, .large])
                .modifier(PaletteProvider())
        }
    }

    private var sourcesText: String {
        let on = chat.enabledSources.compactMap { slug in store.sources.first { $0.slug == slug }?.name }
        if hSize == .compact { return on.isEmpty ? "0" : "\(on.count)" }
        if on.isEmpty { return "Sources" }
        if on.count <= 2 { return on.joined(separator: ", ") }
        return "\(on.prefix(2).joined(separator: ", ")) +\(on.count - 2)"
    }

    // MARK: Skill picker (Mac: type @ for the mention menu; the earlier app: /). Inserts [skill:slug].

    /// The word being typed, if it starts with @ or / at the start of the text or after a space.
    private var skillQuery: String? {
        let tail = text.split(separator: " ", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        guard let first = tail.first, first == "@" || first == "/", !tail.contains("\n") else { return nil }
        return String(tail.dropFirst()).lowercased()
    }

    private var skillMatches: [SkillInfo] {
        guard let q = skillQuery else { return [] }
        let list = store.skills.filter { q.isEmpty || $0.slug.lowercased().contains(q) || $0.name.lowercased().contains(q) }
        return Array(list.prefix(6))
    }

    private func insertSkill(_ s: SkillInfo) {
        var words = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        if !words.isEmpty { words.removeLast() }
        words.append("[skill:\(s.slug)] ")
        text = words.joined(separator: " ")
    }

    private var skillSuggestions: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(skillMatches) { s in
                Button { insertSkill(s) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles").font(.system(size: ts(13))).foregroundStyle(p.accentText).frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.name).font(.system(size: ts(14), weight: .medium)).foregroundStyle(p.text).lineLimit(1)
                            if let d = s.description {
                                Text(d).font(.system(size: ts(12))).foregroundStyle(p.textTertiary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(p.sunken, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func installImagePaste() {
        // The text view becomes first responder a moment after the focus change.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard let tv = UIResponder.firstResponderNow as? UITextView else { return }
            ComposerImagePaste.shared.install(on: tv) { data in
                if let u = Uploads.image(named: "pasted-\(uploads.count + 1).jpg", from: data) { uploads.append(u) }
            }
        }
    }

    /// Widget voice button / share-sheet mic: this session opens with the shared text and files, already listening.
    private func pickUpIncoming() {
        if let d = store.incomingDraft, d.sessionId == chat.sessionId {
            store.incomingDraft = nil
            if !d.text.isEmpty { text = Self.join(text, d.text) }
            uploads += d.uploads
        }
        if store.autoDictate == chat.sessionId, dictation.phase == .idle {
            store.autoDictate = nil
            Task { await dictation.start(useRelay: store.profile.usesRelay, hints: store.profile.dictationHints) }
        }
    }

    // Option A: mic beside Send. Tap to record, red stop to finish; text lands in the box to edit.
    @ViewBuilder private var micButton: some View {
        switch dictation.phase {
        case .idle:
            Button {
                focused = false
                Task { await dictation.start(useRelay: store.profile.usesRelay, hints: store.profile.dictationHints) }
            } label: {
                Image(systemName: "mic")
                    .font(.system(size: ts(15), weight: .medium))
                    .foregroundStyle(p.textSecondary)
                    .frame(width: 30, height: 30)
                    .background(p.fillBubble, in: Circle())
            }
            .accessibilityLabel("Dictate")
        case .recording:
            Button {
                Task {
                    if let t = await dictation.stop() {
                        text = text.isEmpty ? t : text + (text.hasSuffix(" ") || text.hasSuffix("\n") ? "" : " ") + t
                    }
                }
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: ts(11), weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(p.destructiveRaw, in: Circle())
            }
            .accessibilityLabel("Stop dictating")
        case .starting, .finishing:
            ProgressView().controlSize(.small).frame(width: 30, height: 30)
        }
    }

    private var waveform: some View {
        HStack(spacing: 8) {
            HStack(alignment: .center, spacing: 3) {
                ForEach(Array(dictation.levels.enumerated()), id: \.offset) { _, l in
                    Capsule().fill(p.accentSolid).frame(width: 3, height: max(4, 26 * l))
                }
            }
            .frame(height: 28)
            .animation(.linear(duration: 0.08), value: dictation.levels)
            Spacer(minLength: 4)
            if let mic = dictation.externalMic {
                // Dec 1 2026: a connected headset is listening, not the phone (it may not even be near her).
                Label(mic, systemImage: "headphones")
                    .font(Fonts.labelSm).lineLimit(1).foregroundStyle(.orange)
            }
            if dictation.phase == .finishing {
                Text("Transcribing…").font(Fonts.labelSm).foregroundStyle(p.textTertiary)
            } else {
                Text(String(format: "%d:%02d", Int(dictation.elapsed) / 60, Int(dictation.elapsed) % 60))
                    .font(Fonts.labelSm).monospacedDigit().foregroundStyle(p.textTertiary)
                Button("Cancel") { dictation.cancel() }
                    .font(Fonts.labelSm).foregroundStyle(p.textSecondary)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    @ViewBuilder private var sendButton: some View {
        if chat.isProcessing && text.isEmpty {
            Button { Task { await chat.stop() } } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: ts(11), weight: .bold))
                    .foregroundStyle(p.paper)
                    .frame(width: 30, height: 30)
                    .background(p.text, in: Circle())
            }
            .accessibilityLabel("Stop")
        } else {
            Button { send() } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: ts(14), weight: .bold))
                    .foregroundStyle(canSend ? p.onAccent : p.textDisabled)
                    .frame(width: 30, height: 30)
                    .background(canSend ? p.accentSolid : p.fillPressed, in: Circle())
            }
            .disabled(!canSend)
            .accessibilityLabel("Send")
        }
    }

    // Mac FreeFormInput: paperclip opens the file picker; on iOS, Photos or Files.
    private var attachMenu: some View {
        Menu {
            Button { showPhotos = true } label: { Label("Photos", systemImage: "photo.on.rectangle") }
            Button { showFiles = true } label: { Label("Files", systemImage: "folder") }
            if UIPasteboard.general.hasImages {
                Button {
                    if let img = UIPasteboard.general.image, let d = img.pngData(),
                       let u = Uploads.image(named: "pasted.png", from: d) { uploads.append(u) }
                } label: { Label("Paste Image", systemImage: "doc.on.clipboard") }
            }
        } label: {
            Image(systemName: "paperclip")
                .font(.system(size: ts(15)))
                .foregroundStyle(p.textTertiary)
                .frame(width: 28, height: 28)
        }
        .accessibilityLabel("Attach")
    }

    private var uploadChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(uploads) { u in
                    HStack(spacing: 6) {
                        if let d = u.preview, let img = UIImage(data: d) {
                            Image(uiImage: img).resizable().scaledToFill()
                                .frame(width: 28, height: 28)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else {
                            Image(systemName: u.kind == "pdf" ? "doc.richtext" : "doc")
                                .font(.system(size: ts(14))).foregroundStyle(p.textTertiary).frame(width: 28, height: 28)
                        }
                        Text(u.name).font(Fonts.labelSm).foregroundStyle(p.textSecondary).lineLimit(1).frame(maxWidth: 140)
                        Button { uploads.removeAll { $0.id == u.id } } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: ts(14))).foregroundStyle(p.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, 4).padding(.trailing, 8).padding(.vertical, 4)
                    .background(p.sunken, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }

    private var modelMenu: some View {
        Menu {
            Button { Task { await chat.setModel(nil, connection: nil) } } label: {
                Text("Workspace default" + (store.defaultModelName.map { " (\($0))" } ?? ""))
            }
            ForEach(store.llmConnections.filter(\.isAuthenticated)) { c in
                Section(c.name) {
                    ForEach(c.models) { m in
                        Button { Task { await chat.setModel(m.id, connection: c.slug) } } label: {
                            if m.id == chat.model && (chat.connection == nil || chat.connection == c.slug) {
                                Label(m.name, systemImage: "checkmark")
                            } else { Text(m.name) }
                        }
                    }
                }
            }
        } label: {
            pill(icon: "sparkle", text: store.modelName(chat.model, connection: chat.connection), chevron: true)
        }
    }

    private var modeMenu: some View {
        Menu {
            ForEach(PermissionMode.allCases) { m in
                Button { Task { await chat.setPermissionMode(m) } } label: {
                    Label {
                        Text(m.label)
                        Text(m.blurb)
                    } icon: { Image(systemName: m == chat.permissionMode ? "checkmark" : m.symbol) }
                }
            }
        } label: {
            pill(icon: chat.permissionMode.symbol, text: chat.permissionMode.label, tint: modeTint)
        }
    }

    private var modeTint: Color? {
        switch chat.permissionMode {
        case .safe: p.textSecondary
        case .ask: p.infoText
        case .guarded: p.accentText
        case .allowAll: p.successText
        }
    }

    /// Phones at big text sizes: pills show just their icon so nothing truncates to "…".
    private var iconOnly: Bool { hSize == .compact && TextSize.current.factor >= 1.25 }

    private func pill(icon: String, text: String, chevron: Bool = false, tint: Color? = nil) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: ts(11)))
            if !iconOnly { Text(text).lineLimit(1) }
            if chevron { Image(systemName: "chevron.down").font(.system(size: ts(8), weight: .bold)) }
        }
        .font(.system(size: ts(12.5), weight: .medium))
        .foregroundStyle(tint ?? p.textSecondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(p.fillBubble, in: Capsule())
    }
}

// MARK: - Permission prompt (Mac: input/structured/PermissionRequest.tsx)

struct PermissionPanel: View {
    let request: PermissionRequest
    let respond: (_ allowed: Bool, _ always: Bool) -> Void
    @Environment(\.palette) private var p

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(p.infoRaw)
                Text("Permission required").font(.system(size: ts(14.5), weight: .semibold)).foregroundStyle(p.text)
            }
            (Text("Tool: ").fontWeight(.medium).foregroundColor(p.text)
             + Text(request.toolName).font(Fonts.mono).foregroundColor(p.text))
                .font(Fonts.labelSm)
            if let d = request.description, !d.isEmpty {
                Text(d).font(Fonts.labelSm).foregroundStyle(p.textSecondary)
            }
            if let c = request.command, !c.isEmpty {
                ScrollView {
                    Text(c)
                        .font(Fonts.mono)
                        .foregroundStyle(p.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(maxHeight: 140)
                .fixedSize(horizontal: false, vertical: true)
                .background(p.sunken, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if let r = request.reason, !r.isEmpty {
                Text(r).font(Fonts.labelSm).foregroundStyle(p.textSecondary)
            }
            if !request.risks.isEmpty {
                HStack(spacing: 4) {
                    ForEach(request.risks, id: \.self) { k in
                        Text(PermissionRequest.riskLabel(k))
                            .font(.system(size: ts(11.5), weight: .medium))
                            .foregroundStyle(p.destructiveText)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(p.destructiveTint, in: Capsule())
                    }
                }
            }
            HStack(spacing: 8) {
                action("Allow", primary: true) { respond(true, false) }
                action("Always Allow") { respond(true, true) }
                action("Deny") { respond(false, false) }
            }
            Label("\"Always Allow\" remembers this for the session", systemImage: "arrow.clockwise")
                .font(Fonts.caption)
                .foregroundStyle(p.textTertiary)
        }
        .padding(14)
        .background(p.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(p.infoRaw.opacity(0.55), lineWidth: 1.5))
        .shadow(color: .black.opacity(p.isDark ? 0.35 : 0.08), radius: 12, y: 3)
    }

    private func action(_ title: String, primary: Bool = false, _ f: @escaping () -> Void) -> some View {
        Button(action: f) {
            Text(title)
                .font(.system(size: ts(14), weight: .semibold))
                .foregroundStyle(primary ? p.onAccent : p.text)
                .frame(maxWidth: .infinity)
                .frame(height: 38)
                .background(primary ? p.accentSolid : p.fillBubble, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Per-session sources (sessions:command setSources)

struct SessionSourcesView: View {
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var chat: ChatModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p

    var body: some View {
        List {
            Section {
                ForEach(store.sources.filter(\.enabled)) { s in
                    Toggle(isOn: Binding(
                        get: { chat.enabledSources.contains(s.slug) },
                        set: { on in
                            var list = chat.enabledSources.filter { $0 != s.slug }
                            if on { list.append(s.slug) }
                            Task { await chat.setSources(list) }
                        })) {
                        SourceLabel(source: s)
                    }
                }
            } footer: {
                Text("Sources turned on here are available to the agent in this session.")
            }
        }
        .navigationTitle("Sources")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}

struct SourceLabel: View {
    let source: SourceInfo
    @Environment(\.palette) private var p
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(source.name).font(.system(size: ts(15), weight: .medium)).foregroundStyle(p.text)
                if !source.connected {
                    Text("Needs auth").font(.system(size: ts(11), weight: .medium)).foregroundStyle(p.infoText)
                        .padding(.horizontal, 6).padding(.vertical, 1).background(p.infoTint, in: Capsule())
                }
            }
            if let t = source.tagline { Text(t).font(Fonts.labelSm).foregroundStyle(p.textTertiary).lineLimit(2) }
        }
    }
}

struct SourcesView: View {
    @ObservedObject var store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var reconnect = SourceReconnect()
    @Environment(\.palette) private var p

    var body: some View {
        List { Group {
            // Nov 17 2026 (a source's password changed while away from home): sources that need signing in come first.
            let broken = store.sources.filter { $0.enabled && $0.needsSignIn }
            if !broken.isEmpty {
                Section {
                    ForEach(broken) { s in row(s) }
                } header: { Text("Needs Sign-In") } footer: {
                    Text("Reconnect opens the sign-in page. When you're done, come back here.")
                }
            }
            Section("Active") {
                ForEach(store.sources.filter { $0.enabled && !$0.needsSignIn }) { s in row(s) }
            }
            let off = store.sources.filter { !$0.enabled }
            if !off.isEmpty {
                Section("Inactive") { ForEach(off) { s in row(s) } }
            }
        }.listRowBackground(p.raised) }
        .modifier(ThemedList())
        .navigationTitle("Sources")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .sheet(item: $reconnect.page, onDismiss: { reconnect.sheetClosed(store) }) { pg in
            SafariSheet(url: pg.url).ignoresSafeArea()
        }
        .alert(reconnect.alertTitle, isPresented: $reconnect.showAlert) {
            Button("OK", role: .cancel) {}
        } message: { Text(reconnect.alertMessage) }
    }

    @ViewBuilder private func row(_ s: SourceInfo) -> some View {
        HStack(spacing: 10) {
            SourceLabel(source: s)
            Spacer(minLength: 4)
            if s.oauth {
                if reconnect.busySlug == s.slug {
                    ProgressView()
                } else if s.needsSignIn {
                    Button("Reconnect") { reconnect.start(s, store: store) }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }
            }
        }
        .contextMenu {
            if s.oauth {
                Button { reconnect.start(s, store: store) } label: { Label("Reconnect \(s.name)", systemImage: "arrow.triangle.2.circlepath") }
            }
        }
        .swipeActions(edge: .trailing) {
            if s.oauth && !s.needsSignIn {
                Button { reconnect.start(s, store: store) } label: { Label("Reconnect", systemImage: "arrow.triangle.2.circlepath") }.tint(.blue)
            }
        }
    }
}

enum Drafts {
    private static func key(_ profile: UUID, _ session: String) -> String { "draft.\(profile.uuidString).\(session)" }
    static func load(_ profile: UUID, _ session: String) -> String { UserDefaults.standard.string(forKey: key(profile, session)) ?? "" }
    static func save(_ text: String, _ profile: UUID, _ session: String) {
        let k = key(profile, session)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { UserDefaults.standard.removeObject(forKey: k) }
        else { UserDefaults.standard.set(text, forKey: k) }
    }
}
