import Foundation

/// Dec 10 2026: Executive Assistant widget data (approved mockups A + C,.
/// The Mini builds it (skills/executive-assistant/ea_widget.py) and serves it at /api/ea/widget. The widget fetches it
/// itself (it's a few KB); the app also fetches it when a refresh push arrives. The last good copy is kept in the shared
/// keychain so a failed fetch shows the old data with its time instead of going blank.
struct EAWidgetData: Codable, Equatable {
    struct Need: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        var reason: String
        var since: String?
        /// Dec 16 2026: what a tap opens (text thread, Gmail message, calendar event, Craft block, tracking page, or the
        /// EA session). Optional so older cached copies still decode.
        var link: String?
    }
    struct Upcoming: Codable, Equatable {
        var start: String
        var end: String?
        var title: String
        var kind: String
        var cal: String?
        var startDate: Date? { EAWidgetData.date(start) }
        var endDate: Date? { end.flatMap(EAWidgetData.date) }
    }
    struct Latest: Codable, Equatable {
        var text: String
        var at: String
    }
    /// Dec 10 2026 (option B): an FYI the EA surfaced (meeting moved, delivery, finished work). Not a to-do. Stays until
    /// the user taps its Got it circle (POST /api/ea/headsup/ack) or 7 days pass.
    struct HeadsUp: Codable, Equatable, Identifiable {
        var id: String
        var title: String
        var detail: String
        var kind: String
        var at: String
        /// Dec 16 2026: tap target, same as Need.link.
        var link: String?
    }
    var updatedAt: String
    var session: String
    var needs: [Need]
    var needsCount: Int
    var upcoming: [Upcoming]
    var latest: Latest?
    var handledToday: Int
    var handledLast: String?
    var handledLastAt: String?
    /// Today's handled lines, newest first (up to 6). Optional so older cached copies still decode.
    var handledRecent: [Latest]?
    /// Unacked Heads up items, newest first. Optional so older cached copies still decode (nil = server predates it).
    var headsUp: [HeadsUp]?
    var headsUpCount: Int?

    /// When this copy was fetched from the Mini (set on device, not by the server).
    var fetchedAt: Date?

    static let dashboard = Home.dashboard
    static let eaSession = ""   // the home server's assistant session id

    var updated: Date? { Self.date(updatedAt) }
    var openURL: URL { URL(string: "craftagents://session/\(session.isEmpty ? Self.eaSession : session)")! }
    /// Dec 16 2026 (feedback: tapping a Heads up didn't open the message it was about). A widget tap always launches the
    /// Agents app with the URL, so anything that isn't ours goes through craftagents://open?url=…, and the app hands it
    /// to iOS (Messages, Gmail, Calendar, Craft, Safari). No link = the EA session, as before.
    func tapURL(_ link: String?) -> URL {
        guard let l = link?.trimmingCharacters(in: .whitespaces), !l.isEmpty, let u = URL(string: l), u.scheme != nil else { return openURL }
        if u.scheme == "craftagents" { return u }
        var c = URLComponents()
        c.scheme = "craftagents"
        c.host = "open"
        c.queryItems = [URLQueryItem(name: "url", value: l)]
        return c.url ?? openURL
    }
    var micURL: URL { URL(string: "craftagents://session/\(session.isEmpty ? Self.eaSession : session)?voice=1")! }

    /// Handled count only counts today (ET). A copy from yesterday says 0, never yesterday's number.
    func handled(at now: Date) -> Int {
        guard let u = updated else { return 0 }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        return cal.isDate(u, inSameDayAs: now) ? handledToday : 0
    }

    /// Events and timed tasks still ahead of (or in progress at) `now`.
    func upcoming(after now: Date) -> [Upcoming] {
        upcoming.filter { u in
            guard let s = u.startDate else { return false }
            return (u.endDate ?? s.addingTimeInterval(15 * 60)) > now
        }
    }

    static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        // "2026-12-10T09:27-05:00" (no seconds)
        let g = DateFormatter()
        g.locale = Locale(identifier: "en_US_POSIX")
        g.dateFormat = "yyyy-MM-dd'T'HH:mmxxx"
        return g.date(from: s)
    }

    // MARK: Heads up acks

    /// Ids tapped Got it on this device but not yet confirmed by the Mini (offline tap). Hidden until confirmed, retried.
    static var pendingAcks: [String] {
        get { SharedKeychain.data("eaheadsupacks").flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? [] }
        set { _ = SharedKeychain.set(newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue), "eaheadsupacks") }
    }

    /// The copy with pending acks taken out ("all" hides every item).
    func hidingPendingAcks() -> EAWidgetData {
        let p = Set(Self.pendingAcks)
        guard !p.isEmpty, let h = headsUp else { return self }
        var c = self
        c.headsUp = p.contains("all") ? [] : h.filter { !p.contains($0.id) }
        c.headsUpCount = c.headsUp?.count
        return c
    }

    /// Got it: hide at once (cached copy + pending list), then tell the Mini. Returns true when the Mini confirmed.
    @discardableResult
    static func ack(_ id: String) async -> Bool {
        var p = pendingAcks
        if !p.contains(id) { p.append(id) }
        pendingAcks = p
        if var c = cached() {
            c = c.hidingPendingAcks()
            c.save()
        }
        return await flushAcks()
    }

    /// Sends every pending ack; keeps the ones that fail for the next try.
    @discardableResult
    static func flushAcks() async -> Bool {
        var left: [String] = []
        for id in pendingAcks {
            guard let url = URL(string: dashboard + "/api/ea/headsup/ack") else { continue }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["id": id])
            let ok = ((try? await URLSession(configuration: .ephemeral).data(for: req))?.1 as? HTTPURLResponse)?.statusCode == 200
            if !ok { left.append(id) }
        }
        pendingAcks = left
        return left.isEmpty
    }

    // MARK: cache + fetch

    static func cached() -> EAWidgetData? {
        guard let d = SharedKeychain.data("eawidget") else { return nil }
        return try? JSONDecoder().decode(EAWidgetData.self, from: d)
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { _ = SharedKeychain.set(d, "eawidget") }
    }

    /// Fetch from the Mini; saves and returns the fresh copy, or nil (the caller falls back to `cached()`).
    static func fetch(timeout: TimeInterval = 10) async -> EAWidgetData? {
        guard let url = URL(string: dashboard + "/api/ea/widget") else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 2
        guard let (d, r) = try? await URLSession(configuration: cfg).data(for: req),
              (r as? HTTPURLResponse)?.statusCode == 200,
              var w = try? JSONDecoder().decode(EAWidgetData.self, from: d) else { return nil }
        w.fetchedAt = Date()
        w.save()
        return w
    }
}
