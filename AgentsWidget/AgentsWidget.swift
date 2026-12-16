import WidgetKit
import SwiftUI

// Agents home-screen and lock-screen widgets (Nov 13 2026, mockup data/widget/agents-widget.jpg).
// The widget connects to the active server on its own (same keychain state and tokens as the share extension),
// reads sessions:get, and disconnects. iOS refreshes it about every 15 minutes; the app also asks for a reload
// whenever it goes to the background. The last good list is kept, so a failed refresh shows "as of …" instead of
// an empty widget.

// MARK: - Data

typealias WRow = WidgetSnapshot.Row
extension WidgetSnapshot.Row {
    var url: URL { URL(string: "craftagents://session/\(id)")! }
}

struct WSnap: Codable {
    var server: String
    var rows: [WRow]
    var at: Date
    /// False when this is an older list (the server check failed); the header then says "as of …".
    var live: Bool = true

    var unread: [WRow] { rows.filter(\.unread) }
    var working: [WRow] { rows.filter(\.working) }
    var flagged: [WRow] { rows.filter(\.flagged) }

    static let sample = WSnap(server: "Home", rows: [
        WRow(id: "a", title: "Weekend trip ideas", preview: "Here are three options within two hours", unread: true, working: false, flagged: false, last: Date().timeIntervalSince1970 * 1000 - 120_000),
        WRow(id: "b", title: "Inbox check", preview: "Reading new emails…", unread: false, working: true, flagged: false, last: Date().timeIntervalSince1970 * 1000),
        WRow(id: "c", title: "Grocery list", preview: "Added the dinner ingredients", unread: true, working: false, flagged: false, last: Date().timeIntervalSince1970 * 1000 - 660_000),
        WRow(id: "d", title: "Contract follow-up", preview: "Needs review", unread: false, working: false, flagged: true, last: Date().timeIntervalSince1970 * 1000 - 260_000_000),
    ], at: .now)
}

/// First caller wins (thread-safe).
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

enum WidgetData {
    /// Diagnostics to the Mini's log (the home server only), so a widget that never fills in can be traced.
    static func diag(_ prof: ServerProfile?, _ m: String) {
        guard prof?.isHome == true else { return }
        var c = URLComponents(string: Home.dashboard + "/api/agents-diag")!
        c.queryItems = [URLQueryItem(name: "m", value: "widget " + m)]
        URLSession.shared.dataTask(with: c.url!).resume()
    }

    /// The app's latest list: instant, no network. Nil if it belongs to another server.
    static func handed(_ prof: ServerProfile) -> WSnap? {
        guard let w = WidgetSnapshot.load(), w.profileId == prof.id else { return nil }
        return WSnap(server: prof.name, rows: w.rows, at: w.at, live: Date().timeIntervalSince(w.at) < 20 * 60)
    }

    static func profile() -> ServerProfile? {
        guard let st = SharedState.load() else { return nil }
        return st.profiles.first(where: { $0.id == st.activeId }) ?? st.profiles.first
    }

    /// Quick: what the app handed over (used for the gallery and the first draw).
    static func quick() -> WSnap? { profile().flatMap(handed) }

}

// MARK: - Timeline

struct Entry: TimelineEntry {
    var date: Date
    var snap: WSnap?
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: .now, snap: .sample) }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: .now, snap: WidgetData.quick() ?? (context.isPreview ? .sample : nil)))
    }

    // No network here: just read what the app handed over (instant, tiny), and look again in 15 minutes.

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let snap = WidgetData.quick()
        WidgetData.diag(WidgetData.profile(), "timeline rows=\(snap?.rows.count ?? -1)")
        completion(Timeline(entries: [Entry(date: .now, snap: snap)], policy: .after(.now.addingTimeInterval(15 * 60))))
    }
}

// MARK: - Look

private extension Color {
    init(hex: UInt32) { self.init(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255) }
}

