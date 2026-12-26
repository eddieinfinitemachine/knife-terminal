import Foundation

/// Where your latest prompt is on a Claude Code terminal, read off the rows themselves. Claude Code draws a
/// prompt as "❯ your words" from the first column and indents everything else, so no row has to match the
/// transcript's text (a paste shows as "[Pasted text #1]", a slash command without its tags).
public enum StickyPrompt {
    /// The lowest prompt row, or nil when there is none. `first` is a row's first character, asked of every
    /// row; `text` is the whole row, asked only of the few that could be a prompt. `latest` is what you last
    /// sent: it tells a prompt that starts "1. " from the picked option of a question.
    ///
    /// Not counted: the input box (its row sits right under a rule), and a menu's "❯ 1. Yes".
    /// Scrolled up in fullscreen, Claude Code pins a prompt to the top row by itself; that one does count.
    public static func row(count: Int, latest: String?, first: (Int) -> Character, text: (Int) -> String) -> Int? {
        for y in stride(from: count - 1, through: 0, by: -1) {
            guard first(y) == "❯" || first(y) == ">" else { continue }
            if y > 0, first(y - 1) == "─" { continue }
            let rest = text(y).dropFirst()
            guard rest.first?.isWhitespace == true else { continue }
            let words = rest.trimmingCharacters(in: .whitespaces)
            if words.isEmpty { continue }
            if words.prefixMatch(of: #/\d+\. /#) != nil, latest?.hasPrefix(words.prefix(12)) != true { continue }
            return y
        }
        return nil
    }

    /// Whether to pin the latest prompt: it has gone above `top`, the first row on screen. `live` are the rows
    /// the program draws on. Scrolled above the prompt, it's further down, not gone. A screen with no rule on it isn't Claude
    /// Code's chat (an editor it opened), and nothing is laid over that.
    public static func isOffTop(count: Int, top: Int, live: Range<Int>, latest: String?,
                                first: (Int) -> Character, text: (Int) -> String) -> Bool {
        guard live.contains(where: { first($0) == "─" }) else { return false }
        guard let y = row(count: count, latest: latest, first: first, text: text) else { return true }
        return y < top
    }

    /// The prompt as the strip shows it: one run of words, short enough to lay out.
    public static func label(_ prompt: String) -> String {
        String(prompt.prefix(2000)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
