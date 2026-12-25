import SwiftUI
import UIKit
import CoreText
import KnifeKit

// Chrome type, adaptive perceptual color roles, concentric geometry, and iPhone Duo
// toolbar helpers for Knife iOS. Preserves Knife's Helvetica Now + JetBrains Mono +
// Ghostty TermTheme identity while enforcing Dynamic Type, WCAG 2.2 AA / Dark Mode
// APCA optics, 44 pt touch targets, Reduce Motion, and Increase Contrast.

// ─── Fonts (Dynamic Type–scaled) ───

enum KnifeFonts {
    /// Registers bundled Helvetica Now files if present (deliberately omitted from
    /// UIAppFonts so a checkout without licensed fonts still builds).
    static let helveticaNow: Bool = {
        let urls = (Bundle.main.urls(forResourcesWithExtension: "otf", subdirectory: nil) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("HelveticaNow") }
        if !urls.isEmpty {
            CTFontManagerRegisterFontURLs(urls as CFArray, .process, true, nil)
        }
        return UIFont(name: "HelveticaNowText-Regular", size: 12) != nil
    }()
}

/// UI chrome font (Helvetica Now Text when bundled, system otherwise), always
/// scaling with Dynamic Type relative to `style`. Enforces an 11 pt base floor.
func ui(_ size: CGFloat, bold: Bool = false, relativeTo style: Font.TextStyle = .body) -> Font {
    let clamped = max(11, size)
    if KnifeFonts.helveticaNow {
        return Font.custom(bold ? "HelveticaNowText-Medium" : "HelveticaNowText-Regular",
                           size: clamped, relativeTo: style)
    }
    return Font.system(style, design: .default, weight: bold ? .medium : .regular)
}

/// Terminal, code, and command font (JetBrains Mono), scaling with Dynamic Type.
func mono(_ size: CGFloat, bold: Bool = false, relativeTo style: Font.TextStyle = .footnote) -> Font {
    let clamped = max(11, size)
    return Font.custom(bold ? "JetBrains Mono Bold" : "JetBrains Mono",
                       size: clamped, relativeTo: style)
}

/// Scaled UIKit font for `ComposeField` (respects Dynamic Type).
func uiKitFont(_ size: CGFloat, bold: Bool = false, mono isMono: Bool = false,
               textStyle: UIFont.TextStyle = .body) -> UIFont {
    let clamped = max(11, size)
    let base: UIFont
    if isMono {
        base = UIFont(name: bold ? "JetBrains Mono Bold" : "JetBrains Mono", size: clamped)
            ?? .monospacedSystemFont(ofSize: clamped, weight: bold ? .bold : .regular)
    } else if KnifeFonts.helveticaNow,
              let hn = UIFont(name: bold ? "HelveticaNowText-Medium" : "HelveticaNowText-Regular", size: clamped) {
        base = hn
    } else {
        base = .systemFont(ofSize: clamped, weight: bold ? .medium : .regular)
    }
    return UIFontMetrics(forTextStyle: textStyle).scaledFont(for: base)
}

// ─── Semantic Color Roles (WCAG 2.2 AA + Dark Mode Anti-Halation) ───

struct KnifePalette: Sendable {
    let isDark: Bool
    let canvas: Color
    let surface: Color
    let surfaceRaised: Color
    let ink: Color
    let inkStrong: Color
    let inkSecondary: Color
    let inkTertiary: Color
    let hairline: Color
    let accent: Color
    let accentFill: Color
    let attention: Color
    let attentionFill: Color
    let working: Color
    let workingFill: Color
    let success: Color
    let successFill: Color
    let danger: Color
    let dangerFill: Color
    let codeText: Color
    let inlineCodeBg: Color
    // Mac Zach sidebar tokens (status dots + solid ink active bar)
    let dotNeedsInput: Color
    let dotWorking: Color
    let dotIdle: Color
    let dotDormant: Color
    let inkBar: Color
    let inkBarText: Color
    let sectionRule: Color