private struct Look {
    let dark: Bool
    var accent: Color { dark ? Color(hex: 0xb29fff) : Color(hex: 0x6f49ca) }
    var bg: Color { dark ? Color(hex: 0x151618) : Color(hex: 0xfcfdfe) }
    var text: Color { dark ? Color(hex: 0xf2f2f4) : Color(hex: 0x1d1d1f) }
    var dim: Color { Color(hex: 0x8a8a8e) }
    var rule: Color { dark ? .white.opacity(0.08) : .black.opacity(0.06) }
}

private func ago(_ ms: Double) -> String {
    let s = Date().timeIntervalSince1970 - ms / 1000
    if s < 60 { return "now" }
    if s < 3600 { return "\(Int(s / 60))m" }
    if s < 86400 { return "\(Int(s / 3600))h" }
    if s < 6 * 86400 { return Date(timeIntervalSince1970: ms / 1000).formatted(.dateTime.weekday(.abbreviated)) }
    return Date(timeIntervalSince1970: ms / 1000).formatted(.dateTime.month(.abbreviated).day())
}

private struct Logo: View {
    let look: Look
    var body: some View {
        RoundedRectangle(cornerRadius: 4.5).fill(look.accent).frame(width: 16, height: 16)
            .overlay(Image(systemName: "sparkles").font(.system(size: 9, weight: .bold)).foregroundStyle(.white))
    }
}

private struct Marker: View {
    let row: WRow
    let look: Look
    var body: some View {
        Group {
            if row.working {
                Image(systemName: "circle.dotted").font(.system(size: 11, weight: .bold)).foregroundStyle(look.accent)
            } else if row.unread {
                Circle().fill(look.accent).frame(width: 8, height: 8)
            } else if row.flagged {
                Image(systemName: "flag.fill").font(.system(size: 9)).foregroundStyle(Color(hex: 0xe0a030))
            } else {
                Circle().stroke(look.dim.opacity(0.5), lineWidth: 1.2).frame(width: 8, height: 8)
            }
        }
        .frame(width: 13)
    }
}

private struct RowView: View {
    let row: WRow
    let look: Look
    var showTime = true
    /// Preview lines (the long size shows up to 2).
    var lines = 1
    var body: some View {
        Link(destination: row.url) {
            HStack(alignment: lines > 1 ? .top : .center, spacing: 8) {
                Marker(row: row, look: look).padding(.top, lines > 1 ? 3 : 0)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(look.text).lineLimit(1)
                    if row.working || !row.preview.isEmpty {
                        Text(row.working ? "Working…" : row.preview)
                            .font(.system(size: 11)).foregroundStyle(look.dim).lineLimit(lines)
                    }
                }
                Spacer(minLength: 4)
                if showTime { Text(ago(row.last)).font(.system(size: 11)).foregroundStyle(look.dim).padding(.top, lines > 1 ? 1 : 0) }
            }
        }
    }
}

private struct Header: View {
    let snap: WSnap?
    let look: Look
    var trailing: String?
    var body: some View {
        HStack(spacing: 6) {
            Logo(look: look)
            Text("Agents").font(.system(size: 13, weight: .bold)).foregroundStyle(look.accent)
            if let snap, !snap.live {
                Text("as of \(snap.at.formatted(date: .omitted, time: .shortened))").font(.system(size: 10.5)).foregroundStyle(look.dim)
            }
            Spacer(minLength: 4)
            if let trailing { Text(trailing).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(look.dim).lineLimit(1) }
        }
    }
}

private func counts(_ s: WSnap) -> String {
    var parts: [String] = []
    if !s.unread.isEmpty { parts.append("\(s.unread.count) new") }
    if !s.working.isEmpty { parts.append("\(s.working.count) working") }
    return parts.isEmpty ? "All caught up" : parts.joined(separator: " · ")
}

