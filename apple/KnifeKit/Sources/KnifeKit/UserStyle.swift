import Foundation

// Per-person style profiles — the app is shared, the taste isn't.
// Each profile is a set of vetoes over the CW&T house style; `cw` is the
// house style untouched. Ids name the style, not a person — the app is public. Add fields here as preferences accumulate.
public struct UserStyle: Sendable, Equatable {
    public let id: String
    /// Emoji in the chrome (tab rows, project list).
    public let emoticons: Bool
    /// Bold faces anywhere — UI labels and terminal SGR bold alike.
    public let boldText: Bool
    /// Grey/dimmed text on a dark background (terminal palette greys,
    /// SGR dim, grey 256/truecolor foregrounds, secondary UI labels).
    public let greyOnBlack: Bool
    /// Points off the house terminal font size (13).
    public let termFontDelta: Double
    /// What vetoed greys become instead (hex RGB); nil = the theme foreground.
    public let greyReplacementHex: UInt32?
    /// The one loud color this user allows — the active shell in the sidebar;
    /// nil = the house treatment (bold primary).
    public let accentHex: UInt32?
    /// Terminal palettes: Ghostty's (stock dark, Tomorrow light) instead of the house ones.
    public var ghosttyPalette = false
    /// Terminal grid font; nil = Space Mono.
    public var termFont: String? = nil
    /// Chrome (sidebar, footer) font, regular and bold faces; nil = Space Mono.
    /// A face that isn't installed falls back to the system font.
    public var chromeFont: (regular: String, bold: String)? = nil

    // The zach look (2026-11-24 mock). Each is off unless a profile turns it on, so the
    // other profiles draw exactly as they did.
    /// Zach's type sizes in the sidebar: tab rows 13, project rows 12.5, repo headers 11.5.
    public var chromeSizes = false
    /// The active tab row is a solid ink bar (light on dark, black on light) with paper text.
    public var inkActive = false
    /// Section headers read "01 · ACTIVE 7": uppercase, tracked, numbered in drawn order.
    public var numberedLabels = false
    /// Hairline rules above each section header and repo group, Zach's heading levels.
    public var sectionRules = false
    /// Tab titles right-aligned with the dot in a fixed right-hand column, × on the left;
    /// the emoji moves to the repo header and the status words give way to the dot.
    public var rightTitles = false
    /// One line at the top of the sidebar saying what each dot means.
    public var dotKey = false
    /// Zach's dots (TabDot): idle, working, input needed, background agents / shell, dormant.
    public var zachDots = false
    /// The repo (· worktree branch) and chat title in a header above the terminal.
    public var chatHeader = false

    public static func == (a: UserStyle, b: UserStyle) -> Bool { a.id == b.id }

    public static let plain = UserStyle(id: "plain", emoticons: false, boldText: false, greyOnBlack: false,
                                         termFontDelta: -1, greyReplacementHex: nil, accentHex: 0x00FF00)
    public static let house = UserStyle(id: "house", emoticons: true, boldText: true, greyOnBlack: true,
                                     termFontDelta: 0, greyReplacementHex: nil, accentHex: nil)
    /// Ghostty's look: its palettes, JetBrains Mono (bundled) for the grid,
    /// Helvetica Now Text for the chrome (licensed, not bundled — system font without it).
    public static let ghostty = UserStyle(id: "ghostty", emoticons: true, boldText: true, greyOnBlack: true,
                                          termFontDelta: 0, greyReplacementHex: nil, accentHex: nil,
                                          ghosttyPalette: true, termFont: "JetBrains Mono",
                                          chromeFont: ("HelveticaNowText-Regular", "HelveticaNowText-Medium"))
    /// Zach's look over the house style: same palette, terminal font, emoji, bold and greys;
    /// Helvetica Now Display chrome, ink active row, numbered sections with rules, right-aligned
    /// titles, his dots and their key, and a chat header (mock: "Your pick", 2026-11-24).
    public static let zach = UserStyle(id: "zach", emoticons: true, boldText: true, greyOnBlack: true,
                                       termFontDelta: 0, greyReplacementHex: nil, accentHex: nil,
                                       chromeFont: ("HelveticaNowDisplay-Regular", "HelveticaNowDisplay-Md"),
                                       chromeSizes: true, inkActive: true, numberedLabels: true, sectionRules: true,
                                       rightTitles: true, dotKey: true, zachDots: true, chatHeader: true)
    public static let all: [UserStyle] = [.plain, .house, .ghostty, .zach]

    public static func named(_ id: String?) -> UserStyle? {
        let id = ["taylor": "plain", "cw": "house"][id ?? ""] ?? id // ids saved before 1.3.10
        return all.first { $0.id == id }
    }

    /// First-run default: guess the profile from the macOS account, house style otherwise.
    public static func forMachine(username: String, fullName: String) -> UserStyle {
        (username + " " + fullName).lowercased().contains("taylor") ? .plain : .house
    }
}

public extension TermTheme {
    /// A color is "grey" when its channels are near-equal and it sits in the
    /// mid range — dark enough to read as grey on black, light enough not to
    /// be the black background itself (index 0 must stay black).
    static func isGrey(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool {
        let mx = Swift.max(r, g, b), mn = Swift.min(r, g, b)
        return Int(mx) - Int(mn) <= 20 && mx >= 60 && mx < 216
    }

    /// The theme reshaped by a user style: with grey-on-black vetoed in dark
    /// mode, every greyish palette entry is lifted to the style's replacement
    /// color (or the full foreground).
    func applying(_ style: UserStyle, dark: Bool) -> TermTheme {
        guard dark, !style.greyOnBlack else { return self }
        let lift = style.greyReplacementHex.map(RGB.init) ?? foreground
        let lifted = ansi.map { Self.isGrey($0.r, $0.g, $0.b) ? lift : $0 }
        return TermTheme(background: background, foreground: foreground,
                         cursor: cursor, cursorText: cursorText,
                         accent: accent, attention: attention, ansi: lifted)
    }
}
