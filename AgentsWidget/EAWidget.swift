import WidgetKit
import SwiftUI
import UIKit
import AppIntents

// Executive Assistant widget (Dec 10 2026, approved mockups A + C from a design session).
// A: Large "long" widget (iPhone Duo, also offered on the iPad mini): up to 4 Needs you items with a reason line,
//    Next up, the latest update, handled-today count, mic + Open buttons.
// C: Small widget (solid purple "All clear" when nothing needs her) and Lock Screen circle + rectangle.
// Data: GET /api/ea/widget on the Mini (skills/executive-assistant/ea_widget.py). The Mini sends a WidgetKit push
// (and a silent push to the app) after every EA notify and item change; iOS also refreshes about every 15 minutes.
// A failed fetch keeps the last good copy and says "as of <time>". Every tap opens the 🧭 Executive Assistant chat.
// Dec 10 2026 (option B, a design session): Heads up sits right under Needs you in the Large and long sizes and
// takes Latest's place. FYIs only (meeting moved, delivery, finished work), newest first, with a count. Each row's circle
// is an interactive AppIntent: Got it hides it at once, POSTs /api/ea/headsup/ack to the Mini, and the timeline reloads.

/// The Got it circle on a Heads up row ("all" = the Got all link).
struct EAHeadsUpAckIntent: AppIntent {
    static let title: LocalizedStringResource = "Got it"
    static let isDiscoverable = false
    @Parameter(title: "Item") var itemID: String
    init() {}
    init(id: String) { itemID = id }
    func perform() async throws -> some IntentResult {
        let ok = await EAWidgetData.ack(itemID)
        WidgetData.diag(WidgetData.profile(), "ea headsup ack \(itemID) confirmed=\(ok)")
        return .result()
    }
}

struct EAEntry: TimelineEntry {
    var date: Date
    var data: EAWidgetData?
    var live: Bool
    var homeFeed: Bool
}

enum EAFeed {
    /// The Executive Assistant lives on the home server only; another user's devices (his own server) never ask for it.
    static var isHomeFeed: Bool {
        guard let st = SharedState.load() else { return false }
        return st.profiles.contains { $0.isHome && $0.usesRelay }
    }

    static func entries(_ data: EAWidgetData?, live: Bool, now: Date = .now) -> [EAEntry] {
        let homeFeed = isHomeFeed
        // Redraw every 5 minutes so "in 40 m" and Next up stay right between fetches, plus at each event edge.
        var dates = Set((0..<4).map { now.addingTimeInterval(Double($0) * 5 * 60) })
        for u in data?.upcoming(after: now) ?? [] {
            for d in [u.startDate, u.endDate].compactMap({ $0 }) where d > now && d < now.addingTimeInterval(20 * 60) {
                dates.insert(d)
            }
        }
        return dates.sorted().map { EAEntry(date: $0, data: data, live: live, homeFeed: homeFeed) }
    }
}

struct EAProvider: TimelineProvider {
    func placeholder(in context: Context) -> EAEntry {
        EAEntry(date: .now, data: EAWidgetData.cached()?.hidingPendingAcks(), live: false, homeFeed: EAFeed.isHomeFeed)
    }

    func getSnapshot(in context: Context, completion: @escaping (EAEntry) -> Void) {
        completion(EAEntry(date: .now, data: EAWidgetData.cached()?.hidingPendingAcks(), live: false, homeFeed: EAFeed.isHomeFeed))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<EAEntry>) -> Void) {
        guard EAFeed.isHomeFeed else {
            completion(Timeline(entries: [EAEntry(date: .now, data: nil, live: false, homeFeed: false)], policy: .never))
            return
        }
        Task {
            if !EAWidgetData.pendingAcks.isEmpty { await EAWidgetData.flushAcks() }  // retry Got it taps made offline
            let fresh = await EAWidgetData.fetch(timeout: 8)
            let data = (fresh ?? EAWidgetData.cached())?.hidingPendingAcks()
            WidgetData.diag(WidgetData.profile(), "ea timeline fresh=\(fresh != nil) needs=\(data?.needsCount ?? -1) hu=\(data?.headsUp?.count ?? -1) upd=\(data?.updatedAt ?? "-")")
            completion(Timeline(entries: EAFeed.entries(data, live: fresh != nil),
                                policy: .after(.now.addingTimeInterval(15 * 60))))
        }
    }
}

/// Registers the widget's own push token with the Mini so ea_widget.py can send `apns-push-type: widgets`.
struct EAPushHandler: WidgetPushHandler {
    init() {}
    func pushTokenDidChange(_ pushInfo: WidgetPushInfo, widgets: [WidgetInfo]) {
        guard EAFeed.isHomeFeed, let url = URL(string: EAWidgetData.dashboard + "/api/push/register") else { return }
        let hex = pushInfo.token.map { String(format: "%02x", $0) }.joined()
        let idiom = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let vendor = UIDevice.current.identifierForVendor?.uuidString.prefix(6) ?? "x"
        let env = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") == nil ? "production" : "development"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "token": hex, "device": "agents-widget-\(idiom)-\(vendor)", "platform": "apns-widget", "env": env,
            "topic": "com.example.Agents.push-type.widgets", "server": Home.host,
        ])
        URLSession.shared.dataTask(with: req).resume()
        WidgetData.diag(WidgetData.profile(), "ea push token \(hex.prefix(8)) widgets=\(widgets.count)")
    }
}

