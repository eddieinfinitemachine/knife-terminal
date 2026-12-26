import SwiftUI
import UIKit
import KnifeKit

// ─── Terminal Layout Modes ───

enum TerminalLayoutMode: String, CaseIterable, Identifiable {
    /// Reflows hard-wrapped Mac prose, clamps rules, cleans wide boxes, and lifts low-contrast ANSI.
    case readable
    /// Solves the exact font size so the Mac's column width fits edge-to-edge unwrapped (great on Duo / landscape).
    case fitWidth
    /// 1:1 unwrapped Mac layout at the chosen point size with 2D pan and pinch-to-zoom.
    case actual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .readable: return "Readable (Reflow)"
        case .fitWidth: return "Fit Mac Width"
        case .actual: return "Actual Size (Pan & Zoom)"
        }
    }

    var symbol: String {
        switch self {
        case .readable: return "text.alignleft"
        case .fitWidth: return "arrow.left.and.right.text.vertical"
        case .actual: return "arrow.up.left.and.arrow.down.right"
        }
    }
}

// ─── Pure Reflow & Cleaning Engine for Mobile Terminal Reading ───

enum TerminalScreenFormatter {
    private static let ruleChars: Set<Character> = ["─", "━", "═", "╌", "┄", "┈", "╍", "┅", "┉", "⎯", "▁", "▔", "-", "=", "_"]
    private static let boxScalars: ClosedRange<UInt32> = 0x2500...0x259F
    private static let squeezable: Set<Character> = ["─", "━", "═", "╌", "┄", "┈", "╍", "┅", "┉", "⎯", "▁", "▔", "-", "=", "_", "·", " "]

    /// Plain text extraction for Copy Screen and search.
    static func plainText(_ screen: StyledScreen) -> String {
        var lines = screen.allLines.map { line in
            let s = line.map(\.t).joined()
            return String(s.reversed().drop(while: { $0 == " " }).reversed())
        }
        while lines.last == "" { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// Transforms a Mac terminal screen into clean, legible mobile lines:
    /// - trims leading & trailing blanks and collapses 3+ blank lines to 1
    /// - clamps full-width horizontal rules to `cols` so they never wrap raggedly
    /// - strips trailing right borders on overflowing box rows so text word-wraps cleanly
    /// - joins hard-wrapped Mac prose paragraphs so sentences flow naturally on phone screens
    static func formatReadable(_ rawLines: [[TermRun]], cols: Int, macCols: Int) -> [[TermRun]] {
        var trimmed = rawLines.map(trimTrailingSpaces)
        while let first = trimmed.first, isBlank(first) { trimmed.removeFirst() }
        while let last = trimmed.last, isBlank(last) { trimmed.removeLast() }

        // Collapse excessive consecutive blank lines (3+ -> 1)
        var compacted: [[TermRun]] = []
        var blankRun = 0
        for line in trimmed {
            if isBlank(line) {
                blankRun += 1
                if blankRun <= 1 { compacted.append([]) }
            } else {
                blankRun = 0
                compacted.append(line)
            }
        }

        // Join hard-wrapped Mac prose lines into flowing paragraphs.
        // Claude Code and agy wrap prose around 50–80 cols even on wider Mac windows.
        var reflowed: [[TermRun]] = []
        let wrapThreshold = 42

        for line in compacted {
            if let prev = reflowed.last, shouldJoinProse(prev: prev, next: line, threshold: wrapThreshold) {
                var merged = prev
                // Append a single space using the previous run's styling, then the next line without its leading indent
                let strippedNext = dropLeadingSpaces(line)
                if !strippedNext.isEmpty {
                    let prevEndsSpace = merged.last?.t.hasSuffix(" ") == true
                    if !prevEndsSpace {
                        if var lastRun = merged.popLast() {
                            lastRun.t += " "
                            merged.append(lastRun)
                        }
                    }
                    merged.append(contentsOf: strippedNext)
                    reflowed[reflowed.count - 1] = merged
                }
            } else {
                reflowed.append(line)
            }
        }

        // Clean rules and overflowing boxes to fit `cols`
        return reflowed.map { line in
            cleanLineForWidth(line, cols: cols)
        }
    }

    static func isBoxDrawing(_ line: [TermRun]) -> Bool {
        line.contains { run in
            run.t.unicodeScalars.contains { boxScalars.contains($0.value) }
        }
    }

    /// True if the line is purely horizontal rule/border characters (e.g. `╭────╮`, `──────`, `╰────╯`).
    static func isHorizontalRule(_ line: [TermRun]) -> Bool {
        let s = line.map(\.t).joined().trimmingCharacters(in: .whitespaces)
        guard s.count >= 4 else { return false }
        let borderCorners: Set<Character> = ["╭", "╮", "╰", "╯", "┌", "┐", "└", "┘", "├", "┤", "┬", "┴", "┼", "┃", "║", "╠", "╣"]
        return s.allSatisfy { ruleChars.contains($0) || borderCorners.contains($0) || $0 == " " }
    }

    /// True if a box line has readable inner text (e.g. `│ > fade city lights... │`) rather than being pure frame art.
    static func isBoxedContent(_ line: [TermRun]) -> Bool {
        let s = line.map(\.t).joined().trimmingCharacters(in: .whitespaces)
        guard let first = s.first, (first == "│" || first == "┃" || first == "║") else { return false }
        let inner = s.dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: " │┃║"))
        return !inner.isEmpty
    }

