import SwiftUI
import UIKit

// MARK: - Palette
// Values copied from the Mac app's default theme: packages/ui/src/styles/tokens.css (:root and .dark).
// Views only read roles from `Palette`, never raw colours, so more themes can slot in later.

struct Palette {
    var navigator: Color       // --surface-navigator: sidebar, window background
    var paper: Color           // --surface-paper: list + transcript
    var raised: Color          // --surface-raised: composer, cards
    var sunken: Color          // --surface-sunken: code, tool output, inputs
    var floating: Color        // --surface-floating: menus, sheets
    var text: Color
    var textSecondary: Color
    var textTertiary: Color
    var textDisabled: Color
    var accentSolid: Color
    var accentText: Color
    var onAccent: Color
    var infoText: Color
    var infoRaw: Color
    var successText: Color
    var successRaw: Color
    var destructiveText: Color
    var destructiveRaw: Color
    var fgBase: Color
    var isDark: Bool
    // Colour intensity (Settings > Color, Nov 7 2026). nil = Faithful, i.e. exactly the Mac's colours.
    var listOverride: Color? = nil
    var bubbleOverride: Color? = nil
    var bubbleTextOverride: Color? = nil
    var selectedOverride: Color? = nil
    var sidebarOverride: Color? = nil
    var boldSidebar = false

    // Alpha roles (tokens.css "3 ── alpha roles")
    var fillHover: Color { fgBase.opacity(0.045) }
    var fillPressed: Color { fgBase.opacity(0.075) }
    var fillSelected: Color { selectedOverride ?? fgBase.opacity(0.07) }
    var list: Color { listOverride ?? paper }                  // session list background
    var bubble: Color { bubbleOverride ?? fillBubble }         // your own messages
    var bubbleText: Color { bubbleTextOverride ?? text }
    var fillBubble: Color { fgBase.opacity(0.055) }
    var borderSubtle: Color { fgBase.opacity(0.07) }
    var border: Color { fgBase.opacity(0.10) }
    var borderStrong: Color { fgBase.opacity(0.16) }
    var infoTint: Color { infoRaw.opacity(isDark ? 0.16 : 0.12) }
    var destructiveTint: Color { destructiveRaw.opacity(isDark ? 0.16 : 0.10) }
    var accentTint: Color { accentSolid.opacity(isDark ? 0.22 : 0.10) }

    static let light = Palette(
        navigator: Color(hex: "#f2f3f4"), paper: Color(hex: "#fcfdfe"), raised: Color(hex: "#fcfdfe"),
        sunken: Color(hex: "#f4f5f6"), floating: Color(hex: "#fcfdfe"),
        text: Color(hex: "#1a1c1e"), textSecondary: Color(hex: "#424446"), textTertiary: Color(hex: "#5d5f60"),
        textDisabled: Color(hex: "#a3a4a6"),
        accentSolid: Color(hex: "#6f49ca"), accentText: Color(hex: "#6942c3"), onAccent: .white,
        infoText: Color(hex: "#865600"), infoRaw: Color(hex: "#eb9f2c"),
        successText: Color(hex: "#006f30"), successRaw: Color(hex: "#2e9e52"),
        destructiveText: Color(hex: "#bc0013"), destructiveRaw: Color(hex: "#db2c2b"),
        fgBase: Color(hex: "#1a1c1e"), isDark: false)

    static let dark = Palette(
        navigator: Color(hex: "#0d0e10"), paper: Color(hex: "#151618"), raised: Color(hex: "#1a1b1d"),
        sunken: Color(hex: "#111214"), floating: Color(hex: "#1f2022"),
        text: Color(hex: "#ecedef"), textSecondary: Color(hex: "#c3c4c6"), textTertiary: Color(hex: "#9e9fa1"),
        textDisabled: Color(hex: "#545557"),
        accentSolid: Color(hex: "#7e66ca"), accentText: Color(hex: "#b29fff"), onAccent: .white,
        infoText: Color(hex: "#f2af48"), infoRaw: Color(hex: "#f2af48"),
        successText: Color(hex: "#5ac576"), successRaw: Color(hex: "#5ac576"),
        destructiveText: Color(hex: "#ff877f"), destructiveRaw: Color(hex: "#fa6863"),
        fgBase: Color(hex: "#ecedef"), isDark: true)

    /// Label/status colours are an EntityColor: a role name ("info", "accent", …) or {light, dark} hex.
    func entity(_ c: JSONValue?) -> Color? {
        guard let c else { return nil }
        if let s = c.stringValue {
            switch s {
            case "accent": return accentSolid
            case "info": return infoRaw
            case "success": return successRaw
            case "destructive": return destructiveRaw
            case "foreground": return textSecondary
            default: return s.hasPrefix("#") ? Color(hex: s) : nil
            }
        }
        if let hex = (isDark ? c["dark"] : c["light"])?.stringValue ?? c["light"]?.stringValue { return Color(hex: hex) }
        return nil
    }
}

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var label: String { switch self { case .system: "Match System"; case .light: "Light"; case .dark: "Dark" } }
    var scheme: ColorScheme? { switch self { case .system: nil; case .light: .light; case .dark: .dark } }
}

private struct PaletteKey: EnvironmentKey { static let defaultValue = Palette.light }
extension EnvironmentValues {
    var palette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
}