// MARK: - Look (same palette as AgentsWidget.swift)

private extension Color {
    init(eaHex: UInt32) { self.init(red: Double((eaHex >> 16) & 0xff) / 255, green: Double((eaHex >> 8) & 0xff) / 255, blue: Double(eaHex & 0xff) / 255) }
}

private struct EALook {
    let dark: Bool
    var accent: Color { dark ? Color(eaHex: 0xb29fff) : Color(eaHex: 0x6f49ca) }
    var accentSolid: Color { Color(eaHex: 0x6f49ca) }
    var bg: Color { dark ? Color(eaHex: 0x151618) : Color(eaHex: 0xfcfdfe) }
    var text: Color { dark ? Color(eaHex: 0xf2f2f4) : Color(eaHex: 0x1d1d1f) }
    var dim: Color { Color(eaHex: 0x8a8a8e) }
    var rule: Color { dark ? .white.opacity(0.08) : .black.opacity(0.06) }
    var card: Color { dark ? .white.opacity(0.06) : Color(eaHex: 0x6f49ca).opacity(0.06) }
    var green: Color { dark ? Color(eaHex: 0x5fd38d) : Color(eaHex: 0x23a35a) }
}

private func clock(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }

/// "11:00" and "AM" for the time badge.
private func badgeParts(_ d: Date) -> (String, String) {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US")
    f.dateFormat = "h:mm"
    let g = DateFormatter()
    g.locale = Locale(identifier: "en_US")
    g.dateFormat = "a"
    return (f.string(from: d), g.string(from: d))
}

/// "in 1 h 44 m", "now", "tomorrow"
private func relative(_ u: EAWidgetData.Upcoming, now: Date) -> String {
    guard let s = u.startDate else { return "" }
    if s <= now { return "now" }
    if !Calendar.current.isDate(s, inSameDayAs: now) { return s.formatted(.dateTime.weekday(.wide)) }
    let m = Int(s.timeIntervalSince(now) / 60)
    if m < 1 { return "now" }
    if m < 60 { return "in \(m) m" }
    return m % 60 == 0 ? "in \(m / 60) h" : "in \(m / 60) h \(m % 60) m"
}

private func shortTime(_ d: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US")
    f.dateFormat = Calendar.current.component(.minute, from: d) == 0 ? "h" : "h:mm"
    return f.string(from: d)
}

/// The title without a leading emoji, kept short for "then 2:00 Dave".
private func shortTitle(_ t: String) -> String {
    var s = t
    while let c = s.unicodeScalars.first, c.value == 0xFE0F || c.value == 0x200D || (c.properties.isEmoji && c.value > 0x2000) {
        s.unicodeScalars.removeFirst()
    }
    s = s.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("Work: ") { s.removeFirst(6) }
    return s
}

private struct EALogo: View {
    let look: EALook
    var size: CGFloat = 16
    var inverted = false
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28).fill(inverted ? Color.white.opacity(0.22) : look.accent)
            .frame(width: size, height: size)
            .overlay(Image(systemName: "safari").font(.system(size: size * 0.6, weight: .semibold)).foregroundStyle(.white))
    }
}

private struct SectionLabel: View {
    let text: String
    let look: EALook
    var count: Int?
    var body: some View {
        HStack(spacing: 5) {
            Text(text.uppercased()).font(.system(size: 10, weight: .bold)).kerning(0.6).foregroundStyle(look.dim)
            if let count, count > 0 {
                Text("\(count)").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 5).frame(height: 14).background(Capsule().fill(look.accentSolid))
            }
        }
    }
}

// MARK: - Heads up (option B)

private func headsUpIcon(_ kind: String) -> String {
    switch kind {
    case "calendar": return "calendar.badge.clock"
    case "delivery": return "shippingbox"
    case "done": return "checkmark.seal"
    default: return "info.circle"
    }
}

/// Section label with count + Got all, then up to `rows` items, then "+N more". Hidden by the caller when empty.
private struct HeadsUpSection: View {
    let items: [EAWidgetData.HeadsUp]
    let rows: Int
    let detailLines: Int
    let now: Date
    let look: EALook
    var topPad: CGFloat = 12
    /// Where a row without its own link goes (the EA session); set by the caller from the payload.
    var tap: (String?) -> URL = { _ in URL(string: "craftagents://session/\(EAWidgetData.eaSession)")! }