    static func resolve(_ scheme: ColorScheme, contrast: ColorSchemeContrast = .standard) -> KnifePalette {
        let hi = contrast == .increased
        if scheme == .dark {
            // Ghostty dark base (#282C34), OKLCH-stepped surfaces, softened body ink (#E6E8EC)
            // to eliminate OLED halation while keeping >11:1 contrast (APCA Lc ~89).
            let accent = hex(0xB2B9F4)
            let attention = hex(0xF0A46C)
            let working = hex(0x2F7BFF)
            let success = hex(0x7AD696)
            let danger = hex(0xF27B82)
            return KnifePalette(
                isDark: true,
                canvas: hex(0x282C34),
                surface: hex(0x313640),
                surfaceRaised: hex(0x3A404D),
                ink: hi ? hex(0xF4F5F7) : hex(0xE6E8EC),
                inkStrong: hex(0xF5F6F8),
                inkSecondary: hi ? hex(0xC2C8D4) : hex(0xA6AEBC),
                inkTertiary: hi ? hex(0xA6AEBC) : hex(0x8D96A6),
                hairline: Color.white.opacity(hi ? 0.28 : 0.11),
                accent: accent,
                accentFill: accent.opacity(hi ? 0.24 : 0.16),
                attention: attention,
                attentionFill: attention.opacity(hi ? 0.22 : 0.14),
                working: working,
                workingFill: working.opacity(hi ? 0.24 : 0.16),
                success: success,
                successFill: success.opacity(hi ? 0.22 : 0.14),
                danger: danger,
                dangerFill: danger.opacity(hi ? 0.22 : 0.14),
                codeText: hex(0xA8D89E),
                inlineCodeBg: Color.white.opacity(hi ? 0.14 : 0.08),
                dotNeedsInput: hex(0x00FF57),
                dotWorking: hex(0x2F7BFF),
                dotIdle: hex(0x8E95A2),
                dotDormant: hex(0x787F8D),
                inkBar: hex(0xE3E3E4),
                inkBarText: hex(0x1B1D22),
                sectionRule: hex(0xE3E3E4).opacity(hi ? 0.9 : 0.72)
            )
        } else {
            // Tomorrow light paper (#FFFFFF) with AA-checked accent (#2F5D99, 6.5:1)
            // and deepened amber attention (#B34B00, 5.4:1 — fixes old #F5871F 2.6:1 AA failure).
            let accent = hex(0x2F5D99)
            let attention = hex(0xB34B00)
            let working = hex(0x1E63D5)
            let success = hex(0x1E7242)
            let danger = hex(0xC02627)
            return KnifePalette(
                isDark: false,
                canvas: hex(0xFFFFFF),
                surface: hex(0xF4F5F7),
                surfaceRaised: hex(0xEAECEF),
                ink: hi ? hex(0x0D0F12) : hex(0x1D2026),
                inkStrong: hex(0x111318),
                inkSecondary: hi ? hex(0x3A404B) : hex(0x555C69),
                inkTertiary: hi ? hex(0x4F5663) : hex(0x6B7280),
                hairline: hex(0x1D2026).opacity(hi ? 0.28 : 0.10),
                accent: accent,
                accentFill: accent.opacity(hi ? 0.20 : 0.12),
                attention: attention,
                attentionFill: attention.opacity(hi ? 0.18 : 0.10),
                working: working,
                workingFill: working.opacity(hi ? 0.18 : 0.11),
                success: success,
                successFill: success.opacity(hi ? 0.18 : 0.11),
                danger: danger,
                dangerFill: danger.opacity(hi ? 0.18 : 0.10),
                codeText: hex(0x235B35),
                inlineCodeBg: hex(0x1D2026).opacity(hi ? 0.10 : 0.06),
                dotNeedsInput: hex(0x12A146),
                dotWorking: hex(0x1E63D5),
                dotIdle: hex(0x888F9C),
                dotDormant: hex(0x888F9C),
                inkBar: hex(0x111111),
                inkBarText: hex(0xFFFFFF),
                sectionRule: hex(0x111111).opacity(hi ? 0.9 : 0.78)
            )
        }
    }

    static func hex(_ value: UInt32) -> Color {
        Color(red: Double((value >> 16) & 0xFF) / 255,
              green: Double((value >> 8) & 0xFF) / 255,
              blue: Double(value & 0xFF) / 255)
    }
}

extension TermTheme {
    static func current(_ scheme: ColorScheme) -> TermTheme { scheme == .dark ? .dark : .light }
}

extension TermTheme.RGB {
    var color: Color { Color(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255) }
    var uiColor: UIColor { UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1) }
}

// Dynamic adaptive colors matching KnifePalette for UIKit bridges.
let knifeAccent = Color(UIColor { traits in
    traits.userInterfaceStyle == .dark
        ? UIColor(red: 0xB2 / 255, green: 0xB9 / 255, blue: 0xF4 / 255, alpha: 1)
        : UIColor(red: 0x2F / 255, green: 0x5D / 255, blue: 0x99 / 255, alpha: 1)
})

let knifeOrange = Color(UIColor { traits in
    traits.userInterfaceStyle == .dark
        ? UIColor(red: 0xF0 / 255, green: 0xA4 / 255, blue: 0x6C / 255, alpha: 1)
        : UIColor(red: 0xB3 / 255, green: 0x4B / 255, blue: 0x00 / 255, alpha: 1)
})

// ─── Concentric Geometry & Layout Constants ───

