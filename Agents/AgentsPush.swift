import UIKit
import UserNotifications
import WidgetKit

// Nov 26 2026 (feedback: "I don't even need the agent feature in the earlier app anymore... the only thing is moving
// notifications into the standalone agent app"). The Mini's push_agent.py sends an APNs alert the moment an agent
// turn ends; it used to target the earlier app. This app now registers its own token with topic com.example.Agents.
// Reply works straight from the notification; a tap opens craftagents://session/<id>.
// Only the home server sends these (the dashboard refuses registrations from another user's devices).
enum AgentsPush {
    static let category = "AGENT_REPLY"
    static let replyAction = "AGENT_REPLY_TEXT"
    static let dashboard = Home.dashboard

    static func start(_ application: UIApplication, delegate: UNUserNotificationCenterDelegate) {
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        let reply = UNTextInputNotificationAction(identifier: replyAction, title: "Reply", options: [],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Message…")
        // AGENT_OPEN = a second server: tap to open only (inline reply goes through the home dashboard).
        center.setNotificationCategories([UNNotificationCategory(identifier: category, actions: [reply],
                                                                 intentIdentifiers: [], options: []),
                                          UNNotificationCategory(identifier: "AGENT_OPEN", actions: [],
                                                                 intentIdentifiers: [], options: [])])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            DispatchQueue.main.async { application.registerForRemoteNotifications() }
        }
    }

    /// The last APNs token, so switching servers can re-register without waiting for iOS.
    @MainActor static var lastToken: String?

    /// Direct (development-signed) installs carry embedded.mobileprovision and get sandbox tokens; TestFlight and
    /// App Store builds don't, and get production tokens.
    static var apnsEnv: String {
        Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") == nil ? "production" : "development"
    }

    @MainActor static func register(token: Data) {
        lastToken = token.map { String(format: "%02x", $0) }.joined()
        reregister()
    }

    /// Nov 26 2026: notifications follow the ACTIVE server. The Mini sends the owner's replies to devices on the home server
    /// and another user's (relayed from a Linux box) to devices on that server.
    @MainActor static func reregister() {
        // Dec 12 2026: only household servers get push (the Mini sends it). Anyone else's install never
        // contacts the Mini, so their device token stays on their phone.
        guard let hex = lastToken, let prof = AppModel.current?.store?.profile, prof.isHousehold else { return }
        let server = prof.host
        let idiom = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let vendor = UIDevice.current.identifierForVendor?.uuidString.prefix(6) ?? "x"
        post("/api/push/register", ["token": hex, "device": "agents-\(idiom)-\(vendor)", "platform": "apns",
                                    "env": apnsEnv, "topic": Bundle.main.bundleIdentifier ?? "com.example.Agents",
                                    "server": server, "enabled": NotifyPrefs.enabled, "sound": NotifyPrefs.sound])
    }

    static func post(_ path: String, _ body: [String: Any], done: (() -> Void)? = nil) {
        guard let url = URL(string: dashboard + path) else { done?(); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { _, _, _ in done?() }.resume()
    }

    /// The chat on screen right now, so its own replies don't banner.
    @MainActor static var visibleSession: String? {
        guard let store = AppModel.current?.store, UIApplication.shared.applicationState == .active else { return nil }
        if UIDevice.current.userInterfaceIdiom == .phone { return store.phonePath.last }
        return store.selectedSessionId ?? store.phonePath.last
    }
}

extension AgentsAppDelegate: UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in AgentsPush.register(token: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("APNs registration failed: \(error)")
    }

    /// Dec 10 2026: silent push from the Mini (ea_widget.py) after an Executive Assistant update: fetch the widget data
    /// and redraw the widgets. Backup for the widget's own WidgetKit push.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard userInfo["eaWidget"] != nil else { completionHandler(.noData); return }
        Task {
            let fresh = await EAWidgetData.fetch(timeout: 20)
            WidgetCenter.shared.reloadTimelines(ofKind: "ExecutiveAssistant")
            completionHandler(fresh == nil ? .failed : .newData)
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let sid = notification.request.content.userInfo["sessionId"] as? String
        let content = notification.request.content
        Task { @MainActor in
            // Nov 26 2026: Settings > Notifications decides how a reply shows while Agents is open.
            guard sid != nil, NotifyPrefs.enabled, sid != AgentsPush.visibleSession else { completionHandler([]); return }
            switch NotifyPrefs.whileOpen {
            case .off: completionHandler([])
            case .inApp:
                InAppBanner.shared.show(sessionId: sid ?? "", title: content.title, body: content.body)
                completionHandler([])
            case .system: completionHandler(NotifyPrefs.sound ? [.banner, .list, .sound] : [.banner, .list])
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        guard let sid = info["sessionId"] as? String, !sid.isEmpty else { completionHandler(); return }
        if response.actionIdentifier == AgentsPush.replyAction,
           let text = (response as? UNTextInputNotificationResponse)?.userText.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            // Background send through the dashboard; the next push brings the answer back.
            AgentsPush.post("/api/agent/send", ["sessionId": sid, "text": text]) { completionHandler() }
            return
        }
        Task { @MainActor in
            if let url = URL(string: "craftagents://session/\(sid)") { AppModel.open(url) }
            completionHandler()
        }
    }
}
