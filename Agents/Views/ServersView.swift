import SwiftUI
import VisionKit

// MARK: - First run

struct WelcomeView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.palette) private var p

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "server.rack")
                .font(.system(size: ts(40), weight: .light))
                .foregroundStyle(p.accentSolid)
                .frame(width: 84, height: 84)
                .background(p.accentTint, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            Text("Connect to your Craft Agent").font(.system(size: ts(22), weight: .bold)).foregroundStyle(p.text)
            Text("Scan the QR code from your server, or paste its connection link.")
                .font(Fonts.label).foregroundStyle(p.textTertiary).multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Button { app.addServer = AddServerRequest() } label: {
                Text("Add Server").font(.system(size: ts(16), weight: .semibold)).frame(maxWidth: 280).frame(height: 46)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.roundedRectangle(radius: 12))
            Spacer(); Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(p.paper.ignoresSafeArea())
    }
}

// MARK: - Unreachable / auth banner above the session list

struct ConnectionBanner: View {
    @ObservedObject var store: WorkspaceStore
    @EnvironmentObject private var app: AppModel
    @Environment(\.palette) private var p
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon).font(.system(size: ts(16))).foregroundStyle(p.destructiveText).padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: ts(14), weight: .semibold)).foregroundStyle(p.text)
                    Text(detail).font(Fonts.labelSm).foregroundStyle(p.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                if case .unreachable = store.state, UIApplication.shared.canOpenURL(URL(string: "tailscale://")!) {
                    Button("Open Tailscale") { openURL(URL(string: "tailscale://")!) }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }
                if case .authFailed = store.state {
                    Button("Update Token") { app.addServer = AddServerRequest(editing: store.profile) }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }
                Button { store.retry() } label: { Label("Try Again", systemImage: "arrow.clockwise") }
                    .buttonStyle(.bordered).controlSize(.small)
            }
            if let d = store.lastLoaded, !store.sessions.isEmpty {
                Text("Showing sessions saved \(d.formatted(.relative(presentation: .named))).")
                    .font(Fonts.caption).foregroundStyle(p.textTertiary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.destructiveTint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var icon: String {
        if case .authFailed = store.state { return "key.slash" }
        return "wifi.slash"
    }

    private var title: String {
        switch store.state {
        case .unreachable: "Can't reach \(store.profile.name)"
        case .authFailed: "The server refused the token"
        default: "Connection problem"
        }
    }

    private var detail: String {
        switch store.state {
        case .unreachable:
            "\(store.profile.host) didn't answer. It's only reachable on Tailscale: check Tailscale is on, then try again."
        case .authFailed(let m): m
        case .failed(let m): m
        default: ""
        }
    }
}

// MARK: - Add / edit a server

struct AddServerView: View {
    let request: AddServerRequest
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var profiles: ProfileStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.palette) private var p

    @State private var name = ""
    @State private var url = ""
    @State private var token = ""
    @State private var workspaceId = ""
    @State private var selfSigned = false
    @State private var relayDictation = false
    @State private var dictationWords = ""
    @State private var pasteText = ""
    @State private var scanning = false
    @State private var testing = false
    @State private var error: String?
    @State private var workspaces: [(id: String, name: String)] = []

    private var isEdit: Bool { request.editing != nil }
    private var household: Bool {
        let h = (URL(string: url)?.host ?? url).lowercased()
        return !Home.host.isEmpty && h == Home.host
    }

    var body: some View {
        NavigationStack {
            Form {
                if !isEdit {
                    Section {
                        if DataScannerViewController.isSupported {
                            Button { scanning = true } label: { Label("Scan QR Code", systemImage: "qrcode.viewfinder") }
                        }
                        Button {
                            if let s = UIPasteboard.general.string { apply(s) }
                        } label: { Label("Paste Connection Link", systemImage: "doc.on.clipboard") }
                    } footer: {
                        Text("A link looks like craftagents://add?url=…&token=…. A desktop config.json \"remoteServer\" entry works too.")
                    }
                }
                Section("Server") {
                    TextField("Name (e.g. Home Mac)", text: $name)
                    TextField("wss://host:port", text: $url)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField(isEdit ? "Token (leave empty to keep)" : "Token", text: $token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Section {
                    if workspaces.count > 1 {
                        Picker("Workspace", selection: $workspaceId) {
                            ForEach(workspaces, id: \.id) { Text($0.name).tag($0.id) }
                        }
                    } else {
                        TextField("Workspace ID (optional)", text: $workspaceId)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .font(.system(size: ts(14), design: .monospaced))
                    }
                    Toggle("Self-signed certificate", isOn: $selfSigned)
                } footer: {
                    Text("Turn on for servers addressed by IP, like a Mac running the headless server with its own certificate.")
                }
                Section {
                    // Dec 12 2026: the relay choice only appears for household servers.
                    if household {
                        Picker("Dictation", selection: $relayDictation) {
                            Text("On this device").tag(false)
                            Text("Mac Mini relay").tag(true)
                        }
                    }
                    if !(household && relayDictation) {
                        TextField("Dictation words, e.g. names it mishears", text: $dictationWords)
                            .textInputAutocapitalization(.words)
                    }
                } footer: {
                    Text(household && relayDictation ? "The Mac Mini relay is the home server's tuned dictation."
                                        : "On this device keeps your voice on the phone. Add names it keeps getting wrong, separated by commas.")
                }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(p.destructiveText) }
                }
                if isEdit, let e = request.editing {
                    Section {
                        Button("Remove Server", role: .destructive) { app.remove(e.id); dismiss() }
                    }
                }
            }
            .navigationTitle(isEdit ? "Edit Server" : "Add Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if testing { ProgressView() } else {
                        Button(isEdit ? "Save" : "Connect") { Task { await save() } }
                            .disabled(url.isEmpty || (token.isEmpty && !isEdit))
                    }
                }
            }
            .sheet(isPresented: $scanning) {
                QRScanner { code in
                    scanning = false
                    apply(code)
                }
                .ignoresSafeArea()
            }
            .onAppear(perform: prefill)
        }
    }

    private func prefill() {
        if let e = request.editing {
            name = e.name; url = e.url; workspaceId = e.workspaceId; selfSigned = e.allowSelfSigned
            relayDictation = e.usesRelay
            dictationWords = e.dictationWords ?? ""
        }
        if let l = request.link { fill(l) }
    }

    private func apply(_ text: String) {
        if let l = ConnectionLink.parse(text) { fill(l); error = nil }
        else { error = "That isn't a connection link." }
    }

    private func fill(_ l: ConnectionLink) {
        url = l.url
        token = l.token
        if let n = l.name, !n.isEmpty { name = n }
        if let w = l.workspaceId { workspaceId = w }
        selfSigned = l.guessesSelfSigned
        relayDictation = URL(string: l.url)?.host == Home.host
    }

    /// Mirrors the Mac's remote:testConnection (main/handlers/workspace.ts:64-97): connect, list
    /// workspaces, then save. Saving only happens after the server accepted the token.
    private func save() async {
        error = nil
        guard let u = URL(string: url.trimmingCharacters(in: .whitespaces)), ["ws", "wss"].contains(u.scheme ?? "") else {
            error = "The address should start with wss://"; return
        }
        let tok = token.isEmpty ? (request.editing.flatMap { TokenStore.load($0.id) } ?? "") : token.trimmingCharacters(in: .whitespacesAndNewlines)
        testing = true
        defer { testing = false }
        let probe = ServerConnection(url: u, token: tok, workspaceId: workspaceId, allowSelfSigned: selfSigned)
        do {
            try await probe.connect()
            let ws = try await probe.invoke("server:getWorkspaces")
            let list = (ws.arrayValue ?? []).compactMap { j -> (String, String)? in
                guard let id = j["id"]?.stringValue else { return nil }
                return (id, j["name"]?.stringValue ?? id)
            }
            probe.disconnect()
            if workspaceId.isEmpty || !list.contains(where: { $0.0 == workspaceId }) {
                if list.count == 1 { workspaceId = list[0].0 }
                else if list.count > 1 {
                    workspaces = list.map { (id: $0.0, name: $0.1) }
                    workspaceId = list[0].0
                    error = "This server has several workspaces. Pick one, then tap \(isEdit ? "Save" : "Connect") again."
                    return
                } else { error = "The server has no workspaces."; return }
            }
            var prof = request.editing ?? ServerProfile(name: "", url: "", workspaceId: "", allowSelfSigned: false, colorHex: profiles.nextColor())
            prof.name = name.isEmpty ? (u.host ?? "Server") : name
            prof.url = u.absoluteString
            prof.workspaceId = workspaceId
            prof.allowSelfSigned = selfSigned
            prof.dictationRelay = relayDictation
            prof.dictationWords = dictationWords.isEmpty ? nil : dictationWords
            profiles.upsert(prof, token: token.isEmpty ? nil : tok)
            app.saved(prof)
            dismiss()
        } catch {
            probe.disconnect()
            switch ServerConnection.classify(error) {
            case .unreachable: self.error = "Can't reach \(u.host ?? "the server"). If it's on Tailscale, check Tailscale is on."
            case .authFailed: self.error = "The server refused that token."
            case .failed(let m): self.error = m
            default: self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - QR scanner (VisionKit)

struct QRScanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                           qualityLevel: .balanced, isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        try? vc.startScanning()
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void
        var done = false
        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ s: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done else { return }
            for item in items {
                if case .barcode(let b) = item, let v = b.payloadStringValue, ConnectionLink.parse(v) != nil {
                    done = true
                    s.stopScanning()
                    found(v)
                    return
                }
            }
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var profiles: ProfileStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance = Appearance.system.rawValue
    @AppStorage("textSize") private var textSize = TextSize.system.rawValue
    @AppStorage("theme") private var theme = "default"
    @AppStorage("returnSends") private var returnSends = false
    @AppStorage("colorIntensity") private var intensity = ColorIntensity.faithful.rawValue
    @AppStorage(NotifyPrefs.enabledKey) private var notifyOn = true
    @AppStorage(NotifyPrefs.whileOpenKey) private var notifyWhileOpen = NotifyWhileOpen.inApp.rawValue
    @AppStorage(NotifyPrefs.soundKey) private var notifySound = true
    @State private var edit: AddServerRequest?
    @Environment(\.palette) private var p
    /// Sim test hook: AGENTS_OPEN_SETTINGS=theme opens the theme page.
    @State private var showTheme: Bool = {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment["AGENTS_OPEN_SETTINGS"] == "theme"
        #else
        return false
        #endif
    }()

    var body: some View {
        NavigationStack {
            Form { Group {
                Section("Servers") {
                    ForEach(profiles.profiles) { prof in
                        Button {
                            edit = AddServerRequest(editing: prof)
                        } label: {
                            HStack(spacing: 12) {
                                ServerAvatar(profile: prof, size: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(prof.name).foregroundStyle(.primary)
                                    Text(prof.host).font(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if prof.id == profiles.activeId { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                        }
                    }
                    Button { edit = AddServerRequest() } label: { Label("Add Server", systemImage: "plus") }
                }
                // Nov 25 2026: update / roll back the Mini's server without the MacBook (Core/ServerUpdate.swift).
                if let prof = profiles.profiles.first(where: { $0.id == profiles.activeId }), ServerUpdateModel.available(for: prof) {
                    ServerUpdateSection(profile: prof)
                }
                // Nov 17 2026: Sources (with Reconnect) for phones, which have no sidebar.
                if let store = app.store {
                    Section {
                        NavigationLink {
                            SourcesView(store: store)
                        } label: {
                            let broken = store.sources.filter { $0.enabled && $0.needsSignIn }.count
                            LabeledContent {
                                if broken > 0 { Text("\(broken) need sign-in").foregroundStyle(.orange) }
                                else { Text("\(store.sources.filter(\.enabled).count)") }
                            } label: { Label("Sources", systemImage: "powerplug") }
                        }
                    }
                }
                Section {
                    NavigationLink {
                        ThemePickerView()
                    } label: {
                        LabeledContent("Theme", value: ThemePreset.all.first { $0.id == theme }?.name ?? "Default")
                    }
                    Picker("Color", selection: $intensity) {
                        ForEach(ColorIntensity.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    Picker("Appearance", selection: $appearance) {
                        ForEach(Appearance.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    .disabled(Palette.forcedScheme(theme: theme) != nil)
                    Picker("Text Size", selection: $textSize) {
                        ForEach(TextSize.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                    Text("The agent's reply looks like this.")
                        .font(.system(size: ts(15)))
                        .id(textSize)
                } header: { Text("Appearance") } footer: {
                    Text("Color: Faithful matches the Mac, Tinted washes the app in the theme colour, Bold adds a coloured sidebar and filled message bubbles. \"Match iPhone Setting\" follows Settings > Display & Brightness > Text Size.")
                }
                // Nov 26 2026: agent-reply notifications (AgentsPush.swift, InAppBanner.swift).
                Section {
                    Toggle("Reply Notifications", isOn: $notifyOn)
                    if notifyOn {
                        Picker("While Using Agents", selection: $notifyWhileOpen) {
                            ForEach(NotifyWhileOpen.allCases) { Text($0.label).tag($0.rawValue) }
                        }
                        Toggle("Sound", isOn: $notifySound)
                    }
                } header: { Text("Notifications") } footer: {
                    Text(!notifyOn ? "No notifications when an agent finishes a reply."
                         : "A notification arrives when an agent finishes a reply. While Agents is open: In-App Banner slides down inside the app, iOS Banner uses the normal notification, Off stays quiet. The chat you're reading never notifies.")
                }
                .onChange(of: notifyOn) { _, _ in AgentsPush.reregister() }
                .onChange(of: notifySound) { _, _ in AgentsPush.reregister() }
                Section {
                    Toggle("Return Key Sends", isOn: $returnSends)
                } header: { Text("Typing") } footer: {
                    Text(returnSends ? "Return sends your message. On a hardware keyboard, Shift-Return makes a new line, Cmd-Return also sends, Esc stops the agent."
                                     : "Return makes a new line. Tap the arrow to send, or press Cmd-Return on a hardware keyboard. Esc stops the agent.")
                }
                Section {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    LabeledContent("Window", value: WindowDiag.summary)
                    Button("Blank window test (quits, reopen Agents)") { BlankWindowTest.set(true); BlankWindowTest.quit() }
                    if let v = app.store?.serverVersion { LabeledContent("Server", value: v) }
                }
            }.listRowBackground(p.raised) }
            .modifier(ThemedList())
            .navigationDestination(isPresented: $showTheme) { ThemePickerView() }
            .sheet(item: $edit) { AddServerView(request: $0).modifier(PaletteProvider()) }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

// MARK: - Theme picker (the Mac app's presets, ThemePresets.swift)

struct ThemePickerView: View {
    @AppStorage("theme") private var theme = "default"
    @AppStorage("appearance") private var appearance = Appearance.system.rawValue
    @AppStorage("colorIntensity") private var intensity = ColorIntensity.faithful.rawValue
    @Environment(\.colorScheme) private var scheme
    @Environment(\.palette) private var p

    // Nov 25 2026 (feedback: "which themes are dark mode, which are light mode? It's not easy to distinguish"): every
    // theme shows BOTH its light and dark look side by side, grouped by what it supports, and the one in use is ringed.
    private struct Row: Identifiable { let id: String; let name: String; let blurb: String; let light: Palette?; let dark: Palette? }
    private var rows: [Row] {
        [Row(id: "default", name: "Default", blurb: "Craft Agents", light: .light, dark: .dark)]
            + ThemePreset.all.map { Row(id: $0.id, name: $0.name, blurb: $0.blurb, light: $0.light, dark: $0.dark) }
    }
    private var level: ColorIntensity { ColorIntensity(rawValue: intensity) ?? .faithful }
    private var forced: ColorScheme? { Palette.forcedScheme(theme: theme) }

    var body: some View {
        List { Group {
            Section {
                Picker("Appearance", selection: $appearance) {
                    Text("Match iPhone").tag(Appearance.system.rawValue)
                    Text("Light").tag(Appearance.light.rawValue)
                    Text("Dark").tag(Appearance.dark.rawValue)
                }
                .pickerStyle(.segmented)
                .disabled(forced != nil)
            } footer: { Text(modeNote) }
            Section("Light and dark") {
                ForEach(rows.filter { $0.light != nil && $0.dark != nil }) { row($0) }
            }
            Section {
                ForEach(rows.filter { $0.light == nil || $0.dark == nil }) { row($0) }
            } header: { Text("Dark only") } footer: {
                Text("These have no light version, so Agents stays dark while one is picked, whatever Appearance says.")
            }
        }.listRowBackground(p.raised) }
        .modifier(ThemedList())
        .navigationTitle("Theme")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var modeNote: String {
        if forced == .dark { return "This theme only comes in dark." }
        if forced == .light { return "This theme only comes in light." }
        switch Appearance(rawValue: appearance) ?? .system {
        case .system: return "Following your iPhone: \(scheme == .dark ? "dark" : "light") right now. The ringed preview is the one in use."
        case .light: return "Always light. The ringed preview is the one in use."
        case .dark: return "Always dark. The ringed preview is the one in use."
        }
    }

    private func row(_ r: Row) -> some View {
        Button { theme = r.id } label: {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    swatch(r.light, label: "Light", inUse: theme == r.id && scheme == .light)
                    swatch(r.dark, label: "Dark", inUse: theme == r.id && scheme == .dark)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.name).foregroundStyle(p.text)
                    Text(r.blurb).font(.footnote).foregroundStyle(p.textSecondary).lineLimit(1)
                }
                Spacer()
                if theme == r.id { Image(systemName: "checkmark").foregroundStyle(p.accentSolid).fontWeight(.semibold) }
            }
        }
    }

    @ViewBuilder private func swatch(_ pal: Palette?, label: String, inUse: Bool) -> some View {
        VStack(spacing: 2) {
            if let pal {
                preview(pal.intensified(level))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(inUse ? p.accentSolid : .clear, lineWidth: 2.5).padding(-2))
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(p.border, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .frame(width: 56, height: 40)
                    .overlay(Image(systemName: "minus").font(.caption).foregroundStyle(p.textTertiary))
            }
            Text(pal == nil ? "none" : label).font(.system(size: 10)).foregroundStyle(p.textTertiary)
        }
    }

    /// A tiny chat card in the theme's own colours: paper, a bubble, accent and text lines.
    private func preview(_ p: Palette) -> some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 0) {
                (p.sidebar.boldSidebar ? p.sidebar.navigator : p.navigator).frame(width: 10)
                p.paper
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                HStack { Spacer(); Capsule().fill(p.bubble).frame(width: 22, height: 7) }
                Capsule().fill(p.text).frame(width: 30, height: 4)
                Capsule().fill(p.textTertiary).frame(width: 22, height: 4)
                HStack(spacing: 3) {
                    Circle().fill(p.accentSolid).frame(width: 7, height: 7)
                    Circle().fill(p.infoRaw).frame(width: 7, height: 7)
                    Circle().fill(p.successRaw).frame(width: 7, height: 7)
                }
            }
            .padding(.leading, 14).padding([.top, .bottom, .trailing], 6)
        }
        .frame(width: 56, height: 40)
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.primary.opacity(0.12), lineWidth: 1))
    }
}
