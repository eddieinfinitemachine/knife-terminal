import SwiftUI
import UIKit

/// Neutral greys and one accent. The accent means "recording" or "needs you" and nothing else.
extension Color {
    static let page = adaptive(light: 0xFAFAFA, dark: 0x121213)
    static let ink = adaptive(light: 0x2E2E30, dark: 0xE8E8EA, lightMore: 0x1A1A1C, darkMore: 0xF6F6F8)
    static let quietInk = adaptive(light: 0x636367, dark: 0xA4A4AA, lightMore: 0x48484C, darkMore: 0xC8C8CE)
    static let fill = adaptive(light: 0xEFEFF1, dark: 0x1F1F21)
    static let line = adaptive(light: 0xDCDCE0, dark: 0x343437, lightMore: 0x8A8A90, darkMore: 0x7C7C82)
    static let solid = adaptive(light: 0x4A4A4E, dark: 0xDADADE, lightMore: 0x2E2E30, darkMore: 0xF2F2F4)
    static let onSolid = adaptive(light: 0xFFFFFF, dark: 0x1C1C1E)
    static let attention = adaptive(light: 0xBF3A22, dark: 0xFF8068, lightMore: 0x9C2A15, darkMore: 0xFF9C88)
    static let onAttention = adaptive(light: 0xFFFFFF, dark: 0x1C1C1E)

    private static func adaptive(light: UInt32, dark: UInt32, lightMore: UInt32? = nil, darkMore: UInt32? = nil) -> Color {
        Color(uiColor: UIColor { t in
            let more = t.accessibilityContrast == .high
            let hex = t.userInterfaceStyle == .dark ? (more ? darkMore ?? dark : dark) : (more ? lightMore ?? light : light)
            return UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

/// The one main action of a view.
struct SolidButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(enabled ? Color.onSolid : .quietInk)
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(minHeight: 48)
            .background(enabled ? Color.solid : .line, in: .rect(cornerRadius: 24))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(.rect)
    }
}

/// Everything next to it.
struct QuietButton: ButtonStyle {
    var tint: Color = .ink
    var filled = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .multilineTextAlignment(.center)
            .foregroundStyle(tint)
            .padding(.horizontal, filled ? 20 : 8).padding(.vertical, filled ? 12 : 8)
            .frame(minWidth: 44, minHeight: filled ? 48 : 44)
            .background { if filled { RoundedRectangle(cornerRadius: 24).strokeBorder(Color.line) } }
            .opacity(configuration.isPressed ? 0.55 : 1)
            .contentShape(.rect)
    }
}

extension ButtonStyle where Self == SolidButton { static var solid: SolidButton { SolidButton() } }
extension ButtonStyle where Self == QuietButton {
    static var quiet: QuietButton { QuietButton() }
    static var plainText: QuietButton { QuietButton(filled: false) }
}

/// Side by side when they fit, one under the other when the text is large.
struct ButtonRow<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { content }
            VStack(alignment: .leading, spacing: 12) { content }
        }
    }
}

enum Clock {
    static func text(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
