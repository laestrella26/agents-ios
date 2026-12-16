import SwiftUI
import UIKit

/// Resize diagnostic (Nov 8 2026, iPad mini M6: several apps get scaled into split-screen tiles
/// instead of resized). On the next cold launch the app shows only this plain view: no navigation columns, no palette,
/// no Pencil hover, no scene delegate, no sizeRestrictions. If THIS resizes on the mini, the cause is in the app's
/// normal UI or lifecycle; if it still scales, it's the bundle/build or the OS. Nothing is deleted; switching back
/// restores the normal app.
enum BlankWindowTest {
    static let key = "diag.blankWindowTest"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }

    static func set(_ on: Bool) { UserDefaults.standard.set(on, forKey: key) }

    /// craftagents://blanktest?on=1 / ?on=0. Returns true when it handled the URL.
    @discardableResult
    static func handle(_ url: URL) -> Bool {
        guard url.host == "blanktest" else { return false }
        let on = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "on" }?.value != "0"
        set(on)
        return true
    }

    /// Quit so the next launch is a cold launch in the chosen mode (diagnostic only).
    static func quit() {
        UserDefaults.standard.synchronize()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) }
    }
}

struct BlankWindowTestView: View {
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    @State private var root: CGSize = .zero
    @State private var lines: [String] = []
    @State private var lastSent = ""
    private let tick = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            Color(red: 0.16, green: 0.42, blue: 0.36).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 8) {
                Text("Blank window test").font(.title2.bold())
                Text("Resize or tile this window. The numbers should change.").font(.callout).opacity(0.85)
                Divider().overlay(.white.opacity(0.4))
                Text("Root view: \(Int(root.width)) × \(Int(root.height))").font(.title3.monospacedDigit().bold())
                ForEach(lines, id: \.self) { Text($0).font(.callout.monospacedDigit()) }
                Spacer().frame(height: 12)
                Button("Back to normal Agents (quits)") { BlankWindowTest.set(false); BlankWindowTest.quit() }
                    .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
            }
            .foregroundStyle(.white)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { root = $0; refresh() }
        .onReceive(tick) { _ in refresh() }
    }

    private func refresh() {
        let sc = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        func sz(_ s: CGSize?) -> String { s.map { "\(Int($0.width))×\(Int($0.height))" } ?? "?" }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        var l = [
            "Scene: \(sz(sc?.coordinateSpace.bounds.size))",
            "Window: \(sz(sc?.windows.first?.bounds.size))",
            "Screen: \(sz(sc?.screen.bounds.size))",
            "Size class: \(hSize == .compact ? "compact" : "regular") × \(vSize == .compact ? "compact" : "regular")",
            "Min size (untouched): \(sz(sc?.sizeRestrictions?.minimumSize))",
            "Build: \(build)",
        ]
        if let o = sc?.effectiveGeometry.interfaceOrientation { l.append("Orientation: \(o.isPortrait ? "portrait" : "landscape")") }
        if #available(iOS 26.0, *) { l.insert("Effective geometry: \(sz(sc?.effectiveGeometry.coordinateSpace.bounds.size))", at: 1) }
        lines = l
        // Same report channel as WindowDiag, once per change (the home server only).
        let msg = "BLANK root=\(sz(root)) " + l.prefix(5).joined(separator: " | ")
        if msg != lastSent, UserDefaults.standard.bool(forKey: "diag.ownerMini") {
            lastSent = msg
            var c = URLComponents(string: Home.dashboard + "/api/agents-diag")!
            c.queryItems = [URLQueryItem(name: "m", value: msg)]
            URLSession.shared.dataTask(with: c.url!).resume()
        }
    }
}