    private static func isBlank(_ line: [TermRun]) -> Bool {
        line.allSatisfy { $0.t.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private static func trimTrailingSpaces(_ line: [TermRun]) -> [TermRun] {
        var out = line
        while var last = out.last {
            let trimmed = String(last.t.reversed().drop(while: { $0 == " " }).reversed())
            if trimmed.isEmpty {
                out.removeLast()
            } else {
                last.t = trimmed
                out[out.count - 1] = last
                break
            }
        }
        return out
    }

    private static func leadingSpaces(_ line: [TermRun]) -> Int {
        var count = 0
        for run in line {
            for ch in run.t {
                if ch == " " { count += 1 } else { return count }
            }
        }
        return count
    }

    private static func dropLeadingSpaces(_ line: [TermRun]) -> [TermRun] {
        var out: [TermRun] = []
        var dropping = true
        for var run in line {
            if dropping {
                let stripped = String(run.t.drop(while: { $0 == " " }))
                if stripped.isEmpty { continue }
                run.t = stripped
                dropping = false
            }
            out.append(run)
        }
        return out
    }

    /// Detects two consecutive terminal lines that are actually one hard-wrapped prose paragraph.
    private static func shouldJoinProse(prev: [TermRun], next: [TermRun], threshold: Int) -> Bool {
        guard !isBlank(prev), !isBlank(next) else { return false }
        guard !isBoxDrawing(prev), !isBoxDrawing(next) else { return false }
        let prevText = prev.map(\.t).joined()
        let nextText = next.map(\.t).joined()
        let prevTrim = prevText.trimmingCharacters(in: .whitespaces)
        let nextTrim = nextText.trimmingCharacters(in: .whitespaces)

        // Must be long enough to have plausibly hit the Mac terminal's wrap margin
        guard prevText.count >= threshold else { return false }
        // Don't merge tables, diffs, code fences, prompts, or list items
        if prevTrim.contains("│") || prevTrim.contains("|") || nextTrim.contains("│") || nextTrim.contains("|") { return false }
        if isStructuralStart(nextTrim) || isStructuralStart(prevTrim) && prevText.count < threshold + 6 { return false }
        // Same indentation (never merge a de-dented line onto an indented command or code line)
        let pIndent = leadingSpaces(prev)
        let nIndent = leadingSpaces(next)
        guard pIndent == nIndent else { return false }
        // Previous line shouldn't end with a colon or shell prompt marker
        if prevTrim.hasSuffix(":") || prevTrim.hasSuffix("$") || prevTrim.hasSuffix("%") { return false }
        // Next line starting with lowercase or punctuation or continuing a sentence
        guard let firstChar = nextTrim.first else { return false }
        if firstChar.isLowercase || firstChar.isNumber || firstChar == "(" || firstChar == "\"" || firstChar == "'" || firstChar == "`" {
            return true
        }
        // Or previous line did NOT end with sentence-ending punctuation
        if let lastChar = prevTrim.last, !".!?".contains(lastChar), firstChar.isLetter {
            return true
        }
        return false
    }

    private static func isStructuralStart(_ s: String) -> Bool {
        guard let first = s.first else { return true }
        let markers: Set<Character> = ["●", "✻", "✳", "❯", ">", "$", "%", "#", "•", "-", "*", "+", "⎿", "✓", "✗", "⚠", "›"]
        if markers.contains(first) { return true }
        if s.hasPrefix("```") || s.hasPrefix("diff ") || s.hasPrefix("@@") { return true }
        // Numbered list item: "1. " or "2) "
        if first.isNumber, s.firstMatch(of: #/^\d+[.)]\s/#) != nil { return true }
        return false
    }

    /// Clamps rules to `cols` and strips right-hand box borders on overflowing boxed rows so words never slice mid-word.
    private static func cleanLineForWidth(_ line: [TermRun], cols: Int) -> [TermRun] {
        let total = line.reduce(0) { $0 + $1.t.count }
        guard total > cols else { return line }

        // If it's a pure horizontal border/rule (e.g. `╭───────────────╮`), squeeze cleanly to fit `cols`
        if isHorizontalRule(line) {
            return squeeze(line, toCols: cols)
        }

        // If it's boxed content (`│ > fade city lights... │`), drop the trailing right-side border
        // when wider than the phone so it word-wraps cleanly instead of breaking a word in half.
        if isBoxedContent(line) {
            var cleaned = trimTrailingSpaces(line)
            if var last = cleaned.last, let ch = last.t.last, ch == "│" || ch == "┃" || ch == "║" {
                last.t.removeLast()
                if last.t.trimmingCharacters(in: .whitespaces).isEmpty {
                    cleaned.removeLast()
                } else {
                    cleaned[cleaned.count - 1] = last
                }
                cleaned = trimTrailingSpaces(cleaned)
            }
            return squeeze(cleaned, toCols: cols)
        }

        return squeeze(line, toCols: cols)
    }

    /// Shrink runs of repeated horizontal filler (rules, padding) so wide desktop lines fit `cols`.
    static func squeeze(_ line: [TermRun], toCols cols: Int) -> [TermRun] {
        var overflow = line.reduce(0) { $0 + $1.t.count } - cols
        guard overflow > 0 else { return line }
        var out: [TermRun] = []
        var seenInk = false
        for var run in line {
            if overflow <= 0 { out.append(run); continue }
            var newText = ""
            var i = run.t.startIndex
            while i < run.t.endIndex {
                let ch = run.t[i]
                var j = run.t.index(after: i)
                while j < run.t.endIndex, run.t[j] == ch { j = run.t.index(after: j) }
                var len = run.t.distance(from: i, to: j)
                let isIndent = ch == " " && !seenInk
                if ch != " " { seenInk = true }
                if overflow > 0, len > 3, !isIndent, squeezable.contains(ch) {
                    let cut = min(len - 3, overflow)
                    len -= cut
                    overflow -= cut
                }
                newText += String(repeating: ch, count: len)
                i = j
            }
            run.t = newText
            out.append(run)
        }
        return out
    }

    /// Ensures ANSI foreground colors keep comfortable readability on dark (#282C34) and light (#FFFFFF) backgrounds.
    static func legibleColor(_ c: TermTheme.RGB, dark: Bool, dim: Bool) -> UIColor {
        var r = CGFloat(c.r) / 255
        var g = CGFloat(c.g) / 255
        var b = CGFloat(c.b) / 255

        // Relative luminance (sRGB approx)
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        if dark {
            // Soften pure white to prevent OLED halation
            if c.r == 255 && c.g == 255 && c.b == 255 {
                r = 0xE6 / 255; g = 0xE8 / 255; b = 0xEC / 255
            } else if lum < 0.28 {
                // Lift very dark ANSI blues/grays so they stay legible on #282C34
                let boost = (0.34 - lum) * 0.9
                r = min(1, r + boost)
                g = min(1, g + boost)
                b = min(1, b + boost)
            }
        } else {
            // Darken very bright ANSI yellows/cyans/grays on pure white paper
            if lum > 0.72 {
                let factor: CGFloat = 0.56
                r *= factor; g *= factor; b *= factor
            }
        }
        return UIColor(red: r, green: g, blue: b, alpha: dim ? 0.68 : 1.0)
    }
}

// ─── Native Terminal Mirror View (Readable Reflow + Fit Mac Width + Pan/Zoom + Find) ───

private func termUIColor(_ c: TermTheme.RGB, alpha: CGFloat = 1) -> UIColor {
    UIColor(red: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: alpha)
}

enum RemotePageDirection: Equatable {
    case up
    case down
}

enum RemotePullHint: Equatable {
    case up(ready: Bool)
    case down(ready: Bool)
}

struct MirrorTextView: UIViewRepresentable {
    let styled: Data
    let macCols: Int
    let dark: Bool
    let size: CGFloat
    let mode: TerminalLayoutMode
    let searchQuery: String
    let activeHitIndex: Int
    let scrollToBottomToken: Int
    var pendingPageDirection: RemotePageDirection? = nil
    @Binding var lineRatio: Double
    @Binding var isNearBottom: Bool
    @Binding var matchCount: Int
    var onRemotePage: ((RemotePageDirection) -> Void)? = nil
    var onPullHint: ((RemotePullHint?) -> Void)? = nil
    var onPinchSize: ((CGFloat) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MirrorTextUIView {
        let tv = MirrorTextUIView()
        tv.delegate = context.coordinator
        tv.isEditable = false
        tv.isSelectable = true
        tv.alwaysBounceVertical = true
        tv.showsHorizontalScrollIndicator = true
        tv.startPinchToZoom()
        tv.keyboardDismissMode = .interactive
        tv.textContainerInset = UIEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        return tv
    }

    func updateUIView(_ tv: MirrorTextUIView, context: Context) {
        context.coordinator.parent = self
        tv.onPinchSize = onPinchSize
        tv.onMatchCount = { count in
            if matchCount != count {
                DispatchQueue.main.async { matchCount = count }
            }
        }
        tv.onNearBottomChanged = { near in
            if isNearBottom != near {
                DispatchQueue.main.async { isNearBottom = near }
            }
        }
        tv.linkTextAttributes = [
            .foregroundColor: (dark ? TermTheme.dark : TermTheme.light).accent.uiColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        tv.render(
            styled: styled,
            macCols: macCols,
            dark: dark,
            size: size,
            mode: mode,
            searchQuery: searchQuery,
            activeHitIndex: activeHitIndex,
            scrollToBottomToken: scrollToBottomToken,
            pendingPageDirection: pendingPageDirection,
            savedRatio: lineRatio
        )
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: MirrorTextView
        private var armedPull: RemotePageDirection?
        private var lastReportedHint: RemotePullHint?
        init(_ parent: MirrorTextView) { self.parent = parent }

        private func reportHint(_ hint: RemotePullHint?) {
            guard hint != lastReportedHint else { return }
            lastReportedHint = hint
            DispatchQueue.main.async { self.parent.onPullHint?(hint) }
        }

        func scrollViewDidScroll(_ sv: UIScrollView) {
            guard let tv = sv as? MirrorTextUIView, !tv.isApplyingRender else { return }
            let minY = -sv.adjustedContentInset.top
            let visibleH = max(1, sv.bounds.height - sv.adjustedContentInset.top - sv.adjustedContentInset.bottom)
            let scrollable = max(0, sv.contentSize.height - visibleH)
            let maxY = minY + scrollable
            let near = scrollable <= 24 || sv.contentOffset.y >= maxY - 72
            if parent.isNearBottom != near {
                DispatchQueue.main.async { self.parent.isNearBottom = near }
            }
            if scrollable > 1 {
                let ratio = min(1, max(0, Double((sv.contentOffset.y - minY) / scrollable)))
                if abs(parent.lineRatio - ratio) > 0.02 {
                    DispatchQueue.main.async { self.parent.lineRatio = ratio }
                }
            }

            // Fullscreen / alternate-screen TUIs (e.g. Claude Code fullscreen, vim, less) keep scrollback
            // inside the Mac program: pulling past the top/bottom edge sends Page Up / Page Down.
            if tv.isAltScreen && sv.isDragging {
                let threshold: CGFloat = 56
                let topPull = minY - sv.contentOffset.y
                let bottomPull = sv.contentOffset.y - maxY
                if topPull >= threshold {
                    if armedPull != .up {
                        armedPull = .up
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    reportHint(.up(ready: true))
                } else if topPull > 16 {
                    armedPull = nil
                    reportHint(.up(ready: false))
                } else if bottomPull >= threshold {
                    if armedPull != .down {
                        armedPull = .down
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    reportHint(.down(ready: true))
                } else if bottomPull > 16 {
                    armedPull = nil
                    reportHint(.down(ready: false))
                } else {
                    armedPull = nil
                    reportHint(nil)
                }
            }
        }

        func scrollViewDidEndDragging(_ sv: UIScrollView, willDecelerate decelerate: Bool) {
            if let dir = armedPull {
                armedPull = nil
                reportHint(nil)
                (sv as? MirrorTextUIView)?.notePendingRemotePage(dir)
                DispatchQueue.main.async { self.parent.onRemotePage?(dir) }
            } else {
                reportHint(nil)
            }
            if !decelerate {
                (sv as? MirrorTextUIView)?.flushPendingRenderIfNeeded()
            }
        }

        func scrollViewDidEndDecelerating(_ sv: UIScrollView) {
            reportHint(nil)
            (sv as? MirrorTextUIView)?.flushPendingRenderIfNeeded()
        }

        func scrollViewDidEndScrollingAnimation(_ sv: UIScrollView) {
            (sv as? MirrorTextUIView)?.flushPendingRenderIfNeeded()
        }
    }
}

final class MirrorTextUIView: UITextView {
    private var lastStyled = Data()
    private var lastMacCols = 0
    private var lastDark: Bool?
    private var lastWidth: CGFloat = 0
    private var lastSize: CGFloat = 13
    private var lastMode: TerminalLayoutMode = .readable
    private var lastSearchQuery = ""
    private var lastActiveHit = -1
    private var lastScrollToken = 0
    private var pinchBase: CGFloat = 13
    private var pendingRatio: Double = 1.0
    private var hasPendingRender = false
    private var pendingLayoutChange = false
    private var pendingRemotePageAnchor: RemotePageDirection?
    private(set) var isApplyingRender = false
    private(set) var isAltScreen = false
    var onPinchSize: ((CGFloat) -> Void)?
    var onMatchCount: ((Int) -> Void)?
    var onNearBottomChanged: ((Bool) -> Void)?

    func startPinchToZoom() {
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
    }

    func notePendingRemotePage(_ dir: RemotePageDirection) {
        pendingRemotePageAnchor = dir
    }

    func flushPendingRenderIfNeeded() {
        guard hasPendingRender, !isTracking, !isDragging, !isDecelerating else { return }
        hasPendingRender = false
        let layoutChanged = pendingLayoutChange
        pendingLayoutChange = false
        rerender(layoutChanged: layoutChanged)
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        if g.state == .began { pinchBase = lastSize }
        let next = max(7, min(24, pinchBase * g.scale))
        guard abs(next - lastSize) > 0.2 else { return }
        lastSize = next
        UserDefaults.standard.set(Double(next), forKey: "knife.mirrorSize")
        onPinchSize?(next)
        rerender(layoutChanged: true)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.width - lastWidth) > 0.5 {
            lastWidth = bounds.width
            rerender(layoutChanged: true)
        }
    }

    func render(
        styled: Data,
        macCols: Int,
        dark: Bool,
        size: CGFloat,
        mode: TerminalLayoutMode,
        searchQuery: String,
        activeHitIndex: Int,
        scrollToBottomToken: Int,
        pendingPageDirection: RemotePageDirection?,
        savedRatio: Double
    ) {
        pendingRatio = savedRatio
        pendingRemotePageAnchor = pendingPageDirection
        let jumpedToBottom = scrollToBottomToken != lastScrollToken
        lastScrollToken = scrollToBottomToken

        let layoutChanged = macCols != lastMacCols
            || abs(size - lastSize) > 0.05
            || mode != lastMode

        let needsRedraw = styled != lastStyled
            || dark != lastDark
            || layoutChanged
            || searchQuery != lastSearchQuery
            || activeHitIndex != lastActiveHit

        if needsRedraw {
            lastStyled = styled
            lastMacCols = macCols
            lastDark = dark
            lastSize = size
            lastMode = mode
            lastSearchQuery = searchQuery
            lastActiveHit = activeHitIndex
            // Never swap attributedText mid-scroll: doing so kills scroll momentum and snaps the viewport.
            if (isTracking || isDragging || isDecelerating) && !jumpedToBottom {
                hasPendingRender = true
                pendingLayoutChange = pendingLayoutChange || layoutChanged
            } else {
                hasPendingRender = false
                pendingLayoutChange = false
                rerender(layoutChanged: layoutChanged)
            }
        }

        if jumpedToBottom {
            pendingRemotePageAnchor = nil
            scrollToBottom(animated: true)
        }
    }

    func scrollToBottom(animated: Bool) {
        if let tlm = textLayoutManager {
            tlm.ensureLayout(for: tlm.documentRange)
        }
        layoutIfNeeded()
        let minY = -adjustedContentInset.top
        let visibleH = max(1, bounds.height - adjustedContentInset.top - adjustedContentInset.bottom)
        let maxY = minY + max(0, contentSize.height - visibleH)
        setContentOffset(CGPoint(x: contentOffset.x, y: maxY), animated: animated)
    }

    private func rerender(layoutChanged: Bool = false) {
        let isDark = lastDark ?? false
        let theme: TermTheme = isDark ? .dark : .light
        backgroundColor = termUIColor(theme.background)
        guard bounds.width > 40, let screen = StyledScreen.decode(lastStyled) else {
            onMatchCount?(0)
            return
        }
        isAltScreen = screen.altScreen == true
        let sourceLines = screen.allLines

        let horizPad: CGFloat = lastMode == .fitWidth ? 8 : 14
        textContainerInset = UIEdgeInsets(top: 14, left: horizPad, bottom: 14, right: horizPad)
        let usable = bounds.width - textContainerInset.left - textContainerInset.right - 2 * textContainer.lineFragmentPadding

        // Solve font size: in Fit Mac Width, pick the largest size where `macCols` fits unwrapped.
        let effectiveSize: CGFloat
        if lastMode == .fitWidth {
            let targetCols = max(40, lastMacCols > 0 ? lastMacCols : maxLineWidth(sourceLines))
            let sampleW = ("W" as NSString).size(withAttributes: [.font: Self.font(size: 10, bold: false)]).width
            let solved = (usable / (CGFloat(targetCols) * max(1, sampleW))) * 10
            effectiveSize = max(6.5, min(18, floor(solved * 2) / 2))
        } else {
            effectiveSize = lastSize
        }

        let tracksWidth = lastMode != .actual
        textContainer.widthTracksTextView = tracksWidth
        textContainer.size = CGSize(width: tracksWidth ? usable : 100_000, height: .greatestFiniteMagnitude)

        let regular = Self.font(size: effectiveSize, bold: false)
        let boldFont = Self.font(size: effectiveSize, bold: true)
        let cellW = max(1, ("W" as NSString).size(withAttributes: [.font: regular]).width)
        let cols = max(24, Int(usable / cellW))

        let linesToDraw: [[TermRun]] = switch lastMode {
        case .readable:
            TerminalScreenFormatter.formatReadable(sourceLines, cols: cols, macCols: lastMacCols)
        case .fitWidth, .actual:
            trimTrailingBlankLines(sourceLines)
        }

        let lineSpace: CGFloat = lastMode == .readable ? 3.5 : 1.5
        let prose = NSMutableParagraphStyle()
        prose.lineBreakMode = lastMode == .readable ? .byWordWrapping : .byClipping
        prose.lineSpacing = lineSpace

        let rulePara = NSMutableParagraphStyle()
        rulePara.lineBreakMode = lastMode == .readable ? .byCharWrapping : .byClipping
        rulePara.lineSpacing = 1

        let out = NSMutableAttributedString()
        for (i, line) in linesToDraw.enumerated() {
            let para = (lastMode == .readable && TerminalScreenFormatter.isHorizontalRule(line)) ? rulePara : prose
            for run in line {
                let style = run.s ?? 0
                var attrs: [NSAttributedString.Key: Any] = [.paragraphStyle: para]
                attrs[.font] = style & StyledScreen.styleBold != 0 ? boldFont : regular
                var fg = run.f.map { theme.rgb(code: $0) } ?? theme.foreground
                var bg = run.g.map { theme.rgb(code: $0) }
                if style & StyledScreen.styleInverse != 0 {
                    (fg, bg) = (bg ?? theme.background, fg)
                }
                let isDim = style & StyledScreen.styleDim != 0
                if bg == nil {
                    attrs[.foregroundColor] = TerminalScreenFormatter.legibleColor(fg, dark: isDark, dim: isDim)
                } else {
                    attrs[.foregroundColor] = termUIColor(fg, alpha: isDim ? 0.65 : 1)
                    if let bg { attrs[.backgroundColor] = termUIColor(bg) }
                }
                if style & StyledScreen.styleUnderline != 0 { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if style & StyledScreen.styleItalic != 0 { attrs[.obliqueness] = 0.2 }
                out.append(NSAttributedString(string: run.t, attributes: attrs))
            }
            if i < linesToDraw.count - 1 {
                out.append(NSAttributedString(string: "\n", attributes: [.font: regular, .paragraphStyle: prose]))
            }
        }

        Self.linkify(out)

        // Highlight search matches if Find in Session is active
        var activeRange: NSRange?
        let q = lastSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            let matches = Self.findMatches(in: out.string, query: q)
            onMatchCount?(matches.count)
            let passiveBg = isDark
                ? UIColor(red: 0xB2 / 255, green: 0xB9 / 255, blue: 0xF4 / 255, alpha: 0.28)
                : UIColor(red: 0x2F / 255, green: 0x5D / 255, blue: 0x99 / 255, alpha: 0.20)
            let activeBg = isDark
                ? UIColor(red: 0xF0 / 255, green: 0xA4 / 255, blue: 0x6C / 255, alpha: 0.85)
                : UIColor(red: 0xF5 / 255, green: 0x9E / 255, blue: 0x0B / 255, alpha: 0.85)
            let activeFg = UIColor(red: 0x11 / 255, green: 0x13 / 255, blue: 0x18 / 255, alpha: 1)

            let clampedIdx = matches.isEmpty ? -1 : ((lastActiveHit % matches.count) + matches.count) % matches.count
            for (idx, range) in matches.enumerated() {
                if idx == clampedIdx {
                    out.addAttribute(.backgroundColor, value: activeBg, range: range)
                    out.addAttribute(.foregroundColor, value: activeFg, range: range)
                    activeRange = range
                } else {
                    out.addAttribute(.backgroundColor, value: passiveBg, range: range)
                }
            }
        } else {
            onMatchCount?(0)
        }

        let firstLoad = attributedText.length == 0
        let oldMinY = -adjustedContentInset.top
        let oldVisibleH = max(1, bounds.height - adjustedContentInset.top - adjustedContentInset.bottom)
        let oldScrollable = max(0, contentSize.height - oldVisibleH)
        let oldMaxY = oldMinY + oldScrollable
        let oldOffsetY = contentOffset.y
        let currentRatio = firstLoad
            ? pendingRatio
            : (oldScrollable > 1 ? min(1, max(0, Double((oldOffsetY - oldMinY) / oldScrollable))) : 1.0)
        let nearBottom = firstLoad ? (pendingRatio >= 0.95) : (oldScrollable <= 24 || oldOffsetY >= oldMaxY - 64)

        isApplyingRender = true
        defer { isApplyingRender = false }

        attributedText = out
        if let tlm = textLayoutManager {
            tlm.ensureLayout(for: tlm.documentRange)
        }
        layoutIfNeeded()

        let newMinY = -adjustedContentInset.top
        let newVisibleH = max(1, bounds.height - adjustedContentInset.top - adjustedContentInset.bottom)
        let newScrollable = max(0, contentSize.height - newVisibleH)
        let newMaxY = newMinY + newScrollable

        if let activeRange {
            scrollRangeToVisible(activeRange)
        } else if let dir = pendingRemotePageAnchor, !firstLoad {
            pendingRemotePageAnchor = nil
            let targetY = dir == .up ? newMinY : newMaxY
            setContentOffset(CGPoint(x: contentOffset.x, y: targetY), animated: false)
        } else if nearBottom {
            setContentOffset(CGPoint(x: 0, y: newMaxY), animated: false)
        } else if firstLoad || layoutChanged {
            let targetY = newMinY + CGFloat(currentRatio) * newScrollable
            setContentOffset(CGPoint(x: contentOffset.x, y: min(newMaxY, max(newMinY, targetY))), animated: false)
        } else {
            // Content-only update while scrolled up: preserve exact Y offset so reading doesn't drift
            // downward whenever new output appends below.
            let clampedY = min(newMaxY, max(newMinY, oldOffsetY))
            setContentOffset(CGPoint(x: contentOffset.x, y: clampedY), animated: false)
        }

        let nowNear = newScrollable <= 24 || contentOffset.y >= newMaxY - 72
        onNearBottomChanged?(nowNear)
    }

    private func trimTrailingBlankLines(_ lines: [[TermRun]]) -> [[TermRun]] {
        var out = lines
        while let last = out.last, last.allSatisfy({ $0.t.trimmingCharacters(in: .whitespaces).isEmpty }) {
            out.removeLast()
        }
        return out
    }

    private func maxLineWidth(_ lines: [[TermRun]]) -> Int {
        lines.map { $0.reduce(0) { $0 + $1.t.count } }.max() ?? 80
    }

    static func font(size: CGFloat, bold: Bool) -> UIFont {
        UIFont(name: bold ? "JetBrains Mono Bold" : "JetBrains Mono", size: size)
            ?? .monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular)
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func linkify(_ out: NSMutableAttributedString) {
        guard let detector = linkDetector else { return }
        let s = out.string as NSString
        for m in detector.matches(in: out.string, range: NSRange(location: 0, length: s.length)) {
            guard let url = m.url else { continue }
            out.addAttribute(.link, value: url, range: m.range)
        }
    }

    static func findMatches(in text: String, query: String) -> [NSRange] {
        let ns = text as NSString
        var ranges: [NSRange] = []
        var searchRange = NSRange(location: 0, length: ns.length)
        while searchRange.location < ns.length {
            let found = ns.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange)
            if found.location == NSNotFound { break }
            ranges.append(found)
            let nextLoc = found.location + max(1, found.length)
            searchRange = NSRange(location: nextLoc, length: ns.length - nextLoc)
        }
        return ranges
    }
}

// ─── Terminal Quick Key Strip (accessible TUI control on touch screens) ───

struct TerminalKeyStrip: View {
    let tab: MirroredTab
    let showJobPicks: Bool
    let multiSelect: Bool
    /// The row is hidden: only the keys that answer a waiting session.
    var answersOnly = false
    var altScreen: Bool = false
    var remotePagedUp: Bool = false
    let palette: KnifePalette
    let onSend: (String) -> Void

    private struct KeyDef: Identifiable {
        let id: String
        let label: String
        let a11y: String
        let seq: String
        let accent: Bool
    }

    private var keys: [KeyDef] {
        var list: [KeyDef] = []
        if showJobPicks {
            for n in 1...3 {
                list.append(KeyDef(id: "pick-\(n)", label: "\(n)", a11y: "Choose option \(n)", seq: "\(n)\r", accent: true))
            }
        }
        if multiSelect {
            list.append(KeyDef(id: "submit", label: "Submit", a11y: "Submit selections", seq: ScreenPrompt.multiSelectSubmit, accent: true))
        }
        if answersOnly { return list }
        let pageKeys = [
            KeyDef(id: "pgup", label: "PgUp", a11y: "Scroll terminal up one page", seq: "\u{1b}[5~", accent: altScreen),
            KeyDef(id: "pgdn", label: "PgDn", a11y: "Scroll terminal down one page", seq: "\u{1b}[6~", accent: altScreen),
        ]
        if altScreen {
            list += pageKeys
            if remotePagedUp {
                list.append(KeyDef(id: "end", label: "Bottom", a11y: "Jump terminal to bottom", seq: "\u{1b}[1;5F", accent: true))
            }
        }
        list += [
            KeyDef(id: "esc", label: "Esc", a11y: "Escape", seq: "\u{1b}", accent: false),
            KeyDef(id: "tab", label: "Tab", a11y: "Tab", seq: "\t", accent: false),
            KeyDef(id: "ctrlc", label: "^C", a11y: "Control C interrupt", seq: "\u{03}", accent: false),
            KeyDef(id: "up", label: "↑", a11y: "Up arrow", seq: "\u{1b}[A", accent: false),
            KeyDef(id: "down", label: "↓", a11y: "Down arrow", seq: "\u{1b}[B", accent: false),
            KeyDef(id: "left", label: "←", a11y: "Left arrow", seq: "\u{1b}[D", accent: false),
            KeyDef(id: "right", label: "→", a11y: "Right arrow", seq: "\u{1b}[C", accent: false),
            KeyDef(id: "ret", label: "⏎", a11y: "Return", seq: "\r", accent: false),
        ]
        if !altScreen {
            list += pageKeys
        }
        return list
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(keys) { key in
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onSend(key.seq)
                    } label: {
                        Text(key.label)
                            .font(mono(12, bold: true, relativeTo: .caption))
                            .monospacedDigit()
                            .foregroundStyle(key.accent ? palette.accent : palette.ink)
                            .padding(.horizontal, 12)
                            .frame(minWidth: KnifeMetrics.minTouchTarget, minHeight: 34)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(key.accent ? palette.accentFill : palette.surfaceRaised)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(key.accent ? palette.accent.opacity(0.4) : palette.hairline, lineWidth: 1)
                            )
                    }
                    .buttonStyle(KnifePressButtonStyle())
                    .accessibilityLabel(key.a11y)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) {
            Rectangle().fill(palette.hairline).frame(height: 0.5)
        }
    }
}

// ─── Inline Find-in-Session Bar (works in both Chat and Terminal viewers) ───

struct SessionFindBar: View {
    @Binding var query: String
    let matchCount: Int
    let activeIndex: Int
    let palette: KnifePalette
    let onStep: (Int) -> Void
    let onClose: () -> Void
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.inkTertiary)

                TextField("Find in session", text: $query)
                    .font(ui(14, relativeTo: .subheadline))
                    .foregroundStyle(palette.inkStrong)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($fieldFocused)
                    .onSubmit { onStep(1) }

                if !query.isEmpty {
                    Text(matchCount > 0 ? "\(activeIndex + 1) of \(matchCount)" : "No matches")
                        .font(ui(12, relativeTo: .caption))
                        .monospacedDigit()
                        .foregroundStyle(matchCount > 0 ? palette.inkSecondary : palette.attention)

                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(palette.inkTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(palette.hairline, lineWidth: 1)
            )

            Button { onStep(-1) } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 36)
            }
            .disabled(matchCount == 0)
            .accessibilityLabel("Previous match")

            Button { onStep(1) } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 34, height: 36)
            }
            .disabled(matchCount == 0)
            .accessibilityLabel("Next match")

            Button("Done", action: onClose)
                .font(ui(14, bold: true, relativeTo: .subheadline))
                .foregroundStyle(palette.accent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.hairline).frame(height: 0.5)
        }
        .onAppear { fieldFocused = true }
    }
}
