import SwiftUI

// Views used by both the app and the share extension.

// MARK: - Status glyph (Mac SessionStatusIcon: open circle, dashed backlog, half for review, filled check)

struct StatusGlyph: View {
    let statusId: String
    var size: CGFloat = 14
    var color: Color? = nil
    @Environment(\.palette) private var p

    var body: some View {
        ZStack {
            switch statusId {
            case "backlog":
                Circle().stroke(p.textTertiary, style: StrokeStyle(lineWidth: 1.5, dash: [2.2, 2]))
                    .padding(1)
            case "needs-review", "in-progress":
                let c = statusId == "needs-review" ? p.infoRaw : p.accentSolid
                Circle().stroke(c, lineWidth: 1.5).padding(1)
                HalfCircle().fill(c).padding(3)
            case "done":
                Circle().fill(p.accentSolid)
                Image(systemName: "checkmark").font(.system(size: size * 0.55, weight: .bold)).foregroundStyle(.white)
            case "cancelled":
                Circle().fill(p.textTertiary.opacity(0.6))
                Image(systemName: "xmark").font(.system(size: size * 0.48, weight: .bold)).foregroundStyle(.white)
            default:
                Circle().stroke(color ?? p.textTertiary, lineWidth: 1.5).padding(1)
            }
        }
        .frame(width: size, height: size)
    }
}

private struct HalfCircle: Shape {
    func path(in r: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: r.midX, y: r.minY))
        path.addArc(center: CGPoint(x: r.midX, y: r.midY), radius: r.width / 2,
                    startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: false)
        path.closeSubpath()
        return path
    }
}

struct ServerAvatar: View {
    let profile: ServerProfile
    var size: CGFloat = 26
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(profile.color.gradient)
            .frame(width: size, height: size)
            .overlay(
                Text(profile.initial)
                    .font(.system(size: size * 0.48, weight: .bold))
                    .foregroundStyle(.white)
            )
    }
}

enum SessionAge {
    static func text(_ d: Date) -> String {
        let s = max(0, Date().timeIntervalSince(d))
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86400 { return "\(Int(s / 3600))h" }
        if s < 86400 * 7 { return "\(Int(s / 86400))d" }
        if s < 86400 * 30 { return "\(Int(s / (86400 * 7)))w" }
        if s < 86400 * 365 { return "\(Int(s / (86400 * 30)))mo" }
        return "\(Int(s / (86400 * 365)))y"
    }
}