    static func rowHeight(detailLines: Int) -> CGFloat { detailLines >= 2 ? 50 : 40 }

    var body: some View {
        let shown = Array(items.prefix(max(0, rows)))
        let more = items.count - shown.count
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                SectionLabel(text: "Heads up", look: look, count: items.count)
                Spacer(minLength: 4)
                if items.count > 1 {
                    Button(intent: EAHeadsUpAckIntent(id: "all")) {
                        Text("Got all").font(.system(size: 11, weight: .semibold)).foregroundStyle(look.accent)
                    }.buttonStyle(.plain)
                }
            }
            .padding(.top, topPad).padding(.bottom, 4)
            ForEach(Array(shown.enumerated()), id: \.element.id) { i, h in
                if i > 0 { Rectangle().fill(look.rule).frame(height: 1).padding(.vertical, 3).padding(.leading, 30) }
                // Dec 16 2026: the row (icon, text, time) is a Link to its source; the Got it circle stays its own
                // AppIntent button outside the Link, so it only acks and never opens anything.
                let dest = tap(h.link)
                HStack(alignment: .top, spacing: 8) {
                    Link(destination: dest) {
                        HStack(alignment: .top, spacing: 8) {
                            RoundedRectangle(cornerRadius: 6).fill(look.accent.opacity(0.14)).frame(width: 22, height: 22)
                                .overlay(Image(systemName: headsUpIcon(h.kind)).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(look.accent))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(h.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(look.text).lineLimit(1)
                                if !h.detail.isEmpty && detailLines > 0 {
                                    Text(h.detail).font(.system(size: 11)).foregroundStyle(look.dim).lineLimit(detailLines)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 4)
                        }.contentShape(Rectangle())
                    }
                    VStack(alignment: .trailing, spacing: 2) {
                        if let at = EAWidgetData.date(h.at) {
                            Link(destination: dest) {
                                Text(Calendar.current.isDate(at, inSameDayAs: now) ? clock(at) : at.formatted(.dateTime.weekday(.abbreviated)))
                                    .font(.system(size: 10.5)).foregroundStyle(look.dim).lineLimit(1)
                            }
                        }
                        Button(intent: EAHeadsUpAckIntent(id: h.id)) {
                            Image(systemName: "checkmark.circle").font(.system(size: 19, weight: .light)).foregroundStyle(look.accent)
                                .frame(width: 30, height: 24, alignment: .trailing).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            if more > 0 {
                Text("+\(more) more").font(.system(size: 11, weight: .medium)).foregroundStyle(look.dim)
                    .padding(.leading, 30).padding(.top, 3).frame(height: 18)
            }
        }
    }
}

// MARK: - Long (Extra Large Portrait on the Duo, Extra Large on the iPad mini)
// Dec 10 2026, feedback: "You didn't make a long one for the Duo, like the other widgets." Same look as A, but with room
// for every Needs you item with its full reason, Next up plus the rest of today as a timeline, the latest update,
// and the last few handled lines. Lives outside EAWidgetView so the preview renderer can draw it on the Mac.

struct EALongView: View {
    let d: EAWidgetData
    let now: Date
    let stamp: String
    let old: Bool
    let wide: Bool
    @Environment(\.colorScheme) private var scheme
    private var look: EALook { EALook(dark: scheme == .dark) }

    // Row heights used to decide how much fits (points).
    private let labelH: CGFloat = 24, needH: CGFloat = 50, need1H: CGFloat = 36, nextH: CGFloat = 64
    private let rowH: CGFloat = 30, latestH: CGFloat = 36, handledHeadH: CGFloat = 20, handledLineH: CGFloat = 18

    private var ups: [EAWidgetData.Upcoming] { d.upcoming(after: now) }
    private var next: EAWidgetData.Upcoming? { ups.first }
    /// Everything after Next up that is still today.
    private var rest: [EAWidgetData.Upcoming] {
        ups.dropFirst().filter { u in u.startDate.map { Calendar.current.isDate($0, inSameDayAs: now) } ?? false }
    }
    private var handledCount: Int { d.handled(at: now) }
    /// nil = an older server copy without Heads up; then Latest shows as before.
    private var hu: [EAWidgetData.HeadsUp]? { d.headsUp }
    private func huBlock(rows: Int, detailLines: Int) -> CGFloat {
        guard let hu, !hu.isEmpty else { return 0 }
        let r = min(rows, hu.count)
        return labelH + CGFloat(r) * HeadsUpSection.rowHeight(detailLines: detailLines) + (r < hu.count ? 20 : 0)
    }
    /// How many Heads up rows fit in `room` (at least 1 when there are any).
    private func huRows(room: CGFloat, detailLines: Int) -> Int {
        guard let hu, !hu.isEmpty else { return 0 }
        let rh = HeadsUpSection.rowHeight(detailLines: detailLines)
        var n = Int((room - labelH) / rh)
        if n < hu.count { n = Int((room - labelH - 20) / rh) }
        return max(1, min(hu.count, n))
    }
    @ViewBuilder private func headsUpSection(rows: Int, detailLines: Int) -> some View {
        if let hu, !hu.isEmpty {
            HeadsUpSection(items: hu, rows: rows, detailLines: detailLines, now: now, look: look, tap: d.tapURL)
        }
    }
    private var handledLines: [EAWidgetData.Latest] {
        guard handledCount > 0 else { return [] }
        if let r = d.handledRecent, !r.isEmpty { return r }
        if let l = d.handledLast, !l.isEmpty { return [.init(text: l, at: d.handledLastAt ?? "")] }
        return []
    }

    var body: some View {
        GeometryReader { g in
            VStack(alignment: .leading, spacing: 0) {
                header
                if wide {
                    HStack(alignment: .top, spacing: 18) {
                        leftColumn(height: g.size.height - 34).frame(maxWidth: .infinity, alignment: .topLeading)
                        Rectangle().fill(look.rule).frame(width: 1).padding(.top, 10)
                        rightColumn(height: g.size.height - 34).frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                } else {
                    tallColumn(height: g.size.height - 34)
                }
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
            .clipped()
        }
    }

    // MARK: layouts

    private func needsHeight(twoLineReasons: Bool) -> CGFloat {
        d.needs.isEmpty ? 26 : d.needs.reduce(0) { $0 + ($1.reason.isEmpty ? 22 : (twoLineReasons ? needH : need1H)) }
    }

    /// Duo: one tall column, top to bottom by urgency.
    private func tallColumn(height: CGFloat) -> some View {
        let twoLine = needsHeight(twoLineReasons: true) <= height * 0.4
        var used = labelH + needsHeight(twoLineReasons: twoLine)
        // Heads up gets up to ~40% of the column right under Needs you; the day timeline takes what's left.
        let hRows = huRows(room: min(height * 0.42, height - used - (next != nil ? labelH + nextH : 0) - handledHeadH - 8), detailLines: 2)
        used += huBlock(rows: hRows, detailLines: 2)
        if next != nil { used += labelH + nextH }
        if hu == nil, d.latest != nil { used += labelH + latestH }
        used += handledHeadH + 8
        let (rows, lines) = fit(room: height - used - labelH)
        return VStack(alignment: .leading, spacing: 0) {
            needsSection(twoLine: twoLine)
            headsUpSection(rows: hRows, detailLines: 2)
            nextSection
            timeline(rows: rows)
            if hu == nil { latestSection }
            Spacer(minLength: 6)
            handledSection(lines: lines)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// iPad: what needs her on the left, the day on the right.
    private func leftColumn(height: CGFloat) -> some View {
        let twoLine = needsHeight(twoLineReasons: true) <= height * 0.55
        var used = labelH + needsHeight(twoLineReasons: twoLine) + handledHeadH + 8
        // Heads up fills the left column under Needs you (ahead of handled lines, keeping one). Two-line details
        // when they all fit, else one line each so more rows show.
        let huRoom = height - used - CGFloat(min(handledLines.count, 1)) * handledLineH
        var huLines = 2
        var hRows = huRows(room: huRoom, detailLines: 2)
        if let hu, hRows < hu.count, huRows(room: huRoom, detailLines: 1) > hRows {
            huLines = 1
            hRows = huRows(room: huRoom, detailLines: 1)
        }
        used += huBlock(rows: hRows, detailLines: huLines)
        if hu == nil, d.latest != nil { used += labelH + latestH }
        let lines = max(0, min(handledLines.count, Int((height - used) / handledLineH)))
        return VStack(alignment: .leading, spacing: 0) {
            needsSection(twoLine: twoLine)
            headsUpSection(rows: hRows, detailLines: huLines)
            if hu == nil { latestSection }
            Spacer(minLength: 6)
            handledSection(lines: lines)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func rightColumn(height: CGFloat) -> some View {
        let room = height - (next != nil ? labelH + nextH : 0) - labelH - 6
        var rows = max(0, Int(room / rowH))
        if rows < rest.count { rows = max(0, Int((room - 20) / rowH)) }  // keep room for "+N more"
        return VStack(alignment: .leading, spacing: 0) {
            nextSection
            timeline(rows: rows)
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// Splits leftover room between timeline rows (first) and handled lines (up to 3 first, then the rest).
    private func fit(room: CGFloat) -> (Int, Int) {
        let wantLines = min(handledLines.count, 3)
        let base = room - CGFloat(wantLines) * handledLineH
        var rows = max(0, Int(base / rowH))
        if rows >= rest.count { rows = rest.count } else { rows = max(0, Int((base - 20) / rowH)) }  // 20 = "+N more" line
        let left = room - CGFloat(rows) * rowH - (rows < rest.count ? 20 : 0)
        let lines = max(0, min(handledLines.count, Int(left / handledLineH)))
        return (rows, lines)
    }

    // MARK: pieces

    private var header: some View {
        HStack(spacing: 6) {
            EALogo(look: look)
            Text("Executive Assistant").font(.system(size: 13, weight: .bold)).foregroundStyle(look.accent).lineLimit(1)
            HStack(spacing: 2) {
                Image(systemName: old ? "exclamationmark.arrow.circlepath" : "arrow.triangle.2.circlepath").font(.system(size: 9, weight: .semibold))
                Text(stamp).font(.system(size: 10.5))
            }.foregroundStyle(look.dim).lineLimit(1)
            Spacer(minLength: 4)
            Link(destination: d.micURL) {
                Image(systemName: "mic.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(look.accent)
                    .frame(width: 28, height: 28).background(Circle().fill(look.accent.opacity(0.14)))
            }
            Link(destination: d.openURL) {
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left").font(.system(size: 10.5, weight: .semibold))
                    Text("Open").font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.white).padding(.horizontal, 10).frame(height: 28).background(Capsule().fill(look.accentSolid))
            }
        }
        .frame(height: 30)
    }

    private func needsSection(twoLine: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(text: "Needs you", look: look, count: d.needsCount).padding(.top, 10).padding(.bottom, 4)
            if d.needs.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(look.accent).frame(width: 13)
                    Text("All clear, nothing needs you").font(.system(size: 13, weight: .semibold)).foregroundStyle(look.text)
                }.padding(.vertical, 4)
            } else {
                ForEach(Array(d.needs.enumerated()), id: \.element.id) { i, n in
                    if i > 0 { Rectangle().fill(look.rule).frame(height: 1).padding(.vertical, 4).padding(.leading, 21) }
                    Link(destination: d.tapURL(n.link)) {
                        HStack(alignment: .top, spacing: 8) {
                            Circle().fill(look.accent).frame(width: 7, height: 7).frame(width: 13).padding(.top, 5)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(n.title).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(look.text).lineLimit(1)
                                if !n.reason.isEmpty {
                                    Text(n.reason).font(.system(size: 11.5)).foregroundStyle(look.dim).lineLimit(twoLine ? 2 : 1)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 2)
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(look.dim.opacity(0.7)).padding(.top, 4)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var nextSection: some View {
        if let next, let s = next.startDate {
            SectionLabel(text: "Next up", look: look).padding(.top, 12).padding(.bottom, 4)
            HStack(spacing: 10) {
                let (t, ap) = badgeParts(s)
                VStack(spacing: -1) {
                    Text(t).font(.system(size: 16, weight: .bold, design: .rounded))
                    Text(ap).font(.system(size: 8.5, weight: .bold))
                }
                .foregroundStyle(.white).frame(width: 58, height: 44)
                .background(RoundedRectangle(cornerRadius: 10).fill(look.accentSolid))
                VStack(alignment: .leading, spacing: 2) {
                    Text(shortTitle(next.title)).font(.system(size: 14, weight: .semibold)).foregroundStyle(look.text).lineLimit(1)
                    Text(([relative(next, now: now)] + [span(next)].compactMap { $0 } + [next.cal].compactMap { $0 }).joined(separator: " · "))
                        .font(.system(size: 11.5)).foregroundStyle(look.dim).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 14).fill(look.card))
        }
    }

    @ViewBuilder private func timeline(rows: Int) -> some View {
        if next != nil {
            let shown = Array(rest.prefix(rows))
            let more = rest.count - shown.count
            SectionLabel(text: "Rest of today", look: look, count: nil).padding(.top, 12).padding(.bottom, 4)
            if rest.isEmpty {
                Text(next.flatMap(\.startDate).map { Calendar.current.isDate($0, inSameDayAs: now) } == true ? "Nothing else on today" : "Done for today")
                    .font(.system(size: 12)).foregroundStyle(look.dim).padding(.leading, 2)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, u in timelineRow(u) }
                    if more > 0 {
                        Text("+\(more) more later today").font(.system(size: 11, weight: .medium)).foregroundStyle(look.dim)
                            .padding(.leading, 62).frame(height: 20)
                    }
                }
            }
        }
    }

    private func timelineRow(_ u: EAWidgetData.Upcoming) -> some View {
        HStack(spacing: 10) {
            if let s = u.startDate {
                let (t, ap) = badgeParts(s)
                HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                    Text(t).font(.system(size: 12, weight: .bold, design: .rounded))
                    Text(ap).font(.system(size: 7.5, weight: .bold))
                }
                .foregroundStyle(look.accent).frame(width: 52, height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(look.accent.opacity(0.13)))
            }
            if u.kind == "task" {
                Image(systemName: "circle").font(.system(size: 10, weight: .semibold)).foregroundStyle(look.dim)
            }
            Text(shortTitle(u.title)).font(.system(size: 12.5, weight: .medium)).foregroundStyle(look.text).lineLimit(1)
            Spacer(minLength: 4)
            if let sp = span(u) { Text(sp).font(.system(size: 10.5)).foregroundStyle(look.dim) }
        }
        .frame(height: rowH)
    }

    @ViewBuilder private var latestSection: some View {
        if let l = d.latest {
            SectionLabel(text: "Latest", look: look).padding(.top, 12).padding(.bottom, 4)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "bell").font(.system(size: 11, weight: .semibold)).foregroundStyle(look.accent).frame(width: 13).padding(.top, 2)
                Text(l.text).font(.system(size: 12, weight: .medium)).foregroundStyle(look.text).lineLimit(2)
                Spacer(minLength: 4)
                if let at = EAWidgetData.date(l.at) {
                    Text(Calendar.current.isDate(at, inSameDayAs: now) ? clock(at) : at.formatted(.dateTime.weekday(.abbreviated)))
                        .font(.system(size: 11)).foregroundStyle(look.dim)
                }
            }
        }
    }

    private func handledSection(lines: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle").font(.system(size: 11, weight: .semibold)).foregroundStyle(look.green)
                Text("\(handledCount) handled today").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(look.green)
            }
            .frame(height: handledHeadH)
            ForEach(Array(handledLines.prefix(lines).enumerated()), id: \.offset) { _, h in
                HStack(spacing: 8) {
                    Text(EAWidgetData.date(h.at).map(shortClock) ?? "").font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(look.dim).frame(width: 34, alignment: .trailing)
                    Text(h.text).font(.system(size: 11)).foregroundStyle(look.text.opacity(0.8)).lineLimit(1)
                }
                .frame(height: handledLineH)
            }
        }
    }

    // MARK: text

    /// "30 m", "1 h", "1 h 30 m"
    private func span(_ u: EAWidgetData.Upcoming) -> String? {
        guard let s = u.startDate, let e = u.endDate, e > s else { return nil }
        let m = Int(e.timeIntervalSince(s) / 60)
        if m < 60 { return "\(m) m" }
        return m % 60 == 0 ? "\(m / 60) h" : "\(m / 60) h \(m % 60) m"
    }

    private func shortClock(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "h:mm"
        return f.string(from: d)
    }
}

// MARK: - Views

struct EAWidgetView: View {
    let entry: EAEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    private var look: EALook { EALook(dark: scheme == .dark) }

    private var clear: Bool { (entry.data?.needsCount ?? 1) == 0 }

    var body: some View {
        content
            .containerBackground(family == .systemSmall && clear && entry.data != nil ? look.accentSolid : look.bg, for: .widget)
            .widgetURL(entry.data?.openURL ?? URL(string: "craftagents://session/\(EAWidgetData.eaSession)"))
    }

    @ViewBuilder private var content: some View {
        if !entry.homeFeed {
            message("Executive Assistant", "Not available for this server.")
        } else if let d = entry.data {
            switch family {
            case .accessoryCircular: circular(d)
            case .accessoryRectangular: rectangular(d)
            case .systemSmall: small(d)
            case .systemLarge: GeometryReader { g in large(d, height: g.size.height) }
            default:
                let (time, old) = stamp(d)
                EALongView(d: d, now: entry.date, stamp: time, old: old, wide: family == .systemExtraLarge)
            }
        } else {
            message("Can't reach the server", "The widget fills in once Agents can reach it.")
        }
    }

    private func message(_ title: String, _ sub: String) -> some View {
        VStack(spacing: 4) {
            if family != .accessoryCircular && family != .accessoryRectangular { EALogo(look: look, size: 22).padding(.bottom, 4) }
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(look.text).multilineTextAlignment(.center)
            if family != .accessoryCircular {
                Text(sub).font(.system(size: 11)).foregroundStyle(look.dim).multilineTextAlignment(.center)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// "9:14" in the header; "as of 9:14" when the Mini couldn't be reached this time and the copy is old.
    private func stamp(_ d: EAWidgetData) -> (String, Bool) {
        let u = d.updated ?? entry.date
        let old = !entry.live && entry.date.timeIntervalSince(d.fetchedAt ?? u) > 20 * 60
        let day = Calendar.current.isDate(u, inSameDayAs: entry.date) ? clock(u) : u.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        return (old ? "as of \(day)" : day, old)
    }

    // MARK: A · Large

    private func large(_ d: EAWidgetData, height: CGFloat) -> some View {
        let ups = d.upcoming(after: entry.date)
        let next = ups.first
        let then = ups.dropFirst().filter { u in
            guard let s = u.startDate else { return false }
            return Calendar.current.isDate(s, inSameDayAs: next?.startDate ?? entry.date)
        }.prefix(2)
        // Room for Needs you rows: header 30, labels 3 x 16, next-up card 52, latest 36, footer 18.
        // Heads up (when the server sends it) replaces Latest: label 22 + 40 per row, two rows held back for it.
        let hu = d.headsUp
        let huH = HeadsUpSection.rowHeight(detailLines: 1)
        let huReserve: CGFloat = (hu?.isEmpty ?? true) ? 0 : 22 + CGFloat(min(hu!.count, 2)) * huH
        let nextBlock: CGFloat = next == nil ? 0 : 16 + 52
        let latestBlock: CGFloat = (hu == nil && d.latest != nil) ? 16 + 34 : 0
        let fixed: CGFloat = 30 + 16 + nextBlock + latestBlock + huReserve + 20
        let fit = max(1, min(4, Int((height - fixed) / 36)))
        let shown = Array(d.needs.prefix(d.needs.count > fit ? fit - 1 : fit))
        let more = d.needs.count - shown.count
        let needsUsed: CGFloat = d.needs.isEmpty ? 26 : CGFloat(shown.count) * 36 + (more > 0 ? 16 : 0)
        let huRoom = height - (30 + 16 + needsUsed + nextBlock + 22 + 20)
        var huRows = Int(huRoom / huH)
        if let hu, huRows < hu.count { huRows = Int((huRoom - 18) / huH) }
        huRows = max(1, min(hu?.count ?? 0, huRows))
        let (time, old) = stamp(d)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                EALogo(look: look)
                Text("Executive Assistant").font(.system(size: 13, weight: .bold)).foregroundStyle(look.accent).lineLimit(1)
                HStack(spacing: 2) {
                    Image(systemName: old ? "exclamationmark.arrow.circlepath" : "arrow.triangle.2.circlepath").font(.system(size: 9, weight: .semibold))
                    Text(time).font(.system(size: 10.5))
                }.foregroundStyle(look.dim).lineLimit(1)
                Spacer(minLength: 4)
                Link(destination: d.micURL) {
                    Image(systemName: "mic.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(look.accent)
                        .frame(width: 28, height: 28).background(Circle().fill(look.accent.opacity(0.14)))
                }
                Link(destination: d.openURL) {
                    HStack(spacing: 4) {
                        Image(systemName: "bubble.left").font(.system(size: 10.5, weight: .semibold))
                        Text("Open").font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.white).padding(.horizontal, 10).frame(height: 28).background(Capsule().fill(look.accentSolid))
                }
            }

            SectionLabel(text: "Needs you", look: look, count: d.needsCount).padding(.top, 8).padding(.bottom, 2)
            if d.needs.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(look.accent).frame(width: 13)
                    Text("All clear, nothing needs you").font(.system(size: 13, weight: .semibold)).foregroundStyle(look.text)
                }.padding(.vertical, 4)
            } else {
                ForEach(Array(shown.enumerated()), id: \.element.id) { i, n in
                    if i > 0 { Rectangle().fill(look.rule).frame(height: 1).padding(.vertical, 2.5).padding(.leading, 21) }
                    Link(destination: d.tapURL(n.link)) {
                        HStack(spacing: 8) {
                            Circle().fill(look.accent).frame(width: 7, height: 7).frame(width: 13)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(n.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(look.text).lineLimit(1)
                                if !n.reason.isEmpty {
                                    Text(n.reason).font(.system(size: 11)).foregroundStyle(look.dim).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 2)
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(look.dim.opacity(0.7))
                        }
                    }
                }
                if more > 0 {
                    Text("+\(more) more").font(.system(size: 11, weight: .medium)).foregroundStyle(look.dim).padding(.leading, 21).padding(.top, 2)
                }
            }

            if let hu, !hu.isEmpty {
                HeadsUpSection(items: hu, rows: huRows, detailLines: 1, now: entry.date, look: look, topPad: 8, tap: d.tapURL)
            }

            if let next, let s = next.startDate {
                SectionLabel(text: "Next up", look: look).padding(.top, 8).padding(.bottom, 3)
                HStack(spacing: 10) {
                    let (t, ap) = badgeParts(s)
                    VStack(spacing: -1) {
                        Text(t).font(.system(size: 15, weight: .bold, design: .rounded))
                        Text(ap).font(.system(size: 8.5, weight: .bold))
                    }
                    .foregroundStyle(.white).frame(width: 54, height: 38)
                    .background(RoundedRectangle(cornerRadius: 9).fill(look.accentSolid))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(shortTitle(next.title)).font(.system(size: 13, weight: .semibold)).foregroundStyle(look.text).lineLimit(1)
                        Text(([relative(next, now: entry.date)] + (then.isEmpty ? [] :
                                ["then " + then.compactMap { u in u.startDate.map { "\(shortTime($0)) \(shortTitle(u.title))" } }.joined(separator: ", ")]))
                            .joined(separator: " · "))
                            .font(.system(size: 11)).foregroundStyle(look.dim).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 14).fill(look.card))
            }

            if hu == nil, let l = d.latest {
                SectionLabel(text: "Latest", look: look).padding(.top, 8).padding(.bottom, 2)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "bell").font(.system(size: 11, weight: .semibold)).foregroundStyle(look.accent).frame(width: 13).padding(.top, 2)
                    Text(l.text).font(.system(size: 12, weight: .medium)).foregroundStyle(look.text).lineLimit(2)
                    Spacer(minLength: 4)
                    if let at = EAWidgetData.date(l.at) {
                        Text(Calendar.current.isDate(at, inSameDayAs: entry.date) ? clock(at) : at.formatted(.dateTime.weekday(.abbreviated)))
                            .font(.system(size: 11)).foregroundStyle(look.dim)
                    }
                }
            }

            Spacer(minLength: 4)
            let h = d.handled(at: entry.date)
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle").font(.system(size: 11, weight: .semibold)).foregroundStyle(look.green)
                Text("\(h) handled today").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(look.green)
                if h > 0, let last = d.handledLast, !last.isEmpty {
                    Text("· \(last)").font(.system(size: 11)).foregroundStyle(look.dim).lineLimit(1)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: C · Small

    private func small(_ d: EAWidgetData) -> some View {
        let next = d.upcoming(after: entry.date).first
        let (time, old) = stamp(d)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                EALogo(look: look, inverted: clear)
                Text("Assistant").font(.system(size: 13, weight: .bold)).foregroundStyle(clear ? .white : look.accent)
                Spacer(minLength: 0)
                if old { Image(systemName: "exclamationmark.arrow.circlepath").font(.system(size: 10, weight: .semibold)).foregroundStyle(clear ? .white.opacity(0.7) : look.dim) }
            }
            Spacer(minLength: 4)
            if clear {
                Text("0").font(.system(size: 46, weight: .heavy, design: .rounded)).foregroundStyle(.white)
                Text("All clear").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Spacer(minLength: 4)
                Text("\(d.handled(at: entry.date)) handled today").font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                if old { Text(time).font(.system(size: 10)).foregroundStyle(.white.opacity(0.7)) }
            } else {
                HStack(alignment: .lastTextBaseline, spacing: 6) {
                    Text("\(d.needsCount)").font(.system(size: 46, weight: .heavy, design: .rounded)).foregroundStyle(look.text)
                    Text("need you").font(.system(size: 13, weight: .semibold)).foregroundStyle(look.dim)
                }
                if let n = d.needs.first {
                    Text(n.title).font(.system(size: 12, weight: .medium)).foregroundStyle(look.text).lineLimit(2)
                }
                Spacer(minLength: 4)
                if let next, let s = next.startDate {
                    Label("\(shortTime(s)) \(shortTitle(next.title))", systemImage: "clock")
                        .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(look.accent).lineLimit(1)
                } else if old {
                    Text(time).font(.system(size: 10.5)).foregroundStyle(look.dim)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: C · Lock Screen

    private func circular(_ d: EAWidgetData) -> some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: -1) {
                Image(systemName: "safari").font(.system(size: 9, weight: .semibold))
                Text("\(d.needsCount)").font(.system(size: 20, weight: .heavy, design: .rounded))
                Text(d.needsCount == 0 ? "clear" : "need you").font(.system(size: 8.5, weight: .medium)).opacity(0.8)
            }
        }
    }

    private func rectangular(_ d: EAWidgetData) -> some View {
        let next = d.upcoming(after: entry.date).first
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 3) {
                Image(systemName: "safari").font(.system(size: 10, weight: .semibold))
                Text("ASSISTANT · \(d.needsCount)").font(.system(size: 11, weight: .semibold))
            }.opacity(0.75)
            Text(d.needs.first?.title ?? "All clear").font(.system(size: 14, weight: .semibold)).lineLimit(1)
            if let next, let s = next.startDate {
                Text("Next: \(shortTime(s)) \(shortTitle(next.title))").font(.system(size: 12)).opacity(0.75).lineLimit(1)
            } else {
                Text("\(d.handled(at: entry.date)) handled today").font(.system(size: 12)).opacity(0.75).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Widget

struct EAWidget: Widget {
    /// Same long sizes as other widgets: Extra Large Portrait is the tall one on the Duo (iOS 27).
    static var families: [WidgetFamily] {
        if #available(iOS 27.0, *) {
            return [.systemSmall, .systemLarge, .systemExtraLarge, .systemExtraLargePortrait, .accessoryCircular, .accessoryRectangular]
        }
        return [.systemSmall, .systemLarge, .systemExtraLarge, .accessoryCircular, .accessoryRectangular]
    }

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ExecutiveAssistant", provider: EAProvider()) { entry in
            EAWidgetView(entry: entry)
        }
        .configurationDisplayName("Executive Assistant")
        .description("What needs you, heads up, what's next, and what the assistant handled today.")
        .supportedFamilies(Self.families)
        .pushHandler(EAPushHandler.self)
    }
}

@main
struct AgentsWidgets: WidgetBundle {
    var body: some Widget {
        AgentsWidget()
        EAWidget()
    }
}
