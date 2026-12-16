import SwiftUI
import UIKit

// Nov 26 2026 (feedback: "make an option for in app notifications", picked Settings switches + an in-app banner).
// While Agents is open, a finished reply in ANOTHER chat can show as this small banner that slides down from the top
// (Settings > Notifications > While Using Agents = In-App Banner), instead of the iOS banner.

enum NotifyWhileOpen: String, CaseIterable, Identifiable {
    case inApp, system, off
    var id: String { rawValue }
    var label: String {
        switch self {
        case .inApp: "In-App Banner"
        case .system: "iOS Banner"
        case .off: "Off"
        }
    }
}

enum NotifyPrefs {
    static let enabledKey = "notifyReplies"        // Bool, default true
    static let whileOpenKey = "notifyWhileOpen"    // NotifyWhileOpen raw value, default inApp
    static let soundKey = "notifySound"            // Bool, default true
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static var sound: Bool { UserDefaults.standard.object(forKey: soundKey) as? Bool ?? true }
    static var whileOpen: NotifyWhileOpen {
        NotifyWhileOpen(rawValue: UserDefaults.standard.string(forKey: whileOpenKey) ?? "") ?? .inApp
    }
}

struct InAppNote: Identifiable, Equatable {
    let id = UUID()
    let sessionId: String
    let title: String
    let body: String
}

@MainActor
final class InAppBanner: ObservableObject {
    static let shared = InAppBanner()
    @Published var note: InAppNote?
    private var hide: Task<Void, Never>?

    func show(sessionId: String, title: String, body: String) {
        note = InAppNote(sessionId: sessionId, title: title, body: body)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        hide?.cancel()
        hide = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.note = nil
        }
    }

    func dismiss() { hide?.cancel(); note = nil }
}

struct InAppBannerView: View {
    @ObservedObject private var model = InAppBanner.shared
    @Environment(\.palette) private var p
    @State private var drag: CGFloat = 0

    var body: some View {
        VStack {
            if let n = model.note {
                Button {
                    model.dismiss()
                    if let url = URL(string: "craftagents://session/\(n.sessionId)") { AppModel.open(url) }
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "bubble.left.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(p.accentText)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(n.title).font(.subheadline.weight(.semibold)).foregroundStyle(p.text).lineLimit(1)
                            Text(n.body).font(.footnote).foregroundStyle(p.textSecondary).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .frame(maxWidth: 520)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(p.floating))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(p.textTertiary.opacity(0.25)))
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .offset(y: min(drag, 0))
                .gesture(DragGesture()
                    .onChanged { drag = $0.translation.height }
                    .onEnded { v in
                        if v.translation.height < -20 { model.dismiss() }
                        drag = 0
                    })
                .transition(.move(edge: .top).combined(with: .opacity))
                .id(n.id)
            }
            Spacer()
        }
        .padding(.top, 4)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.note)
    }
}