private struct Empty: View {
    let look: Look
    var body: some View {
        VStack(spacing: 4) {
            Text("Nothing yet").font(.system(size: 13, weight: .semibold)).foregroundStyle(look.text)
            Text("Open Agents once to load your sessions.").font(.system(size: 11)).foregroundStyle(look.dim)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Long (Extra Large Portrait on the Duo, Extra Large on the iPad mini)
// Dec 10 2026, feedback: the long size like other widgets. Same look as Large, but rows get two preview lines, each
// section shows its full count, there's a count strip under the header, and the list keeps going until the height is
// used: Working, Recent, New replies, Flagged, then more recent sessions. On the iPad (wide) the same list flows
// down the left column and continues in the right. Lives outside AgentsWidgetView so the preview renderer can draw it.

struct AgentsLongView: View {
    let s: WSnap
    let wide: Bool
    @Environment(\.colorScheme) private var scheme
    private var look: Look { Look(dark: scheme == .dark) }

    typealias Sec = (title: String, total: Int, rows: [WRow], shown: Int)

    // Heights used to decide what fits (points, conservative so nothing clips).
    private let headH: CGFloat = 30, stripH: CGFloat = 32, labelH: CGFloat = 22
    private let bareH: CGFloat = 23, oneH: CGFloat = 36, twoH: CGFloat = 50

    var body: some View {
        GeometryReader { g in
            let h = g.size.height - headH - stripH
            VStack(alignment: .leading, spacing: 0) {
                header
                strip
                if wide {
                    let colW = (g.size.width - 37) / 2  // two 18 pt gaps around the 1 pt divider
                    let cols = pack(budgets: [h, h], width: colW)
                    HStack(alignment: .top, spacing: 18) {
                        column(cols[0]).frame(width: colW, alignment: .topLeading)
                        Rectangle().fill(look.rule).frame(width: 1).padding(.top, 8)
                        column(cols[1]).frame(width: colW, alignment: .topLeading)
                    }
                } else {
                    column(pack(budgets: [h], width: g.size.width)[0])
                }
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
            .clipped()
        }
    }

    /// How many preview lines a row needs at this column width (11 pt, ~6 pt per character to stay safe).
    private func lines(_ r: WRow, width: CGFloat) -> Int {
        if r.working { return 1 }
        if r.preview.isEmpty { return 0 }
        let perLine = max(20, Int((width - 60) / 6))
        return r.preview.count > perLine ? 2 : 1
    }

    private func height(_ r: WRow, width: CGFloat) -> CGFloat {
        switch lines(r, width: width) { case 0: bareH; case 1: oneH; default: twoH }
    }

    /// Fills the columns in order. A section that runs out of room in one column continues at the top of the next.
    private func pack(budgets: [CGFloat], width: CGFloat) -> [[Sec]] {
        var seen = Set<String>()
        func fresh(_ rows: [WRow]) -> [WRow] { rows.filter { !seen.contains($0.id) } }
        // Same order as Large (feedback, Nov 13): Working, Recent, New replies, Flagged; leftover room = more Recent.
        var queue: [(String, Int, [WRow])] = []
        let working = s.working
        working.forEach { seen.insert($0.id) }
        queue.append(("Working", working.count, working))
        let recent = Array(fresh(s.rows).prefix(3))
        recent.forEach { seen.insert($0.id) }
        let unread = fresh(s.unread)
        unread.forEach { seen.insert($0.id) }
        let flagged = fresh(s.flagged)
        flagged.forEach { seen.insert($0.id) }
        let more = fresh(s.rows)
        queue.append(("Recent", 0, recent))
        queue.append(("New replies", unread.count, unread))  // counts only ones not already listed above
        queue.append(("Flagged", flagged.count, flagged))

        var cols: [[Sec]] = budgets.map { _ in [] }
        var c = 0, used: CGFloat = 0
        func place(_ title: String, _ total: Int, _ r: WRow) -> Bool {
            while c < budgets.count {
                let newSec = cols[c].last?.title != title
                let need = height(r, width: width) + (newSec ? labelH : 0)
                if used + need <= budgets[c] {
                    if newSec { cols[c].append((title, total, [], 0)) }
                    cols[c][cols[c].count - 1].rows.append(r)
                    used += need
                    return true
                }
                c += 1; used = 0
            }
            return false
        }
        for (title, total, rows) in queue {
            for r in rows where !place(title, total, r) { break }
        }
        // Room left: keep going with more recent sessions, under their own label so the order stays honest.
        for r in more where !place("Earlier", 0, r) { break }
        // Counts: total shown across all columns; a section continued in the next column shows no count again.
        var shown: [String: Int] = [:]
        for col in cols { for sec in col { shown[sec.title, default: 0] += sec.rows.count } }
        for ci in cols.indices { for si in cols[ci].indices {
            let t = cols[ci][si].title
            let continued = si == 0 && ci > 0 && cols[ci - 1].last?.title == t
            if continued { cols[ci][si].total = 0 } else { cols[ci][si].shown = shown[t] ?? 0 }
        } }
        return cols
    }

    private func column(_ secs: [Sec]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(secs.enumerated()), id: \.offset) { _, sec in
                HStack(spacing: 6) {
                    Text(sec.title.uppercased()).font(.system(size: 10, weight: .bold)).kerning(0.6).foregroundStyle(look.dim)
                    if sec.total > sec.shown {
                        Text("\(sec.shown) of \(sec.total)").font(.system(size: 10, weight: .semibold)).foregroundStyle(look.dim.opacity(0.8))
                    } else if sec.total > 0 {
                        Text("\(sec.total)").font(.system(size: 10, weight: .semibold)).foregroundStyle(look.accent)
                    }
                }
                .padding(.top, 8).padding(.bottom, 3)
                ForEach(Array(sec.rows.enumerated()), id: \.element.id) { i, r in
                    if i > 0 { Rectangle().fill(look.rule).frame(height: 1).padding(.vertical, 4).padding(.leading, 21) }
                    RowView(row: r, look: look, lines: 2)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Logo(look: look)
            Text("Agents").font(.system(size: 13, weight: .bold)).foregroundStyle(look.accent)
            Text("· \(s.server)").font(.system(size: 12, weight: .semibold)).foregroundStyle(look.dim).lineLimit(1)
            if !s.live {
                Text("as of \(s.at.formatted(date: .omitted, time: .shortened))").font(.system(size: 10.5)).foregroundStyle(look.dim)
            }
            Spacer(minLength: 4)
            Link(destination: URL(string: "craftagents://new?voice=1")!) {
                Image(systemName: "mic.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(look.accent)
                    .frame(width: 28, height: 28).background(Circle().fill(look.accent.opacity(0.14)))
            }
            Link(destination: URL(string: "craftagents://new")!) {
                Image(systemName: "square.and.pencil").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 28, height: 28).background(Circle().fill(look.accent))
            }
        }
        .frame(height: headH)
    }

    /// Count chips: new, working, flagged, and how many sessions the list holds.
    private var strip: some View {
        HStack(spacing: 6) {
            chip("\(s.unread.count) new", "circle.fill", strong: !s.unread.isEmpty)
            if !s.working.isEmpty { chip("\(s.working.count) working", "circle.dotted", strong: true) }
            if !s.flagged.isEmpty { chip("\(s.flagged.count) flagged", "flag.fill", strong: false) }
            Spacer(minLength: 0)
            Text("\(s.rows.count) sessions").font(.system(size: 10.5, weight: .medium)).foregroundStyle(look.dim)
        }
        .frame(height: stripH - 6).padding(.top, 6)
    }

    private func chip(_ text: String, _ icon: String, strong: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: icon == "circle.fill" ? 6 : 9, weight: .bold))
            Text(text).font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(strong ? look.accent : look.dim)
        .padding(.horizontal, 8).frame(height: 22)
        .background(Capsule().fill(strong ? look.accent.opacity(0.13) : look.rule))
    }
}

// MARK: - Sizes

struct AgentsWidgetView: View {
    let entry: Entry
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    private var look: Look { Look(dark: scheme == .dark) }

    var body: some View {
        content.containerBackground(look.bg, for: .widget)
    }

    @ViewBuilder private var content: some View {
        switch family {
        case .accessoryCircular: circular
        case .accessoryRectangular: rectangular
        default:
            if let s = entry.snap {
                switch family {
                case .systemSmall: small(s)
                case .systemLarge: GeometryReader { g in large(s, height: g.size.height) }
                case .systemExtraLarge: AgentsLongView(s: s, wide: true)
                case .systemMedium: medium(s)
                default:
                    // Extra Large Portrait (iOS 27): the tall one on the Duo.
                    if #available(iOS 27.0, *), family == .systemExtraLargePortrait { AgentsLongView(s: s, wide: false) } else { medium(s) }
                }
            } else { Empty(look: look) }
        }
    }

    private func small(_ s: WSnap) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Header(snap: s, look: look)
            Spacer(minLength: 6)
            Text("\(s.unread.count)").font(.system(size: 46, weight: .heavy, design: .rounded)).foregroundStyle(look.text)
            Text(s.unread.count == 1 ? "new reply" : "new replies").font(.system(size: 12, weight: .semibold)).foregroundStyle(look.dim)
            Spacer(minLength: 6)
            if !s.working.isEmpty {
                Label("\(s.working.count) working", systemImage: "circle.dotted")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(look.accent)
            } else if let u = s.unread.first {
                Text(u.title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(look.text).lineLimit(1)
            } else {
                Text("All caught up").font(.system(size: 12, weight: .semibold)).foregroundStyle(look.accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(s.unread.first?.url ?? s.rows.first?.url)
    }

    private func medium(_ s: WSnap) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Header(snap: s, look: look, trailing: counts(s))
            Spacer(minLength: 4)
            VStack(spacing: 0) {
                ForEach(Array(mediumRows(s).enumerated()), id: \.element.id) { i, r in
                    if i > 0 { Rectangle().fill(look.rule).frame(height: 1).padding(.vertical, 3) }
                    RowView(row: r, look: look)
                }
            }
            Spacer(minLength: 0)
        }
    }

    /// Medium: anything still working first, then the newest sessions.
    private func mediumRows(_ s: WSnap) -> [WRow] {
        let w = Array(s.working.prefix(2))
        return Array((w + s.rows.filter { r in !w.contains { $0.id == r.id } }).prefix(3))
    }

    private func large(_ s: WSnap, height: CGFloat) -> some View {
        // Order (feedback, Nov 13): Working, Recent, New replies (lots of unread automation threads), Flagged if room.
        // Dec 8 2026: any room left fills with more recent sessions (it used to stay empty).
        func build(_ cap: Int) -> [(String, [WRow])] {
            var seen = Set<String>()
            func take(_ rows: [WRow], _ n: Int) -> [WRow] {
                let out = rows.filter { !seen.contains($0.id) }.prefix(max(0, n))
                out.forEach { seen.insert($0.id) }
                return Array(out)
            }
            let working = take(s.working, 2)
            let recent = take(s.rows, min(2, cap - working.count))
            let unread = take(s.unread, cap - working.count - recent.count)
            let flagged = take(s.flagged, cap - working.count - recent.count - unread.count)
            let more = take(s.rows, cap - working.count - recent.count - unread.count - flagged.count)
            return [("Working", working), ("Recent", recent + more), ("New replies", unread), ("Flagged", flagged)]
                .filter { !$0.1.isEmpty }
        }
        // Dec 8 2026 (screenshots: "there is still space"): walk the real layout instead of guessing an
        // average row. Header ~32 pt, section label ~19, one-line row ~22, row with a preview line ~36 (dividers
        // included). Start generous and step down until it fits; never fewer than 5 (the iPad mini's old fit).
        func measure(_ secs: [(String, [WRow])]) -> CGFloat {
            // Measured on the Duo (Dec 8 2026 screenshot vs the logged 319 pt): header ~30, label ~14, row ~21.5.
            secs.reduce(30) { h, sec in
                h + 14 + sec.1.reduce(0) { $0 + (($1.working || !$1.preview.isEmpty) ? 34 : 21.5) }
            }
        }
        var cap = 16
        var sections = build(cap)
        while cap > 5, measure(sections) > height {
            cap -= 1
            sections = build(cap)
        }
        WidgetData.diag(WidgetData.profile(), "large h=\(Int(height)) cap=\(cap) rows=\(sections.reduce(0) { $0 + $1.1.count }) all=\(s.rows.count) unread=\(s.unread.count) est=\(Int(measure(sections)))")
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Logo(look: look)
                Text("Agents").font(.system(size: 13, weight: .bold)).foregroundStyle(look.accent)
                Text("· \(s.server)").font(.system(size: 12, weight: .semibold)).foregroundStyle(look.dim).lineLimit(1)
                if !s.live {
                    Text("as of \(s.at.formatted(date: .omitted, time: .shortened))").font(.system(size: 10.5)).foregroundStyle(look.dim)
                }
                Spacer(minLength: 4)
                Link(destination: URL(string: "craftagents://new?voice=1")!) {
                    Image(systemName: "mic.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(look.accent)
                        .frame(width: 28, height: 28).background(Circle().fill(look.accent.opacity(0.14)))
                }
                Link(destination: URL(string: "craftagents://new")!) {
                    Image(systemName: "square.and.pencil").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 28, height: 28).background(Circle().fill(look.accent))
                }
            }
            ForEach(sections, id: \.0) { title, rows in
                Text(title.uppercased()).font(.system(size: 10, weight: .bold)).kerning(0.6).foregroundStyle(look.dim)
                    .padding(.top, 6).padding(.bottom, 1)
                ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
                    if i > 0 { Rectangle().fill(look.rule).frame(height: 1).padding(.vertical, 2.5) }
                    RowView(row: r, look: look)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: -1) {
                Text("\(entry.snap?.unread.count ?? 0)").font(.system(size: 22, weight: .heavy, design: .rounded))
                Text("new").font(.system(size: 10, weight: .medium)).opacity(0.8)
            }
        }
        .widgetURL(entry.snap?.unread.first?.url)
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("AGENTS").font(.system(size: 11, weight: .semibold)).opacity(0.75)
            Text(entry.snap.map(counts) ?? "Open Agents").font(.system(size: 14, weight: .semibold)).lineLimit(1)
            if let t = (entry.snap?.unread.first ?? entry.snap?.rows.first)?.title {
                Text(t).font(.system(size: 12)).opacity(0.75).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(entry.snap?.unread.first?.url)
    }
}

// MARK: - Widget

// Dec 10 2026: @main moved to the AgentsWidgets bundle in EAWidget.swift (adds the Executive Assistant widget).
struct AgentsWidget: Widget {
    /// Dec 10 2026: same long sizes as other widgets and the EA widget. Extra Large Portrait is the tall one on the
    /// Duo (iOS 27); Extra Large is the wide one on the iPad mini.
    static var families: [WidgetFamily] {
        if #available(iOS 27.0, *) {
            return [.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge, .systemExtraLargePortrait, .accessoryCircular, .accessoryRectangular]
        }
        return [.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge, .accessoryCircular, .accessoryRectangular]
    }

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "AgentsSessions", provider: Provider()) { entry in
            AgentsWidgetView(entry: entry)
        }
        .configurationDisplayName("Agents")
        .description("New replies, sessions still working, and your latest sessions.")
        .supportedFamilies(Self.families)
    }
}
