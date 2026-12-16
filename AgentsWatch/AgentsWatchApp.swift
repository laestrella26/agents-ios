import SwiftUI
import WatchKit

// Nov 21 2026: Agents for Apple Watch. Recent sessions, read the latest answers, reply or start a session by voice.
@main
struct AgentsWatchApp: App {
    @StateObject private var store = SessionsStore()

    init() { Dashboard.shared.start() }

    var body: some Scene {
        WindowGroup {
            SessionsScreen().environmentObject(store).tint(WatchColor.accent)
        }
    }
}

/// Nov 21 2026 (feedback: "everything is black and white and gray"): the iPhone app's default purple.
enum WatchColor {
    static let accent = Color(red: 0x7e/255, green: 0x66/255, blue: 0xca/255)     // #7e66ca
    static let lavender = Color(red: 0xb2/255, green: 0x9f/255, blue: 0xff/255)   // #b29fff
    static let wash = LinearGradient(colors: [Color(red: 0x7e/255, green: 0x66/255, blue: 0xca/255).opacity(0.55), .black],
                                     startPoint: .top, endPoint: .bottom)
    static func status(_ s: String) -> Color {
        switch s {
        case "needs-review": return .orange
        case "done": return .green
        case "cancelled": return .gray
        case "in-progress": return .yellow
        default: return lavender
        }
    }
}

struct SessionsScreen: View {
    @EnvironmentObject var store: SessionsStore
    @Environment(\.scenePhase) private var phase
    @State private var path: [String] = []
    @State private var creating = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                TextFieldLink(prompt: Text("Ask an agent")) {
                    Label(creating ? "Starting…" : "New Session", systemImage: "plus.bubble.fill")
                        .font(.headline)
                        .foregroundStyle(.white)
                } onSubmit: { text in
                    creating = true
                    Task {
                        if let id = await store.create(text) { path.append(id) }
                        creating = false
                    }
                }
                .disabled(creating)
                .listRowBackground(RoundedRectangle(cornerRadius: 14).fill(WatchColor.accent))

                if let e = store.error {
                    Text(e).font(.footnote).foregroundStyle(.orange)
                }
                ForEach(store.sessions) { s in
                    NavigationLink(value: s.id) { SessionRow(s: s) }
                }
                if store.sessions.isEmpty && store.loading {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            // Nov 21 2026 : the title bar covered rows while scrolling. No title, no bar background;
            // the clock stays.
            .navigationTitle("")
            .toolbarBackground(.hidden, for: .navigationBar)
            .containerBackground(WatchColor.wash, for: .navigation)
            .navigationDestination(for: String.self) { id in
                ChatScreen(chat: store.chat(id), title: store.name(id))
            }
            .refreshable { await store.load() }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await store.load()
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }
}

struct SessionRow: View {
    let s: WSession
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(s.name).font(.headline).lineLimit(2)
            if !s.preview.isEmpty {
                Text(s.preview).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 4) {
                Circle().fill(WatchColor.status(s.status)).frame(width: 6, height: 6)
                Text(s.date, style: .relative).font(.caption2).foregroundStyle(WatchColor.lavender.opacity(0.8))
            }
        }
        .padding(.vertical, 2)
    }
}

struct ChatScreen: View {
    @ObservedObject var chat: ChatStore
    let title: String
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // VStack, not Lazy: only ~8 messages, and scrollTo needs every row to exist.
                VStack(alignment: .leading, spacing: 10) {
                    // Nov 21 2026 : the session name lives here, not in the title bar, which grew to two
                    // lines and covered the chat while scrolling.
                    Text(title).font(.caption2.weight(.semibold)).foregroundStyle(WatchColor.lavender).lineLimit(2)
                    if !chat.loaded {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                    ForEach(chat.shown) { m in
                        MessageView(m: m).id(m.id)
                    }
                    if chat.working {
                        HStack(alignment: .top, spacing: 6) {
                            ProgressView().tint(WatchColor.lavender).frame(width: 16, height: 16)
                            Text(chat.currentStep ?? "Working…")
                                .font(.caption2).foregroundStyle(WatchColor.lavender).lineLimit(3)
                        }
                        .id("working")
                    }
                    if chat.misses > 0 && chat.error == nil {
                        Text("Reconnecting…").font(.caption2).foregroundStyle(.secondary)
                    }
                    if let e = chat.error {
                        Text(e).font(.footnote).foregroundStyle(.orange)
                    }
                    TextFieldLink(prompt: Text("Reply")) {
                        Label(chat.sending ? "Sending…" : "Reply", systemImage: "mic.fill")
                            .frame(maxWidth: .infinity)
                    } onSubmit: { text in
                        Task {
                            await chat.send(text)
                            withAnimation { proxy.scrollTo("end", anchor: .bottom) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(chat.sending)
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 2)
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(WatchColor.wash, for: .navigation)
            .toolbarBackground(.hidden, for: .navigationBar)
            // Nov 21 2026 : opening a session, first load or a reopen of a cached chat, lands at the bottom.
            .onAppear { if chat.loaded { toBottom(proxy) } }
            .onChange(of: chat.loaded) { _, ok in if ok { toBottom(proxy) } }
            .onChange(of: chat.newAnswerId) { _, id in
                if let id { withAnimation { proxy.scrollTo(id, anchor: .top) } }
            }
        }
        // Restarts (and checks at once) when the watch wakes and right after she sends.
        .task(id: "\(phase)-\(chat.poke)") {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await chat.load()
                let secs: UInt64 = chat.misses > 0 ? 2 : (chat.working ? 3 : 15)   // a miss retries quickly
                try? await Task.sleep(nanoseconds: secs * 1_000_000_000)
            }
        }
    }
}

private func toBottom(_ proxy: ScrollViewProxy) {
    // Twice: once now, once after the rows have been laid out.
    proxy.scrollTo("end", anchor: .bottom)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { proxy.scrollTo("end", anchor: .bottom) }
}

struct MessageView: View {
    let m: WMessage
    var body: some View {
        if m.role == "user" {
            HStack {
                Spacer(minLength: 16)
                Text(m.text)
                    .font(.footnote)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .foregroundStyle(.white)
                    .background(WatchColor.accent.opacity(m.pending ? 0.45 : 1), in: RoundedRectangle(cornerRadius: 10))
            }
        } else {
            Text(WatchText.render(m.text))
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }
}

/// Agent answers are markdown written for a big screen. Keep inline styling; flatten headings, bullets and
/// code/preview fences into something readable on a watch.
enum WatchText {
    static func render(_ s: String) -> AttributedString {
        var out: [String] = []
        var fence: String?
        for raw in s.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if let f = fence {
                    fence = nil
                    if f.contains("preview") || f.contains("datatable") || f.contains("spreadsheet") || f == "mermaid" {
                        out.append("_[\(f) on the phone]_")
                    }
                } else {
                    fence = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            if let f = fence {
                if f.contains("preview") || f.contains("datatable") || f.contains("spreadsheet") || f == "mermaid" { continue }
                out.append("`\(raw)`")
                continue
            }
            if line.hasPrefix("#") {
                let t = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                out.append("**\(t)**")
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                out.append("• " + line.dropFirst(2))
            } else if line.hasPrefix("|") && line.replacingOccurrences(of: "|", with: "").allSatisfy({ "-: ".contains($0) }) {
                continue   // table separator row
            } else {
                out.append(raw)
            }
        }
        let text = out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
