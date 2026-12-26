import Foundation

// The Mac publishes each tab's visible screen as styled runs so the phone can
// render colors natively. Compact JSON: t = text, f/g = fg/bg color code
// (0-255 ansi, or trueColorFlag | 0xRRGGBB), s = style bits.

public struct TermRun: Codable, Sendable, Equatable {
    public var t: String
    public var f: Int?
    public var g: Int?
    public var s: Int?

    public init(t: String, f: Int? = nil, g: Int? = nil, s: Int? = nil) {
        self.t = t; self.f = f; self.g = g; self.s = s
    }
}

public struct StyledScreen: Codable, Sendable {
    public var lines: [[TermRun]]
    /// Where the host's cursor sits (`[col, row]`), nil when hidden or scrolled back.
    public var cursor: [Int]?
    /// Tab's true last-activity timestamp from Mac (`TabModel.lastActivity`), riding inside the
    /// existing `styled` JSON blob so Production CloudKit needs no schema deploy while `Tab.updatedAt`
    /// remains the server sync clock for `queryLive(since:)`.
    public var lastActivity: Date?
    /// Explicit dormant flag matching Mac's `TabTier` rule (24h window + urgency/ready).
    public var dormant: Bool?
    /// Scrollback rows strictly above the live viewport (`lines`). Kept separate from `lines` so
    /// `ansi()` (guest Mac mirroring), `UsageBar`, and `ScreenPrompt` stay scoped to the viewport
    /// while iOS renders `allLines` for native scrollback.
    public var scrollback: [[TermRun]]?
    /// True when the terminal is in its alternate screen buffer (fullscreen TUIs like Claude Code,
    /// vim, less), where history lives inside the program and scrolling requires Page Up / Page Down.
    public var altScreen: Bool?

    public init(lines: [[TermRun]], cursor: [Int]? = nil, lastActivity: Date? = nil, dormant: Bool? = nil,
                scrollback: [[TermRun]]? = nil, altScreen: Bool? = nil) {
        self.lines = lines; self.cursor = cursor; self.lastActivity = lastActivity; self.dormant = dormant
        self.scrollback = scrollback; self.altScreen = altScreen
    }

    /// Full scrollable terminal content: scrollback rows followed by the live viewport rows.
    public var allLines: [[TermRun]] {
        guard let scrollback, !scrollback.isEmpty else { return lines }
        return scrollback + lines
    }

    public static let styleBold = 1
    public static let styleDim = 2
    public static let styleItalic = 4
    public static let styleUnderline = 8
    public static let styleInverse = 16
    public static let trueColorFlag = 0x1_000_000

    /// Approximate JSON size of one styled line, for enforcing a scrollback payload budget under CloudKit's 1 MB record cap.
    public static func estimatedJSONBytes(of line: [TermRun]) -> Int {
        line.reduce(4) { acc, run in
            var n = run.t.utf8.count + 10
            if run.f != nil { n += 10 }
            if run.g != nil { n += 10 }
            if run.s != nil { n += 7 }
            return acc + n
        }
    }

    /// Keeps the newest scrollback lines within `maxLines` and `maxBytes`, stripping leading blank rows
    /// while preserving trailing blank rows adjacent to the viewport. Returns `nil` when empty.
    public static func boundedScrollback(
        _ lines: [[TermRun]],
        maxLines: Int = 300,
        maxBytes: Int = 48_000
    ) -> [[TermRun]]? {
        guard !lines.isEmpty, maxLines > 0, maxBytes > 0 else { return nil }
        var keptReversed: [[TermRun]] = []
        var bytes = 0
        for line in lines.reversed() {
            if keptReversed.count >= maxLines { break }
            let cost = estimatedJSONBytes(of: line)
            if !keptReversed.isEmpty && bytes + cost > maxBytes { break }
            keptReversed.append(line)
            bytes += cost
        }
        var chronological = Array(keptReversed.reversed())
        while let first = chronological.first,
              first.allSatisfy({ $0.t.trimmingCharacters(in: .whitespaces).isEmpty }) {
            chronological.removeFirst()
        }
        return chronological.isEmpty ? nil : chronological
    }

    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }

    public static func decode(_ data: Data) -> StyledScreen? {
        guard !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(StyledScreen.self, from: data)
    }
}

public extension TermTheme {
    /// xterm-256 index → RGB under this theme (0-15 themed, 16-255 standard).
    func rgb(ansi idx: Int) -> RGB {
        if idx >= 0 && idx < 16 { return ansi[idx] }
        if idx >= 16 && idx < 232 {
            let i = idx - 16
            let steps: [UInt32] = [0, 95, 135, 175, 215, 255]
            return RGB(steps[i / 36] << 16 | steps[(i / 6) % 6] << 8 | steps[i % 6])
        }
        if idx >= 232 && idx < 256 {
            let v = UInt32(8 + (idx - 232) * 10)
            return RGB(v << 16 | v << 8 | v)
        }
        return foreground
    }

    /// Decode a TermRun color code (ansi index or trueColorFlag | rgb).
    func rgb(code: Int) -> RGB {
        if code >= StyledScreen.trueColorFlag {
            return RGB(UInt32(code - StyledScreen.trueColorFlag))
        }
        return rgb(ansi: code)
    }
}

public extension StyledScreen {
    /// The screen as terminal bytes, for redrawing it in a real terminal view (a guest's tab in
    /// collaborative mode): home, each line cleared and rewritten with its SGR attributes, the
    /// rest of the screen cleared. Autowrap is off so lines wider than the viewer clip, not wrap.
    /// The cursor goes where the host has it, counted up from the last line: a viewer with fewer
    /// rows has scrolled by then. No cursor known → none shown, rather than one after the last line.
    func ansi() -> String {
        var out = "\u{1b}[?7l\u{1b}[H"
        for (i, line) in lines.enumerated() {
            if i > 0 { out += "\r\n" }
            out += "\u{1b}[2K"
            for run in line {
                var sgr: [String] = ["0"]
                if let s = run.s {
                    if s & Self.styleBold != 0 { sgr.append("1") }
                    if s & Self.styleDim != 0 { sgr.append("2") }
                    if s & Self.styleItalic != 0 { sgr.append("3") }
                    if s & Self.styleUnderline != 0 { sgr.append("4") }
                    if s & Self.styleInverse != 0 { sgr.append("7") }
                }
                if let f = run.f { sgr.append(Self.sgrColor(f, base: 38)) }
                if let g = run.g { sgr.append(Self.sgrColor(g, base: 48)) }
                out += "\u{1b}[" + sgr.joined(separator: ";") + "m" + run.t
            }
            out += "\u{1b}[0m"
        }
        out += "\u{1b}[0m\u{1b}[J"
        guard let c = cursor, c.count == 2 else { return out + "\u{1b}[?25l" }
        let last = max(lines.count - 1, 0)
        if c[1] > last { out += String(repeating: "\r\n", count: min(c[1] - last, 500)) }
        else if c[1] < last { out += "\u{1b}[\(last - c[1])A" }
        return out + "\u{1b}[\(c[0] + 1)G\u{1b}[?25h"
    }

    private static func sgrColor(_ code: Int, base: Int) -> String {
        if code >= trueColorFlag {
            let rgb = code - trueColorFlag
            return "\(base);2;\(rgb >> 16 & 0xff);\(rgb >> 8 & 0xff);\(rgb & 0xff)"
        }
        return "\(base);5;\(code)"
    }
}