enum KnifeMetrics {
    static let cardOuterRadius: CGFloat = 20
    static let cardPadding: CGFloat = 10
    static let cardInnerRadius: CGFloat = 10 // exact concentric: 20 - 10
    static let bubbleRadius: CGFloat = 18
    static let codeRadius: CGFloat = 12
    static let thumbRadius: CGFloat = 10
    static let composerRadius: CGFloat = 22
    static let minTouchTarget: CGFloat = 44
    /// Editorial reading measure cap for wide screens (iPhone Duo unfolded / iPad).
    static let readableMaxWidth: CGFloat = 680
}

// ─── Motion & Tactile Button Style ───

/// Subtle tactile press response (< 150 ms ease-out, never ease-in). Respects Reduce Motion.
struct KnifePressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.97 : 1.0)
            .opacity(configuration.isPressed ? 0.82 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

// ─── Status Signals (Never Color Alone, Reduce Motion–Aware) ───

/// Breathing activity indicator that stops pulsing and shows a steady ring under Reduce Motion.
struct KnifePulseDot: View {
    let color: Color
    var size: CGFloat = 8
    var pulsing: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        ZStack {
            if pulsing && reduceMotion {
                Circle()
                    .stroke(color.opacity(0.45), lineWidth: 1.5)
                    .frame(width: size + 4, height: size + 4)
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
                .opacity(pulsing && !reduceMotion && dim ? 0.28 : 1.0)
        }
        .frame(width: size + 4, height: size + 4)
        .onAppear { startIfNeeded() }
        .onChange(of: pulsing) { _, _ in startIfNeeded() }
        .onChange(of: reduceMotion) { _, _ in startIfNeeded() }
        .accessibilityHidden(true)
    }

    private func startIfNeeded() {
        guard pulsing && !reduceMotion else {
            dim = false
            return
        }
        withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
            dim = true
        }
    }
}

/// Compact semantic status badge pairing a distinct glyph with concise text (never color alone).
struct SessionStatusPill: View {
    enum Kind { case needsYou, working, idle, shared }
    let kind: Kind
    let palette: KnifePalette

    var body: some View {
        HStack(spacing: 4) {
            switch kind {
            case .needsYou:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text("Needs You")
            case .working:
                KnifePulseDot(color: palette.working, size: 6, pulsing: true)
                Text("Working")
            case .idle:
                Image(systemName: "circle.fill")
                    .font(.system(size: 6))
                Text("Idle")
            case .shared:
                Image(systemName: "person.2.fill")
                    .font(.system(size: 10, weight: .medium))
                Text("Shared")
            }
        }
        .font(ui(11, bold: kind == .needsYou, relativeTo: .caption2))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(foreground)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(background))
        .accessibilityElement(children: .combine)
    }

    private var foreground: Color {
        switch kind {
        case .needsYou: palette.attention
        case .working: palette.working
        case .idle: palette.inkTertiary
        case .shared: palette.accent
        }
    }

    private var background: Color {
        switch kind {
        case .needsYou: palette.attentionFill
        case .working: palette.workingFill
        case .idle: palette.surface
        case .shared: palette.accentFill
        }
    }
}

// ─── iPhone Duo & Liquid Glass Helpers ───

enum DuoToolbarPriority { case high, automatic, low }

extension ToolbarContent {
    /// Places toolbar items on the vertical side rail on iPhone Duo outer display and inner landscape.
    @ToolbarContentBuilder func inVerticalBar() -> some ToolbarContent {
        if #available(iOS 27.1, *) {
            axisBehavior(.verticalPreferred)
        } else {
            self
        }
    }

    /// Controls overflow order on the iPhone Duo vertical rail (overflow collapses bottom to top).
    @ToolbarContentBuilder func duoPriority(_ priority: DuoToolbarPriority) -> some ToolbarContent {
        if #available(iOS 27.0, *) {
            switch priority {
            case .high: visibilityPriority(.high)
            case .automatic: visibilityPriority(.automatic)
            case .low: visibilityPriority(.low)
            }
        } else {
            self
        }
    }
}

extension View {
    /// Task-focused views on iPhone Duo prioritize keeping toolbar items visible over the tab bar.
    @ViewBuilder func duoPrefersToolbarItems() -> some View {
        if #available(iOS 27.1, *) {
            toolbarVerticalCompressionBehavior(.prefersToolbarItems)
        } else {
            self
        }
    }

    /// Native Liquid Glass scroll edge effect separating scrolling content from floating toolbars.
    @ViewBuilder func knifeScrollEdgeEffect() -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectStyle(.automatic, for: .all)
        } else {
            self
        }
    }
}

/// Relative timestamp with tabular digits support.
func knifeRelativeTime(_ date: Date) -> String {
    let s = Int(-date.timeIntervalSinceNow)
    if s < 5 { return "Now" }
    if s < 60 { return "\(s)s ago" }
    if s < 3600 { return "\(s / 60)m ago" }
    if s < 86_400 { return "\(s / 3600)h ago" }
    return "\(s / 86_400)d ago"
}