/// Resolves the palette from the chosen theme and the effective colour scheme.
struct PaletteProvider: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @AppStorage("theme") private var theme = "default"
    @AppStorage("colorIntensity") private var intensity = ColorIntensity.faithful.rawValue
    func body(content: Content) -> some View {
        content.environment(\.palette, Palette.resolve(theme: theme, dark: scheme == .dark)
            .intensified(ColorIntensity(rawValue: intensity) ?? .faithful))
    }
}

enum ColorIntensity: String, CaseIterable, Identifiable {
    case faithful, tinted, bold
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

extension Palette {
    /// Faithful = the Mac's colours. Tinted washes the sidebar, list, transcript and your bubbles in the accent.
    /// Bold adds a deep accent sidebar with white text and filled accent bubbles. Dark mode gets gentler amounts.
    func intensified(_ level: ColorIntensity) -> Palette {
        guard level != .faithful else { return self }
        var q = self
        let a = accentSolid
        let k: Double = isDark ? 0.6 : 1
        q.navigator = paper.mix(with: a, by: 0.16 * k)
        q.listOverride = paper.mix(with: a, by: 0.08 * k)
        q.paper = paper.mix(with: a, by: 0.035 * k)
        q.raised = raised.mix(with: a, by: 0.02 * k)
        q.bubbleOverride = paper.mix(with: a, by: isDark ? 0.28 : 0.18)
        q.selectedOverride = a.opacity(isDark ? 0.30 : 0.22)
        if level == .bold {
            q.bubbleOverride = a
            q.bubbleTextOverride = onAccent
            q.sidebarOverride = a.mix(with: .black, by: isDark ? 0.55 : 0.35)
            q.boldSidebar = true
        }
        return q
    }

    /// The palette the sidebar draws with: in Bold, a deep accent surface with white text.
    var sidebar: Palette {
        guard boldSidebar, let bg = sidebarOverride else { return self }
        var q = self
        q.navigator = bg
        q.raised = bg.mix(with: .white, by: 0.14)   // server card
        q.sunken = bg.mix(with: .black, by: 0.15)
        q.text = .white
        q.textSecondary = .white.opacity(0.82)
        q.textTertiary = .white.opacity(0.62)
        q.textDisabled = .white.opacity(0.4)
        q.fgBase = .white
        q.accentText = .white
        q.selectedOverride = .white.opacity(0.18)
        return q
    }
}

extension Palette {
    /// Default = the Mac's built-in theme (tokens.css). A preset that only has one mode uses it in both.
    static func resolve(theme: String, dark: Bool) -> Palette {
        guard let t = ThemePreset.all.first(where: { $0.id == theme }) else { return dark ? .dark : .light }
        return (dark ? (t.dark ?? t.light) : (t.light ?? t.dark)) ?? (dark ? .dark : .light)
    }

    /// The colour scheme a theme forces, if it only comes in one mode (Dracula, Tokyo Night, …).
    static func forcedScheme(theme: String) -> ColorScheme? {
        guard let t = ThemePreset.all.first(where: { $0.id == theme }) else { return nil }
        if t.light == nil { return .dark }
        if t.dark == nil { return .light }
        return nil
    }
}

// MARK: - Type scale (Mac: text-label 13, label-sm 12, caption 11, body 14)
enum Fonts {
    static var body: Font { .system(size: ts(15)) }
    static var label: Font { .system(size: ts(14)) }
    static var labelSm: Font { .system(size: ts(12.5)) }
    static var caption: Font { .system(size: ts(11.5)) }
    static var mono: Font { .system(size: ts(12.5), design: .monospaced) }
    static var monoSm: Font { .system(size: ts(11.5), design: .monospaced) }
}

// MARK: - Text size (Settings > Text Size; Nov 5 2026, for reading without glasses)
// Every font in the app is a fixed point size from the Mac design, so iOS Dynamic Type never reached it.
// ts() scales them: "Match iPhone" follows the system text size, the rest are fixed percentages.
enum TextSize: String, CaseIterable, Identifiable {
    case system, small, standard, large, xlarge, xxlarge, huge
    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: "Match iPhone Setting"
        case .small: "Small"
        case .standard: "Standard"
        case .large: "Large"
        case .xlarge: "Extra Large"
        case .xxlarge: "Extra Extra Large"
        case .huge: "Huge"
        }
    }
    var factor: CGFloat {
        switch self {
        case .system: min(2.2, max(0.85, UIFontMetrics(forTextStyle: .body).scaledValue(for: 17) / 17))
        case .small: 0.88
        case .standard: 1.0
        case .large: 1.15
        case .xlarge: 1.3
        case .xxlarge: 1.5
        case .huge: 1.75
        }
    }
    static var current: TextSize { TextSize(rawValue: UserDefaults.standard.string(forKey: "textSize") ?? "") ?? .system }
}

/// Scaled point size for the chosen Text Size.
func ts(_ size: CGFloat) -> CGFloat { (size * TextSize.current.factor).rounded(.toNearestOrEven) }

/// Settings-style Form/List in the theme's colours instead of iOS grey and blue (Nov 25 2026, feedback: "the settings
/// interface does not use the same theme color"). Rows: wrap the sections in a Group with .listRowBackground(p.raised).
struct ThemedList: ViewModifier {
    @Environment(\.palette) private var p
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(p.navigator.ignoresSafeArea())
            .toolbarBackground(p.navigator, for: .navigationBar)
            .tint(p.accentSolid)
            .foregroundStyle(p.text)
    }
}
