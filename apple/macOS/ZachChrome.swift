import SwiftUI
import KnifeKit

// The zach style's sidebar pieces (UserStyle.numberedLabels, sectionRules, …), from the approved
// mock ("Your pick", 2026-11-24). Only drawn where the profile turns the flag on; the house
// pieces in ContentView are left as they were.

/// The mock's ink and paper: the active row's bar and its text, and the rule over each section.
enum ZachInk {
    static func ink(dark: Bool) -> Color { dark ? rgb(0xE3E3E4) : rgb(0x111111) }
    static func paper(dark: Bool) -> Color { dark ? rgb(0x1B1D22) : rgb(0xFFFFFF) }
    /// The rule between repo groups: the sidebar's own separator.
    static let rule = Color.primary.opacity(0.12)

    static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
}

/// "01 · ACTIVE 7": a section header in the zach style. Uppercase and tracked, the number dimmed;
/// with `sectionRules` an ink rule over it. `folded` draws the fold arrow after the number
/// (prompts, clipboard, a folded tier); `heading` is the ★ heading (13 pt medium, a 2 pt rule).
struct ZachLabel<Trailing: View>: View {
    var number: Int? = nil
    var folded: Bool? = nil
    let title: String
    var count: String? = nil
    var top: CGFloat = 10
    var heading = false
    @ViewBuilder var trailing: () -> Trailing
    @ObservedObject private var theme = AppModel.shared.theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if theme.user.sectionRules {
                Rectangle().fill(ZachInk.ink(dark: theme.isDark)).frame(height: heading ? 2 : 1)
                    .padding(.bottom, 5)
            }
            HStack(spacing: 0) {
                if let number {
                    // "01  ·" before a plain title; "03 ▸" before a foldable one
                    Text(String(format: "%02d", number) + (folded == nil ? "\u{a0}\u{a0}·" : ""))
                        .foregroundStyle(theme.faint)
                        .padding(.trailing, folded == nil ? 8 : 6)
                }
                if let folded {
                    Text(folded ? "▸" : "▾").font(ui(8)).foregroundStyle(theme.faint).padding(.trailing, 8)
                }
                Text(heading ? title : title.uppercased())
                    .tracking(heading ? 0 : 0.8)
                    .foregroundStyle(.primary)
                    .lineLimit(1).truncationMode(.tail)
                if let count { Text(count).foregroundStyle(theme.faint).padding(.leading, 6) }
                Spacer(minLength: 0)
                trailing()
            }
            .font(heading ? ui(13, bold: true) : ui(10))
        }
        .padding(.horizontal, 12)
        .padding(.top, top)
        .padding(.bottom, 2)
        .contentShape(Rectangle())
    }
}

extension ZachLabel where Trailing == EmptyView {
    init(number: Int? = nil, folded: Bool? = nil, title: String, count: String? = nil, top: CGFloat = 10, heading: Bool = false) {
        self.init(number: number, folded: folded, title: title, count: count, top: top, heading: heading) { EmptyView() }
    }
}

/// The number the next numbered section gets after PromptSections' (prompts, the repo's
/// prompts, the clipboard while it shows): the "projects" label below them reads it, so the
/// count follows what PromptSections actually draws.
struct NextSectionNumber: PreferenceKey {
    static let defaultValue = 0
    static func reduce(value: inout Int, nextValue: () -> Int) { value = max(value, nextValue()) }
}
